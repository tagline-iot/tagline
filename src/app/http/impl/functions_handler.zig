//! Function management and invocation endpoints (ADR-0006).
//!
//!     PUT  /api/functions/:tenant/:name   deploy {"manifest": {...}, "source": "..."}
//!     GET  /api/functions/:tenant         list active versions
//!     GET  /api/functions/:tenant/:name/versions/:version
//!                                         one version with its source
//!     POST /fn/:tenant/:name              invoke synchronously (HTTP trigger)
//!     POST /fn/:tenant/:name/async        enqueue an asynchronous invocation
//!     *    /fn/:tenant/:name[/path...]    any method and sub-path, for an HTTP
//!                                         trigger with "event": "request"
//!
//! The function's HTTP trigger decides who may call: admin credentials by
//! default, anyone with `"auth": "none"`. The async route always needs the
//! admin credentials.

const std = @import("std");

const context_mod = @import("../../../lib/http/context.zig");
const response_mod = @import("../../../lib/http/response.zig");
const service_mod = @import("../../functions/service.zig");
const http_event = @import("../../functions/http_event.zig");
const time_mod = @import("../../../lib/time.zig");
const functions_repo = @import("../../repository/impl/functions_repository.zig");

const Context = context_mod.Context;

pub const max_event_bytes = 1024 * 1024;

fn service(ctx: *Context) ?*service_mod.Service {
    return ctx.services.functions;
}

fn unavailable(ctx: *Context) !void {
    try ctx.res.setJsonStatus(.service_unavailable, .{ .@"error" = "functions_unavailable", .message = "the functions runtime is not running" });
}

fn fail(ctx: *Context, status: response_mod.Status, code: []const u8, message: []const u8) !void {
    try ctx.res.setJsonStatus(status, .{ .@"error" = code, .message = message });
}

fn params(ctx: *Context) ?struct { tenant: []const u8, name: []const u8 } {
    return .{ .tenant = ctx.param("tenant") orelse return null, .name = ctx.param("name") orelse return null };
}

pub fn deploy(ctx: *Context) !void {
    const functions = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    const Body = struct { manifest: std.json.Value = .null, source: []const u8 };
    const parsed = std.json.parseFromSlice(Body, ctx.allocator, ctx.req.body, .{ .ignore_unknown_fields = false }) catch
        return fail(ctx, .bad_request, "invalid_body", "expected {\"manifest\": {...}, \"source\": \"...\"}");
    defer parsed.deinit();
    const manifest_json = switch (parsed.value.manifest) {
        .null => try ctx.allocator.dupe(u8, "{}"),
        .object => try std.json.Stringify.valueAlloc(ctx.allocator, parsed.value.manifest, .{}),
        else => return fail(ctx, .bad_request, "invalid_manifest", "manifest must be an object"),
    };
    defer ctx.allocator.free(manifest_json);

    const deployed = functions.deploy(target.tenant, target.name, manifest_json, parsed.value.source) catch |err| return switch (err) {
        error.InvalidName => fail(ctx, .bad_request, "invalid_name", "tenant and function names use lowercase letters, digits, '-' and '_' (at most 64)"),
        error.InvalidManifest => fail(ctx, .bad_request, "invalid_manifest", "the manifest has unknown fields or wrong types"),
        error.InvalidHandler => fail(ctx, .bad_request, "invalid_manifest", "handler must be a JavaScript identifier"),
        error.InvalidLimits => fail(ctx, .bad_request, "invalid_manifest", "a limit is out of range"),
        error.InvalidTrigger => fail(ctx, .bad_request, "invalid_manifest", "a trigger is invalid"),
        error.UnsupportedTrigger => fail(ctx, .bad_request, "invalid_manifest", "mqtt triggers are not supported yet"),
        error.InvalidGrant => fail(ctx, .bad_request, "invalid_manifest", "a publish or documents grant is invalid or duplicated"),
        error.BundleTooLarge => fail(ctx, .bad_request, "invalid_source", "the source is larger than 1 MiB"),
        error.InvalidBundle => fail(ctx, .bad_request, "invalid_source", "the source must be UTF-8"),
        else => err,
    };
    try ctx.res.setJsonStatus(.created, .{
        .tenant = target.tenant,
        .name = target.name,
        .version = deployed.version,
        .sha256 = &deployed.sha256,
    });
}

