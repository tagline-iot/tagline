//! Port of test/eio_actor/system_test.ml (ADR-0004 §4): ordered shutdown
//! (children before parents), the shutdown deadline, and metrics that match
//! the events. Deterministic loop and mock clock.

const std = @import("std");
const testing = std.testing;
const core = @import("../../async/async_core.zig");
const L = @import("../../loop_actor.zig");
const H = @import("harness.zig");
const A = L.Actor;
const B = L.Behavior;
const S = L.Supervisor;
const Sys = L.ActorSystem;
const Reg = L.Registry;
const gpa = testing.allocator;

const Message = union(enum) { incr, block, crash, get: *?i64 };
const Ctx = A.Actor(Message).Ctx;

/// on_stop log shared by the actors of one test.
const Events = struct {
    names: [16][]const u8 = undefined,
    reasons: [16]A.ExitReason = undefined,
    n: usize = 0,
    fn add(self: *Events, name: []const u8, reason: A.ExitReason) void {
        self.names[self.n] = name;
        self.reasons[self.n] = reason;
        self.n += 1;
    }
    fn index(self: *const Events, name: []const u8) usize {
        for (self.names[0..self.n], 0..) |x, i| if (std.mem.eql(u8, x, name)) return i;
        return std.math.maxInt(usize);
    }
    fn before(self: *const Events, a: []const u8, b: []const u8) bool {
        return self.index(a) < self.index(b);
    }
    fn reasonOf(self: *const Events, name: []const u8) ?A.ExitReason {
        const i = self.index(name);
        return if (i < self.n) self.reasons[i] else null;
    }
};

/// `handle` of the OCaml test; `Block` is a pending effect (the OCaml
/// handler awaited a promise).
const Worker = struct {
    pub const Msg = Message;
    pub const State = i64;
    pub const Eff = void;
    name: []const u8 = "",
    events: ?*Events = null,
    /// Runs in on_stop (supervisor-order probe).
    on_stop_probe: ?*const fn (*Worker) void = null,
    probe_context: ?*anyopaque = null,
    /// Registers itself under this key from init.
    reg: ?*Reg.Registry = null,
    key: ?Reg.Key(Message) = null,
    ctx: ?*Ctx = null,
    hook: core.Cancel.Hook = .{ .fire = onCancel },
    blocked: bool = false,
    buf: [1]void = .{{}},

    pub fn init(self: *Worker, ctx: *Ctx, out: *i64) anyerror!A.Completion {
        self.ctx = ctx;
        if (self.reg) |reg| _ = try reg.register(Message, self.key.?, ctx.selfRef());
        out.* = 0;
        return .done;
    }
    pub fn handle(self: *Worker, n: i64, m: Message) anyerror!B.Transition(i64, void) {
        return switch (m) {
            .incr => .{ .@"continue" = n + 1 },
            .block => .{ .continue_with = .{ .state = n, .effects = &self.buf } },
            .crash => error.Boom,
            .get => |slot| blk: {
                slot.* = n;
                break :blk .{ .@"continue" = n };
            },
        };
    }
    pub fn onEffect(self: *Worker, ctx: *Ctx, _: void) anyerror!A.Completion {
        self.blocked = true;
        try ctx.cancel.register(&self.hook);
        return .pending;
    }
    pub fn onStop(self: *Worker, _: *Ctx, _: ?i64, reason: A.ExitReason) anyerror!void {
        if (self.events) |e| e.add(self.name, reason);
        if (self.on_stop_probe) |f| f(self);
    }
    fn open(self: *Worker) void {
        self.blocked = false;
        self.ctx.?.cancel.unregister(&self.hook);
        self.ctx.?.complete({});
    }
    fn onCancel(hook: *core.Cancel.Hook) void {
        const self: *Worker = @fieldParentPtr("hook", hook);
        self.blocked = false;
        self.ctx.?.complete(error.Canceled);
    }
};

const Child = S.Child(Worker);

