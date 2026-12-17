//! Port of test/eio_actor/actor_test.ml (ADR-0004 §5, §6, §8) on the
//! deterministic loop. Handlers that suspended in OCaml (`Promise.await`,
//! `Fiber.yield` inside `handle`) suspend in a pending `onEffect` here:
//! `handle` is synchronous (ADR §5.2).

const std = @import("std");
const testing = std.testing;
const core = @import("../../async/async_core.zig");
const L = @import("../../loop_actor.zig");
const H = @import("harness.zig");
const A = L.Actor;
const B = L.Behavior;
const gpa = testing.allocator;

fn expectNormal(reason: ?A.ExitReason, text: []const u8) !void {
    try testing.expect(reason != null and reason.?.isNormal(text));
}

// --- the counter actor from ADR §5.4 ----------------------------------------

const Command = union(enum) { increment, decrement, get: *?i64, stop };

const Counter = struct {
    pub const Msg = Command;
    pub const State = i64;
    pub const Eff = void;
    stopped_with: [4]?i64 = undefined,
    stops: usize = 0,

    pub fn init(_: *Counter, _: *A.Actor(Msg).Ctx, out: *i64) anyerror!A.Completion {
        out.* = 0;
        return .done;
    }
    pub fn handle(_: *Counter, state: i64, msg: Command) anyerror!B.Transition(i64, void) {
        return switch (msg) {
            .increment => .{ .@"continue" = state + 1 },
            .decrement => .{ .@"continue" = state - 1 },
            .get => |slot| blk: {
                slot.* = state;
                break :blk .{ .@"continue" = state };
            },
            .stop => .{ .stop = "stop requested" },
        };
    }
    pub fn onStop(self: *Counter, _: *A.Actor(Msg).Ctx, st: ?i64, _: A.ExitReason) anyerror!void {
        self.stopped_with[self.stops] = st;
        self.stops += 1;
    }
};

fn get(loop: *H.Loop, r: A.Actor(Command).Ref) ?i64 {
    var slot: ?i64 = null;
    if (r.send(.{ .get = &slot }) != .ok) return null;
    loop.settle();
    return slot;
}

test "loop_actor actor counter" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Counter = .{};
    const counter = try A.spawn(Counter, gpa, &loop.queue, &loop.scope, &impl, .{ .name = "counter", .capacity = 16 });
    defer counter.destroy();
    const r = counter.ref();
    try testing.expect(counter.generation() == 1 and r.generation == 1);
    try testing.expect(counter.lifecycle == .running);
    for ([_]Command{ .increment, .increment, .increment, .decrement }) |m| try testing.expect(r.send(m) == .ok);
    try testing.expectEqual(@as(?i64, 2), get(&loop, r));
    try testing.expect(r.send(.stop) == .ok);
    loop.settle();
    try expectNormal(counter.exitReason(), "stop requested");
    try testing.expect(counter.lifecycle == .stopped);
    try testing.expectEqual(@as(usize, 1), impl.stops);
    try testing.expectEqual(@as(?i64, 2), impl.stopped_with[0]);
    try testing.expectEqual(L.ActorRef.SendError.stopped, r.send(.increment).err);
    try testing.expectEqual(@as(?i64, null), get(&loop, r));
    try testing.expect(loop.scope.isIdle());
}

// --- two actors exchanging typed messages -----------------------------------

const PingerMsg = union(enum) { start: i64, pong: i64 };
const PongerMsg = struct { n: i64, reply_to: A.Actor(PingerMsg).Ref };

const Ponger = struct {
    pub const Msg = PongerMsg;
    pub const State = void;
    pub const Eff = PongerMsg;
    buf: [1]PongerMsg = undefined,
    pub fn init(_: *Ponger, _: *A.Actor(Msg).Ctx, _: *void) anyerror!A.Completion {
        return .done;
    }
    pub fn handle(self: *Ponger, _: void, m: PongerMsg) anyerror!B.Transition(void, PongerMsg) {
        self.buf[0] = m;
        return .{ .continue_with = .{ .state = {}, .effects = &self.buf } };
    }
    pub fn onEffect(_: *Ponger, _: *A.Actor(Msg).Ctx, m: PongerMsg) anyerror!A.Completion {
        if (m.reply_to.send(.{ .pong = m.n }) != .ok) return error.Reply;
        return .done;
    }
};

