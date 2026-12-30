//! Port of test/eio_actor/monitor_test.ml: `watch` and dead letters.

const std = @import("std");
const testing = std.testing;
const L = @import("../../actor.zig");
const H = @import("harness.zig");
const A = L.Actor;
const B = L.Behavior;
const D = L.DeadLetters;
const gpa = testing.allocator;

const Message = union(enum) { work: i64, crash, block };

/// `handle` with `Block p -> Promise.await p` as a pending effect opened by
/// the test.
const Impl = struct {
    pub const Msg = Message;
    pub const State = void;
    pub const Eff = void;
    with_describe: bool = true,
    ctx: ?*A.Actor(Message).Ctx = null,
    blocked: bool = false,
    buf: [1]void = .{{}},

    pub fn init(self: *Impl, ctx: *A.Actor(Message).Ctx, _: *void) anyerror!A.Completion {
        self.ctx = ctx;
        return .done;
    }
    pub fn handle(self: *Impl, _: void, m: Message) anyerror!B.Transition(void, void) {
        return switch (m) {
            .work => .{ .@"continue" = {} },
            .crash => error.Boom,
            .block => .{ .continue_with = .{ .state = {}, .effects = &self.buf } },
        };
    }
    pub fn onEffect(self: *Impl, _: *A.Actor(Message).Ctx, _: void) anyerror!A.Completion {
        self.blocked = true;
        return .pending;
    }
    pub fn describe(self: *Impl, m: *const Message, buf: []u8) anyerror![]const u8 {
        if (!self.with_describe) return error.NoDescribe;
        return switch (m.*) {
            .work => |n| std.fmt.bufPrint(buf, "work {d}", .{n}),
            .crash => "crash",
            .block => "block",
        };
    }
    fn open(self: *Impl) void {
        if (!self.blocked) return;
        self.blocked = false;
        self.ctx.?.complete({});
    }
};

/// An Impl without `describe` (OCaml `~describe:None`).
const Opaque = struct {
    pub const Msg = Message;
    pub const State = void;
    pub fn init(_: *Opaque, _: *A.Actor(Message).Ctx, _: *void) anyerror!A.Completion {
        return .done;
    }
    pub fn handle(_: *Opaque, _: void, _: Message) anyerror!B.Transition(void, void) {
        return .{ .@"continue" = {} };
    }
};

const Opts = struct {
    dead_letters: ?*D = null,
    shutdown: L.Mailbox.Shutdown = .drain,
    overflow: L.Mailbox.Overflow = .reject,
    capacity: usize = 4,
    max_watchers: usize = A.default_max_watchers,
};

fn spawn(loop: *H.Loop, impl: anytype, name: []const u8, o: Opts) !*A.Actor(Message) {
    return A.spawn(@TypeOf(impl.*), gpa, &loop.queue, &loop.scope, impl, .{
        .name = name,
        .capacity = o.capacity,
        .overflow = o.overflow,
        .shutdown = o.shutdown,
        .dead_letters = o.dead_letters,
        .max_watchers = o.max_watchers,
    });
}

const Recorder = struct {
    watcher: A.Watcher = .{ .notify = notify },
    seen: std.ArrayList(A.Termination) = .empty,
    order: *std.ArrayList(u8),
    tag: u8,
    fn notify(w: *A.Watcher, n: A.Termination) void {
        const self: *Recorder = @fieldParentPtr("watcher", w);
        self.seen.append(gpa, n) catch unreachable;
        self.order.append(gpa, self.tag) catch unreachable;
    }
};

test "actor monitor watch once" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Impl = .{};
    const a = try spawn(&loop, &impl, "w", .{});
    defer a.destroy();
    var order: std.ArrayList(u8) = .empty;
    defer order.deinit(gpa);
    var w1: Recorder = .{ .order = &order, .tag = 1 };
    defer w1.seen.deinit(gpa);
    var w2: Recorder = .{ .order = &order, .tag = 2 };
    defer w2.seen.deinit(gpa);
    var removed: Recorder = .{ .order = &order, .tag = 9 };
    defer removed.seen.deinit(gpa);
    try a.watch(&w1.watcher);
    try a.watch(&w2.watcher);
    try a.watch(&removed.watcher);
    removed.watcher.unwatch();
    a.stop("bye");
    a.stop(null);
    loop.settle();
    try testing.expectEqual(@as(usize, 1), w1.seen.items.len);
    const n = w1.seen.items[0];
    try testing.expect(n.reason.isNormal("bye") and n.generation == 1);
    try testing.expectEqualStrings("w", n.name);
    try testing.expectEqualStrings(a.id, n.id);
    try testing.expectEqualSlices(u8, &.{ 1, 2 }, order.items);
    try testing.expectEqual(@as(usize, 0), removed.seen.items.len);
    var late: Recorder = .{ .order = &order, .tag = 3 };
    defer late.seen.deinit(gpa);
    try a.watch(&late.watcher);
    try testing.expectEqual(@as(usize, 1), late.seen.items.len);
}