fn start(sys: *Sys.System, sup: ?*S.Supervisor, config: S.Config, capacity: usize, w: *Worker, name: []const u8, events: ?*Events) !*Child {
    w.name = name;
    w.events = events;
    return (try sys.startChild(Worker, w, sup, config, .{ .name = name, .capacity = capacity })).ok;
}

const Shutdown = struct {
    waiter: core.Promise(Sys.Report).Waiter = .{ .task = .{ .run = done } },
    report: ?Sys.Report = null,
    fn begin(self: *Shutdown, sys: *Sys.System, timeout: ?f64) !void {
        self.report = try sys.shutdown(timeout, &self.waiter);
    }
    fn done(task: *core.Task) void {
        const w: *core.Promise(Sys.Report).Waiter = @fieldParentPtr("task", task);
        const self: *Shutdown = @fieldParentPtr("waiter", w);
        self.report = w.value;
    }
};

/// `Sys.shutdown` from the test fiber, run to completion.
fn shutdownNow(loop: *H.Loop, sys: *Sys.System) !Sys.Report {
    var s: Shutdown = .{};
    try s.begin(sys, null);
    loop.settle();
    while (s.report == null) if (!loop.tryAdvance()) return error.Stuck;
    return s.report.?;
}

fn get(loop: *H.Loop, r: A.Actor(Message).Ref) ?i64 {
    var slot: ?i64 = null;
    if (r.send(.{ .get = &slot }) != .ok) return null;
    loop.settle();
    return slot;
}

fn half(_: *anyopaque) f64 {
    return 0.5;
}
var dummy: u8 = 0;
const fixed_random: S.Random = .{ .context = &dummy, .call = half };

test "loop_actor system ordered shutdown" {
    var loop: H.Loop = undefined;
    loop.init();
    var events: Events = .{};
    const sys = try Sys.System.create(gpa, &loop.queue, &loop.scope, loop.clock(), .{});
    defer sys.destroy();
    const root = sys.rootSupervisor();
    const mid = (try sys.supervisor(null, "mid", null)).ok;
    const leaf = (try sys.supervisor(mid, "leaf", null)).ok;
    const other = (try sys.supervisor(null, "other", null)).ok;
    var ws: [6]Worker = @splat(.{});
    const children = [_]*Child{
        try start(sys, null, S.default_config, 8, &ws[0], "root-1", &events),
        try start(sys, null, S.default_config, 8, &ws[1], "root-2", &events),
        try start(sys, mid, S.default_config, 8, &ws[2], "mid-1", &events),
        try start(sys, leaf, S.default_config, 8, &ws[3], "leaf-1", &events),
        try start(sys, leaf, S.default_config, 8, &ws[4], "leaf-2", &events),
        try start(sys, other, S.default_config, 8, &ws[5], "other-1", &events),
    };
    try testing.expectEqualStrings("system", root.name);
    try testing.expectEqual(@as(usize, 6), sys.metrics().actor_count);
    const report = try shutdownNow(&loop, sys);
    try testing.expect(report.graceful);
    for (children) |c| try testing.expect(c.exitReason() != null);
    try testing.expectEqual(@as(usize, 6), events.n);
    for (events.reasons[0..events.n]) |r| try testing.expect(r == .normal);
    try testing.expect(events.before("leaf-1", "mid-1") and events.before("leaf-2", "mid-1"));
    try testing.expect(events.before("mid-1", "root-1") and events.before("mid-1", "root-2"));
    try testing.expect(events.before("other-1", "root-1") and events.before("other-1", "root-2"));
    // Siblings: newest first, so "other" (created last) before "mid".
    try testing.expect(events.before("other-1", "leaf-1"));
}

const OrderProbe = struct {
    mid: *S.Supervisor,
    log: [2][]const u8 = undefined,
    n: usize = 0,
};
var order_probe: ?*OrderProbe = null;

