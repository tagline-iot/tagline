//! Port of lib/eio_actor/ask.ml: request/reply (ADR-0004 §10).
//!
//! `Call(Reply)` is one ask, owned by the caller (OCaml: the asking fiber).
//! `begin` registers it as pending with the incarnation behind a reference
//! and returns the `ReplyTo` handle to put in the request; `send` sends the
//! request and starts the timeout on the monotonic clock. The result is
//! stored in `call.result` and `call.done` is posted (never run inline).
//!
//! Late and duplicate replies are discarded: a reply finds its call through
//! the recipient's slot and the call's correlation id, never through a
//! pointer held by the replier, so replying after the ask ended (reply,
//! timeout, termination, caller cancellation) is always safe. Only the first
//! reply counts. When the incarnation terminates, every pending ask fails
//! with `stopped` at once. Each incarnation accepts at most
//! `max_pending_asks` pending asks.

const std = @import("std");
const core = @import("uv").async_core;
const actor_ref = @import("actor_ref.zig");
const context_mod = @import("context.zig");
const log = @import("log.zig");

pub const AskError = union(enum) {
    timeout,
    stopped,
    mailbox_full,
    too_many_pending,
    /// The actor answered with `replyError`.
    reply_error: anyerror,

    /// `pp_ask_error`.
    pub fn format(self: AskError, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .timeout => try w.writeAll("timeout"),
            .stopped => try w.writeAll("stopped"),
            .mailbox_full => try w.writeAll("mailbox full"),
            .too_many_pending => try w.writeAll("too many pending asks"),
            .reply_error => |e| try w.print("reply error ({s})", .{@errorName(e)}),
        }
    }
};

pub fn AskResult(comptime Reply: type) type {
    return union(enum) { ok: Reply, err: AskError };
}

/// The handle through which the actor answers one request. A plain value.
pub fn ReplyTo(comptime Reply: type) type {
    return struct {
        const Self = @This();
        slot: *anyopaque,
        lookup: *const fn (*anyopaque, u64) ?*actor_ref.Pending,
        generation: u64,
        correlation_id: u64,

        fn deliver(self: Self, res: AskResult(Reply)) void {
            if (self.lookup(self.slot, self.generation)) |p| if (p.find(self.correlation_id)) |entry| {
                const call: *Call(Reply) = @fieldParentPtr("entry", entry);
                call.complete(res);
                return;
            };
            log.debug("late_reply_discarded", .{ .correlation_id = self.correlation_id });
        }

        /// Answers the request; discarded if the caller no longer waits or
        /// it was already answered. Never blocks or yields.
        pub fn reply(self: Self, v: Reply) void {
            self.deliver(.{ .ok = v });
        }

        pub fn replyError(self: Self, e: anyerror) void {
            self.deliver(.{ .err = .{ .reply_error = e } });
        }

        pub fn replyResult(self: Self, r: anyerror!Reply) void {
            if (r) |v| self.reply(v) else |e| self.replyError(e);
        }
    };
}

