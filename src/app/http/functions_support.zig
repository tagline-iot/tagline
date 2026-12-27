//! Replies and parameters shared by the handlers over the functions service.

const std = @import("std");

const context_mod = @import("../../lib/http/context.zig");
const response_mod = @import("../../lib/http/response.zig");
const service_mod = @import("../functions/service.zig");

const Context = context_mod.Context;
pub const Service = service_mod.Service;

pub const Target = struct { tenant: []const u8, name: []const u8 };

pub fn service(ctx: *Context) ?*service_mod.Service {
    return ctx.services.functions;
}

pub fn unavailable(ctx: *Context) !void {
    try fail(ctx, .service_unavailable, "functions_unavailable", "the functions runtime is not running");
}

pub fn fail(ctx: *Context, status: response_mod.Status, code: []const u8, message: []const u8) !void {
    try ctx.res.setJsonStatus(status, .{ .@"error" = code, .message = message });
}

/// The `:tenant` and `:name` path parameters.
pub fn params(ctx: *Context) ?Target {
    return .{ .tenant = ctx.param("tenant") orelse return null, .name = ctx.param("name") orelse return null };
}

/// Answer a rollback request: `{"version": n}` names a stored version, and
/// an empty body means the previous one. `runner.rollback` returns
/// the version now current.
pub fn answerRollback(ctx: *Context, target: Target, runner: anytype) !void {
    const Body = struct { version: ?i64 = null };
    const wanted: ?i64 = if (ctx.req.body.len == 0) null else blk: {
        const parsed = std.json.parseFromSlice(Body, ctx.allocator, ctx.req.body, .{}) catch
            return fail(ctx, .bad_request, "invalid_body", "expected {\"version\"?: number}");
        defer parsed.deinit();
        break :blk parsed.value.version;
    };
    const version = runner.rollback(target, wanted) catch |err| return switch (err) {
        error.NotDeployed => fail(ctx, .not_found, "not_found", "it is not deployed"),
        error.VersionNotFound => fail(ctx, .not_found, "version_not_found", "no such version"),
        error.NoPreviousVersion => fail(ctx, .conflict, "no_previous_version", "there is no earlier version to roll back to"),
        error.FunctionNotFound => fail(ctx, .conflict, "function_not_found", "that version runs a function that is no longer deployed"),
        else => err,
    };
    try ctx.res.setJson(.{ .tenant = target.tenant, .name = target.name, .version = version });
}
