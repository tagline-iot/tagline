//! Port of test/eio_actor/supervisor_test.ml (ADR-0004 §8): pure decision
//! tables, then the runner on the deterministic loop and mock clock.

const std = @import("std");
const testing = std.testing;
const core = @import("../../async/async_core.zig");
const L = @import("../../loop_actor.zig");
const H = @import("harness.zig");
const A = L.Actor;
const B = L.Behavior;
const S = L.Supervisor;
const D = L.DeadLetters;
const gpa = testing.allocator;

fn at(s: f64) u64 {
    return @intFromFloat(s * 1e9);
}

fn near(a: f64, b: f64) bool {
    return @abs(a - b) < 1e-9;
}

// --- pure decide tables -----------------------------------------------------

const Kind = enum { @"resume", restart, stop, escalate, limit_stop, limit_escalate };

fn kindOf(d: S.Decision) Kind {
    return switch (d) {
        .resume_child => .@"resume",
        .restart_child => .restart,
        .stop_child => .stop,
        .escalate_failure => .escalate,
        .limit_exceeded => |l| if (l == .stop) .limit_stop else .limit_escalate,
    };
}

/// The expected table, written out independently of the implementation.
fn expected(policy: S.RestartPolicy, strategy: S.FailureStrategy, reason: A.ExitReason, resumable: bool) Kind {
    return switch (reason) {
        .cancelled => .stop,
        .normal => if (policy == .permanent) .restart else .stop,
        .crashed => switch (strategy) {
            .@"resume" => if (resumable) .@"resume" else .stop,
            .stop => .stop,
            .escalate => .escalate,
            .restart => if (policy == .temporary) .stop else .restart,
        },
    };
}

test "loop_actor supervisor decide table" {
    var cases: usize = 0;
    const reasons = [_]A.ExitReason{ .{ .normal = "done" }, .{ .crashed = error.Exit }, .cancelled };
    for ([_]S.RestartPolicy{ .permanent, .transient, .temporary }) |policy| {
        for ([_]S.FailureStrategy{ .@"resume", .restart, .stop, .escalate }) |strategy| {
            for (reasons) |reason| for ([_]bool{ false, true }) |resumable| {
                cases += 1;
                var config = S.default_config;
                config.restart = policy;
                config.strategy = strategy;
                const d = try S.decide(config, .empty, at(1), 0.5, resumable, reason);
                const want = expected(policy, strategy, reason, resumable);
                try testing.expectEqual(want, kindOf(d.decision));
                try testing.expectEqual(@as(usize, if (want == .restart) 1 else 0), S.restartsInWindow(config, d.history, at(1)));
            };
        }
    }
    try testing.expectEqual(@as(usize, 3 * 4 * 3 * 2), cases);
}

test "loop_actor supervisor decide defaults" {
    const c = S.default_config;
    try testing.expectEqual(S.FailureStrategy.stop, c.strategy);
    try testing.expect(c.limit.max_restarts == 5 and c.limit.window == 60);
    try testing.expect(c.backoff.initial_delay == 0.1 and c.backoff.max_delay == 30 and c.backoff.multiplier == 2 and c.backoff.jitter > 0);
    const d = try S.decide(c, .empty, at(0), 0.5, false, .{ .crashed = error.Exit });
    try testing.expect(d.decision == .stop_child);
}

