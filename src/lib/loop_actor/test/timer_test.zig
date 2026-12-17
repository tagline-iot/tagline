//! Port of test/eio_actor/timer_test.ml (ADR-0004 §11) on the mock clock:
//! time moves only when a test advances it. `test_no_stale_timer_after_restart`
//! lives in supervisor_test.zig (it needs the supervisor).

const std = @import("std");
const testing = std.testing;
const core = @import("../../async/async_core.zig");
const L = @import("../../loop_actor.zig");
const H = @import("harness.zig");
const A = L.Actor;
const B = L.Behavior;
const C = L.Context;
const gpa = testing.allocator;

pub const Tick = struct { label: []const u8, generation: u64, at: f64 };

pub const Message = union(enum) {
    tick: []const u8,
    /// Run timer operations in the actor.
    do: *const fn (*Timed, *Ctx) anyerror!void,
    /// `Stall p`: a pending effect opened by the test.
    stall,
    crash,
};
pub const Ctx = A.Actor(Message).Ctx;

pub const Timed = struct {
    pub const Msg = Message;
    pub const State = void;
    pub const Eff = void;
    loop: *H.Loop,
    ticks: std.ArrayList(Tick) = .empty,
    ctx: ?*Ctx = null,
    stalled: bool = false,
    buf: [1]void = .{{}},
    results: [5]C.TimerResult = undefined,
    invalid: [4]bool = undefined,
    in_on_stop: ?struct { usize, C.TimerResult } = null,
    on_stop_probe: bool = false,
    /// Called by `init` (supervised restarts start their timer there).
    on_init: ?*const fn (*Timed, *Ctx) anyerror!void = null,

    pub fn init(self: *Timed, ctx: *Ctx, _: *void) anyerror!A.Completion {
        self.ctx = ctx;
        if (self.on_init) |f| try f(self, ctx);
        return .done;
    }
    pub fn handle(self: *Timed, _: void, m: Message) anyerror!B.Transition(void, void) {
        switch (m) {
            .tick => |label| try self.ticks.append(gpa, .{ .label = label, .generation = self.ctx.?.generation(), .at = self.loop.seconds() }),
            .do => |f| try f(self, self.ctx.?),
            .stall => return .{ .continue_with = .{ .state = {}, .effects = &self.buf } },
            .crash => return error.Boom,
        }
        return .{ .@"continue" = {} };
    }
    pub fn onEffect(self: *Timed, _: *Ctx, _: void) anyerror!A.Completion {
        self.stalled = true;
        return .pending;
    }
    pub fn onStop(self: *Timed, ctx: *Ctx, _: ?void, _: A.ExitReason) anyerror!void {
        if (self.on_stop_probe) self.in_on_stop = .{ ctx.activeTimers(), try ctx.scheduleOnce(1, .{ .tick = "stop" }) };
    }
    pub fn open(self: *Timed) void {
        self.stalled = false;
        self.ctx.?.complete({});
    }
    pub fn labels(self: *const Timed, buf: [][]const u8) [][]const u8 {
        for (self.ticks.items, 0..) |t, i| buf[i] = t.label;
        return buf[0..self.ticks.items.len];
    }
    pub fn deinit(self: *Timed) void {
        self.ticks.deinit(gpa);
    }
};

fn spawnTimed(loop: *H.Loop, impl: *Timed, max_timers: usize, with_clock: bool) !*A.Actor(Message) {
    return A.spawn(Timed, gpa, &loop.queue, &loop.scope, impl, .{
        .name = "timed",
        .capacity = 16,
        .clock = if (with_clock) loop.clock() else null,
        .max_timers = max_timers,
    });
}

fn expectLabels(impl: *const Timed, expected: []const []const u8) !void {
    try testing.expectEqual(expected.len, impl.ticks.items.len);
    for (expected, impl.ticks.items) |e, t| try testing.expectEqualStrings(e, t.label);
}

fn expectTimes(impl: *const Timed, expected: []const f64) !void {
    try testing.expectEqual(expected.len, impl.ticks.items.len);
    for (expected, impl.ticks.items) |e, t| try testing.expectApproxEqAbs(e, t.at, 1e-9);
}

fn ok(r: C.TimerResult) !void {
    try testing.expect(r == .ok);
}

fn do_(a: *A.Actor(Message), f: *const fn (*Timed, *Ctx) anyerror!void) void {
    _ = a.ref().send(.{ .do = f });
}

test "loop_actor timer once and schedule" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Timed = .{ .loop = &loop };
    defer impl.deinit();
    const a = try spawnTimed(&loop, &impl, C.default_max_timers, true);
    defer a.destroy();
    do_(a, struct {
        fn f(_: *Timed, c: *Ctx) anyerror!void {
            try ok(try c.startTimer("k", .once, 1.5, .{ .tick = "k" }));
            try ok(try c.scheduleOnce(0.5, .{ .tick = "anon" }));
        }
    }.f);
    loop.settle();
    try testing.expectEqual(@as(usize, 2), impl.ctx.?.activeTimers());
    try testing.expect(impl.ctx.?.isTimerActive("k"));
    while (loop.tryAdvance()) {}
    try expectLabels(&impl, &.{ "anon", "k" });
    try expectTimes(&impl, &.{ 0.5, 1.5 });
    try testing.expectEqual(@as(usize, 0), impl.ctx.?.activeTimers());
    try testing.expect(!impl.ctx.?.isTimerActive("k"));
    a.stop(null);
    loop.settle();
}