const Pinger = struct {
    pub const Msg = PingerMsg;
    pub const State = struct { self: A.Actor(PingerMsg).Ref, limit: i64 };
    pub const Eff = PongerMsg;
    ponger: A.Actor(PongerMsg).Ref,
    pongs: i64 = 0,
    buf: [1]PongerMsg = undefined,
    pub fn init(_: *Pinger, ctx: *A.Actor(Msg).Ctx, out: *State) anyerror!A.Completion {
        out.* = .{ .self = ctx.selfRef(), .limit = 0 };
        return .done;
    }
    pub fn handle(self: *Pinger, st: State, msg: PingerMsg) anyerror!B.Transition(State, PongerMsg) {
        switch (msg) {
            .start => |limit| {
                self.buf[0] = .{ .n = 1, .reply_to = st.self };
                return .{ .continue_with = .{ .state = .{ .self = st.self, .limit = limit }, .effects = &self.buf } };
            },
            .pong => |n| {
                self.pongs += 1;
                if (n >= st.limit) return .{ .stop = "done" };
                self.buf[0] = .{ .n = n + 1, .reply_to = st.self };
                return .{ .continue_with = .{ .state = st, .effects = &self.buf } };
            },
        }
    }
    pub fn onEffect(self: *Pinger, _: *A.Actor(Msg).Ctx, m: PongerMsg) anyerror!A.Completion {
        if (self.ponger.send(m) != .ok) return error.Ping;
        return .done;
    }
};

test "loop_actor actor ping pong" {
    var loop: H.Loop = undefined;
    loop.init();
    var pong_impl: Ponger = .{};
    const ponger = try A.spawn(Ponger, gpa, &loop.queue, &loop.scope, &pong_impl, .{ .name = "ponger", .capacity = 4 });
    defer ponger.destroy();
    var ping_impl: Pinger = .{ .ponger = ponger.ref() };
    const pinger = try A.spawn(Pinger, gpa, &loop.queue, &loop.scope, &ping_impl, .{ .name = "pinger", .capacity = 4 });
    defer pinger.destroy();
    try testing.expect(pinger.ref().send(.{ .start = 5 }) == .ok);
    loop.settle();
    try expectNormal(pinger.exitReason(), "done");
    try testing.expectEqual(@as(i64, 5), ping_impl.pongs);
    try testing.expect(ponger.lifecycle == .running);
    ponger.stop(null);
    loop.settle();
    try expectNormal(ponger.exitReason(), "stopped");
    try testing.expect(!std.mem.eql(u8, ponger.id, pinger.id));
}

// --- effects are interpreted in order before the next message ---------------

const EffectOrder = struct {
    pub const Msg = u8;
    pub const State = void;
    pub const Eff = [2]u8;
    log: std.ArrayList([2]u8) = .empty,
    buf: [2][2]u8 = undefined,
    ctx: ?*A.Actor(u8).Ctx = null,
    yield_task: core.Task = .{ .run = resumeAfterYield },
    pending: [2]u8 = undefined,
    queue: *core.RunQueue,

    pub fn init(self: *EffectOrder, ctx: *A.Actor(u8).Ctx, _: *void) anyerror!A.Completion {
        self.ctx = ctx;
        return .done;
    }
    pub fn handle(self: *EffectOrder, _: void, n: u8) anyerror!B.Transition(void, [2]u8) {
        try self.log.append(gpa, .{ 'h', n });
        self.buf = .{ .{ n, 'a' }, .{ n, 'b' } };
        return .{ .continue_with = .{ .state = {}, .effects = &self.buf } };
    }
    /// `Eio.Fiber.yield (); log := e :: !log`
    pub fn onEffect(self: *EffectOrder, _: *A.Actor(u8).Ctx, e: [2]u8) anyerror!A.Completion {
        self.pending = e;
        self.queue.post(&self.yield_task);
        return .pending;
    }
    fn resumeAfterYield(task: *core.Task) void {
        const self: *EffectOrder = @fieldParentPtr("yield_task", task);
        self.log.append(gpa, self.pending) catch unreachable;
        self.ctx.?.complete({});
    }
};