pub fn Call(comptime Reply: type) type {
    return struct {
        const Self = @This();
        pub const Result = AskResult(Reply);

        entry: actor_ref.PendingEntry = .{ .fail = onFail },
        pending: ?*actor_ref.Pending = null,
        timer: core.Clock.Timer = .{ .task = .{ .run = onTimeout } },
        clock: ?core.Clock = null,
        queue: ?*core.RunQueue = null,
        result: ?Result = null,
        /// Posted once the result is set.
        done: ?*core.Task = null,

        fn finishWith(self: *Self, res: Result) void {
            if (self.result != null) return;
            self.result = res;
            if (self.pending) |p| p.unregister(&self.entry);
            self.pending = null;
            if (self.clock) |c| c.cancel(&self.timer);
            if (self.done) |t| self.queue.?.post(t);
        }

        fn complete(self: *Self, res: Result) void {
            self.finishWith(res);
        }

        fn onFail(entry: *actor_ref.PendingEntry) void {
            const self: *Self = @fieldParentPtr("entry", entry);
            self.pending = null; // already unregistered by the table
            self.finishWith(.{ .err = .stopped });
        }

        fn onTimeout(task: *core.Task) void {
            const timer: *core.Clock.Timer = @fieldParentPtr("task", task);
            const self: *Self = @fieldParentPtr("timer", timer);
            self.finishWith(.{ .err = .timeout });
        }

        pub const Begin = union(enum) { ok: ReplyTo(Reply), err: AskError };

        /// Registers a pending ask with `r`'s incarnation. On `.ok`, build
        /// the request around the handle and call `send` (or `abandon` if
        /// building it failed: OCaml's `make` raising).
        pub fn begin(self: *Self, comptime Msg: type, r: actor_ref.Ref(Msg)) Begin {
            self.* = .{ .done = self.done };
            const p = r.pending() orelse return .{ .err = .stopped };
            p.register(&self.entry) catch |e| return .{ .err = switch (e) {
                error.Closed => .stopped,
                error.Full => .too_many_pending,
            } };
            self.pending = p;
            return .{ .ok = .{ .slot = r.slot, .lookup = actor_ref.Slot(Msg).pendingFor, .generation = r.generation, .correlation_id = self.entry.correlation_id } };
        }

        /// Unregisters an ask whose request was never sent.
        pub fn abandon(self: *Self) void {
            if (self.pending) |p| p.unregister(&self.entry);
            self.pending = null;
        }

        /// Sends `msg` with `Actor_ref.send` (never blocking) and waits at
        /// most `timeout` seconds on `clock`. Returns the result at once
        /// when the send failed, else null: `done` is posted when
        /// `self.result` is set. `error.InvalidArgument` if `timeout` is not
        /// finite and positive (nothing is sent; the ask is abandoned).
        pub fn send(self: *Self, comptime Msg: type, clock: core.Clock, queue: *core.RunQueue, timeout: f64, r: actor_ref.Ref(Msg), msg: Msg) error{InvalidArgument}!?Result {
            if (!(std.math.isFinite(timeout) and timeout > 0)) {
                self.abandon();
                return error.InvalidArgument;
            }
            r.send(msg) catch |e| {
                self.abandon();
                return .{ .err = switch (e) {
                    error.Stopped => .stopped,
                    error.MailboxFull => .mailbox_full,
                } };
            };
            // A reply may already have arrived (the send runs nothing
            // inline, so it cannot); arm the timeout race.
            self.queue = queue;
            if (self.result) |res| return res;
            self.clock = clock;
            clock.sleep(&self.timer, context_mod.toNs(timeout));
            return null;
        }

        /// Cancellation of the asking fiber: the ask ends, a later reply is
        /// discarded and nothing is posted.
        pub fn cancel(self: *Self) void {
            if (self.done) |t| if (self.queue) |q| q.withdraw(t);
            const done = self.done;
            self.done = null;
            self.finishWith(.{ .err = .timeout });
            self.done = done;
        }
    };
}

/// `pending_count`: pending asks of the reference's incarnation; 0 for a
/// stale reference or a terminated incarnation.
pub fn pendingCount(comptime Msg: type, r: actor_ref.Ref(Msg)) usize {
    return r.pendingCount();
}

// PORT STATUS
// source: lib/eio_actor/ask.ml
// status: complete
// deviations: the asking fiber → a caller-owned `Call(Reply)` with a posted
//   `done` task; `ask ~clock ~timeout r make` → `begin` + `send` (+
//   `abandon` when building the request fails); replies are matched by
//   (slot, generation, correlation id) so late replies never touch freed
//   memory; exceptions → `anyerror`.