pub fn list(ctx: *Context) !void {
    const functions = service(ctx) orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    const versions = try functions.list(ctx.allocator, tenant);
    defer functions_repo.freeVersions(ctx.allocator, versions);
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const Item = struct { name: []const u8, version: i64, sha256: []const u8, manifest: std.json.Value };
    const items = try arena.allocator().alloc(Item, versions.len);
    for (versions, items) |version, *item| {
        item.* = .{
            .name = version.name,
            .version = version.version,
            .sha256 = version.sha256,
            .manifest = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), version.manifest, .{}) catch .null,
        };
    }
    try ctx.res.setJson(.{ .tenant = tenant, .functions = items });
}

/// `{tenant, name, version, sha256, manifest, source}`: what `tagline-fn
/// replay` runs (ADR-0012 Replay).
pub fn getVersion(ctx: *Context) !void {
    const functions = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    const number = std.fmt.parseInt(i64, ctx.param("version") orelse return error.BadRequest, 10) catch
        return fail(ctx, .bad_request, "invalid_version", "the version must be a number");
    var version = (try functions.getVersion(ctx.allocator, target.tenant, target.name, number)) orelse
        return fail(ctx, .not_found, "not_found", "no such function version");
    defer version.deinit(ctx.allocator);
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    try ctx.res.setJson(.{
        .tenant = version.tenant_id,
        .name = version.name,
        .version = version.version,
        .sha256 = version.sha256,
        .manifest = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), version.manifest, .{}) catch .null,
        .source = version.source,
    });
}

/// The request body is the event; an empty body is `{}`.
fn eventJson(ctx: *Context) ?[]const u8 {
    const body = std.mem.trim(u8, ctx.req.body, " \t\r\n");
    if (body.len == 0) return "{}";
    if (body.len > max_event_bytes) return null;
    const valid = std.json.validate(ctx.allocator, body) catch return null;
    return if (valid) body else null;
}

/// Every method on `/fn/:tenant/:name` and `/fn/:tenant/:name/:path*`.
pub fn invoke(ctx: *Context) !void {
    const functions = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    const sub_path = ctx.param("path") orelse "";
    const invocation = functions.prepareHttp(target.tenant, target.name) catch |err| return invocationError(ctx, err);
    var submitted = false;
    defer if (!submitted) functions.cancelHttp(invocation);
    const trigger = invocation.trigger;

    const identity: ?[]const u8 = switch (trigger.auth) {
        .admin => try ctx.services.authenticator.authenticateBasic(ctx.allocator, ctx.req.header("Authorization")),
        .none => null,
    };
    var owned_event: ?[]u8 = null;
    defer if (owned_event) |value| ctx.allocator.free(value);
    const event = switch (trigger.event) {
        .body => blk: {
            if (sub_path.len != 0) return fail(ctx, .not_found, "not_found", "this function takes requests only at /fn/<tenant>/<name>; deploy it with --request for sub-paths");
            if (ctx.req.method != .POST) {
                try ctx.res.setHeader("Allow", "POST");
                return fail(ctx, .method_not_allowed, "method_not_allowed", "this function takes POST only; deploy it with --request for other methods");
            }
            break :blk eventJson(ctx) orelse return fail(ctx, .bad_request, "invalid_event", "the request body must be JSON");
        },
        .request => blk: {
            owned_event = try requestEvent(ctx, sub_path, trigger.auth == .admin);
            if (owned_event.?.len > max_event_bytes) return fail(ctx, .payload_too_large, "event_too_large", "the request is too large for a function event (1 MiB)");
            break :blk owned_event.?;
        },
    };
    submitted = true;
    functions.submitHttp(invocation, event, identity, .{ .traceparent = ctx.req.header("traceparent"), .request_id = ctx.request_id }) catch |err| return invocationError(ctx, err);
    // Nothing touches the invocation's result before the handler returns:
    // completions reach the event loop through a later callback.
    invocation.deferred = ctx.deferResponse() catch null;
}

