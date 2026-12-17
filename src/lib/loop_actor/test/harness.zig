//! Deterministic test loop (Eio_mock.Backend + Eio_mock.Clock.Mono): a
//! RunQueue, a mock monotonic clock and a root scope. Nothing sleeps.

const std = @import("std");
const core = @import("../../async/async_core.zig");
const Scope = @import("../scope.zig");

pub const Loop = struct {
    queue: core.RunQueue = .{},
    mock: core.MockClock = undefined,
    scope: Scope = undefined,

    /// `self` must not move afterwards.
    pub fn init(self: *Loop) void {
        self.* = .{};
        self.mock = .init(&self.queue);
        self.scope = .init(&self.queue);
    }

    pub fn clock(self: *Loop) core.Clock {
        return self.mock.clock();
    }

    /// Runs every runnable task until nothing is runnable.
    pub fn settle(self: *Loop) void {
        var guard: usize = 0;
        while (self.queue.drain() > 0) : (guard += 1) {
            if (guard > 1_000_000) @panic("loop does not settle");
        }
    }

    /// `Eio.Fiber.yield` from the test's own fiber: one drain round.
    pub fn yieldOnce(self: *Loop) void {
        _ = self.queue.drain();
    }

    /// `Eio_mock.Clock.Mono.advance`: settles, moves time to the next armed
    /// timer and settles again; false if no timer is armed.
    pub fn tryAdvance(self: *Loop) bool {
        self.settle();
        const next = self.mock.timers.earliest() orelse return false;
        self.mock.set(next);
        self.settle();
        return true;
    }

    pub fn advance(self: *Loop, secs: f64) void {
        self.settle();
        self.mock.set(self.mock.now_ns + @as(u64, @intFromFloat(secs * 1e9)));
        self.settle();
    }

    pub fn seconds(self: *Loop) f64 {
        return @as(f64, @floatFromInt(self.mock.now_ns)) / 1e9;
    }
};

/// A posted task that runs `f(ctx)` once (a forked one-shot fiber).
pub fn Later(comptime Ctx: type, comptime f: fn (*Ctx) void) type {
    return struct {
        task: core.Task = .{ .run = run },
        ctx: *Ctx = undefined,
        fn run(task: *core.Task) void {
            const self: *@This() = @fieldParentPtr("task", task);
            f(self.ctx);
        }
    };
}