// Port of test/eio_actor/ask_test.ml (ADR-0004 §10) on the mock clock.
const testing = std.testing;
const L = @import("../actor.zig");
const H = @import("test/harness.zig");
const A = L.Actor;
const B = L.Behavior;
const S = L.Supervisor;
const Ask = L.Ask;
const gpa = testing.allocator;
const RT = Ask.ReplyTo(i64);
const AskState = struct { n: i64 = 0, held: [8]RT = undefined, n_held: usize = 0 };
const Ctx = A.Actor(Message).Ctx;
const test_Result = Ask.AskResult(i64);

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

/// An asking fiber (`ask_async`): the result lands in `result`.
const Asker = struct {
    call: Ask.Call(i64) = .{},
    done: core.Task = .{ .run = onDone },
    result: ?test_Result = null,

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
fn ask(loop: *H.Loop, r: A.Actor(Message).Ref, comptime kind: std.meta.Tag(Message)) !test_Result {
    var a: Asker = .{};
    try a.start(loop, 1.0, r, kind);
    loop.settle();
    return a.result.?;
}

fn isError(e: Ask.AskError, r: ?test_Result) bool {
    const res = r orelse return false;
    return res == .err and std.meta.eql(res.err, e);
}

fn spawn(loop: *H.Loop, impl: *Asked, capacity: usize, max_pending: usize) !*A.Actor(Message) {
    return A.spawn(Asked, gpa, &loop.queue, &loop.scope, impl, .{ .name = "asked", .capacity = capacity, .max_pending_asks = max_pending });
}

test "actor ask success" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Asked = .{};
    defer impl.cids.deinit(gpa);
    const a = try spawn(&loop, &impl, 8, A.default_max_pending_asks);
    defer a.destroy();
    const r = a.ref();
    try testing.expectEqual(@as(i64, 0), (try ask(&loop, r, .get)).ok);
    r.send(.incr) catch {};
    r.send(.incr) catch {};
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

test "actor ask timeout and late reply" {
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
    try r.send(.{ .release = 7 });
    loop.settle();
    try testing.expect(a.lifecycle == .running);
    try testing.expectEqual(@as(i64, 0), (try ask(&loop, r, .get)).ok);
    try testing.expectEqual(@as(usize, 0), r.pendingCount());
    a.stop(null);
    loop.settle();
    try testing.expect(a.exitReason().?.isNormal("stopped"));
}

test "actor ask caller cancellation" {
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
    r.send(.{ .release = 1 }) catch {};
    loop.settle();
    try testing.expect(a.lifecycle == .running);
    try testing.expect(p.result == null);
    a.stop(null);
    loop.settle();
}

test "actor ask termination fails pending" {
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
    rb.send(.block) catch {};
    var held: Asker = .{};
    try held.start(&loop, 1, rb, .hold);
    rb.send(.crash) catch {};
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

test "actor ask restart fails pending" {
    var loop: H.Loop = undefined;
    loop.init();
    const sup = try S.Supervisor.create(gpa, &loop.queue, &loop.scope, loop.clock(), .{ .random = .{ .context = &dummy, .call = half } });
    defer sup.destroy();
    var config = S.default_config;
    config.strategy = .restart;
    config.backoff.jitter = 0;
    var impl: Asked = .{ .gen_factor = 100 };
    defer impl.cids.deinit(gpa);
    const c = try sup.startChild(Asked, &impl, config, .{ .name = "asked", .capacity = 8 });
    const r1 = c.ref();
    var p: Asker = .{};
    try p.start(&loop, 1, r1, .hold);
    loop.settle();
    try testing.expectEqual(@as(usize, 1), r1.pendingCount());
    r1.send(.crash) catch {};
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

test "actor ask mailbox full and bound" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Asked = .{};
    defer impl.cids.deinit(gpa);
    const a = try spawn(&loop, &impl, 1, A.default_max_pending_asks);
    defer a.destroy();
    const r = a.ref();
    r.send(.block) catch {};
    loop.settle();
    r.send(.incr) catch {};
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

test "actor ask validation" {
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