test "loop_actor supervisor decide limit" {
    var base = S.default_config;
    base.restart = .permanent;
    base.strategy = .restart;
    base.limit = .{ .max_restarts = 2, .window = 10 };
    base.backoff.jitter = 0;
    const crash: A.ExitReason = .{ .crashed = error.Exit };
    const d1 = try S.decide(base, .empty, at(0), 0.5, false, crash);
    const d2 = try S.decide(base, d1.history, at(1), 0.5, false, crash);
    const d3 = try S.decide(base, d2.history, at(2), 0.5, false, crash);
    try testing.expectEqual(@as(usize, 1), d1.decision.restart_child.attempt);
    try testing.expectEqual(@as(usize, 2), d2.decision.restart_child.attempt);
    try testing.expectEqual(S.OnLimit.escalate, d3.decision.limit_exceeded);
    try testing.expectEqual(@as(usize, 2), S.restartsInWindow(base, d3.history, at(2)));
    var stop_cfg = base;
    stop_cfg.on_limit = .stop;
    try testing.expectEqual(S.OnLimit.stop, (try S.decide(stop_cfg, d2.history, at(2), 0.5, false, crash)).decision.limit_exceeded);
    // The window moved past the first restart: one slot is free.
    const d4 = try S.decide(base, d2.history, at(10.5), 0.5, false, crash);
    try testing.expectEqual(@as(usize, 2), d4.decision.restart_child.attempt);
    try testing.expectEqual(@as(usize, 2), S.restartsInWindow(base, d4.history, at(10.5)));
    const d5 = try S.decide(base, d4.history, at(25), 0.5, false, crash);
    try testing.expectEqual(@as(usize, 1), d5.decision.restart_child.attempt);
    try testing.expect(near(d5.decision.restart_child.delay, 0.1));
    // Normal exits of permanent children count against the same limit.
    const n1 = try S.decide(base, .empty, at(0), 0, false, .{ .normal = "x" });
    const n2 = try S.decide(base, n1.history, at(0), 0, false, .{ .normal = "x" });
    const n3 = try S.decide(base, n2.history, at(0), 0, false, .{ .normal = "x" });
    try testing.expectEqual(S.OnLimit.escalate, n3.decision.limit_exceeded);
    // Cancellation never consumes the limit.
    const cn = try S.decide(base, .empty, at(0), 0, false, .cancelled);
    try testing.expectEqual(@as(usize, 0), S.restartsInWindow(base, cn.history, at(0)));
}

test "loop_actor supervisor validation" {
    const c = S.default_config;
    var bad: [7]S.Config = @splat(c);
    bad[0].limit.max_restarts = 0;
    bad[1].limit.window = 0;
    bad[2].backoff.initial_delay = -1;
    bad[3].backoff.max_delay = 0.01;
    bad[4].backoff.multiplier = 0.5;
    bad[5].backoff.jitter = 1.5;
    bad[6].backoff.jitter = std.math.nan(f64);
    for (bad) |cfg| try testing.expectError(error.InvalidArgument, S.validateConfig(cfg));
    try S.validateConfig(c);
    try testing.expectError(error.InvalidArgument, S.decide(c, .empty, at(0), 1.5, false, .{ .normal = "" }));
    try testing.expectError(error.InvalidArgument, S.backoffDelay(c.backoff, 0, 0));
    try testing.expectError(error.InvalidArgument, S.backoffDelay(c.backoff, 1, -0.1));
}

test "loop_actor supervisor backoff" {
    var b = S.default_backoff;
    b.jitter = 0;
    for ([_]f64{ 0.1, 0.2, 0.4, 0.8, 1.6, 3.2 }, 1..) |want, attempt| try testing.expect(near(try S.backoffDelay(b, attempt, 0.3), want));
    try testing.expect(near(try S.backoffDelay(b, 20, 0), 30) and near(try S.backoffDelay(b, 100_000, 1), 30));
    var j = S.default_backoff;
    j.jitter = 0.5;
    try testing.expect(near(try S.backoffDelay(j, 2, 0), 0.1));
    try testing.expect(near(try S.backoffDelay(j, 2, 1), 0.3));
    try testing.expect(try S.backoffDelay(j, 30, 1) <= 30);
    // Property: every delay lies within the documented bounds (fixed seed).
    var prng = std.Random.DefaultPrng.init(20261118);
    const rng = prng.random();
    for (0..2000) |_| {
        const attempt = 1 + rng.uintLessThan(usize, 25);
        var bb = S.default_backoff;
        bb.jitter = rng.float(f64);
        const random = rng.float(f64);
        const base = @min(30, 0.1 * std.math.pow(f64, 2, @floatFromInt(attempt - 1)));
        const d = try S.backoffDelay(bb, attempt, random);
        const lo = base * (1 - bb.jitter);
        const hi = @min(30, base * (1 + bb.jitter));
        try testing.expect(d >= lo - 1e-12 and d <= hi + 1e-12);
    }
}