fn probeM(_: *Worker) void {
    const p = order_probe.?;
    p.log[p.n] = "child m stopped";
    p.n += 1;
}
fn probeR(_: *Worker) void {
    const p = order_probe.?;
    const ended = if (p.mid.outcome()) |o| o == .shut_down else false;
    p.log[p.n] = if (ended) "child r stopped (mid ended=true)" else "child r stopped (mid ended=false)";
    p.n += 1;
}

test "loop_actor system supervisors end after children" {
    var loop: H.Loop = undefined;
    loop.init();
    const sys = try Sys.System.create(gpa, &loop.queue, &loop.scope, loop.clock(), .{});
    defer sys.destroy();
    const mid = (try sys.supervisor(null, "mid", null)).ok;
    var probe: OrderProbe = .{ .mid = mid };
    order_probe = &probe;
    defer order_probe = null;
    var wm: Worker = .{ .on_stop_probe = probeM };
    var wr: Worker = .{ .on_stop_probe = probeR };
    _ = try start(sys, mid, S.default_config, 4, &wm, "m", null);
    _ = try start(sys, null, S.default_config, 4, &wr, "r", null);
    _ = try shutdownNow(&loop, sys);
    try testing.expectEqual(@as(usize, 2), probe.n);
    try testing.expectEqualStrings("child m stopped", probe.log[0]);
    try testing.expectEqualStrings("child r stopped (mid ended=true)", probe.log[1]);
}

test "loop_actor system metrics" {
    var loop: H.Loop = undefined;
    loop.init();
    const sys = try Sys.System.create(gpa, &loop.queue, &loop.scope, loop.clock(), .{ .random = fixed_random });
    defer sys.destroy();
    try testing.expectEqual(Sys.Metrics{}, sys.metrics());
    var config = S.default_config;
    config.restart = .permanent;
    config.strategy = .restart;
    config.backoff.jitter = 0;
    const nested = (try sys.supervisor(null, "nested", null)).ok;
    var ws: [3]Worker = @splat(.{});
    const worker = try start(sys, null, config, 8, &ws[0], "worker", null);
    const busy = try start(sys, nested, S.default_config, 2, &ws[1], "busy", null);
    const plain = try start(sys, null, S.default_config, 8, &ws[2], "plain", null);
    try testing.expectEqual(@as(usize, 3), sys.metrics().actor_count);
    // Mailbox depth and rejections: block busy, fill its mailbox, overflow.
    const rb = busy.ref();
    try testing.expect(rb.send(.block) == .ok);
    loop.settle();
    try testing.expect(rb.send(.incr) == .ok);
    try testing.expect(rb.send(.incr) == .ok);
    try testing.expectEqual(@as(usize, 2), sys.metrics().mailbox_depth);
    try testing.expectEqual(L.ActorRef.SendError.mailbox_full, rb.send(.incr).err);
    try testing.expectEqual(L.ActorRef.SendError.mailbox_full, rb.send(.incr).err);
    try testing.expectEqual(@as(u64, 2), sys.metrics().send_rejected_total);
    try testing.expectEqual(@as(u64, 0), sys.metrics().dead_letters_total);
    ws[1].open();
    loop.settle();
    try testing.expectEqual(@as(usize, 0), sys.metrics().mailbox_depth);
    // A failure and a restart.
    try testing.expect(worker.ref().send(.crash) == .ok);
    loop.settle();
    const m1 = sys.metrics();
    try testing.expect(m1.failure_total == 1 and m1.restart_total == 0 and m1.actor_count == 3);
    try testing.expect(loop.tryAdvance());
    try testing.expectEqual(@as(u64, 1), sys.metrics().restart_total);
    _ = worker.ref().send(.incr);
    try testing.expectEqual(@as(?i64, 1), get(&loop, worker.ref()));
    // Dead letters: sends to a stopped child.
    const rp = plain.ref();
    plain.stopChild(null);
    loop.settle();
    try testing.expect(plain.exitReason() != null);
    try testing.expectEqual(L.ActorRef.SendError.stopped, rp.send(.incr).err);
    try testing.expectEqual(L.ActorRef.SendError.stopped, rp.send(.incr).err);
    const m2 = sys.metrics();
    try testing.expectEqual(@as(u64, 2), m2.dead_letters_total);
    try testing.expectEqual(@as(usize, 2), sys.dead_letters.length());
    try testing.expectEqual(@as(usize, 2), m2.actor_count);
    try testing.expect(m2.failure_total == 1 and m2.restart_total == 1);
    const report = try shutdownNow(&loop, sys);
    try testing.expectEqual(Sys.Report{ .graceful = true, .cancelled = 0 }, report);
    const m3 = sys.metrics();
    try testing.expectEqual(@as(usize, 0), m3.actor_count);
    try testing.expect(m3.failure_total == 1 and m3.restart_total == 1);
    try testing.expectEqual(@as(u64, 2), m3.send_rejected_total);
    var buf: [160]u8 = undefined;
    try testing.expectEqualStrings("actors=0 mailbox_depth=0 restarts=1 failures=1 dead_letters=2 send_rejected=2", try std.fmt.bufPrint(&buf, "{f}", .{m3}));
}