fn requestEvent(ctx: *Context, sub_path: []const u8, hide_authorization: bool) ![]u8 {
    return http_event.writeAlloc(ctx.allocator, ctx.req, .{
        .sub_path = sub_path,
        .request_id = ctx.request_id,
        .source_ip = ctx.client_ip,
        .time_ms = time_mod.milliTimestamp(),
        .hide_authorization = hide_authorization,
    });
}

/// Always needs the admin credentials (the route's middleware); the event
/// follows the function's HTTP trigger, and is the body without one.
pub fn invokeAsync(ctx: *Context) !void {
    const functions = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    const trigger = functions.httpTriggerOf(target.tenant, target.name) catch |err| return invocationError(ctx, err);
    var owned_event: ?[]u8 = null;
    defer if (owned_event) |value| ctx.allocator.free(value);
    const event = if (trigger != null and trigger.?.event == .request) blk: {
        owned_event = try requestEvent(ctx, "", true);
        if (owned_event.?.len > max_event_bytes) return fail(ctx, .payload_too_large, "event_too_large", "the request is too large for a function event (1 MiB)");
        break :blk owned_event.?;
    } else eventJson(ctx) orelse return fail(ctx, .bad_request, "invalid_event", "the request body must be JSON");
    const id = functions.enqueue(target.tenant, target.name, "http", event, ctx.req.header("traceparent")) catch |err| return invocationError(ctx, err);
    try ctx.res.setJsonStatus(.accepted, .{ .invocationId = &id });
}

fn invocationError(ctx: *Context, err: anyerror) !void {
    return switch (err) {
        error.FunctionNotFound, error.TenantNotFound => fail(ctx, .not_found, "function_not_found", "no such function"),
        error.NoHttpTrigger => fail(ctx, .not_found, "no_http_trigger", "the function has no http trigger"),
        error.Busy => {
            try ctx.res.setHeader("Retry-After", "1");
            try fail(ctx, .service_unavailable, "busy", "the function is at its concurrency limit; retry later");
        },
        error.NotStarted => unavailable(ctx),
        else => err,
    };
}

test "a deployed version is returned with its manifest and source" {
    const testing = std.testing;
    const service_test = @import("../../functions/service_test.zig");
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "pay", "{\"debug\":{\"capture_events\":true}}", "export const handler = () => 1;");
    _ = try fixture.service.deploy("acme", "pay", "{}", "export const handler = () => 2;");

    var services: @import("../../../lib/http/services.zig").Services = undefined;
    services.functions = fixture.service;
    const Request = @import("../../../lib/http/request.zig").Request;
    var ctx = Context.init(testing.allocator, services, Request.init(.GET, "/", "/", "", &.{}));
    defer ctx.deinit();
    try ctx.setParams(&.{ .{ .name = "tenant", .value = "acme" }, .{ .name = "name", .value = "pay" }, .{ .name = "version", .value = "1" } });
    try getVersion(&ctx);
    try testing.expectEqual(.ok, ctx.res.status);
    try testing.expect(std.mem.find(u8, ctx.res.body, "\"source\":\"export const handler = () => 1;\"") != null);
    try testing.expect(std.mem.find(u8, ctx.res.body, "\"capture_events\":true") != null);

    var missing = Context.init(testing.allocator, services, Request.init(.GET, "/", "/", "", &.{}));
    defer missing.deinit();
    try missing.setParams(&.{ .{ .name = "tenant", .value = "acme" }, .{ .name = "name", .value = "pay" }, .{ .name = "version", .value = "9" } });
    try getVersion(&missing);
    try testing.expectEqual(.not_found, missing.res.status);
}
