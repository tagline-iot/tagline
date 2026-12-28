//! Port of lib/eio_actor/mailbox.ml: bounded actor mailboxes (ADR-0004 §7).
//!
//! At most `capacity` messages, delivered FIFO in acceptance order. A send
//! at capacity follows the overflow policy. The ring is allocated once at
//! `init`, so sending never allocates.
//!
//! Suspension (OCaml: `Eio.Condition.await_no_mutex`) is explicit: `take`
//! and `sendWait` park a caller-owned `core.Condition.Waiter` and return
//! `.parked`/null; the waiter's task runs when the mailbox changes and the
//! caller then retries. Withdrawing a parked waiter (cancellation) leaves the
//! mailbox unchanged. The mailbox never logs or inspects payloads.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("uv").async_core;

pub const Overflow = enum {
    /// A send at capacity fails with `mailbox_full`. The default.
    reject,
    /// `sendWait` suspends until there is room; `send` behaves like reject.
    wait,
    /// A send at capacity discards the new message.
    drop_newest,
    /// A send at capacity evicts the oldest queued message. Only for
    /// explicitly disposable messages.
    drop_oldest,
};

pub const Shutdown = enum { drain, discard };

pub const Stats = struct {
    capacity: usize,
    depth: usize,
    max_depth: usize,
    accepted: u64,
    rejected: u64,
    dropped: u64,
    stopped: u64,
    discarded: u64,
};

pub fn SendResult(comptime T: type) type {
    return union(enum) {
        accepted,
        mailbox_full,
        stopped,
        dropped_newest,
        /// The new message was enqueued; this oldest one was evicted.
        dropped_oldest: T,
    };
}

pub fn Take(comptime T: type) type {
    return union(enum) {
        item: T,
        /// Closed and empty (OCaml `None`).
        closed,
        /// Nothing queued: the waiter is parked; retry when its task runs.
        parked,
    };
}

