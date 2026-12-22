//! Debug session endpoints (ADR-0013 Sessions and access).
//!
//!     POST   /api/debug/:tenant            {function | worker, version?, event? | invocationId?} -> a session
//!     GET    /debug/:tenant/:session       the session's WebSocket; ?token= from the POST
//!     DELETE /api/debug/:tenant/:session   close the session and abort its run
//!
//! The WebSocket carries the Chrome DevTools Protocol. DevTools cannot send
//! credentials on it, so the session's token, valid for one connection,
//! carries the access.

const std = @import("std");
const functions = @import("functions");

const context_mod = @import("../../../lib/http/context.zig");
const response_mod = @import("../../../lib/http/response.zig");
const stream_mod = @import("../../../lib/http/stream.zig");
const service_mod = @import("../../functions/service.zig");

const Context = context_mod.Context;

fn unavailable(ctx: *Context) !void {
    try ctx.res.setJsonStatus(.service_unavailable, .{ .@"error" = "functions_unavailable", .message = "the functions runtime is not running" });
}

fn fail(ctx: *Context, status: response_mod.Status, code: []const u8, message: []const u8) !void {
    try ctx.res.setJsonStatus(status, .{ .@"error" = code, .message = message });
}

fn invalidTenant(ctx: *Context) !void {
    return fail(ctx, .bad_request, "invalid_tenant", "tenant names use lowercase letters, digits, '-' and '_' (at most 64)");
}

const CreateRequest = struct {
    function: ?[]const u8 = null,
    worker: ?[]const u8 = null,
    version: ?i64 = null,
    event: ?std.json.Value = null,
    invocationId: ?[]const u8 = null,
    /// Where the client has the function's file, e.g. `file:///home/me/app/todo.js`.
    sourceUrl: ?[]const u8 = null,
};

const usage = "expected {\"function\" or \"worker\": name, \"version\"?: n, \"event\"?: any JSON, \"invocationId\"?: id, \"sourceUrl\"?: url}";

pub fn create(ctx: *Context) !void {
    const service = ctx.services.functions orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    if (!functions.manifest.validTenantName(tenant)) return invalidTenant(ctx);
    var arena: std.heap.ArenaAllocator = .init(ctx.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = std.json.parseFromSliceLeaky(CreateRequest, a, ctx.req.body, .{}) catch return fail(ctx, .bad_request, "invalid_request", usage);
    if (body.function == null and body.worker == null and body.invocationId == null) return fail(ctx, .bad_request, "invalid_request", usage);
    if (body.event != null and body.invocationId != null) return fail(ctx, .bad_request, "invalid_request", "give an event or an invocationId, not both");
    if (body.sourceUrl) |url| {
        if (url.len == 0 or url.len > 2048 or !std.unicode.utf8ValidateSlice(url)) return fail(ctx, .bad_request, "invalid_request", "sourceUrl is a URL of at most 2048 bytes");
        for (url) |byte| if (byte < 0x20 or byte == 0x7f) return fail(ctx, .bad_request, "invalid_request", "sourceUrl is a URL of at most 2048 bytes");
    }
    const event_json: ?[]const u8 = if (body.event) |event| try std.json.Stringify.valueAlloc(a, event, .{}) else null;

    const created = service.debug_sessions.open(tenant, .{
        .function = body.function,
        .worker = body.worker,
        .version = body.version,
        .event_json = event_json,
        .invocation_id = body.invocationId,
        .source_url = body.sourceUrl,
    }) catch |err| return switch (err) {
        error.TooManySessions => fail(ctx, .too_many_requests, "too_many_sessions", "the server has as many debug sessions as it allows; close one or retry later"),
        error.TenantBusy => fail(ctx, .conflict, "session_exists", "the tenant already has a debug session; close it first"),
        error.TenantNotFound, error.FunctionNotFound => fail(ctx, .not_found, "function_not_found", "no such function or version"),
        error.WorkerNotFound => fail(ctx, .not_found, "worker_not_found", "no such worker"),
        error.InvocationNotFound => fail(ctx, .not_found, "invocation_not_found", "no such invocation"),
        error.EventNotCaptured => fail(ctx, .conflict, "event_not_captured", "the invocation's event was not captured; set debug.capture_events in the manifest, or pass an event"),
        error.NoEvent => fail(ctx, .bad_request, "event_required", "this worker is not a cron worker: pass an event or an invocationId"),
        error.NoDebugTarget, error.InvalidName => fail(ctx, .bad_request, "invalid_request", usage),
        else => err,
    };

    const scheme_secure = if (ctx.req.header("X-Forwarded-Proto")) |proto| std.ascii.eqlIgnoreCase(std.mem.trim(u8, proto, " "), "https") else false;
    const host = ctx.req.header("Host") orelse "localhost";
    // host/debug/tenant/session?token=…, as both URLs carry it.
    const address = try std.fmt.allocPrint(a, "{s}/debug/{s}/{s}?token={s}", .{ host, tenant, &created.id, &created.token });
    const websocket_url = try std.fmt.allocPrint(a, "{s}://{s}", .{ if (scheme_secure) "wss" else "ws", address });
    var encoded: std.Io.Writer.Allocating = .init(a);
    try std.Uri.Component.percentEncode(&encoded.writer, address, isUnreserved);
    const devtools_url = try std.fmt.allocPrint(a, "devtools://devtools/bundled/js_app.html?v8only=true&{s}={s}", .{ if (scheme_secure) "wss" else "ws", encoded.written() });
    try ctx.res.setJsonStatus(.created, .{
        .tenant = tenant,
        .session = &created.id,
        .websocketUrl = websocket_url,
        .devtoolsUrl = devtools_url,
        .expiresAtMs = created.expires_at_ms,
    });
}

/// Characters kept as they are in the DevTools URL's `ws` parameter; `/`
/// stays readable, `?` and `=` are encoded.
fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~' or c == '/' or c == ':';
}

