//! Port of test/eio_actor/ask_test.ml (ADR-0004 §10) on the mock clock.

const std = @import("std");
const testing = std.testing;
const core = @import("../../async/async_core.zig");
const L = @import("../../loop_actor.zig");
const H = @import("harness.zig");
const A = L.Actor;
const B = L.Behavior;
const S = L.Supervisor;
const Ask = L.Ask;
const gpa = testing.allocator;

const RT = Ask.ReplyTo(i64);
const Message = union(enum) {
    get: RT,
    fail: RT,
    /// Keep the handle; answer later on `release`.
    hold: RT,
    /// Reply (late) to every held handle, twice, then with an error.
    release: i64,
    block,
    incr,
    crash,
};
const AskState = struct { n: i64 = 0, held: [8]RT = undefined, n_held: usize = 0 };
const Ctx = A.Actor(Message).Ctx;

const Asked = struct {
    pub const Msg = Message;
    pub const State = AskState;
    pub const Eff = void;
    cids: std.ArrayList(u64) = .empty,
    gen_factor: i64 = 0,
    ctx: ?*Ctx = null,
    buf: [1]void = .{{}},

    pub fn init(self: *Asked, ctx: *Ctx, out: *AskState) anyerror!A.Completion {
        self.ctx = ctx;
        out.* = .{ .n = @as(i64, @intCast(ctx.generation())) * self.gen_factor };
        return .done;
    }
    pub fn handle(self: *Asked, st0: AskState, m: Message) anyerror!B.Transition(AskState, void) {
        var st = st0;
        switch (m) {
            .get => |rt| {
                try self.cids.append(gpa, rt.correlation_id);
                rt.reply(st.n);
            },
            .fail => |rt| rt.replyError(error.Boom),
            .hold => |rt| {
                st.held[st.n_held] = rt;
                st.n_held += 1;
            },
            .release => |v| {
                for (st.held[0..st.n_held]) |rt| {
                    rt.reply(v);
                    rt.reply(v + 1);
                    rt.replyError(error.Boom);
                }
                st.n_held = 0;
            },
            .block => return .{ .continue_with = .{ .state = st, .effects = &self.buf } },
            .incr => st.n += 1,
            .crash => return error.Boom,
        }
        return .{ .@"continue" = st };
    }
    pub fn onEffect(_: *Asked, _: *Ctx, _: void) anyerror!A.Completion {
        return .pending;
    }
    fn open(self: *Asked) void {
        self.ctx.?.complete({});
    }
};

const Result = Ask.AskResult(i64);

/// An asking fiber (`ask_async`): the result lands in `result`.
const Asker = struct {
    call: Ask.Call(i64) = .{},
    done: core.Task = .{ .run = onDone },
    result: ?Result = null,

    fn start(self: *Asker, loop: *H.Loop, timeout: f64, r: A.Actor(Message).Ref, comptime kind: std.meta.Tag(Message)) !void {
        self.call.done = &self.done;
        const rt = switch (self.call.begin(Message, r)) {
            .ok => |rt| rt,
            .err => |e| {
                self.result = .{ .err = e };
                return;
            },
        };
        const msg = @unionInit(Message, @tagName(kind), rt);
        if (try self.call.send(Message, loop.clock(), &loop.queue, timeout, r, msg)) |res| self.result = res;
    }
    fn onDone(task: *core.Task) void {
        const self: *Asker = @fieldParentPtr("done", task);
        self.result = self.call.result;
    }
};

/// `Ask.ask` from the test fiber: starts, settles, returns the result.
fn ask(loop: *H.Loop, r: A.Actor(Message).Ref, comptime kind: std.meta.Tag(Message)) !Result {
    var a: Asker = .{};
    try a.start(loop, 1.0, r, kind);
    loop.settle();
    return a.result.?;
}

fn isError(e: Ask.AskError, r: ?Result) bool {
    const res = r orelse return false;
    return res == .err and std.meta.eql(res.err, e);
}

fn spawn(loop: *H.Loop, impl: *Asked, capacity: usize, max_pending: usize) !*A.Actor(Message) {
    return A.spawn(Asked, gpa, &loop.queue, &loop.scope, impl, .{ .name = "asked", .capacity = capacity, .max_pending_asks = max_pending });
}

