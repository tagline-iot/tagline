//! Stream endpoints (ADR-0009).
//!
//!     GET  /stream/:tenant/:channel          subscribe: SSE, or WebSocket with an Upgrade
//!     POST /api/stream-tokens/:tenant        {"channels": [...], "ttlSeconds"?, "send"?} -> a token
//!     GET  /api/streams/:tenant              channels with subscriber counts
//!     GET  /streams/dashboard                a demo page that charts a channel
//!
//! Subscribing needs, when an admin is configured, either the admin's Basic
//! credentials or a stream token for the channel in `?token=` (browsers'
//! `EventSource` and `WebSocket` cannot send an Authorization header).
//! `Last-Event-ID` (or `?lastEventId=`) resumes after an event; otherwise
//! `?replay=N` sends the last N buffered events, all of them by default.
//! WebSocket clients whose token was issued with `send` (or who use admin
//! credentials) may send text messages, which invoke functions with a
//! `stream` trigger on the channel.

const std = @import("std");
const functions = @import("functions");

const context_mod = @import("../../../lib/http/context.zig");
const response_mod = @import("../../../lib/http/response.zig");
const stream_mod = @import("../../../lib/http/stream.zig");
const time_mod = @import("../../../lib/time.zig");
const service_mod = @import("../../functions/service.zig");
const hub_mod = @import("../../streams/hub.zig");
const token_mod = @import("../../streams/token.zig");

const Context = context_mod.Context;

const dashboard_html = @embedFile("../assets/stream_dashboard.html");

fn unavailable(ctx: *Context) !void {
    try ctx.res.setJsonStatus(.service_unavailable, .{ .@"error" = "functions_unavailable", .message = "the functions runtime is not running" });
}

fn fail(ctx: *Context, status: response_mod.Status, code: []const u8, message: []const u8) !void {
    try ctx.res.setJsonStatus(status, .{ .@"error" = code, .message = message });
}

pub fn subscribe(ctx: *Context) !void {
    const service = ctx.services.functions orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    const channel = ctx.param("channel") orelse return error.BadRequest;
    if (!functions.manifest.validTenantName(tenant)) return fail(ctx, .bad_request, "invalid_tenant", "tenant names use lowercase letters, digits, '-' and '_' (at most 64)");
    if (!token_mod.validChannel(channel)) return fail(ctx, .bad_request, "invalid_channel", "channel names are 1-64 of a-z 0-9 - _ . starting with a letter or digit");
    const access = try authorized(ctx, service, tenant, channel) orelse {
        try ctx.res.setHeader("WWW-Authenticate", "Basic realm=\"tagline\"");
        return fail(ctx, .unauthorized, "unauthorized", "pass a stream token for this channel in ?token=, or admin credentials");
    };

    const protocol: hub_mod.Protocol = if (stream_mod.headerHasToken(ctx.req.header("Upgrade"), "websocket")) .websocket else .sse;
    var accept: [28]u8 = undefined;
    if (protocol == .websocket) {
        const key = ctx.req.header("Sec-WebSocket-Key") orelse return fail(ctx, .bad_request, "invalid_upgrade", "Sec-WebSocket-Key is missing");
        if (!stream_mod.headerHasToken(ctx.req.header("Connection"), "upgrade") or !std.mem.eql(u8, std.mem.trim(u8, ctx.req.header("Sec-WebSocket-Version") orelse "", " "), "13")) {
            try ctx.res.setHeader("Sec-WebSocket-Version", "13");
            return fail(ctx, .bad_request, "invalid_upgrade", "a WebSocket upgrade needs Connection: Upgrade and Sec-WebSocket-Version: 13");
        }
        accept = stream_mod.websocketAccept(key);
    }

    const last_event_id = ctx.req.header("Last-Event-ID") orelse ctx.req.queryParam("lastEventId");
    const start: hub_mod.Start = if (last_event_id) |id|
        .{ .after = id }
    else if (ctx.req.queryParam("replay")) |raw|
        .{ .last = std.fmt.parseInt(u32, raw, 10) catch return fail(ctx, .bad_request, "invalid_replay", "replay is a count of buffered events") }
    else
        .buffered;
    service.hub.subscribe(ctx, tenant, channel, protocol, start, access.send) catch |err| return switch (err) {
        error.TooManySubscribers => fail(ctx, .too_many_requests, "too_many_subscribers", "the tenant has too many open streams"),
        error.TooManyChannels => fail(ctx, .too_many_requests, "too_many_channels", "the tenant has too many channels"),
        error.InvalidChannel => fail(ctx, .bad_request, "invalid_channel", "invalid channel name"),
        error.OutOfMemory => err,
    };

    // The headers are written when this handler returns.
    switch (protocol) {
        .websocket => {
            ctx.res.status = .switching_protocols;
            ctx.res.content_type = null;
            try ctx.res.setHeader("Upgrade", "websocket");
            try ctx.res.setHeader("Connection", "Upgrade");
            try ctx.res.setOwnedHeader("Sec-WebSocket-Accept", &accept);
        },
        .sse => {
            ctx.res.status = .ok;
            ctx.res.content_type = "text/event-stream; charset=utf-8";
            try ctx.res.setHeader("Cache-Control", "no-cache, no-transform");
            try ctx.res.setHeader("Connection", "close");
            // Ask nginx and similar proxies not to buffer the stream.
            try ctx.res.setHeader("X-Accel-Buffering", "no");
        },
    }
}