const TermWatcher = struct {
    pub const Msg = A.Termination;
    pub const State = void;
    got: std.ArrayList(A.ExitReason) = .empty,
    pub fn init(_: *TermWatcher, _: *A.Actor(A.Termination).Ctx, _: *void) anyerror!A.Completion {
        return .done;
    }
    pub fn handle(self: *TermWatcher, _: void, n: A.Termination) anyerror!B.Transition(void, void) {
        try self.got.append(gpa, n.reason);
        return .{ .@"continue" = {} };
    }
};

fn identity(n: A.Termination) A.Termination {
    return n;
}

test "actor monitor watch failure and ref" {
    var loop: H.Loop = undefined;
    loop.init();
    var wimpl: TermWatcher = .{};
    defer wimpl.got.deinit(gpa);
    const watcher = try A.spawn(TermWatcher, gpa, &loop.queue, &loop.scope, &wimpl, .{ .name = "watcher", .capacity = 4 });
    defer watcher.destroy();
    var impl: Impl = .{};
    const a = try spawn(&loop, &impl, "crashy", .{});
    defer a.destroy();
    var rw: A.RefWatcher(A.Termination) = .{ .target = watcher.ref(), .make = identity };
    try a.watch(&rw.watcher);
    try a.ref().send(.crash);
    loop.settle();
    try testing.expectEqual(@as(usize, 1), wimpl.got.items.len);
    try testing.expectEqual(error.Boom, wimpl.got.items[0].crashed);

    var bimpl: Impl = .{};
    const bounded = try spawn(&loop, &bimpl, "bounded", .{ .max_watchers = 1 });
    defer bounded.destroy();
    var order: std.ArrayList(u8) = .empty;
    defer order.deinit(gpa);
    var x: Recorder = .{ .order = &order, .tag = 1 };
    defer x.seen.deinit(gpa);
    var y: Recorder = .{ .order = &order, .tag = 2 };
    defer y.seen.deinit(gpa);
    try bounded.watch(&x.watcher);
    try testing.expectError(error.TooManyWatchers, bounded.watch(&y.watcher));
    var zimpl: Impl = .{};
    try testing.expectError(error.InvalidArgument, spawn(&loop, &zimpl, "x", .{ .max_watchers = 0 }));
    bounded.stop(null);
    watcher.stop(null);
    loop.settle();
}

test "actor monitor watch cancelled" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Impl = .{};
    const a = try spawn(&loop, &impl, "victim", .{});
    defer a.destroy();
    var order: std.ArrayList(u8) = .empty;
    defer order.deinit(gpa);
    var w: Recorder = .{ .order = &order, .tag = 1 };
    defer w.seen.deinit(gpa);
    try a.watch(&w.watcher);
    loop.settle();
    loop.scope.fail(error.StopTest);
    loop.settle();
    try testing.expectEqual(@as(usize, 1), w.seen.items.len);
    try testing.expect(w.seen.items[0].reason == .cancelled);
}

test "actor monitor dead letter ring" {
    try testing.expectError(error.InvalidArgument, D.init(gpa, 0));
    var d = try D.init(gpa, 3);
    defer d.deinit(gpa);
    for (1..6) |i| {
        var buf: [4]u8 = undefined;
        d.record(.init(try std.fmt.bufPrint(&buf, "{d}", .{i}), 1, .discarded, null));
    }
    try testing.expectEqualStrings("3", d.get(0).recipient());
    try testing.expectEqualStrings("4", d.get(1).recipient());
    try testing.expectEqualStrings("5", d.get(2).recipient());
    try testing.expect(d.length() == 3 and d.total() == 5 and d.overwritten() == 2 and d.capacity() == 3);
    d.clear();
    try testing.expect(d.length() == 0 and d.total() == 5);
    d.record(.init("6", 1, .discarded, null));
    try testing.expectEqual(@as(usize, 1), d.length());
}