test "loop_actor ask success" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Asked = .{};
    defer impl.cids.deinit(gpa);
    const a = try spawn(&loop, &impl, 8, A.default_max_pending_asks);
    defer a.destroy();
    const r = a.ref();
    try testing.expectEqual(@as(i64, 0), (try ask(&loop, r, .get)).ok);
    _ = r.send(.incr);
    _ = r.send(.incr);
    try testing.expectEqual(@as(i64, 2), (try ask(&loop, r, .get)).ok);
    try testing.expect(near(loop.seconds(), 0));
    try testing.expectEqual(@as(usize, 0), r.pendingCount());
    try testing.expectEqual(@as(usize, 2), impl.cids.items.len);
    try testing.expect(impl.cids.items[0] != impl.cids.items[1]);
    const f = try ask(&loop, r, .fail);
    try testing.expectEqual(error.Boom, f.err.reply_error);
    try testing.expectEqual(@as(usize, 0), r.pendingCount());
    a.stop(null);
    loop.settle();
}

fn near(a: f64, b: f64) bool {
    return @abs(a - b) < 1e-9;
}

test "loop_actor ask timeout and late reply" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Asked = .{};
    defer impl.cids.deinit(gpa);
    const a = try spawn(&loop, &impl, 8, A.default_max_pending_asks);
    defer a.destroy();
    const r = a.ref();
    var p: Asker = .{};
    try p.start(&loop, 2.5, r, .hold);
    loop.settle();
    try testing.expectEqual(@as(usize, 1), r.pendingCount());
    try testing.expect(p.result == null);
    try testing.expect(loop.tryAdvance());
    try testing.expect(isError(.timeout, p.result));
    try testing.expect(near(loop.seconds(), 2.5));
    try testing.expectEqual(@as(usize, 0), r.pendingCount());
    // Late and duplicate replies are discarded.
    try testing.expect(r.send(.{ .release = 7 }) == .ok);
    loop.settle();
    try testing.expect(a.lifecycle == .running);
    try testing.expectEqual(@as(i64, 0), (try ask(&loop, r, .get)).ok);
    try testing.expectEqual(@as(usize, 0), r.pendingCount());
    a.stop(null);
    loop.settle();
    try testing.expect(a.exitReason().?.isNormal("stopped"));
}

test "loop_actor ask caller cancellation" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Asked = .{};
    defer impl.cids.deinit(gpa);
    const a = try spawn(&loop, &impl, 8, A.default_max_pending_asks);
    defer a.destroy();
    const r = a.ref();
    var p: Asker = .{};
    try p.start(&loop, 10, r, .hold);
    loop.settle();
    try testing.expectEqual(@as(usize, 1), r.pendingCount());
    p.call.cancel(); // Fiber.first: the other branch won
    try testing.expectEqual(@as(usize, 0), r.pendingCount());
    _ = r.send(.{ .release = 1 });
    loop.settle();
    try testing.expect(a.lifecycle == .running);
    try testing.expect(p.result == null);
    a.stop(null);
    loop.settle();
}

test "loop_actor ask termination fails pending" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Asked = .{};
    defer impl.cids.deinit(gpa);
    const a = try spawn(&loop, &impl, 8, A.default_max_pending_asks);
    defer a.destroy();
    const r = a.ref();
    var p1: Asker = .{};
    var p2: Asker = .{};
    try p1.start(&loop, 1, r, .hold);
    try p2.start(&loop, 1, r, .hold);
    loop.settle();
    try testing.expectEqual(@as(usize, 2), r.pendingCount());
    a.stop(null);
    loop.settle();
    try testing.expect(isError(.stopped, p1.result) and isError(.stopped, p2.result));
    try testing.expect(near(loop.seconds(), 0));
    try testing.expectEqual(@as(usize, 0), r.pendingCount());
    try testing.expect(isError(.stopped, try ask(&loop, r, .get)));

    // Failure: a request queued behind the failing message fails too.
    var bimpl: Asked = .{};
    defer bimpl.cids.deinit(gpa);
    const b = try spawn(&loop, &bimpl, 8, A.default_max_pending_asks);
    defer b.destroy();
    const rb = b.ref();
    _ = rb.send(.block);
    var held: Asker = .{};
    try held.start(&loop, 1, rb, .hold);
    _ = rb.send(.crash);
    var queued: Asker = .{};
    try queued.start(&loop, 1, rb, .get);
    loop.settle();
    try testing.expectEqual(@as(usize, 2), rb.pendingCount());
    bimpl.open();
    loop.settle();
    try testing.expect(isError(.stopped, held.result) and isError(.stopped, queued.result));
    try testing.expectEqual(error.Boom, b.exitReason().?.crashed);
    try testing.expect(near(loop.seconds(), 0));
}