test "loop_actor actor effect order" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: EffectOrder = .{ .queue = &loop.queue };
    defer impl.log.deinit(gpa);
    const a = try A.spawn(EffectOrder, gpa, &loop.queue, &loop.scope, &impl, .{ .name = "effects", .capacity = 4 });
    defer a.destroy();
    _ = a.ref().send(1);
    _ = a.ref().send(2);
    a.stop(null);
    loop.settle();
    try testing.expect(a.exitReason() != null);
    try testing.expectEqualSlices([2]u8, &.{ .{ 'h', 1 }, .{ 1, 'a' }, .{ 1, 'b' }, .{ 'h', 2 }, .{ 2, 'a' }, .{ 2, 'b' } }, impl.log.items);
}

// --- at most one handler (and its effects) runs at a time -------------------

const Serial = struct {
    pub const Msg = [2]u8;
    pub const State = void;
    pub const Eff = [2]u8;
    queue: *core.RunQueue,
    ctx: ?*A.Actor([2]u8).Ctx = null,
    active: usize = 0,
    max_active: usize = 0,
    seen: std.ArrayList([2]u8) = .empty,
    buf: [1][2]u8 = undefined,
    yields: usize = 0,
    current: [2]u8 = undefined,
    yield_task: core.Task = .{ .run = onYield },

    pub fn init(self: *Serial, ctx: *A.Actor([2]u8).Ctx, _: *void) anyerror!A.Completion {
        self.ctx = ctx;
        return .done;
    }
    pub fn handle(self: *Serial, _: void, m: [2]u8) anyerror!B.Transition(void, [2]u8) {
        self.buf[0] = m;
        return .{ .continue_with = .{ .state = {}, .effects = &self.buf } };
    }
    pub fn onEffect(self: *Serial, _: *A.Actor([2]u8).Ctx, m: [2]u8) anyerror!A.Completion {
        self.active += 1;
        self.max_active = @max(self.max_active, self.active);
        self.current = m;
        self.yields = 3;
        self.queue.post(&self.yield_task);
        return .pending;
    }
    fn onYield(task: *core.Task) void {
        const self: *Serial = @fieldParentPtr("yield_task", task);
        if (self.yields > 1) {
            self.yields -= 1;
            return self.queue.post(&self.yield_task);
        }
        self.seen.append(gpa, self.current) catch unreachable;
        self.active -= 1;
        self.ctx.?.complete({});
    }
};

/// `for i = 1 to per_sender do send_wait; yield done`
const SerialSender = struct {
    task: core.Task = .{ .run = run },
    waiter: core.Condition.Waiter = .{ .task = .{ .run = wake } },
    queue: *core.RunQueue,
    target: A.Actor([2]u8).Ref,
    id: u8,
    i: u8 = 1,
    failures: usize = 0,

    fn step(self: *SerialSender) void {
        if (self.i > 10) return;
        const r = self.target.sendWait(.{ self.id, self.i }, &self.waiter) orelse return;
        if (r != .ok) self.failures += 1;
        self.i += 1;
        self.queue.post(&self.task);
    }
    fn run(task: *core.Task) void {
        const self: *SerialSender = @fieldParentPtr("task", task);
        self.step();
    }
    fn wake(task: *core.Task) void {
        const w: *core.Condition.Waiter = @fieldParentPtr("task", task);
        const self: *SerialSender = @fieldParentPtr("waiter", w);
        self.step();
    }
};

