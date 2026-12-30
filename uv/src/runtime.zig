//! libuv binding for the `async` package: drives the RunQueue from the loop and
//! implements `Clock` on one timer.
//!
//! Lifetime: `Runtime` embeds libuv handles, so it must not move after
//! `init` and must not be freed before `close`'s callback has run
//! (two-phase handle destruction).

const std = @import("std");
const uv = @import("root.zig");
const core = @import("async");

/// The task queue and clock of the `async` package, driven by a loop: queued
/// tasks run on the loop thread, and clock timers are one libuv timer. It
/// must not move after `init`; `close` it once every waiter is done.
pub const Runtime = struct {
    loop: uv.Loop,
    queue: core.RunQueue = .{},
    timers: core.TimerQueue = .{},
    idle_storage: uv.Idle.Storage = undefined,
    idle: uv.Idle = undefined,
    timer_storage: uv.Timer.Storage = undefined,
    timer: uv.Timer = undefined,
    open_handles: u8 = 0,
    on_closed: ?*const fn (*Runtime) void = null,

    /// Opens the runtime's two handles on `loop`. Neither keeps the loop
    /// alive: a pending sleep does.
    pub fn init(self: *Runtime, loop: uv.Loop) !void {
        self.* = .{ .loop = loop };
        self.idle = try uv.Idle.init(&self.idle_storage, loop);
        self.idle.setData(self);
        self.open_handles += 1;
        self.timer = try uv.Timer.init(&self.timer_storage, loop);
        self.timer.setData(self);
        self.open_handles += 1;
        // Neither handle keeps the loop alive on its own: the loop exits when
        // only these remain, exactly like Eio_main.run returning.
        self.timer.keepAlive(false);
        self.queue.on_wake = onWake;
    }

    /// The monotonic clock whose timers this runtime fires.
    pub fn clock(self: *Runtime) core.Clock {
        return .{ .context = self, .vtable = &clock_vtable };
    }

    /// Closes both handles; `on_closed` runs once both close callbacks ran.
    /// Every waiter must have been withdrawn or run before this is called.
    pub fn close(self: *Runtime, on_closed: ?*const fn (*Runtime) void) void {
        std.debug.assert(self.queue.isEmpty() and self.timers.earliest() == null);
        self.on_closed = on_closed;
        self.idle.close(onIdleClosed);
        self.timer.close(onTimerClosed);
    }

    fn onIdleClosed(idle: uv.Idle) void {
        idle.getData(Runtime).?.handleClosed();
    }

    fn onTimerClosed(timer: uv.Timer) void {
        timer.getData(Runtime).?.handleClosed();
    }

    fn handleClosed(self: *Runtime) void {
        self.open_handles -= 1;
        if (self.open_handles == 0) if (self.on_closed) |cb| cb(self);
    }

    fn onWake(queue: *core.RunQueue) void {
        const self: *Runtime = @fieldParentPtr("queue", queue);
        // An active idle handle makes uv_run poll with a zero timeout, so the
        // queue is drained on the next iteration without blocking on I/O.
        self.idle.start(onIdle);
    }

    fn onIdle(idle: uv.Idle) void {
        const self = idle.getData(Runtime).?;
        _ = self.queue.drain();
        if (self.queue.isEmpty()) self.idle.stop();
    }

    const clock_vtable: core.Clock.VTable = .{ .now_ns = nowNs, .arm = arm, .disarm = disarm };

    fn nowNs(_: *anyopaque) u64 {
        return uv.hrtime(); // monotonic nanoseconds
    }

    fn arm(context: *anyopaque, t: *core.Clock.Timer) void {
        const self: *Runtime = @ptrCast(@alignCast(context));
        if (t.deadline_ns <= uv.hrtime()) {
            self.queue.post(&t.task);
            return;
        }
        self.timers.insert(t);
        self.rearm();
    }

    fn disarm(context: *anyopaque, t: *core.Clock.Timer) void {
        const self: *Runtime = @ptrCast(@alignCast(context));
        self.timers.remove(t);
        self.queue.withdraw(&t.task);
        self.rearm();
    }

    fn rearm(self: *Runtime) void {
        const deadline = self.timers.earliest() orelse {
            self.timer.stop();
            self.timer.keepAlive(false);
            return;
        };
        const now = uv.hrtime();
        // libuv timers have millisecond resolution: round UP so a timer never
        // fires before its deadline (Eio's Mono deadlines are nanoseconds).
        const wait_ns = deadline -| now;
        const wait_ms = std.math.divCeil(u64, wait_ns, std.time.ns_per_ms) catch unreachable;
        self.timer.start(onTimer, wait_ms, 0);
        self.timer.keepAlive(true); // a pending sleep keeps the loop alive
    }

    fn onTimer(timer: uv.Timer) void {
        const self = timer.getData(Runtime).?;
        self.timers.postDue(uv.hrtime(), &self.queue);
        self.rearm();
    }
};

test "Runtime drains the queue and fires timers on a real loop" {
    var loop_storage: uv.Loop.Storage = undefined;
    const loop = try uv.Loop.init(&loop_storage);
    var rt: Runtime = undefined;
    try rt.init(loop);
    const clock = rt.clock();

    const Fiber = struct {
        timer: core.Clock.Timer = .{ .task = .{ .run = onTimer } },
        step: core.Task = .{ .run = onStep },
        clock: core.Clock,
        queue: *core.RunQueue,
        started_ns: u64 = 0,
        elapsed_ns: u64 = 0,
        steps: u32 = 0,
        fn onStep(task: *core.Task) void {
            const self: *@This() = @fieldParentPtr("step", task);
            self.steps += 1;
            self.started_ns = self.clock.now();
            self.clock.sleep(&self.timer, 3 * std.time.ns_per_ms);
        }
        fn onTimer(task: *core.Task) void {
            const t: *core.Clock.Timer = @fieldParentPtr("task", task);
            const self: *@This() = @fieldParentPtr("timer", t);
            self.elapsed_ns = self.clock.now() - self.started_ns;
        }
    };
    var f: Fiber = .{ .clock = clock, .queue = &rt.queue };
    rt.queue.post(&f.step);
    loop.run(.default); // returns when nothing is pending
    try std.testing.expectEqual(@as(u32, 1), f.steps);
    try std.testing.expect(f.elapsed_ns >= 3 * std.time.ns_per_ms);

    rt.close(null);
    loop.run(.default);
    try std.testing.expectEqual(@as(u8, 0), rt.open_handles);
    try loop.close();
}