fn half(_: *anyopaque) f64 {
    return 0.5;
}
var dummy: u8 = 0;

test "loop_actor ask restart fails pending" {
    var loop: H.Loop = undefined;
    loop.init();
    const sup = try S.Supervisor.create(gpa, &loop.queue, &loop.scope, loop.clock(), .{ .random = .{ .context = &dummy, .call = half } });
    defer sup.destroy();
    var config = S.default_config;
    config.strategy = .restart;
    config.backoff.jitter = 0;
    var impl: Asked = .{ .gen_factor = 100 };
    defer impl.cids.deinit(gpa);
    const c = (try sup.startChild(Asked, &impl, config, .{ .name = "asked", .capacity = 8 })).ok;
    const r1 = c.ref();
    var p: Asker = .{};
    try p.start(&loop, 1, r1, .hold);
    loop.settle();
    try testing.expectEqual(@as(usize, 1), r1.pendingCount());
    _ = r1.send(.crash);
    loop.settle();
    try testing.expect(isError(.stopped, p.result));
    try testing.expectEqual(@as(usize, 0), r1.pendingCount());
    try testing.expect(loop.tryAdvance());
    const r2 = c.ref();
    try testing.expectEqual(@as(u64, 2), r2.generation);
    try testing.expect(isError(.stopped, try ask(&loop, r1, .get)));
    try testing.expectEqual(@as(i64, 200), (try ask(&loop, r2, .get)).ok);
    sup.stop();
    loop.settle();
    try testing.expect(sup.outcome() != null);
}

test "loop_actor ask mailbox full and bound" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Asked = .{};
    defer impl.cids.deinit(gpa);
    const a = try spawn(&loop, &impl, 1, A.default_max_pending_asks);
    defer a.destroy();
    const r = a.ref();
    _ = r.send(.block);
    loop.settle();
    _ = r.send(.incr);
    try testing.expect(isError(.mailbox_full, try ask(&loop, r, .get)));
    try testing.expectEqual(@as(usize, 0), r.pendingCount());
    impl.open();
    loop.settle();
    a.stop(null);
    loop.settle();

    var bimpl: Asked = .{};
    defer bimpl.cids.deinit(gpa);
    const b = try spawn(&loop, &bimpl, 8, 2);
    defer b.destroy();
    const rb = b.ref();
    var p1: Asker = .{};
    var p2: Asker = .{};
    try p1.start(&loop, 1, rb, .hold);
    try p2.start(&loop, 1, rb, .hold);
    loop.settle();
    var third: Ask.Call(i64) = .{};
    try testing.expect(isError(.too_many_pending, switch (third.begin(Message, rb)) {
        .ok => null, // the request would be built and sent here
        .err => |e| .{ .err = e },
    }));
    try testing.expectEqual(@as(usize, 2), rb.pendingCount());
    try testing.expect(loop.tryAdvance());
    try testing.expect(isError(.timeout, p1.result) and isError(.timeout, p2.result));
    try testing.expectEqual(@as(i64, 0), (try ask(&loop, rb, .get)).ok);
    b.stop(null);
    loop.settle();
}

test "loop_actor ask validation" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Asked = .{};
    defer impl.cids.deinit(gpa);
    const a = try spawn(&loop, &impl, 8, A.default_max_pending_asks);
    defer a.destroy();
    const r = a.ref();
    for ([_]f64{ 0, -1, std.math.nan(f64), std.math.inf(f64) }) |timeout| {
        var call: Ask.Call(i64) = .{};
        const rt = call.begin(Message, r).ok;
        try testing.expectError(error.InvalidArgument, call.send(Message, loop.clock(), &loop.queue, timeout, r, .{ .get = rt }));
    }
    try testing.expectEqual(@as(usize, 0), r.pendingCount());
    var zimpl: Asked = .{};
    try testing.expectError(error.InvalidArgument, spawn(&loop, &zimpl, 8, 0));
    // Building the request failed (`make` raised): abandon leaves nothing.
    var call: Ask.Call(i64) = .{};
    _ = call.begin(Message, r).ok;
    call.abandon();
    try testing.expectEqual(@as(usize, 0), r.pendingCount());
    a.stop(null);
    loop.settle();
}
