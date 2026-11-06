const std = @import("std");

const context_mod = @import("../context.zig");
const runtime_mod = @import("../runtime.zig");
const logger_mod = @import("../../logger.zig");

pub fn middleware(ctx: *context_mod.Context, exec: *runtime_mod.Executor) runtime_mod.AppError!void {
    logger_mod.debug("http", "request_started", "http request started", .{
        .method = @tagName(ctx.req.method),
        .path = ctx.req.path,
        .request_id = ctx.request_id,
    });

    try exec.next(ctx);

    logger_mod.debug("http", "request_finished", "http request finished", .{
        .method = @tagName(ctx.req.method),
        .path = ctx.req.path,
        .status = ctx.res.status.code(),
        .request_id = ctx.request_id,
    });
}