test "loop_actor actor one handler at a time" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Serial = .{ .queue = &loop.queue };
    defer impl.seen.deinit(gpa);
    const a = try A.spawn(Serial, gpa, &loop.queue, &loop.scope, &impl, .{ .name = "serial", .capacity = 64, .overflow = .wait });
    defer a.destroy();
    var senders: [4]SerialSender = undefined;
    for (&senders, 0..) |*s, id| {
        s.* = .{ .queue = &loop.queue, .target = a.ref(), .id = @intCast(id) };
        s.step();
    }
    loop.settle();
    for (senders) |s| try testing.expect(s.i == 11 and s.failures == 0);
    a.stop(null);
    loop.settle();
    try testing.expectEqual(@as(usize, 1), impl.max_active);
    try testing.expectEqual(@as(usize, 40), impl.seen.items.len);
    for (0..4) |s| {
        var next: u8 = 1;
        for (impl.seen.items) |m| if (m[0] == s) {
            try testing.expectEqual(next, m[1]);
            next += 1;
        };
        try testing.expectEqual(@as(u8, 11), next);
    }
}

// --- a stopped actor rejects sends; stop is idempotent ----------------------

const Plain = struct {
    pub const Msg = void;
    pub const State = void;
    handled: usize = 0,
    stops: usize = 0,
    pub fn init(_: *Plain, _: *A.Actor(void).Ctx, _: *void) anyerror!A.Completion {
        return .done;
    }
    pub fn handle(self: *Plain, _: void, _: void) anyerror!B.Transition(void, void) {
        self.handled += 1;
        return .{ .@"continue" = {} };
    }
    pub fn onStop(self: *Plain, _: *A.Actor(void).Ctx, _: ?void, _: A.ExitReason) anyerror!void {
        self.stops += 1;
    }
};

/// A handler blocked on a gate (`Eio.Promise.await gate` → pending effect
/// completed by the test).
const Gated = struct {
    pub const Msg = void;
    pub const State = void;
    pub const Eff = void;
    ctx: ?*A.Actor(void).Ctx = null,
    blocked: bool = false,
    hook: core.Cancel.Hook = .{ .fire = onCancel },
    buf: [1]void = .{{}},
    pub fn init(self: *Gated, ctx: *A.Actor(void).Ctx, _: *void) anyerror!A.Completion {
        self.ctx = ctx;
        return .done;
    }
    pub fn handle(self: *Gated, _: void, _: void) anyerror!B.Transition(void, void) {
        return .{ .continue_with = .{ .state = {}, .effects = &self.buf } };
    }
    pub fn onEffect(self: *Gated, ctx: *A.Actor(void).Ctx, _: void) anyerror!A.Completion {
        self.blocked = true;
        try ctx.cancel.register(&self.hook);
        return .pending;
    }
    fn open(self: *Gated) void {
        self.blocked = false;
        self.ctx.?.cancel.unregister(&self.hook);
        self.ctx.?.complete({});
    }
    fn onCancel(hook: *core.Cancel.Hook) void {
        const self: *Gated = @fieldParentPtr("hook", hook);
        self.blocked = false;
        self.ctx.?.complete(error.Canceled);
    }
};

const Waiting = struct {
    waiter: core.Condition.Waiter = .{ .task = .{ .run = wake } },
    target: A.Actor(void).Ref,
    result: ?L.ActorRef.SendResult = null,
    fn start(self: *Waiting) void {
        self.result = self.target.sendWait({}, &self.waiter);
    }
    fn wake(task: *core.Task) void {
        const w: *core.Condition.Waiter = @fieldParentPtr("task", task);
        const self: *Waiting = @fieldParentPtr("waiter", w);
        self.start();
    }
};