/// What the request may do on the channel, or null if it may not subscribe.
/// Admin credentials, and an open server, may also send.
fn authorized(ctx: *Context, service: *service_mod.Service, tenant: []const u8, channel: []const u8) !?token_mod.Access {
    const authenticator = ctx.services.authenticator;
    if (!authenticator.admin.isConfigured()) return .{ .send = true };
    if (try ctx.req.queryParamAlloc(ctx.allocator, "token")) |token| {
        defer ctx.allocator.free(token);
        return service.stream_signer.access(token, tenant, channel, time_mod.milliTimestamp());
    }
    const user = authenticator.authenticateBasic(ctx.allocator, ctx.req.header("Authorization")) catch return null;
    return if (user != null) .{ .send = true } else null;
}

const TokenRequest = struct {
    channels: []const []const u8,
    ttlSeconds: ?i64 = null,
    /// WebSocket clients may send messages to functions.
    send: bool = false,
};

pub fn issueToken(ctx: *Context) !void {
    const service = ctx.services.functions orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    if (!functions.manifest.validTenantName(tenant)) return fail(ctx, .bad_request, "invalid_tenant", "tenant names use lowercase letters, digits, '-' and '_' (at most 64)");
    const parsed = std.json.parseFromSlice(TokenRequest, ctx.allocator, ctx.req.body, .{}) catch
        return fail(ctx, .bad_request, "invalid_request", "expected {\"channels\": [\"name\" or \"*\", ...], \"ttlSeconds\"?: 1-86400, \"send\"?: bool}");
    defer parsed.deinit();
    const ttl_ms = if (parsed.value.ttlSeconds) |seconds| std.math.mul(i64, seconds, 1000) catch -1 else token_mod.default_ttl_ms;
    if (ttl_ms <= 0 or ttl_ms > token_mod.max_ttl_ms) return fail(ctx, .bad_request, "invalid_ttl", "ttlSeconds is 1-86400");
    const expires_at_ms = time_mod.milliTimestamp() + ttl_ms;
    const token = service.stream_signer.issue(ctx.allocator, tenant, parsed.value.channels, expires_at_ms, .{ .send = parsed.value.send }) catch |err| return switch (err) {
        error.InvalidChannel => fail(ctx, .bad_request, "invalid_channel", "channel names are 1-64 of a-z 0-9 - _ . starting with a letter or digit, or *"),
        error.TooManyChannels => fail(ctx, .bad_request, "invalid_request", "a token names 1-16 channels"),
        error.InvalidTtl, error.OutOfMemory => err,
    };
    defer ctx.allocator.free(token);
    try ctx.res.setJsonStatus(.created, .{ .tenant = tenant, .channels = parsed.value.channels, .send = parsed.value.send, .token = token, .expiresAtMs = expires_at_ms });
}

pub fn listChannels(ctx: *Context) !void {
    const service = ctx.services.functions orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    const infos = try service.hub.listChannels(ctx.allocator, tenant);
    defer hub_mod.freeChannelInfos(ctx.allocator, infos);
    const Item = struct { channel: []const u8, subscribers: usize, buffered: usize, lastEventId: ?[]const u8, lastEventAtMs: ?i64 };
    const items = try ctx.allocator.alloc(Item, infos.len);
    defer ctx.allocator.free(items);
    for (infos, items) |info, *item| item.* = .{
        .channel = info.channel,
        .subscribers = info.subscribers,
        .buffered = info.buffered,
        .lastEventId = info.last_event_id,
        .lastEventAtMs = info.last_event_at_ms,
    };
    try ctx.res.setJson(.{ .tenant = tenant, .channels = items });
}

pub fn dashboard(ctx: *Context) !void {
    ctx.res.setOwnedBody(.ok, "text/html; charset=utf-8", try ctx.allocator.dupe(u8, dashboard_html));
}