// --- runner -----------------------------------------------------------------

const Message = union(enum) { incr, get: *?i64, crash, finish };
const Ctx = A.Actor(Message).Ctx;

const StopRecord = struct { generation: u64, state: ?i64, reason: A.ExitReason };

const Counter = struct {
    pub const Msg = Message;
    pub const State = i64;
    inits: usize = 0,
    /// Initial state = generation * this.
    gen_factor: i64 = 0,
    /// Fixed storage: `onStop` may run after the test body (Env.deinit).
    stop_buf: [8]StopRecord = undefined,
    n_stops: usize = 0,
    init_fails: bool = false,

    pub fn init(self: *Counter, ctx: *Ctx, out: *i64) anyerror!A.Completion {
        if (self.init_fails) return error.Boom;
        self.inits += 1;
        out.* = @as(i64, @intCast(ctx.generation())) * self.gen_factor;
        return .done;
    }
    pub fn handle(_: *Counter, st: i64, m: Message) anyerror!B.Transition(i64, void) {
        return switch (m) {
            .incr => .{ .@"continue" = st + 1 },
            .get => |slot| blk: {
                slot.* = st;
                break :blk .{ .@"continue" = st };
            },
            .crash => error.Boom,
            .finish => .{ .stop = "finished" },
        };
    }
    pub fn onStop(self: *Counter, ctx: *Ctx, st: ?i64, reason: A.ExitReason) anyerror!void {
        self.stop_buf[self.n_stops] = .{ .generation = ctx.generation(), .state = st, .reason = reason };
        self.n_stops += 1;
    }
    pub fn describe(_: *Counter, m: *const Message, _: []u8) anyerror![]const u8 {
        return @tagName(m.*);
    }
    fn stops(self: *const Counter) []const StopRecord {
        return self.stop_buf[0..self.n_stops];
    }
    fn deinit(_: *Counter) void {}
};

const Child = S.Child(Counter);

fn restartConfig(max_restarts: usize, on_limit: S.OnLimit, restart: S.RestartPolicy) S.Config {
    var b = S.default_backoff;
    b.jitter = 0;
    return .{ .restart = restart, .strategy = .restart, .limit = .{ .max_restarts = max_restarts, .window = 60 }, .backoff = b, .on_limit = on_limit };
}

const default_restart = restartConfig(5, .escalate, .transient);

fn half(_: *anyopaque) f64 {
    return 0.5;
}
var dummy: u8 = 0;
const fixed_random: S.Random = .{ .context = &dummy, .call = half };

const Env = struct {
    loop: H.Loop = undefined,
    sup: *S.Supervisor = undefined,

    fn init(self: *Env, opts: S.CreateOptions) !void {
        self.loop.init();
        self.sup = try S.Supervisor.create(gpa, &self.loop.queue, &self.loop.scope, self.loop.clock(), opts);
    }
    fn deinit(self: *Env) void {
        self.sup.stop();
        self.loop.settle();
        self.sup.destroy();
    }
    fn start(self: *Env, impl: *Counter, config: S.Config, name: []const u8, dl: ?*D) !*Child {
        return (try self.sup.startChild(Counter, impl, config, .{ .name = name, .capacity = 8, .dead_letters = dl })).ok;
    }
    fn get(self: *Env, r: A.Actor(Message).Ref) ?i64 {
        var slot: ?i64 = null;
        if (r.send(.{ .get = &slot }) != .ok) return null;
        self.loop.settle();
        return slot;
    }
};