pub fn Mailbox(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Result = SendResult(T);

        ring: []T,
        head: usize = 0,
        len: usize = 0,
        overflow: Overflow,
        not_empty: core.Condition,
        not_full: core.Condition,
        closed: bool = false,
        max_depth: usize = 0,
        accepted: u64 = 0,
        rejected: u64 = 0,
        dropped: u64 = 0,
        stopped_count: u64 = 0,
        discarded: u64 = 0,

        /// `create ~capacity ?overflow ()`: an open, empty mailbox.
        /// `error.InvalidArgument` if `capacity == 0`.
        pub fn init(gpa: Allocator, queue: *core.RunQueue, capacity_: usize, overflow: Overflow) (Allocator.Error || error{InvalidArgument})!Self {
            if (capacity_ == 0) return error.InvalidArgument;
            return .{
                .ring = try gpa.alloc(T, capacity_),
                .overflow = overflow,
                .not_empty = .init(queue),
                .not_full = .init(queue),
            };
        }

        /// Parked waiters must have been withdrawn or woken first.
        pub fn deinit(self: *Self, gpa: Allocator) void {
            std.debug.assert(self.not_empty.waiters.first == null and self.not_full.waiters.first == null);
            gpa.free(self.ring);
            self.* = undefined;
        }

        fn push(self: *Self, msg: T) void {
            self.ring[(self.head + self.len) % self.ring.len] = msg;
            self.len += 1;
        }

        fn pop(self: *Self) T {
            const msg = self.ring[self.head];
            self.head = (self.head + 1) % self.ring.len;
            self.len -= 1;
            return msg;
        }

        fn enqueue(self: *Self, msg: T) void {
            self.push(msg);
            self.accepted += 1;
            if (self.len > self.max_depth) self.max_depth = self.len;
            self.not_empty.broadcast();
        }

        fn stop(self: *Self) Result {
            self.stopped_count += 1;
            return .stopped;
        }

        /// Never blocks: `stopped` when closed, `accepted` when there is
        /// room, otherwise the overflow policy (`wait` behaves like reject).
        pub fn send(self: *Self, msg: T) Result {
            if (self.closed) return self.stop();
            if (self.len < self.ring.len) {
                self.enqueue(msg);
                return .accepted;
            }
            switch (self.overflow) {
                .reject, .wait => {
                    self.rejected += 1;
                    return .mailbox_full;
                },
                .drop_newest => {
                    self.dropped += 1;
                    return .dropped_newest;
                },
                .drop_oldest => {
                    const oldest = self.pop();
                    self.dropped += 1;
                    self.enqueue(msg);
                    return .{ .dropped_oldest = oldest };
                },
            }
        }

        /// `send` for every policy except `wait`. Under `wait`: `accepted`
        /// when there is room, `stopped` once closed, otherwise null after
        /// parking `waiter` — call again (same message) when its task runs.
        /// Withdraw the waiter to cancel; the message is then not enqueued.
        pub fn sendWait(self: *Self, msg: T, waiter: *core.Condition.Waiter) ?Result {
            if (self.overflow != .wait) return self.send(msg);
            if (self.closed) return self.stop();
            if (self.len < self.ring.len) {
                self.enqueue(msg);
                return .accepted;
            }
            self.not_full.wait(waiter);
            return null;
        }

        /// The oldest message; `closed` once closed and empty (after a
        /// drain close the remaining messages come first); otherwise parks
        /// `waiter` and returns `parked`.
        pub fn take(self: *Self, waiter: ?*core.Condition.Waiter) Take(T) {
            if (self.len > 0) {
                const msg = self.pop();
                self.not_full.broadcast();
                return .{ .item = msg };
            }
            if (self.closed) return .closed;
            if (waiter) |w| self.not_empty.wait(w);
            return .parked;
        }

        /// Messages removed by a discard close, oldest first. They stay in
        /// the ring (a closed mailbox never enqueues again) until iterated.
        pub const Discarded = struct {
            ring: []T,
            head: usize,
            len: usize,

            pub fn next(self: *Discarded) ?T {
                if (self.len == 0) return null;
                const msg = self.ring[self.head];
                self.head = (self.head + 1) % self.ring.len;
                self.len -= 1;
                return msg;
            }
        };

        /// Closes atomically: later sends return `stopped`; waiting senders
        /// and receivers are woken. `drain` keeps queued messages for
        /// `take` and returns nothing; `discard` removes them and returns
        /// them oldest first. Idempotent; a later discard close cuts a drain
        /// short.
        pub fn close(self: *Self, shutdown: Shutdown) Discarded {
            const was_open = !self.closed;
            self.closed = true;
            var out: Discarded = .{ .ring = self.ring, .head = self.head, .len = 0 };
            if (shutdown == .discard) {
                out.len = self.len;
                self.discarded += self.len;
                self.head = (self.head + self.len) % self.ring.len;
                self.len = 0;
            }
            if (was_open or out.len > 0) {
                self.not_full.broadcast();
                self.not_empty.broadcast();
            }
            return out;
        }

        pub fn isClosed(self: *const Self) bool {
            return self.closed;
        }
        pub fn depth(self: *const Self) usize {
            return self.len;
        }
        pub fn capacity(self: *const Self) usize {
            return self.ring.len;
        }

        pub fn stats(self: *const Self) Stats {
            return .{
                .capacity = self.ring.len,
                .depth = self.len,
                .max_depth = self.max_depth,
                .accepted = self.accepted,
                .rejected = self.rejected,
                .dropped = self.dropped,
                .stopped = self.stopped_count,
                .discarded = self.discarded,
            };
        }
    };
}

// PORT STATUS
// source: lib/eio_actor/mailbox.ml
// status: complete
// deviations: `Stdlib.Queue` → a ring allocated at init (`init` takes the
//   allocator and the RunQueue); `take`/`sendWait` suspension → parked
//   `core.Condition.Waiter` + retry (`take` with a null waiter never parks);
//   `close ~shutdown:\`Discard` returns an iterator instead of a list;
//   Invalid_argument → error.InvalidArgument.

// Port of test/eio_actor/mailbox_test.ml (ADR-0004 §7). Eio_mock fibers →
// task structs on a RunQueue; `Fiber.yield` → repost. Interleavings come
// from a fixed-seed PRNG.
const testing = std.testing;
const MB = Mailbox(i64);
const R = MB.Result;
const Pair = struct { id: u8, seq: u8 };
const PMB = Mailbox(Pair);

fn fill(mb: *MB, n: i64) !void {
    var i: i64 = 1;
    while (i <= n) : (i += 1) try testing.expectEqual(R.accepted, mb.send(i));
}