test "loop_actor actor stop rejects" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Plain = .{};
    const a = try A.spawn(Plain, gpa, &loop.queue, &loop.scope, &impl, .{ .name = "drain", .capacity = 8 });
    defer a.destroy();
    const r = a.ref();
    for (0..3) |_| _ = r.send({});
    a.stop("first");
    try testing.expect(a.lifecycle == .stopping);
    a.stop("second");
    try testing.expectEqual(L.ActorRef.SendError.stopped, r.send({}).err);
    var dummy: core.Condition.Waiter = .{ .task = .{ .run = undefined } };
    try testing.expectEqual(L.ActorRef.SendError.stopped, r.sendWait({}, &dummy).?.err);
    loop.settle();
    try expectNormal(a.exitReason(), "first");
    a.stop(null);
    try testing.expectEqual(@as(usize, 3), impl.handled);
    try testing.expectEqual(@as(usize, 1), impl.stops);
    try testing.expectEqual(@as(u64, 2), a.mailboxStats().stopped);

    // Discard drops what is queued.
    var dimpl: Plain = .{};
    const d = try A.spawn(Plain, gpa, &loop.queue, &loop.scope, &dimpl, .{ .name = "discard", .capacity = 8, .shutdown = .discard });
    defer d.destroy();
    for (0..3) |_| _ = d.ref().send({});
    d.stop(null);
    loop.settle();
    try expectNormal(d.exitReason(), "stopped");
    try testing.expectEqual(@as(usize, 0), dimpl.handled);
    try testing.expectEqual(@as(u64, 3), d.mailboxStats().discarded);

    // A sender blocked by Wait wakes with Stopped.
    var gimpl: Gated = .{};
    const w = try A.spawn(Gated, gpa, &loop.queue, &loop.scope, &gimpl, .{ .name = "wait", .capacity = 1, .overflow = .wait, .shutdown = .discard });
    defer w.destroy();
    _ = w.ref().send({});
    loop.settle(); // the handler now waits on the gate
    try testing.expect(gimpl.blocked);
    _ = w.ref().send({}); // the mailbox is full
    try testing.expectEqual(L.ActorRef.SendError.mailbox_full, w.ref().send({}).err);
    var blocked: Waiting = .{ .target = w.ref() };
    blocked.start();
    loop.settle();
    try testing.expect(blocked.result == null);
    w.stop(null);
    loop.settle();
    try testing.expectEqual(L.ActorRef.SendError.stopped, blocked.result.?.err);
    try testing.expect(w.exitReason() == null);
    gimpl.open();
    loop.settle();
    try expectNormal(w.exitReason(), "stopped");
}

// --- stop during init, and a self-send from init ------------------------------

const SlowInit = struct {
    pub const Msg = []const u8;
    pub const State = void;
    ctx: ?*A.Actor([]const u8).Ctx = null,
    handled: std.ArrayList([]const u8) = .empty,
    pub fn init(self: *SlowInit, ctx: *A.Actor([]const u8).Ctx, _: *void) anyerror!A.Completion {
        self.ctx = ctx;
        _ = ctx.selfRef().send("from init");
        return .pending;
    }
    pub fn handle(self: *SlowInit, _: void, m: []const u8) anyerror!B.Transition(void, void) {
        try self.handled.append(gpa, m);
        return .{ .@"continue" = {} };
    }
};

test "loop_actor actor stop during init" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: SlowInit = .{};
    defer impl.handled.deinit(gpa);
    const a = try A.spawn(SlowInit, gpa, &loop.queue, &loop.scope, &impl, .{ .name = "slow-init", .capacity = 4 });
    defer a.destroy();
    try testing.expect(a.lifecycle == .starting);
    a.stop(null);
    try testing.expect(a.lifecycle == .stopping);
    impl.ctx.?.complete({});
    loop.settle();
    try expectNormal(a.exitReason(), "stopped");
    try testing.expectEqual(@as(usize, 1), impl.handled.items.len);
    try testing.expectEqualStrings("from init", impl.handled.items[0]);
}

// --- stale references never reach a newer generation ------------------------

