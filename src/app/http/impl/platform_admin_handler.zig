//! Entry point for the reserved platform admin tenant.
const context_mod = @import("../../../lib/http/context.zig");

pub fn defaultTenant(ctx: *context_mod.Context) !void {
    try ctx.res.redirect(.found, "/fn/_default/platform-tenants/");
}