test "loop_actor supervisor restart fresh state" {
    var env: Env = .{};
    try env.init(.{ .random = fixed_random });
    defer env.deinit();
    var impl: Counter = .{ .gen_factor = 1000 };
    defer impl.deinit();
    const c = try env.start(&impl, default_restart, "counter", null);
    const r1 = c.ref();
    try testing.expect(c.generation() == 1 and r1.generation == 1);
    for (0..3) |_| _ = r1.send(.incr);
    try testing.expectEqual(@as(?i64, 1003), env.get(r1));
    try testing.expect(r1.send(.crash) == .ok);
    env.loop.settle();
    try testing.expect(c.lifecycle() == .restarting);
    try testing.expect(impl.inits == 1 and c.restarts() == 0);
    try testing.expectEqual(L.ActorRef.SendError.stopped, c.ref().send(.incr).err);
    try testing.expectEqual(@as(u64, 1), env.sup.failure_total);
    try testing.expect(env.loop.tryAdvance());
    try testing.expect(near(env.loop.seconds(), 0.1));
    try testing.expectEqual(@as(u64, 2), c.generation());
    try testing.expectEqual(@as(usize, 2), impl.inits);
    try testing.expect(c.lifecycle() == .running);
    try testing.expectEqual(@as(?i64, 2000), env.get(c.ref()));
    try testing.expect(c.restarts() == 1 and env.sup.restart_total == 1 and env.sup.failure_total == 1);
    try testing.expectEqual(@as(usize, 1), impl.stops().len);
    const s0 = impl.stops()[0];
    try testing.expect(s0.generation == 1 and s0.state.? == 1003 and s0.reason.crashed == error.Boom);
    // A second failure backs off exponentially.
    _ = c.ref().send(.crash);
    try testing.expect(env.loop.tryAdvance());
    try testing.expect(near(env.loop.seconds(), 0.3));
    try testing.expectEqual(@as(u64, 3), c.generation());
    env.sup.stop();
    env.loop.settle();
    try testing.expect(env.sup.outcome().? == .shut_down);
    try testing.expectEqual(@as(usize, 3), impl.stops().len);
}

test "loop_actor supervisor stale reference" {
    var env: Env = .{};
    try env.init(.{ .random = fixed_random });
    defer env.deinit();
    var dl = try D.init(gpa, 8);
    defer dl.deinit(gpa);
    var impl: Counter = .{};
    defer impl.deinit();
    const c = try env.start(&impl, default_restart, "stale", &dl);
    const old = c.ref();
    _ = old.send(.crash);
    try testing.expect(env.loop.tryAdvance());
    const fresh = c.ref();
    try testing.expect(fresh.generation == 2 and old.generation == 1);
    try testing.expectEqualStrings(old.id(), fresh.id());
    try testing.expect(!fresh.eql(old));
    try testing.expectEqual(L.ActorRef.SendError.stopped, old.send(.incr).err);
    var w: core.Condition.Waiter = .{ .task = .{ .run = undefined } };
    try testing.expectEqual(L.ActorRef.SendError.stopped, old.sendWait(.incr, &w).?.err);
    try testing.expectEqual(@as(?i64, 0), env.get(fresh));
    var n: usize = 0;
    for (0..dl.length()) |i| {
        const e = dl.get(i);
        if (e.cause == .stopped_recipient and e.generation == 1) {
            try testing.expectEqualStrings("incr", e.message().?);
            n += 1;
        }
    }
    try testing.expectEqual(@as(usize, 2), n);
}

const Escalations = struct {
    notices: std.ArrayList(A.Termination) = .empty,
    fn call(ctx: *anyopaque, n: A.Termination) void {
        const self: *Escalations = @ptrCast(@alignCast(ctx));
        self.notices.append(gpa, n) catch unreachable;
    }
    fn hook(self: *Escalations) S.OnEscalate {
        return .{ .context = self, .call = call };
    }
};

test "loop_actor supervisor limit stop" {
    var esc: Escalations = .{};
    defer esc.notices.deinit(gpa);
    var env: Env = .{};
    try env.init(.{ .random = fixed_random, .on_escalate = esc.hook() });
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    var simpl: Counter = .{};
    defer simpl.deinit();
    const c = try env.start(&impl, restartConfig(2, .stop, .transient), "flaky", null);
    const sibling = try env.start(&simpl, default_restart, "sibling", null);
    _ = sibling.ref().send(.incr);
    for (0..2) |_| {
        _ = c.ref().send(.crash);
        try testing.expect(env.loop.tryAdvance());
    }
    try testing.expect(c.restarts() == 2 and c.generation() == 3);
    _ = c.ref().send(.crash);
    env.loop.settle();
    try testing.expectEqual(error.Boom, c.exitReason().?.crashed);
    try testing.expectEqual(error.Boom, c.lifecycle().failed);
    try testing.expectEqual(@as(usize, 2), c.restarts());
    try testing.expect(esc.notices.items.len == 0 and env.sup.outcome() == null);
    try testing.expectEqual(@as(?i64, 1), env.get(sibling.ref()));
    try testing.expectEqual(@as(usize, 1), env.sup.childCount());
    try testing.expect(env.sup.failure_total == 3 and env.sup.restart_total == 2);
    env.sup.stop();
    env.loop.settle();
    try testing.expect(env.sup.outcome().? == .shut_down);
}