/// Takes only what is queued; never suspends.
fn drainNow(mb: anytype, out: anytype) !void {
    while (mb.depth() > 0) switch (mb.take(null)) {
        .item => |m| try out.append(testing.allocator, m),
        else => break,
    };
}

fn expectQueue(mb: *MB, expected: []const i64) !void {
    var got: std.ArrayList(i64) = .empty;
    defer got.deinit(testing.allocator);
    try drainNow(mb, &got);
    try testing.expectEqualSlices(i64, expected, got.items);
}

fn expectDiscard(mb: *MB, expected: []const i64) !void {
    var it = mb.close(.discard);
    var got: std.ArrayList(i64) = .empty;
    defer got.deinit(testing.allocator);
    while (it.next()) |m| try got.append(testing.allocator, m);
    try testing.expectEqualSlices(i64, expected, got.items);
}

fn noop(_: *core.Task) void {}
var dummy_waiter: core.Condition.Waiter = .{ .task = .{ .run = noop } };

test "actor mailbox invalid capacity" {
    var q: core.RunQueue = .{};
    try testing.expectError(error.InvalidArgument, MB.init(testing.allocator, &q, 0, .reject));
    var mb = try MB.init(testing.allocator, &q, 1, .reject);
    defer mb.deinit(testing.allocator);
    try testing.expectEqual(Overflow.reject, mb.overflow);
    try testing.expectEqual(@as(usize, 1), mb.capacity());
}

test "actor mailbox policies at capacity" {
    var q: core.RunQueue = .{};
    {
        var mb = try MB.init(testing.allocator, &q, 2, .reject);
        defer mb.deinit(testing.allocator);
        try fill(&mb, 2);
        try testing.expectEqual(R.mailbox_full, mb.send(3));
        try testing.expectEqual(R.mailbox_full, mb.sendWait(4, &dummy_waiter).?);
        const s = mb.stats();
        try testing.expect(s.depth == 2 and s.accepted == 2 and s.rejected == 2 and s.dropped == 0);
        try expectQueue(&mb, &.{ 1, 2 });
    }
    {
        var mb = try MB.init(testing.allocator, &q, 2, .drop_newest);
        defer mb.deinit(testing.allocator);
        try fill(&mb, 2);
        try testing.expectEqual(R.dropped_newest, mb.send(3));
        try testing.expectEqual(R.dropped_newest, mb.sendWait(4, &dummy_waiter).?);
        const s = mb.stats();
        try testing.expect(s.depth == 2 and s.accepted == 2 and s.rejected == 0 and s.dropped == 2);
        try expectQueue(&mb, &.{ 1, 2 });
    }
    {
        var mb = try MB.init(testing.allocator, &q, 2, .drop_oldest);
        defer mb.deinit(testing.allocator);
        try fill(&mb, 2);
        try testing.expectEqual(R{ .dropped_oldest = 1 }, mb.send(3));
        try testing.expectEqual(R{ .dropped_oldest = 2 }, mb.sendWait(4, &dummy_waiter).?);
        const s = mb.stats();
        try testing.expect(s.depth == 2 and s.accepted == 4 and s.rejected == 0 and s.dropped == 2 and s.max_depth == 2);
        try expectQueue(&mb, &.{ 3, 4 });
    }
}

/// A fiber blocked in `send_wait`.
const Sender = struct {
    waiter: core.Condition.Waiter = .{ .task = .{ .run = run } },
    mb: *MB,
    msg: i64,
    result: ?R = null,

    fn start(self: *Sender) void {
        self.result = self.mb.sendWait(self.msg, &self.waiter);
    }
    fn run(task: *core.Task) void {
        const w: *core.Condition.Waiter = @fieldParentPtr("task", task);
        const self: *Sender = @fieldParentPtr("waiter", w);
        self.start();
    }
};

