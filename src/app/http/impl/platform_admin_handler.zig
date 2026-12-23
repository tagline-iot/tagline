//! Entry point for the reserved platform admin tenant.
const context_mod = @import("../../../lib/http/context.zig");
const time_mod = @import("../../../lib/time.zig");

pub fn defaultTenant(ctx: *context_mod.Context) !void {
    _ = ctx.services.authenticator.authenticateRequest(
        ctx.allocator,
        ctx.req.header("Authorization"),
        ctx.req.header("Cookie"),
        time_mod.milliTimestamp(),
    ) catch {
        try ctx.res.redirect(.found, "/login?next=%2Ffn%2F_default");
        return;
    };
    try ctx.res.redirect(.found, "/fn/_default/platform-tenants/");
}
