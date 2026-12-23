const std = @import("std");
const Context = @import("../context.zig").Context;
const Executor = @import("../runtime.zig").Executor;
const time_mod = @import("../../time.zig");
const AppError = @import("../runtime.zig").AppError;

pub fn middleware(ctx: *Context, exec: *Executor) AppError!void {
    ctx.user_id = try ctx.services.authenticator.authenticateRequest(
        ctx.allocator,
        ctx.req.header("Authorization"),
        ctx.req.header("Cookie"),
        time_mod.milliTimestamp(),
    );
    try exec.next(ctx);
}