test "loop_actor supervisor limit escalate" {
    var esc: Escalations = .{};
    defer esc.notices.deinit(gpa);
    var env: Env = .{};
    try env.init(.{ .random = fixed_random, .on_escalate = esc.hook() });
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    var simpl: Counter = .{};
    defer simpl.deinit();
    const c = try env.start(&impl, restartConfig(1, .escalate, .transient), "flaky", null);
    const sibling = try env.start(&simpl, default_restart, "sibling", null);
    _ = c.ref().send(.crash);
    try testing.expect(env.loop.tryAdvance());
    _ = c.ref().send(.crash);
    env.loop.settle();
    try testing.expectEqual(@as(usize, 1), esc.notices.items.len);
    const n = esc.notices.items[0];
    try testing.expect(n.generation == 2 and n.reason.crashed == error.Boom);
    try testing.expectEqualStrings(c.id(), n.id);
    try testing.expectEqual(@as(u64, 2), env.sup.outcome().?.escalated.generation);
    try testing.expect(sibling.exitReason().?.isNormal("supervisor escalated"));
    try testing.expectEqual(@as(usize, 0), sibling.restarts());
    var late: Counter = .{};
    defer late.deinit();
    try testing.expectEqual(S.StartError.supervisor_stopped, (try env.sup.startChild(Counter, &late, S.default_config, .{ .name = "late", .capacity = 1 })).err);
    try testing.expectEqual(@as(usize, 0), env.sup.childCount());
    try testing.expect(env.loop.scope.failure == null);
}

test "loop_actor supervisor escalate strategy" {
    var env: Env = .{};
    try env.init(.{});
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    var config = S.default_config;
    config.strategy = .escalate;
    const c = try env.start(&impl, config, "escalator", null);
    _ = c.ref().send(.crash);
    env.loop.settle();
    try testing.expect(env.sup.outcome().? == .escalated and c.restarts() == 0);
}

const NoticeLog = struct {
    watcher: A.Watcher = .{ .notify = notify },
    seen: std.ArrayList(A.Termination) = .empty,
    fn notify(w: *A.Watcher, n: A.Termination) void {
        const self: *NoticeLog = @fieldParentPtr("watcher", w);
        self.seen.append(gpa, n) catch unreachable;
    }
};

test "loop_actor supervisor scope cancellation" {
    var env: Env = .{};
    try env.init(.{});
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    const c = try env.start(&impl, restartConfig(5, .escalate, .permanent), "victim", null);
    var notices: NoticeLog = .{};
    defer notices.seen.deinit(gpa);
    try testing.expect(c.watch(&notices.watcher) == null);
    _ = c.ref().send(.incr);
    env.loop.settle();
    env.loop.scope.fail(error.StopTest);
    env.loop.settle();
    try testing.expectEqual(error.StopTest, env.loop.scope.failure.?);
    try testing.expectEqual(@as(u64, 0), env.sup.failure_total);
    try testing.expect(env.sup.restart_total == 0 and c.restarts() == 0);
    try testing.expectEqual(@as(usize, 1), notices.seen.items.len);
    try testing.expect(notices.seen.items[0].reason == .cancelled and notices.seen.items[0].generation == 1);
    try testing.expectEqual(@as(usize, 1), impl.stops().len);
    try testing.expect(c.exitReason().? == .cancelled);
    try testing.expect(env.sup.outcome().? == .cancelled_by_switch);
    try testing.expect(c.lifecycle() == .stopped);
}

