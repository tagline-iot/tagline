//! libuv binding for `async_core.zig`: drives the RunQueue from the loop and
//! implements `Clock` on one `uv_timer_t`.
//!
//! Template: copy next to async_core.zig during prep. `uv_c` is the target's
//! translate-c module of <uv.h> (tagline: `src/cshim/uv_translate.h`).
//! Tested with Zig 0.17.1 against libuv 1.53 headers.
//!
//! Lifetime: `Runtime` embeds libuv handles, so it must not move after
//! `init` and must not be freed before `close`'s callback has run
//! (two-phase handle destruction).

const std = @import("std");
const c = @import("uv_c");
const core = @import("async_core.zig");

pub const Runtime = struct {
    loop: *c.uv_loop_t,
    queue: core.RunQueue = .{},
    timers: core.TimerQueue = .{},
    idle: c.uv_idle_t = undefined,
    timer: c.uv_timer_t = undefined,
    open_handles: u8 = 0,
    on_closed: ?*const fn (*Runtime) void = null,

    pub fn init(self: *Runtime, loop: *c.uv_loop_t) !void {
        self.* = .{ .loop = loop };
        try check(c.uv_idle_init(loop, &self.idle));
        self.idle.data = self;
        self.open_handles += 1;
        try check(c.uv_timer_init(loop, &self.timer));
        self.timer.data = self;
        self.open_handles += 1;
        // Neither handle keeps the loop alive on its own: the loop exits when
        // only these remain, exactly like Eio_main.run returning.
        c.uv_unref(@ptrCast(&self.timer));
        self.queue.on_wake = onWake;
    }

    pub fn clock(self: *Runtime) core.Clock {
        return .{ .context = self, .vtable = &clock_vtable };
    }

    /// Closes both handles; `on_closed` runs once both close callbacks ran.
    /// Every waiter must have been withdrawn or run before this is called.
    pub fn close(self: *Runtime, on_closed: ?*const fn (*Runtime) void) void {
        std.debug.assert(self.queue.isEmpty() and self.timers.earliest() == null);
        self.on_closed = on_closed;
        c.uv_close(@ptrCast(&self.idle), onHandleClosed);
        c.uv_close(@ptrCast(&self.timer), onHandleClosed);
    }

    fn onHandleClosed(handle: [*c]c.uv_handle_t) callconv(.c) void {
        const self: *Runtime = @ptrCast(@alignCast(handle.*.data));
        self.open_handles -= 1;
        if (self.open_handles == 0) if (self.on_closed) |cb| cb(self);
    }

    fn onWake(queue: *core.RunQueue) void {
        const self: *Runtime = @fieldParentPtr("queue", queue);
        // An active idle handle makes uv_run poll with a zero timeout, so the
        // queue is drained on the next iteration without blocking on I/O.
        _ = c.uv_idle_start(&self.idle, onIdle);
    }

    fn onIdle(handle: [*c]c.uv_idle_t) callconv(.c) void {
        const self: *Runtime = @ptrCast(@alignCast(handle.*.data));
        _ = self.queue.drain();
        if (self.queue.isEmpty()) _ = c.uv_idle_stop(&self.idle);
    }

    const clock_vtable: core.Clock.VTable = .{ .now_ns = nowNs, .arm = arm, .disarm = disarm };

    fn nowNs(_: *anyopaque) u64 {
        return c.uv_hrtime(); // monotonic nanoseconds
    }

    fn arm(context: *anyopaque, t: *core.Clock.Timer) void {
        const self: *Runtime = @ptrCast(@alignCast(context));
        if (t.deadline_ns <= c.uv_hrtime()) {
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
            _ = c.uv_timer_stop(&self.timer);
            c.uv_unref(@ptrCast(&self.timer));
            return;
        };
        const now = c.uv_hrtime();
        // libuv timers have millisecond resolution: round UP so a timer never
        // fires before its deadline (Eio's Mono deadlines are nanoseconds).
        const wait_ns = deadline -| now;
        const wait_ms = std.math.divCeil(u64, wait_ns, std.time.ns_per_ms) catch unreachable;
        _ = c.uv_timer_start(&self.timer, onTimer, wait_ms, 0);
        c.uv_ref(@ptrCast(&self.timer)); // a pending sleep keeps the loop alive
    }

    fn onTimer(handle: [*c]c.uv_timer_t) callconv(.c) void {
        const self: *Runtime = @ptrCast(@alignCast(handle.*.data));
        self.timers.postDue(c.uv_hrtime(), &self.queue);
        self.rearm();
    }
};

/// Never discard a libuv status: map it to an error.
pub fn check(status: c_int) error{Uv}!void {
    if (status < 0) return error.Uv;
}

test "Runtime drains the queue and fires timers on a real loop" {
    var loop: c.uv_loop_t = undefined;
    try check(c.uv_loop_init(&loop));
    var rt: Runtime = undefined;
    try rt.init(&loop);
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
    try check(c.uv_run(&loop, c.UV_RUN_DEFAULT)); // returns when nothing is pending
    try std.testing.expectEqual(@as(u32, 1), f.steps);
    try std.testing.expect(f.elapsed_ns >= 3 * std.time.ns_per_ms);

    rt.close(null);
    try check(c.uv_run(&loop, c.UV_RUN_DEFAULT));
    try std.testing.expectEqual(@as(u8, 0), rt.open_handles);
    try check(c.uv_loop_close(&loop));
}
