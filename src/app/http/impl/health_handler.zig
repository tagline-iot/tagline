const context_mod = @import("../../../lib/http/context.zig");
const handler_mod = @import("../handler.zig");

const Handler = handler_mod.requestInterface(struct {
    pub fn handle(ctx: *context_mod.Context) !void {
        ctx.res.setText(.ok, "ok\n");
    }
});

pub const handle = Handler.handle;