test "loop_actor actor stale reference" {
    var q: core.RunQueue = .{};
    const S = L.ActorRef.Slot([]const u8);
    var slot = S.init(&q, "stale#0", null, null);
    var mb1 = try S.Mbox.init(gpa, &q, 4, .reject);
    defer mb1.deinit(gpa);
    var mb2 = try S.Mbox.init(gpa, &q, 4, .reject);
    defer mb2.deinit(gpa);
    var p1: L.ActorRef.Pending = .{ .max = 1 };
    var p2: L.ActorRef.Pending = .{ .max = 1 };
    const r0 = slot.install(&mb1, &p1);
    try testing.expectEqual(@as(u64, 1), r0.generation);
    const r1 = slot.install(&mb2, &p2);
    try testing.expectEqual(@as(u64, 2), r1.generation);
    try testing.expectEqualStrings(r0.id(), r1.id());
    try testing.expect(!r0.eql(r1));
    try testing.expectEqual(L.ActorRef.SendError.stopped, r0.send("x").err);
    var dummy: core.Condition.Waiter = .{ .task = .{ .run = undefined } };
    try testing.expectEqual(L.ActorRef.SendError.stopped, r0.sendWait("x", &dummy).?.err);
    try testing.expectEqual(@as(usize, 0), mb1.depth());
    try testing.expect(r1.send("y") == .ok);
    try testing.expectEqual(@as(usize, 1), mb2.depth());
}

// --- failure isolation --------------------------------------------------------

const Crashing = struct {
    pub const Msg = enum { inc, boom };
    pub const State = i64;
    calls: usize = 0,
    last: ?i64 = null,
    reason: ?A.ExitReason = null,
    pub fn init(_: *Crashing, _: *A.Actor(Msg).Ctx, out: *i64) anyerror!A.Completion {
        out.* = 10;
        return .done;
    }
    pub fn handle(_: *Crashing, st: i64, m: Msg) anyerror!B.Transition(i64, void) {
        return switch (m) {
            .inc => .{ .@"continue" = st + 1 },
            .boom => error.Boom,
        };
    }
    pub fn onStop(self: *Crashing, _: *A.Actor(Msg).Ctx, st: ?i64, r: A.ExitReason) anyerror!void {
        self.calls += 1;
        self.last = st;
        self.reason = r;
    }
};

const BadInit = struct {
    pub const Msg = void;
    pub const State = void;
    stops: usize = 0,
    last: ?void = {},
    pub fn init(_: *BadInit, _: *A.Actor(void).Ctx, _: *void) anyerror!A.Completion {
        return error.Init;
    }
    pub fn handle(_: *BadInit, _: void, _: void) anyerror!B.Transition(void, void) {
        return .{ .@"continue" = {} };
    }
    pub fn onStop(self: *BadInit, _: *A.Actor(void).Ctx, st: ?void, _: A.ExitReason) anyerror!void {
        self.stops += 1;
        self.last = st;
    }
};

const BadEffect = struct {
    pub const Msg = void;
    pub const State = void;
    pub const Eff = void;
    buf: [1]void = .{{}},
    pub fn init(_: *BadEffect, _: *A.Actor(void).Ctx, _: *void) anyerror!A.Completion {
        return .done;
    }
    pub fn handle(self: *BadEffect, _: void, _: void) anyerror!B.Transition(void, void) {
        return .{ .continue_with = .{ .state = {}, .effects = &self.buf } };
    }
    pub fn onEffect(_: *BadEffect, _: *A.Actor(void).Ctx, _: void) anyerror!A.Completion {
        return error.Effect;
    }
};

const BadCleanup = struct {
    pub const Msg = void;
    pub const State = void;
    pub fn init(_: *BadCleanup, _: *A.Actor(void).Ctx, _: *void) anyerror!A.Completion {
        return .done;
    }
    pub fn handle(_: *BadCleanup, _: void, _: void) anyerror!B.Transition(void, void) {
        return .{ .stop = "bye" };
    }
    pub fn onStop(_: *BadCleanup, _: *A.Actor(void).Ctx, _: ?void, _: A.ExitReason) anyerror!void {
        return error.Cleanup;
    }
};