test "loop_actor supervisor cancel during backoff" {
    var env: Env = .{};
    try env.init(.{});
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    const c = try env.start(&impl, default_restart, "backoff", null);
    _ = c.ref().send(.crash);
    env.loop.settle();
    try testing.expect(c.lifecycle() == .restarting);
    env.loop.scope.fail(error.StopTest);
    env.loop.settle();
    try testing.expectEqual(@as(u64, 1), env.sup.failure_total);
    try testing.expectEqual(@as(u64, 0), env.sup.restart_total);
    try testing.expect(c.exitReason().? == .cancelled);
}

test "loop_actor supervisor siblings untouched" {
    var env: Env = .{};
    try env.init(.{ .random = fixed_random });
    defer env.deinit();
    var impls: [3]Counter = @splat(.{});
    defer for (&impls) |*i| i.deinit();
    const a = try env.start(&impls[0], default_restart, "a", null);
    const b = try env.start(&impls[1], default_restart, "b", null);
    const c = try env.start(&impls[2], default_restart, "c", null);
    var wa: NoticeLog = .{};
    defer wa.seen.deinit(gpa);
    var wc: NoticeLog = .{};
    defer wc.seen.deinit(gpa);
    _ = a.watch(&wa.watcher);
    _ = c.watch(&wc.watcher);
    _ = a.ref().send(.incr);
    _ = c.ref().send(.incr);
    _ = c.ref().send(.incr);
    _ = b.ref().send(.crash);
    try testing.expect(env.loop.tryAdvance());
    try testing.expectEqual(@as(u64, 2), b.generation());
    try testing.expect(a.generation() == 1 and env.get(a.ref()).? == 1);
    try testing.expect(c.generation() == 1 and env.get(c.ref()).? == 2);
    try testing.expect(wa.seen.items.len == 0 and wc.seen.items.len == 0);
    try testing.expect(a.lifecycle() == .running and c.lifecycle() == .running);
    env.sup.stop();
    env.loop.settle();
    try testing.expect(env.sup.outcome().? == .shut_down);
}

test "loop_actor supervisor resume" {
    var env: Env = .{};
    try env.init(.{});
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    var config = S.default_config;
    config.strategy = .@"resume";
    const c = try env.start(&impl, config, "resumer", null);
    const r = c.ref();
    for ([_]Message{ .incr, .incr, .crash, .incr }) |m| _ = r.send(m);
    try testing.expectEqual(@as(?i64, 3), env.get(r));
    try testing.expect(c.generation() == 1 and impl.inits == 1);
    try testing.expect(r.send(.incr) == .ok);
    try testing.expect(env.sup.failure_total == 1 and env.sup.restart_total == 0);
    // An init failure cannot be resumed.
    var bad: Counter = .{ .init_fails = true };
    defer bad.deinit();
    const b = (try env.sup.startChild(Counter, &bad, config, .{ .name = "bad-init", .capacity = 1 })).ok;
    env.loop.settle();
    try testing.expectEqual(error.Boom, b.exitReason().?.crashed);
}

test "loop_actor supervisor policies" {
    var env: Env = .{};
    try env.init(.{ .random = fixed_random });
    defer env.deinit();
    var impls: [3]Counter = @splat(.{});
    defer for (&impls) |*i| i.deinit();
    const perm = try env.start(&impls[0], restartConfig(5, .escalate, .permanent), "perm", null);
    const trans = try env.start(&impls[1], default_restart, "trans", null);
    const temp = try env.start(&impls[2], restartConfig(5, .escalate, .temporary), "temp", null);
    _ = perm.ref().send(.finish);
    _ = trans.ref().send(.finish);
    _ = temp.ref().send(.crash);
    try testing.expect(env.loop.tryAdvance());
    try testing.expectEqual(@as(u64, 2), perm.generation());
    try testing.expect(trans.exitReason().?.isNormal("finished"));
    try testing.expectEqual(error.Boom, temp.exitReason().?.crashed);
    try testing.expect(env.sup.restart_total == 1 and env.sup.childCount() == 1);
    env.sup.stop();
    env.loop.settle();
    try testing.expect(perm.exitReason().?.isNormal("supervisor stopped") and perm.generation() == 2);
}