test "actor mailbox wait" {
    var q: core.RunQueue = .{};
    var mb = try MB.init(testing.allocator, &q, 1, .wait);
    defer mb.deinit(testing.allocator);
    try fill(&mb, 1);
    try testing.expectEqual(R.mailbox_full, mb.send(2));
    var s: Sender = .{ .mb = &mb, .msg = 3 };
    s.start();
    _ = q.drain();
    try testing.expectEqual(@as(?R, null), s.result);
    try testing.expectEqual(@as(usize, 1), mb.depth());
    try testing.expectEqual(@as(i64, 1), mb.take(null).item);
    _ = q.drain();
    try testing.expectEqual(@as(?R, .accepted), s.result);
    try testing.expectEqual(@as(i64, 3), mb.take(null).item);
    const st = mb.stats();
    try testing.expect(st.accepted == 2 and st.rejected == 1 and st.dropped == 0);
}

test "actor mailbox close wakes waiting senders" {
    var q: core.RunQueue = .{};
    var mb = try MB.init(testing.allocator, &q, 1, .wait);
    defer mb.deinit(testing.allocator);
    try fill(&mb, 1);
    var senders = [_]Sender{ .{ .mb = &mb, .msg = 10 }, .{ .mb = &mb, .msg = 11 }, .{ .mb = &mb, .msg = 12 } };
    for (&senders) |*s| s.start();
    _ = q.drain();
    for (senders) |s| try testing.expectEqual(@as(?R, null), s.result);
    var none = mb.close(.drain);
    try testing.expectEqual(@as(?i64, null), none.next());
    while (q.drain() > 0) {}
    for (senders) |s| try testing.expectEqual(@as(?R, .stopped), s.result);
    try testing.expectEqual(R.stopped, mb.send(13));
    try testing.expectEqual(R.stopped, mb.sendWait(14, &dummy_waiter).?);
    try testing.expectEqual(@as(i64, 1), mb.take(null).item);
    try testing.expect(mb.take(null) == .closed);
    try testing.expectEqual(@as(u64, 5), mb.stats().stopped);
}

const Receiver = struct {
    waiter: core.Condition.Waiter = .{ .task = .{ .run = run } },
    mb: *MB,
    got: ?Take(i64) = null,
    fn start(self: *Receiver) void {
        const r = self.mb.take(&self.waiter);
        if (r != .parked) self.got = r;
    }
    fn run(task: *core.Task) void {
        const w: *core.Condition.Waiter = @fieldParentPtr("task", task);
        const self: *Receiver = @fieldParentPtr("waiter", w);
        self.start();
    }
};

test "actor mailbox close wakes receiver" {
    var q: core.RunQueue = .{};
    var mb = try MB.init(testing.allocator, &q, 4, .reject);
    defer mb.deinit(testing.allocator);
    var r: Receiver = .{ .mb = &mb };
    r.start();
    _ = q.drain();
    try testing.expect(r.got == null);
    _ = mb.close(.discard);
    _ = q.drain();
    try testing.expect(r.got.? == .closed);
}

test "actor mailbox drain and discard" {
    var q: core.RunQueue = .{};
    {
        var mb = try MB.init(testing.allocator, &q, 4, .reject);
        defer mb.deinit(testing.allocator);
        try fill(&mb, 3);
        var it = mb.close(.drain);
        try testing.expectEqual(@as(?i64, null), it.next());
        try testing.expect(mb.isClosed());
        try testing.expectEqual(R.stopped, mb.send(9));
        try testing.expectEqual(@as(i64, 1), mb.take(null).item);
        try testing.expectEqual(@as(i64, 2), mb.take(null).item);
        try testing.expectEqual(@as(i64, 3), mb.take(null).item);
        try testing.expect(mb.take(null) == .closed);
        try testing.expect(mb.take(null) == .closed);
        it = mb.close(.drain);
        try testing.expectEqual(@as(?i64, null), it.next());
        const s = mb.stats();
        try testing.expect(s.accepted == 3 and s.discarded == 0 and s.stopped == 1);
    }
    {
        var mb = try MB.init(testing.allocator, &q, 4, .reject);
        defer mb.deinit(testing.allocator);
        try fill(&mb, 3);
        try expectDiscard(&mb, &.{ 1, 2, 3 });
        try testing.expectEqual(@as(usize, 0), mb.depth());
        try testing.expect(mb.take(null) == .closed);
        try testing.expectEqual(R.stopped, mb.send(9));
        try expectDiscard(&mb, &.{});
        try testing.expectEqual(@as(u64, 3), mb.stats().discarded);
    }
    {
        var mb = try MB.init(testing.allocator, &q, 4, .reject);
        defer mb.deinit(testing.allocator);
        try fill(&mb, 3);
        _ = mb.close(.drain);
        try testing.expectEqual(@as(i64, 1), mb.take(null).item);
        try expectDiscard(&mb, &.{ 2, 3 });
        try testing.expect(mb.take(null) == .closed);
    }
}