test "loop_actor actor failure isolation" {
    var loop: H.Loop = undefined;
    loop.init();
    var sib_impl: Counter = .{};
    const sibling = try A.spawn(Counter, gpa, &loop.queue, &loop.scope, &sib_impl, .{ .name = "sibling", .capacity = 4 });
    defer sibling.destroy();
    var cimpl: Crashing = .{};
    const crashing = try A.spawn(Crashing, gpa, &loop.queue, &loop.scope, &cimpl, .{ .name = "crashing", .capacity = 4 });
    defer crashing.destroy();
    const r = crashing.ref();
    _ = r.send(.inc);
    _ = r.send(.boom);
    _ = r.send(.inc);
    loop.settle();
    try testing.expectEqual(error.Boom, crashing.exitReason().?.crashed);
    try testing.expectEqual(error.Boom, crashing.lifecycle.failed);
    try testing.expect(cimpl.calls == 1 and cimpl.last.? == 11 and cimpl.reason.? == .crashed);
    try testing.expectEqual(L.ActorRef.SendError.stopped, r.send(.inc).err);
    try testing.expectEqual(@as(u64, 1), crashing.mailboxStats().discarded);
    _ = sibling.ref().send(.increment);
    try testing.expectEqual(@as(?i64, 1), get(&loop, sibling.ref()));

    var bimpl: BadInit = .{};
    const bad_init = try A.spawn(BadInit, gpa, &loop.queue, &loop.scope, &bimpl, .{ .name = "bad-init", .capacity = 4 });
    defer bad_init.destroy();
    try testing.expectEqual(error.Init, bad_init.exitReason().?.crashed);
    try testing.expect(bimpl.stops == 1 and bimpl.last == null);

    var eimpl: BadEffect = .{};
    const bad_effect = try A.spawn(BadEffect, gpa, &loop.queue, &loop.scope, &eimpl, .{ .name = "bad-effect", .capacity = 4 });
    defer bad_effect.destroy();
    _ = bad_effect.ref().send({});
    loop.settle();
    try testing.expectEqual(error.Effect, bad_effect.exitReason().?.crashed);

    var climpl: BadCleanup = .{};
    const bad_cleanup = try A.spawn(BadCleanup, gpa, &loop.queue, &loop.scope, &climpl, .{ .name = "bad-cleanup", .capacity = 4 });
    defer bad_cleanup.destroy();
    _ = bad_cleanup.ref().send({});
    loop.settle();
    try expectNormal(bad_cleanup.exitReason(), "bye");
    try testing.expect(sibling.lifecycle == .running);
    sibling.stop(null);
    loop.settle();
    try testing.expect(loop.scope.isIdle() and loop.scope.failure == null);
}

// --- on_stop exactly once under stop, failure and cancellation --------------

const Blocking = struct {
    pub const Msg = void;
    pub const State = void;
    pub const Eff = void;
    gate: Gated = .{},
    name: []const u8 = "",
    stops: *std.ArrayList(A.ExitReason),
    buf: [1]void = .{{}},
    pub fn init(self: *Blocking, ctx: *A.Actor(void).Ctx, _: *void) anyerror!A.Completion {
        self.gate.ctx = ctx;
        return .done;
    }
    pub fn handle(self: *Blocking, _: void, _: void) anyerror!B.Transition(void, void) {
        return .{ .continue_with = .{ .state = {}, .effects = &self.buf } };
    }
    /// Blocks forever: only cancellation ends this effect.
    pub fn onEffect(self: *Blocking, ctx: *A.Actor(void).Ctx, e: void) anyerror!A.Completion {
        return self.gate.onEffect(ctx, e);
    }
    pub fn onStop(self: *Blocking, _: *A.Actor(void).Ctx, _: ?void, r: A.ExitReason) anyerror!void {
        try self.stops.append(gpa, r);
    }
};

const Failing = struct {
    pub const Msg = void;
    pub const State = void;
    count: usize = 0,
    pub fn init(_: *Failing, _: *A.Actor(void).Ctx, _: *void) anyerror!A.Completion {
        return .done;
    }
    pub fn handle(_: *Failing, _: void, _: void) anyerror!B.Transition(void, void) {
        return error.X;
    }
    pub fn onStop(self: *Failing, _: *A.Actor(void).Ctx, _: ?void, _: A.ExitReason) anyerror!void {
        self.count += 1;
    }
};

