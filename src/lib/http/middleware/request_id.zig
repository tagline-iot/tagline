const std = @import("std");

const context_mod = @import("../context.zig");
const runtime_mod = @import("../runtime.zig");
const time_mod = @import("../../time.zig");

pub fn middleware(ctx: *context_mod.Context, exec: *runtime_mod.Executor) runtime_mod.AppError!void {
    const request_id = try std.fmt.allocPrint(ctx.allocator, "req-{d}", .{time_mod.microTimestamp()});
    ctx.request_id = request_id;
    // Owned copy: a deferred response outlives the context that owns request_id.
    try ctx.res.setOwnedHeader("X-Request-Id", request_id);
    try exec.next(ctx);
}
