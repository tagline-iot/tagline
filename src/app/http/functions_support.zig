//! Replies and parameters shared by the handlers over the functions service.

const context_mod = @import("../../lib/http/context.zig");
const response_mod = @import("../../lib/http/response.zig");
const service_mod = @import("../functions/service.zig");

const Context = context_mod.Context;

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