test "actor mailbox cancelled sender" {
    var q: core.RunQueue = .{};
    var mb = try MB.init(testing.allocator, &q, 1, .wait);
    defer mb.deinit(testing.allocator);
    try fill(&mb, 1);
    var s: Sender = .{ .mb = &mb, .msg = 2 };
    s.start();
    try testing.expectEqual(@as(?R, null), s.result);
    // Fiber.first: the other branch wins; the sender is cancelled.
    mb.not_full.withdraw(&s.waiter);
    try expectQueue(&mb, &.{1});
    try testing.expectEqual(R.accepted, mb.send(3));
    try testing.expectEqual(@as(u64, 2), mb.stats().accepted);
}

const Ctx = struct {
    q: *core.RunQueue,
    mb: *PMB,
    rng: std.Random,
    accepted: std.ArrayList(Pair) = .empty,
    received: std.ArrayList(Pair) = .empty,
    max_seen: usize = 0,
    errors: usize = 0,
};

/// `for seq = 1 to per_sender do random_yields; send_wait ... done`
const FifoSender = struct {
    task: core.Task = .{ .run = run },
    waiter: core.Condition.Waiter = .{ .task = .{ .run = wake } },
    ctx: *Ctx,
    id: u8,
    seq: u8 = 1,
    per_sender: u8,
    yields: usize = 0,
    sending: bool = false,

    fn begin(self: *FifoSender) void {
        self.yields = self.ctx.rng.uintLessThan(usize, 3);
        self.step();
    }
    fn step(self: *FifoSender) void {
        if (self.seq > self.per_sender) return;
        if (!self.sending and self.yields > 0) {
            self.yields -= 1;
            self.ctx.q.post(&self.task);
            return;
        }
        self.sending = true;
        const r = self.ctx.mb.sendWait(.{ .id = self.id, .seq = self.seq }, &self.waiter) orelse return;
        self.sending = false;
        if (r == .accepted) {
            self.ctx.accepted.append(testing.allocator, .{ .id = self.id, .seq = self.seq }) catch unreachable;
            self.ctx.max_seen = @max(self.ctx.max_seen, self.ctx.mb.depth());
        } else self.ctx.errors += 1;
        self.seq += 1;
        if (self.seq <= self.per_sender) self.begin();
    }
    fn run(task: *core.Task) void {
        const self: *FifoSender = @fieldParentPtr("task", task);
        self.step();
    }
    fn wake(task: *core.Task) void {
        const w: *core.Condition.Waiter = @fieldParentPtr("task", task);
        const self: *FifoSender = @fieldParentPtr("waiter", w);
        self.step();
    }
};

const FifoConsumer = struct {
    task: core.Task = .{ .run = run },
    waiter: core.Condition.Waiter = .{ .task = .{ .run = wake } },
    ctx: *Ctx,
    remaining: usize,
    capacity: usize,
    yields: usize = 0,
    taking: bool = false,

    fn begin(self: *FifoConsumer) void {
        self.yields = self.ctx.rng.uintLessThan(usize, 3);
        self.step();
    }
    fn step(self: *FifoConsumer) void {
        if (!self.taking and self.yields > 0) {
            self.yields -= 1;
            self.ctx.q.post(&self.task);
            return;
        }
        self.taking = true;
        switch (self.ctx.mb.take(&self.waiter)) {
            .parked => return,
            .item => |m| self.ctx.received.append(testing.allocator, m) catch unreachable,
            .closed => self.ctx.errors += 1,
        }
        self.taking = false;
        self.remaining -= 1;
        if (self.remaining > 0) return self.begin();
        _ = self.ctx.mb.close(.drain);
        if (self.ctx.mb.take(null) != .closed) self.ctx.errors += 1;
        if (self.ctx.mb.stats().max_depth > self.capacity) self.ctx.errors += 1;
    }
    fn run(task: *core.Task) void {
        const self: *FifoConsumer = @fieldParentPtr("task", task);
        self.step();
    }
    fn wake(task: *core.Task) void {
        const w: *core.Condition.Waiter = @fieldParentPtr("task", task);
        const self: *FifoConsumer = @fieldParentPtr("waiter", w);
        self.step();
    }
};