fn expectCauses(d: *const D, expected: []const struct { D.Cause, ?[]const u8 }) !void {
    try testing.expectEqual(expected.len, d.length());
    for (expected, 0..) |e, i| {
        const got = d.get(i);
        try testing.expectEqual(e[0], got.cause);
        if (e[1]) |m| try testing.expectEqualStrings(m, got.message().?) else try testing.expect(got.message() == null);
    }
}

test "actor monitor discarded and stopped" {
    var loop: H.Loop = undefined;
    loop.init();
    var dl = try D.init(gpa, 16);
    defer dl.deinit(gpa);
    var impl: Impl = .{};
    const a = try spawn(&loop, &impl, "discard", .{ .dead_letters = &dl, .shutdown = .discard });
    defer a.destroy();
    const r = a.ref();
    try r.send(.block);
    loop.settle();
    try r.send(.{ .work = 1 });
    try r.send(.{ .work = 2 });
    a.stop(null);
    try expectCauses(&dl, &.{ .{ .discarded, "work 1" }, .{ .discarded, "work 2" } });
    try testing.expectError(error.Stopped, r.send(.{ .work = 3 }));
    impl.open();
    loop.settle();
    try testing.expect(a.exitReason() != null);
    try testing.expectEqual(D.Cause.stopped_recipient, dl.get(2).cause);
    try testing.expectEqualStrings("work 3", dl.get(2).message().?);

    dl.clear();
    var bimpl: Impl = .{};
    const b = try spawn(&loop, &bimpl, "fail", .{ .dead_letters = &dl });
    defer b.destroy();
    try b.ref().send(.block);
    loop.settle();
    try b.ref().send(.crash);
    try b.ref().send(.{ .work = 7 });
    bimpl.open();
    loop.settle();
    try testing.expect(b.exitReason() != null);
    try expectCauses(&dl, &.{.{ .discarded, "work 7" }});

    dl.clear();
    var cimpl: Opaque = .{};
    const c = try spawn(&loop, &cimpl, "opaque", .{ .dead_letters = &dl });
    defer c.destroy();
    c.stop(null);
    loop.settle();
    try testing.expectError(error.Stopped, c.ref().send(.{ .work = 9 }));
    try expectCauses(&dl, &.{.{ .stopped_recipient, null }});
    for (0..dl.length()) |i| try testing.expectEqualStrings(c.id, dl.get(i).recipient());
}

test "actor monitor overflow dead letters" {
    var loop: H.Loop = undefined;
    loop.init();
    var dl = try D.init(gpa, 16);
    defer dl.deinit(gpa);
    var impls: [3]Impl = @splat(.{});
    const newest = try spawn(&loop, &impls[0], "n", .{ .dead_letters = &dl, .overflow = .drop_newest, .capacity = 1 });
    defer newest.destroy();
    const oldest = try spawn(&loop, &impls[1], "o", .{ .dead_letters = &dl, .overflow = .drop_oldest, .capacity = 1 });
    defer oldest.destroy();
    const reject = try spawn(&loop, &impls[2], "r", .{ .dead_letters = &dl, .overflow = .reject, .capacity = 1 });
    defer reject.destroy();
    for ([_]*A.Actor(Message){ newest, oldest, reject }) |a| {
        try a.ref().send(.block);
        loop.settle();
        try a.ref().send(.{ .work = 1 });
        // Only drop_oldest takes the second message, evicting the first;
        // drop_newest dead-letters it, and both it and reject refuse it.
        const second = a.ref().send(.{ .work = 2 });
        if (a == oldest) try second else try testing.expectError(error.MailboxFull, second);
    }
    try expectCauses(&dl, &.{ .{ .dropped_newest, "work 2" }, .{ .dropped_oldest, "work 1" } });
    for (&impls) |*i| i.open();
    for ([_]*A.Actor(Message){ newest, oldest, reject }) |a| a.stop(null);
    loop.settle();
    try testing.expect(loop.scope.isIdle());
}