test "loop_actor supervisor stop child during backoff" {
    var env: Env = .{};
    try env.init(.{});
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    const c = try env.start(&impl, default_restart, "c", null);
    _ = c.ref().send(.crash);
    env.loop.settle();
    try testing.expect(c.lifecycle() == .restarting);
    c.stopChild(null);
    env.loop.settle();
    try testing.expectEqual(error.Boom, c.exitReason().?.crashed);
    try testing.expect(c.restarts() == 0 and env.sup.restart_total == 0);
    c.stopChild(null);
    var dimpl: Counter = .{};
    defer dimpl.deinit();
    const d = try env.start(&dimpl, default_restart, "d", null);
    d.stopChild("bye");
    env.loop.settle();
    try testing.expect(d.exitReason().?.isNormal("bye"));
    try testing.expectEqual(@as(usize, 0), env.sup.childCount());
    env.sup.stop();
    env.sup.stop();
    env.loop.settle();
    try testing.expect(env.sup.outcome().? == .shut_down);
}

const GenWatcher = struct {
    pub const Msg = A.Termination;
    pub const State = void;
    got: std.ArrayList(u64) = .empty,
    pub fn init(_: *GenWatcher, _: *A.Actor(A.Termination).Ctx, _: *void) anyerror!A.Completion {
        return .done;
    }
    pub fn handle(self: *GenWatcher, _: void, n: A.Termination) anyerror!B.Transition(void, void) {
        try self.got.append(gpa, n.generation);
        return .{ .@"continue" = {} };
    }
};

fn identity(n: A.Termination) A.Termination {
    return n;
}

test "loop_actor supervisor watch per incarnation" {
    var env: Env = .{};
    try env.init(.{ .random = fixed_random });
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    const c = try env.start(&impl, default_restart, "watched", null);
    var w: NoticeLog = .{};
    defer w.seen.deinit(gpa);
    var w2: NoticeLog = .{};
    defer w2.seen.deinit(gpa);
    _ = c.watch(&w.watcher);
    _ = c.watch(&w2.watcher);
    w2.watcher.unwatch();
    w2.watcher.unwatch();
    _ = c.ref().send(.crash);
    try testing.expect(env.loop.tryAdvance());
    _ = c.ref().send(.finish);
    env.loop.settle();
    try testing.expectEqual(@as(usize, 2), w.seen.items.len);
    try testing.expect(w.seen.items[0].generation == 1 and w.seen.items[0].reason.crashed == error.Boom);
    try testing.expect(w.seen.items[1].generation == 2 and w.seen.items[1].reason.isNormal("finished"));
    for (w.seen.items) |n| {
        try testing.expectEqualStrings(c.id(), n.id);
        try testing.expectEqualStrings("watched", n.name);
    }
    try testing.expectEqual(@as(usize, 0), w2.seen.items.len);
    var late: NoticeLog = .{};
    defer late.seen.deinit(gpa);
    _ = c.watch(&late.watcher);
    try testing.expect(late.seen.items.len == 1 and late.seen.items[0].generation == 2);
    w.watcher.unwatch();
    // Bounded registrations.
    var dimpl: Counter = .{};
    defer dimpl.deinit();
    const d = (try env.sup.startChild(Counter, &dimpl, S.default_config, .{ .name = "bounded", .capacity = 1, .max_watchers = 2 })).ok;
    var ws: [3]NoticeLog = @splat(.{});
    defer for (&ws) |*x| x.seen.deinit(gpa);
    _ = d.watch(&ws[0].watcher);
    _ = d.watch(&ws[1].watcher);
    try testing.expectEqual(A.WatchError.too_many_watchers, d.watch(&ws[2].watcher).?);
    // watch_ref delivers notices to another actor.
    var gw: GenWatcher = .{};
    defer gw.got.deinit(gpa);
    const watcher = try A.spawn(GenWatcher, gpa, &env.loop.queue, &env.loop.scope, &gw, .{ .name = "watcher", .capacity = 4 });
    defer watcher.destroy();
    var eimpl: Counter = .{};
    defer eimpl.deinit();
    const e = try env.start(&eimpl, default_restart, "e", null);
    var rw: A.RefWatcher(A.Termination) = .{ .target = watcher.ref(), .make = identity };
    _ = e.watch(&rw.watcher);
    e.stopChild(null);
    env.loop.settle();
    try testing.expectEqualSlices(u64, &.{1}, gw.got.items);
    watcher.stop(null);
    // Stop before the deferred watcher logs are freed.
    env.sup.stop();
    env.loop.settle();
}

