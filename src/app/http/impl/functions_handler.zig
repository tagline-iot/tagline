//! Function management and invocation endpoints (ADR-0006).
//!
//!     PUT  /api/functions/:tenant/:name   deploy {"manifest": {...}, "source": "..."}, and
//!                                         for a function of several files "entry": "./x.js"
//!                                         and "modules": {"./lib/y.js": "...", ...}
//!     GET  /api/functions/:tenant         list active versions
//!     GET  /api/functions/:tenant/:name/versions/:version
//!                                         one version with its source (and entry and
//!                                         modules, for several files)
//!     POST /api/functions/:tenant/:name/rollback
//!                                         activate {"version"?}, by default the previous one
//!     DELETE /api/functions/:tenant/:name remove it and its versions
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
const support = @import("../functions_support.zig");
const http_event = @import("../../functions/http_event.zig");
const time_mod = @import("../../../lib/time.zig");
const functions_repo = @import("../../repository/impl/functions_repository.zig");
const definition_mod = @import("../../workflows/definition.zig");
const bundle = @import("functions").bundle;

const Context = context_mod.Context;
const service = support.service;
const unavailable = support.unavailable;
const fail = support.fail;
const params = support.params;

pub const max_event_bytes = 1024 * 1024;

pub fn deploy(ctx: *Context) !void {
    const functions = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    const Body = struct {
        manifest: std.json.Value = .null,
        source: []const u8,
        entry: ?[]const u8 = null,
        modules: ?std.json.ArrayHashMap([]const u8) = null,
    };
    const parsed = std.json.parseFromSlice(Body, ctx.allocator, ctx.req.body, .{ .ignore_unknown_fields = false }) catch
        return fail(ctx, .bad_request, "invalid_body", "expected {\"manifest\": {...}, \"source\": \"...\", \"entry\"?: \"./x.js\", \"modules\"?: {\"./y.js\": \"...\"}}");
    defer parsed.deinit();
    // A function of several files is stored as their bundle (ADR-0006 Bundles).
    var bundled: ?[]u8 = null;
    defer if (bundled) |blob| ctx.allocator.free(blob);
    if (parsed.value.modules) |modules| if (modules.map.count() > 0) {
        const entry = parsed.value.entry orelse return fail(ctx, .bad_request, "invalid_source", "modules need the entry's path, e.g. \"entry\": \"./todo.js\"");
        var files: std.ArrayList(bundle.File) = .empty;
        defer files.deinit(ctx.allocator);
        try files.append(ctx.allocator, .{ .path = entry, .source = parsed.value.source });
        var entries = modules.map.iterator();
        while (entries.next()) |module| try files.append(ctx.allocator, .{ .path = module.key_ptr.*, .source = module.value_ptr.* });
        bundled = bundle.encode(ctx.allocator, entry, files.items) catch |err| return switch (err) {
            error.OutOfMemory => err,
            error.InvalidPath => fail(ctx, .bad_request, "invalid_source", "file paths start with ./ or ../ and have no empty, . or .. parts"),
            error.DuplicatePath => fail(ctx, .bad_request, "invalid_source", "a file is given twice"),
            error.TooManyFiles => fail(ctx, .bad_request, "invalid_source", "a function has at most 256 files"),
            error.InvalidBundle => fail(ctx, .bad_request, "invalid_source", "every file must be UTF-8"),
            error.MissingEntry => unreachable,
        };
    };
    const source = bundled orelse parsed.value.source;
    const manifest_json = switch (parsed.value.manifest) {
        .null => try ctx.allocator.dupe(u8, "{}"),
        .object => try std.json.Stringify.valueAlloc(ctx.allocator, parsed.value.manifest, .{}),
        else => return fail(ctx, .bad_request, "invalid_manifest", "manifest must be an object"),
    };
    defer ctx.allocator.free(manifest_json);

    const deployed = functions.deploy(target.tenant, target.name, manifest_json, source) catch |err| return switch (err) {
        error.InvalidName => fail(ctx, .bad_request, "invalid_name", "tenant and function names use lowercase letters, digits, '-' and '_' (at most 64)"),
        error.InvalidManifest => fail(ctx, .bad_request, "invalid_manifest", "the manifest has unknown fields or wrong types"),
        error.InvalidHandler => fail(ctx, .bad_request, "invalid_manifest", "handler must be a JavaScript identifier"),
        error.InvalidLimits => fail(ctx, .bad_request, "invalid_manifest", "a limit is out of range"),
        error.InvalidTrigger => fail(ctx, .bad_request, "invalid_manifest", "a trigger is invalid"),
        error.UnsupportedTrigger => fail(ctx, .bad_request, "invalid_manifest", "mqtt triggers are not supported yet"),
        error.InvalidGrant => fail(ctx, .bad_request, "invalid_manifest", "a publish or documents grant is invalid or duplicated"),
        error.BundleTooLarge => fail(ctx, .bad_request, "invalid_source", "the source is larger than 1 MiB"),
        error.InvalidBundle => fail(ctx, .bad_request, "invalid_source", "the source must be UTF-8 JavaScript or a valid bundle"),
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

pub fn rollback(ctx: *Context) !void {
    const Runner = struct {
        service: *support.Service,
        pub fn rollback(self: @This(), target: support.Target, version: ?i64) !i64 {
            return self.service.rollbackFunction(target.tenant, target.name, version);
        }
    };
    const deployed = service(ctx) orelse return unavailable(ctx);
    return support.answerRollback(ctx, params(ctx) orelse return error.BadRequest, Runner{ .service = deployed });
}

pub fn delete(ctx: *Context) !void {
    const functions = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    var diagnostic: definition_mod.Diagnostic = .{};
    functions.deleteFunction(target.tenant, target.name, &diagnostic) catch |err| return switch (err) {
        error.NotDeployed => fail(ctx, .not_found, "function_not_found", "no such function"),
        error.FunctionInUse => fail(ctx, .conflict, "function_in_use", diagnostic.message()),
        else => err,
    };
    ctx.res.setText(.no_content, "");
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
    const a = arena.allocator();
    const manifest = std.json.parseFromSliceLeaky(std.json.Value, a, version.manifest, .{}) catch .null;
    if (bundle.isBundle(version.source)) {
        const parsed = try bundle.parse(a, version.source);
        // The entry's source, and the other files by path.
        var modules: std.json.ArrayHashMap([]const u8) = .{};
        for (parsed.files) |file| {
            if (!std.mem.eql(u8, file.path, parsed.entry)) try modules.map.put(a, file.path, file.source);
        }
        return ctx.res.setJson(.{
            .tenant = version.tenant_id,
            .name = version.name,
            .version = version.version,
            .sha256 = version.sha256,
            .manifest = manifest,
            .source = parsed.entrySource(),
            .entry = parsed.entry,
            .modules = modules,
        });
    }
    try ctx.res.setJson(.{
        .tenant = version.tenant_id,
        .name = version.name,
        .version = version.version,
        .sha256 = version.sha256,
        .manifest = manifest,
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
        .admin => try ctx.services.authenticator.authenticateRequest(
            ctx.allocator,
            ctx.req.header("Authorization"),
            ctx.req.header("Cookie"),
            time_mod.milliTimestamp(),
        ),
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

test "a function of several files: deployed with its modules, run, and returned by file" {
    const testing = std.testing;
    const service_test = @import("../../functions/service_test.zig");
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    var services: @import("../../../lib/http/services.zig").Services = undefined;
    services.functions = fixture.service;
    const Request = @import("../../../lib/http/request.zig").Request;

    const body =
        \\{"manifest":{},"source":"import { twice } from './lib/math.js';\nexport const handler = (e) => ({ n: twice(e.n) });",
        \\ "entry":"./calc.js","modules":{"./lib/math.js":"import { one } from '../../shared/one.js';\nexport const twice = (n) => 2 * n + one - 1;","../shared/one.js":"export const one = 1;"}}
    ;
    var put = Context.init(testing.allocator, services, Request.init(.PUT, "/", "/", body, &.{}));
    defer put.deinit();
    try put.setParams(&.{ .{ .name = "tenant", .value = "acme" }, .{ .name = "name", .value = "calc" } });
    try deploy(&put);
    try testing.expectEqual(.created, put.res.status);

    var run = try fixture.invokeHttp("acme", "calc", "{\"n\":21}");
    try testing.expectEqualStrings("{\"n\":42}", run.text());

    var get = Context.init(testing.allocator, services, Request.init(.GET, "/", "/", "", &.{}));
    defer get.deinit();
    try get.setParams(&.{ .{ .name = "tenant", .value = "acme" }, .{ .name = "name", .value = "calc" }, .{ .name = "version", .value = "1" } });
    try getVersion(&get);
    try testing.expectEqual(.ok, get.res.status);
    for ([_][]const u8{ "\"source\":\"import { twice } from './lib/math.js';", "\"entry\":\"./calc.js\"", "\"modules\":{\"../shared/one.js\":\"export const one = 1;\",\"./lib/math.js\":" }) |part| {
        if (std.mem.find(u8, get.res.body, part) == null) {
            std.debug.print("missing {s} in {s}\n", .{ part, get.res.body });
            return error.TestUnexpectedResult;
        }
    }

    const refused = [_]struct { body: []const u8, message: []const u8 }{
        .{ .body = "{\"source\":\"export const handler = 1;\",\"modules\":{\"./a.js\":\"\"}}", .message = "modules need the entry's path" },
        .{ .body = "{\"source\":\"export const handler = 1;\",\"entry\":\"./m.js\",\"modules\":{\"lib/a.js\":\"\"}}", .message = "file paths start with ./ or ../" },
        .{ .body = "{\"source\":\"export const handler = 1;\",\"entry\":\"./m.js\",\"modules\":{\"./m.js\":\"\"}}", .message = "a file is given twice" },
        .{ .body = "{\"source\":\"\\u0000tagline-bundle/1\\n{}\"}", .message = "a valid bundle" },
    };
    for (refused) |case| {
        var bad = Context.init(testing.allocator, services, Request.init(.PUT, "/", "/", case.body, &.{}));
        defer bad.deinit();
        try bad.setParams(&.{ .{ .name = "tenant", .value = "acme" }, .{ .name = "name", .value = "calc" } });
        try deploy(&bad);
        try testing.expectEqual(.bad_request, bad.res.status);
        if (std.mem.find(u8, bad.res.body, case.message) == null) {
            std.debug.print("expected {s} in {s}\n", .{ case.message, bad.res.body });
            return error.TestUnexpectedResult;
        }
    }
}