test "actor mailbox fifo under concurrent senders" {
    const gpa = testing.allocator;
    for (1..201) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();
        const senders = 2 + rng.uintLessThan(u8, 4);
        const per_sender = 1 + rng.uintLessThan(u8, 20);
        const capacity = 1 + rng.uintLessThan(usize, 4);
        var q: core.RunQueue = .{};
        var mb = try PMB.init(gpa, &q, capacity, .wait);
        defer mb.deinit(gpa);
        var ctx: Ctx = .{ .q = &q, .mb = &mb, .rng = rng };
        defer ctx.accepted.deinit(gpa);
        defer ctx.received.deinit(gpa);
        var fibers: [5]FifoSender = undefined;
        for (fibers[0..senders], 1..) |*f, id| {
            f.* = .{ .ctx = &ctx, .id = @intCast(id), .per_sender = per_sender };
            f.begin();
        }
        var consumer: FifoConsumer = .{ .ctx = &ctx, .remaining = @as(usize, senders) * per_sender, .capacity = capacity };
        consumer.begin();
        var guard: usize = 0;
        while (q.drain() > 0) : (guard += 1) try testing.expect(guard < 100_000);
        try testing.expectEqual(@as(usize, 0), ctx.errors);
        try testing.expectEqual(@as(usize, 0), consumer.remaining);
        try testing.expectEqualSlices(Pair, ctx.accepted.items, ctx.received.items);
        try testing.expectEqual(@as(usize, senders) * per_sender, ctx.received.items.len);
        for (1..senders + 1) |id| {
            var next: u8 = 1;
            for (ctx.received.items) |p| if (p.id == id) {
                try testing.expectEqual(next, p.seq);
                next += 1;
            };
            try testing.expectEqual(per_sender + 1, next);
        }
        try testing.expect(ctx.max_seen <= capacity);
    }
}

test "actor mailbox capacity never exceeded" {
    const gpa = testing.allocator;
    const policies = [_]Overflow{ .reject, .wait, .drop_newest, .drop_oldest };
    for (1..201) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();
        const overflow = policies[rng.uintLessThan(usize, 4)];
        const capacity = 1 + rng.uintLessThan(usize, 5);
        var q: core.RunQueue = .{};
        var mb = try MB.init(gpa, &q, capacity, overflow);
        defer mb.deinit(gpa);
        var model: std.ArrayList(i64) = .empty;
        defer model.deinit(gpa);
        var sent_ok: u64 = 0;
        var rejected: u64 = 0;
        var dropped: u64 = 0;
        for (1..301) |n_| {
            const n: i64 = @intCast(n_);
            if (rng.uintLessThan(u8, 3) < 2) {
                const full = model.items.len >= capacity;
                switch (mb.send(n)) {
                    .accepted => {
                        try testing.expect(!full);
                        try model.append(gpa, n);
                        sent_ok += 1;
                    },
                    .mailbox_full => {
                        try testing.expect(full and (overflow == .reject or overflow == .wait));
                        rejected += 1;
                    },
                    .dropped_newest => {
                        try testing.expect(full and overflow == .drop_newest);
                        dropped += 1;
                    },
                    .dropped_oldest => |old| {
                        try testing.expect(full and overflow == .drop_oldest);
                        try testing.expectEqual(model.orderedRemove(0), old);
                        try model.append(gpa, n);
                        sent_ok += 1;
                        dropped += 1;
                    },
                    .stopped => return error.TestUnexpectedResult,
                }
            } else if (model.items.len > 0) {
                try testing.expectEqual(model.orderedRemove(0), mb.take(null).item);
            }
            try testing.expect(mb.depth() <= capacity);
        }
        const s = mb.stats();
        try testing.expect(s.max_depth <= capacity);
        try testing.expectEqual(model.items.len, s.depth);
        try testing.expect(s.accepted == sent_ok and s.rejected == rejected and s.dropped == dropped);
        try expectDiscard(&mb, model.items);
    }
}