test "loop_actor supervisor start errors" {
    var loop: H.Loop = undefined;
    loop.init();
    try testing.expectError(error.InvalidArgument, S.Supervisor.create(gpa, &loop.queue, &loop.scope, loop.clock(), .{ .max_children = 0 }));
    var env: Env = .{};
    try env.init(.{ .max_children = 1 });
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    try testing.expectError(error.InvalidArgument, env.sup.startChild(Counter, &impl, S.default_config, .{ .name = "x", .capacity = 0 }));
    try testing.expect((try env.sup.startChild(Counter, &impl, S.default_config, .{ .name = "x", .capacity = 1 })) == .ok);
    try testing.expectEqual(S.StartError.too_many_children, (try env.sup.startChild(Counter, &impl, S.default_config, .{ .name = "x", .capacity = 1 })).err);
    env.sup.stop();
    try testing.expectEqual(S.StartError.supervisor_stopped, (try env.sup.startChild(Counter, &impl, S.default_config, .{ .name = "x", .capacity = 1 })).err);
    env.loop.settle();
}

// --- timer_test.ml: test_no_stale_timer_after_restart -------------------------

const T = @import("timer_test.zig");

fn startHeartbeat(t: *T.Timed, c: *T.Ctx) anyerror!void {
    _ = t;
    const label = switch (c.generation()) {
        1 => "g1",
        2 => "g2",
        else => "g?",
    };
    if (try c.startTimer("hb", .{ .fixed_delay = 1 }, 1, .{ .tick = label }) != .ok) return error.StartTimer;
}

test "loop_actor timer no stale timer after restart" {
    var env: Env = .{};
    try env.init(.{ .random = fixed_random });
    defer env.deinit();
    var config = S.default_config;
    config.strategy = .restart;
    config.backoff.initial_delay = 0.5;
    config.backoff.jitter = 0;
    var impl: T.Timed = .{ .loop = &env.loop, .on_init = startHeartbeat };
    defer impl.deinit();
    const c = (try env.sup.startChild(T.Timed, &impl, config, .{ .name = "timed", .capacity = 8 })).ok;
    const r1 = c.ref();
    try testing.expect(env.loop.tryAdvance());
    try testing.expectEqual(@as(usize, 1), impl.ticks.items.len);
    try testing.expectEqualStrings("g1", impl.ticks.items[0].label);
    // Stall, queue a crash, and let the next g1 tick land behind it.
    _ = r1.send(.stall);
    _ = r1.send(.crash);
    try testing.expect(env.loop.tryAdvance());
    impl.open();
    env.loop.settle();
    try testing.expect(c.lifecycle() == .restarting);
    const crashed_at = env.loop.seconds();
    for (0..4) |_| _ = env.loop.tryAdvance();
    try testing.expectEqual(@as(u64, 2), c.generation());
    var after: usize = 0;
    var g1: usize = 0;
    for (impl.ticks.items) |t| {
        if (std.mem.eql(u8, t.label, "g1")) g1 += 1;
        if (t.at > crashed_at) {
            try testing.expect(std.mem.eql(u8, t.label, "g2") and t.generation == 2);
            try testing.expect(near(t.at, crashed_at + 0.5 + @as(f64, @floatFromInt(after + 1))));
            after += 1;
        }
    }
    try testing.expect(after >= 2);
    try testing.expectEqual(@as(usize, 1), g1);
    env.sup.stop();
    env.loop.settle();
    try testing.expect(!env.loop.tryAdvance());
}
