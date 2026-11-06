const context_mod = @import("../context.zig");
const runtime_mod = @import("../runtime.zig");
const response_mod = @import("../response.zig");
const logger_mod = @import("../../logger.zig");

pub fn middleware(ctx: *context_mod.Context, exec: *runtime_mod.Executor) runtime_mod.AppError!void {
    exec.next(ctx) catch |err| switch (err) {
        error.Unauthorized => {
            try ctx.res.setHeader("WWW-Authenticate", "Basic realm=\"user-management\"");
            ctx.res.setText(.unauthorized, "unauthorized\n");
        },
        error.BadRequest => {
            try ctx.res.setJsonStatus(.bad_request, response_mod.ErrorResponse{ .@"error" = "bad request" });
        },
        else => {
            logger_mod.err("http", "request_failed", "http request failed", .{
                .path = ctx.req.path,
                .error_name = @errorName(err),
                .request_id = ctx.request_id,
            });
            ctx.res.setText(.internal_server_error, "internal server error\n");
        },
    };
}