test "loop_actor system deadline" {
    var loop: H.Loop = undefined;
    loop.init();
    const sys = try Sys.System.create(gpa, &loop.queue, &loop.scope, loop.clock(), .{ .shutdown_timeout = 2 });
    defer sys.destroy();
    var events: Events = .{};
    var ws: [2]Worker = @splat(.{});
    const stuck = try start(sys, null, S.default_config, 8, &ws[0], "stuck", &events);
    const fine = try start(sys, null, S.default_config, 8, &ws[1], "fine", &events);
    try testing.expect(stuck.ref().send(.block) == .ok);
    loop.settle();
    var s: Shutdown = .{};
    try s.begin(sys, null);
    loop.settle();
    try testing.expect(s.report == null);
    try testing.expect(fine.exitReason().?.isNormal("supervisor stopped"));
    try testing.expect(stuck.exitReason() == null);
    try testing.expect(loop.tryAdvance());
    try testing.expectEqual(@as(u64, 2_000_000_000), loop.mock.now_ns);
    try testing.expectEqual(Sys.Report{ .graceful = false, .cancelled = 1 }, s.report.?);
    try testing.expect(stuck.exitReason().? == .cancelled);
    try testing.expect(events.reasonOf("stuck").? == .cancelled);
    const m = sys.metrics();
    try testing.expect(m.failure_total == 0 and m.actor_count == 0);
    // Idempotent: a later call returns the same report at once.
    var again: Shutdown = .{};
    try again.begin(sys, null);
    try testing.expectEqual(Sys.Report{ .graceful = false, .cancelled = 1 }, again.report.?);
    // The caller's scope is untouched.
    try testing.expect(loop.scope.failure == null);
}

test "loop_actor system after shutdown" {
    var loop: H.Loop = undefined;
    loop.init();
    const sys = try Sys.System.create(gpa, &loop.queue, &loop.scope, loop.clock(), .{});
    defer sys.destroy();
    const key: Reg.Key(Message) = .init("svc", .init());
    var w: Worker = .{ .reg = &sys.registry, .key = key };
    const c = try start(sys, null, S.default_config, 4, &w, "svc", null);
    try testing.expect(sys.registry.mem(Message, key));
    try testing.expect(!sys.isShutDown());
    const report = try shutdownNow(&loop, sys);
    try testing.expect(report.graceful);
    try testing.expect(sys.isShutDown());
    try testing.expect(c.exitReason() != null);
    try testing.expectEqual(@as(usize, 0), sys.registry.length());
    var late: Worker = .{};
    try testing.expectEqual(S.StartError.supervisor_stopped, (try sys.startChild(Worker, &late, null, S.default_config, .{ .name = "late", .capacity = 4 })).err);
    try testing.expectEqual(S.StartError.supervisor_stopped, (try sys.supervisor(null, null, null)).err);
    try testing.expectEqual(report, try shutdownNow(&loop, sys));
}