test "loop_actor timer replacement by key" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Timed = .{ .loop = &loop };
    defer impl.deinit();
    const a = try spawnTimed(&loop, &impl, C.default_max_timers, true);
    defer a.destroy();
    do_(a, struct {
        fn f(_: *Timed, c: *Ctx) anyerror!void {
            try ok(try c.startTimer("k", .once, 1, .{ .tick = "a" }));
            try ok(try c.startTimer("k", .once, 2, .{ .tick = "b" }));
        }
    }.f);
    loop.settle();
    try testing.expectEqual(@as(usize, 1), impl.ctx.?.activeTimers());
    while (loop.tryAdvance()) {}
    try expectLabels(&impl, &.{"b"});
    try expectTimes(&impl, &.{2});
    // Replacing a timer whose message is already in the mailbox.
    impl.ticks.clearRetainingCapacity();
    const t0 = loop.seconds();
    do_(a, struct {
        fn f(_: *Timed, c: *Ctx) anyerror!void {
            try ok(try c.startTimer("k", .once, 1, .{ .tick = "c" }));
        }
    }.f);
    _ = a.ref().send(.stall);
    do_(a, struct {
        fn f(_: *Timed, c: *Ctx) anyerror!void {
            try ok(try c.startTimer("k", .once, 5, .{ .tick = "d" }));
        }
    }.f);
    try testing.expect(loop.tryAdvance());
    try testing.expectEqual(@as(usize, 2), a.mailboxStats().depth);
    impl.open();
    loop.settle();
    try expectLabels(&impl, &.{});
    while (loop.tryAdvance()) {}
    try expectLabels(&impl, &.{"d"});
    try expectTimes(&impl, &.{t0 + 1 + 5});
    a.stop(null);
    loop.settle();
}

test "loop_actor timer cancellation" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Timed = .{ .loop = &loop };
    defer impl.deinit();
    const a = try spawnTimed(&loop, &impl, C.default_max_timers, true);
    defer a.destroy();
    do_(a, struct {
        fn f(_: *Timed, c: *Ctx) anyerror!void {
            try ok(try c.startTimer("hb", .{ .fixed_delay = 1 }, 1, .{ .tick = "hb" }));
        }
    }.f);
    try testing.expect(loop.tryAdvance());
    try testing.expect(loop.tryAdvance());
    try expectLabels(&impl, &.{ "hb", "hb" });
    do_(a, struct {
        fn f(_: *Timed, c: *Ctx) anyerror!void {
            c.cancelTimer("hb");
        }
    }.f);
    loop.settle();
    try testing.expect(!impl.ctx.?.isTimerActive("hb"));
    try testing.expect(!loop.tryAdvance());
    try testing.expectEqual(@as(usize, 2), impl.ticks.items.len);
    // A cancelled timer's queued message is not delivered.
    impl.ticks.clearRetainingCapacity();
    do_(a, struct {
        fn f(_: *Timed, c: *Ctx) anyerror!void {
            try ok(try c.startTimer("x", .once, 1, .{ .tick = "x" }));
        }
    }.f);
    _ = a.ref().send(.stall);
    do_(a, struct {
        fn f(_: *Timed, c: *Ctx) anyerror!void {
            c.cancelTimer("x");
        }
    }.f);
    try testing.expect(loop.tryAdvance());
    impl.open();
    loop.settle();
    try expectLabels(&impl, &.{});
    // cancel_all_timers covers named and anonymous timers.
    do_(a, struct {
        fn f(_: *Timed, c: *Ctx) anyerror!void {
            try ok(try c.startTimer("a", .{ .fixed_delay = 1 }, 1, .{ .tick = "a" }));
            try ok(try c.scheduleOnce(2, .{ .tick = "anon" }));
            c.cancelAllTimers();
            c.cancelTimer("never started");
        }
    }.f);
    loop.settle();
    try testing.expectEqual(@as(usize, 0), impl.ctx.?.activeTimers());
    try testing.expect(!loop.tryAdvance());
    try expectLabels(&impl, &.{});
    a.stop(null);
    loop.settle();
    try testing.expect(a.exitReason() != null);
}