pub fn connect(ctx: *Context) !void {
    const service = ctx.services.functions orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    const id = ctx.param("session") orelse return error.BadRequest;
    if (!functions.manifest.validTenantName(tenant)) return invalidTenant(ctx);
    if (!stream_mod.headerHasToken(ctx.req.header("Upgrade"), "websocket")) return fail(ctx, .bad_request, "invalid_upgrade", "a debug session is a WebSocket");
    const key = ctx.req.header("Sec-WebSocket-Key") orelse return fail(ctx, .bad_request, "invalid_upgrade", "Sec-WebSocket-Key is missing");
    if (!stream_mod.headerHasToken(ctx.req.header("Connection"), "upgrade") or !std.mem.eql(u8, std.mem.trim(u8, ctx.req.header("Sec-WebSocket-Version") orelse "", " "), "13")) {
        try ctx.res.setHeader("Sec-WebSocket-Version", "13");
        return fail(ctx, .bad_request, "invalid_upgrade", "a WebSocket upgrade needs Connection: Upgrade and Sec-WebSocket-Version: 13");
    }
    const accept = stream_mod.websocketAccept(key);
    const token = (try ctx.req.queryParamAlloc(ctx.allocator, "token")) orelse return fail(ctx, .unauthorized, "unauthorized", "pass the session's token in ?token=");
    defer ctx.allocator.free(token);
    service.debug_sessions.connect(ctx, tenant, id, token) catch |err| return switch (err) {
        error.SessionNotFound => fail(ctx, .not_found, "session_not_found", "no such debug session; it may have ended"),
        error.InvalidToken => fail(ctx, .unauthorized, "unauthorized", "the token is not this session's"),
        error.AlreadyConnected => fail(ctx, .conflict, "already_connected", "the session's token was used; create a new session"),
    };
    // The headers are written when this handler returns.
    ctx.res.status = .switching_protocols;
    ctx.res.content_type = null;
    try ctx.res.setHeader("Upgrade", "websocket");
    try ctx.res.setHeader("Connection", "Upgrade");
    try ctx.res.setOwnedHeader("Sec-WebSocket-Accept", &accept);
}

pub fn delete(ctx: *Context) !void {
    const service = ctx.services.functions orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    const id = ctx.param("session") orelse return error.BadRequest;
    if (!service.debug_sessions.close(tenant, id)) return fail(ctx, .not_found, "session_not_found", "no such debug session");
    ctx.res.setText(.no_content, "");
}