const EscLog = struct {
    sup: [4][]const u8 = undefined,
    name: [4][]const u8 = undefined,
    n: usize = 0,
    fn call(ctx: *anyopaque, sup: []const u8, t: A.Termination) void {
        const self: *EscLog = @ptrCast(@alignCast(ctx));
        self.sup[self.n] = sup;
        self.name[self.n] = t.name;
        self.n += 1;
    }
};

test "loop_actor system escalation and errors" {
    var loop: H.Loop = undefined;
    loop.init();
    var esc: EscLog = .{};
    const sys = try Sys.System.create(gpa, &loop.queue, &loop.scope, loop.clock(), .{ .max_supervisors = 1, .on_escalate = .{ .context = &esc, .call = EscLog.call } });
    defer sys.destroy();
    const group = (try sys.supervisor(null, "group", null)).ok;
    try testing.expectEqual(S.StartError.too_many_children, (try sys.supervisor(null, null, null)).err);
    var config = S.default_config;
    config.strategy = .escalate;
    var ws: [4]Worker = @splat(.{});
    const bad = try start(sys, group, config, 8, &ws[0], "bad", null);
    const sibling = try start(sys, group, S.default_config, 8, &ws[1], "sibling", null);
    const root_child = try start(sys, null, S.default_config, 8, &ws[2], "root-child", null);
    _ = bad.ref().send(.crash);
    loop.settle();
    try testing.expectEqual(@as(usize, 1), esc.n);
    try testing.expectEqualStrings("group", esc.sup[0]);
    try testing.expectEqualStrings("bad", esc.name[0]);
    try testing.expect(group.outcome().? == .escalated);
    try testing.expect(sibling.exitReason() != null);
    try testing.expect(root_child.exitReason() == null);
    try testing.expectEqual(@as(u64, 1), sys.metrics().failure_total);
    try testing.expectEqual(S.StartError.supervisor_stopped, (try sys.startChild(Worker, &ws[3], group, S.default_config, .{ .name = "x", .capacity = 1 })).err);
    const foreign = try S.Supervisor.create(gpa, &loop.queue, &loop.scope, loop.clock(), .{});
    defer foreign.destroy();
    try testing.expectError(error.InvalidArgument, sys.startChild(Worker, &ws[3], foreign, S.default_config, .{ .name = "x", .capacity = 1 }));
    foreign.stop();
    var s: Shutdown = .{};
    try testing.expectError(error.InvalidArgument, s.begin(sys, 0));
    try testing.expect((try shutdownNow(&loop, sys)).graceful);
    const bads = [_]Sys.CreateOptions{
        .{ .max_children = 0 },
        .{ .max_supervisors = 0 },
        .{ .registry_capacity = 0 },
        .{ .dead_letter_capacity = 0 },
        .{ .shutdown_timeout = std.math.nan(f64) },
    };
    for (bads) |o| try testing.expectError(error.InvalidArgument, Sys.System.create(gpa, &loop.queue, &loop.scope, loop.clock(), o));
}

test "loop_actor system parent scope failure cancels the tree" {
    // test_run_reraises: without `run`, the equivalent is the caller's
    // switch failing; every actor terminates before shutdown reports.
    var loop: H.Loop = undefined;
    loop.init();
    const sys = try Sys.System.create(gpa, &loop.queue, &loop.scope, loop.clock(), .{});
    defer sys.destroy();
    var w: Worker = .{};
    const c = try start(sys, null, S.default_config, 8, &w, "c", null);
    loop.scope.fail(error.Boom);
    loop.settle();
    try testing.expect(c.exitReason().? == .cancelled);
    const report = try shutdownNow(&loop, sys);
    try testing.expect(report.graceful);
}