test "loop_actor timer fixed delay no burst" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Timed = .{ .loop = &loop };
    defer impl.deinit();
    const a = try spawnTimed(&loop, &impl, C.default_max_timers, true);
    defer a.destroy();
    do_(a, struct {
        fn f(_: *Timed, c: *Ctx) anyerror!void {
            try ok(try c.startTimer("hb", .{ .fixed_delay = 1 }, 1, .{ .tick = "hb" }));
        }
    }.f);
    try testing.expect(loop.tryAdvance());
    try expectTimes(&impl, &.{1});
    // The handler stalls for 10 s: one tick is queued meanwhile; the timer
    // then waits for its delivery instead of piling up missed ticks.
    _ = a.ref().send(.stall);
    try testing.expect(loop.tryAdvance());
    try testing.expect(!loop.tryAdvance());
    loop.mock.set(12_000_000_000);
    loop.settle();
    try testing.expectEqual(@as(usize, 1), a.mailboxStats().depth);
    impl.open();
    loop.settle();
    try expectTimes(&impl, &.{ 1, 12 });
    try testing.expect(loop.tryAdvance());
    try expectTimes(&impl, &.{ 1, 12, 13 });
    try testing.expect(a.mailboxStats().max_depth <= 2);
    a.stop(null);
    loop.settle();
    try testing.expect(!loop.tryAdvance());
}

test "loop_actor timer bounds and errors" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Timed = .{ .loop = &loop };
    defer impl.deinit();
    const a = try spawnTimed(&loop, &impl, 2, true);
    defer a.destroy();
    do_(a, struct {
        fn f(t: *Timed, c: *Ctx) anyerror!void {
            t.results[0] = try c.startTimer("a", .once, 5, .{ .tick = "a" });
            t.results[1] = try c.startTimer("b", .once, 5, .{ .tick = "b" });
            t.results[2] = try c.startTimer("c", .once, 5, .{ .tick = "c" });
            t.results[3] = try c.startTimer("a", .once, 5, .{ .tick = "a" });
            t.results[4] = try c.scheduleOnce(1, .{ .tick = "x" });
        }
    }.f);
    loop.settle();
    try testing.expect(impl.results[0] == .ok and impl.results[1] == .ok and impl.results[3] == .ok);
    try testing.expectEqual(C.TimerError.too_many_timers, impl.results[2].err);
    try testing.expectEqual(C.TimerError.too_many_timers, impl.results[4].err);
    try testing.expectEqual(@as(usize, 2), impl.ctx.?.activeTimers());
    do_(a, struct {
        fn f(t: *Timed, c: *Ctx) anyerror!void {
            t.invalid[0] = c.startTimer("n", .once, -1, .{ .tick = "n" }) == error.InvalidArgument;
            t.invalid[1] = c.startTimer("n", .once, std.math.nan(f64), .{ .tick = "n" }) == error.InvalidArgument;
            t.invalid[2] = c.startTimer("n", .{ .fixed_delay = 0 }, 1, .{ .tick = "n" }) == error.InvalidArgument;
            t.invalid[3] = c.scheduleOnce(std.math.inf(f64), .{ .tick = "n" }) == error.InvalidArgument;
        }
    }.f);
    loop.settle();
    try testing.expectEqualSlices(bool, &.{ true, true, true, true }, &impl.invalid);
    var zimpl: Timed = .{ .loop = &loop };
    try testing.expectError(error.InvalidArgument, spawnTimed(&loop, &zimpl, 0, true));
    a.stop(null);
    loop.settle();
    try testing.expectEqual(@as(usize, 0), impl.ctx.?.activeTimers());
    try testing.expectEqual(C.TimerError.terminated, (try impl.ctx.?.startTimer("late", .once, 1, .{ .tick = "late" })).err);
    try testing.expect(!loop.tryAdvance());

    // on_stop runs after the timers were cancelled.
    var bimpl: Timed = .{ .loop = &loop, .on_stop_probe = true };
    defer bimpl.deinit();
    const b = try spawnTimed(&loop, &bimpl, C.default_max_timers, true);
    defer b.destroy();
    do_(b, struct {
        fn f(_: *Timed, c: *Ctx) anyerror!void {
            try ok(try c.startTimer("t", .once, 1, .{ .tick = "t" }));
        }
    }.f);
    loop.settle();
    b.stop(null);
    loop.settle();
    try testing.expectEqual(@as(usize, 0), bimpl.in_on_stop.?[0]);
    try testing.expectEqual(C.TimerError.terminated, bimpl.in_on_stop.?[1].err);

    // Without a clock there are no timers.
    var cimpl: Timed = .{ .loop = &loop };
    defer cimpl.deinit();
    const c = try spawnTimed(&loop, &cimpl, C.default_max_timers, false);
    defer c.destroy();
    loop.settle();
    try testing.expectEqual(C.TimerError.no_clock, (try cimpl.ctx.?.startTimer("k", .once, 1, .{ .tick = "k" })).err);
    c.stop(null);
    loop.settle();
}

test "loop_actor timer scope finishes" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Timed = .{ .loop = &loop };
    defer impl.deinit();
    const a = try spawnTimed(&loop, &impl, C.default_max_timers, true);
    defer a.destroy();
    do_(a, struct {
        fn f(_: *Timed, c: *Ctx) anyerror!void {
            try ok(try c.startTimer("hb", .{ .fixed_delay = 1 }, 1, .{ .tick = "hb" }));
        }
    }.f);
    loop.settle();
    a.stop(null);
    loop.settle();
    try testing.expect(loop.scope.isIdle());
    try testing.expect(loop.mock.timers.earliest() == null);
}
