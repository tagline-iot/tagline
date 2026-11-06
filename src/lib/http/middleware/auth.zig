const Context = @import("../context.zig").Context;
const Executor = @import("../runtime.zig").Executor;
const AppError = @import("../runtime.zig").AppError;

pub fn middleware(ctx: *Context, exec: *Executor) AppError!void {
    ctx.user_id = try ctx.services.authenticator.authenticateBasic(
        ctx.allocator,
        ctx.req.header("Authorization"),
    );
    try exec.next(ctx);
}