test "loop_actor actor on_stop under cancellation" {
    var loop: H.Loop = undefined;
    loop.init();
    var stops: std.ArrayList(A.ExitReason) = .empty;
    defer stops.deinit(gpa);
    var idle_impl: Blocking = .{ .stops = &stops };
    var busy_impl: Blocking = .{ .stops = &stops };
    const idle = try A.spawn(Blocking, gpa, &loop.queue, &loop.scope, &idle_impl, .{ .name = "idle", .capacity = 4 });
    defer idle.destroy();
    const busy = try A.spawn(Blocking, gpa, &loop.queue, &loop.scope, &busy_impl, .{ .name = "busy", .capacity = 4 });
    defer busy.destroy();
    _ = busy.ref().send({});
    loop.yieldOnce();
    loop.scope.fail(error.Exit);
    loop.settle();
    try testing.expectEqual(error.Exit, loop.scope.failure.?);
    try testing.expect(loop.scope.isIdle());
    try testing.expectEqual(@as(usize, 2), stops.items.len);
    for (stops.items) |r| try testing.expect(r == .cancelled);
    for ([_]*A.Actor(void){ idle, busy }) |a| {
        try testing.expect(a.exitReason().? == .cancelled);
        try testing.expect(a.lifecycle == .stopped);
        try testing.expectEqual(L.ActorRef.SendError.stopped, a.ref().send({}).err);
    }

    // stop and failure, called repeatedly
    var loop2: H.Loop = undefined;
    loop2.init();
    var fimpl: Failing = .{};
    const once = try A.spawn(Failing, gpa, &loop2.queue, &loop2.scope, &fimpl, .{ .name = "once", .capacity = 4 });
    defer once.destroy();
    _ = once.ref().send({});
    loop2.settle();
    once.stop(null);
    once.stop(null);
    loop2.settle();
    try testing.expectEqual(@as(usize, 1), fimpl.count);

    // await_termination from a cancelled waiter: the actor is unaffected.
    var pimpl: Plain = .{};
    const a = try A.spawn(Plain, gpa, &loop2.queue, &loop2.scope, &pimpl, .{ .name = "waited", .capacity = 4 });
    defer a.destroy();
    var waiter: core.Promise(A.ExitReason).Waiter = .{ .task = .{ .run = undefined } };
    try testing.expect(a.awaitTermination(&waiter) == null);
    a.terminated.withdraw(&waiter);
    loop2.settle();
    try testing.expect(a.lifecycle == .running);
    a.stop(null);
    loop2.settle();
    try testing.expect(loop2.scope.isIdle());
}

// --- no leaks: the scope is idle after stop ---------------------------------

test "loop_actor actor no leak" {
    var loop: H.Loop = undefined;
    loop.init();
    var impls: [5]Plain = @splat(.{});
    var actors: [5]*A.Actor(void) = undefined;
    for (&actors, &impls, 0..) |*a, *impl, i| {
        var name_buf: [8]u8 = undefined;
        a.* = try A.spawn(Plain, gpa, &loop.queue, &loop.scope, impl, .{ .name = try std.fmt.bufPrint(&name_buf, "a{d}", .{i}), .capacity = 2 });
    }
    defer for (actors) |a| a.destroy();
    for (actors) |a| a.stop(null);
    loop.settle();
    try testing.expect(loop.scope.isIdle());
    for (actors) |a| {
        try expectNormal(a.exitReason(), "stopped");
        try testing.expect(a.lifecycle == .stopped);
    }
}

test "loop_actor actor invalid capacity" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Plain = .{};
    try testing.expectError(error.InvalidArgument, A.spawn(Plain, gpa, &loop.queue, &loop.scope, &impl, .{ .name = "bad", .capacity = 0 }));
}
