//! Restricts platform wide LNS administration routes to the configured
//! control plane administrator. That credential represents the `_default`
//! platform tenant; tenant scoped keys must never be accepted here.
const std = @import("std");
const Context = @import("../context.zig").Context;
const Executor = @import("../runtime.zig").Executor;

pub fn middleware(ctx: *Context, exec: *Executor) !void {
    const admin = ctx.services.authenticator.admin;
    if (!admin.isConfigured() or ctx.user_id == null or !std.mem.eql(u8, ctx.user_id.?, admin.user.?)) {
        try ctx.res.setJsonStatus(.forbidden, .{
            .@"error" = "default_tenant_admin_required",
            .message = "this operation requires the _default platform administrator",
        });
        return;
    }
    try exec.next(ctx);
}
