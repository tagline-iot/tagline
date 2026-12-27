//! Eio-equivalent primitives for a single-threaded callback runtime.
//!
//! Copied from zig-rewrite/templates for the OCaml LNS port (docs/lns-port).
//! Template origin: copy into the target (e.g. `src/lib/async_core.zig`)
//! during prep, before any phase runs, so every ported module uses ONE
//! implementation of Promise / Stream / Condition / Semaphore / Cancel /
//! Clock instead of reinventing them per file. Tested with Zig 0.17.1
//! (`zig test async_core.zig`).
//!
//! Model (see references/eio-to-libuv.md):
//! - An Eio fiber becomes a heap struct (a state machine). Each suspension
//!   point is a *waiter* embedded in that struct: intrusive, so suspending
//!   never allocates and so can never fail with OutOfMemory.
//! - Operations that can complete immediately return the result
//!   synchronously (`?T`, `bool`); the caller continues inline, exactly like
//!   Eio's fast path. Only when the result is `null`/`false` is the waiter
//!   parked, and its `task.run` is later called from `RunQueue.drain`.
//! - Waking another party NEVER runs its continuation inline. It is posted
//!   to the RunQueue. This matches Eio (a resolved promise enqueues its
//!   waiters) and avoids re-entrancy: a callback cannot mutate the
//!   structure that is waking it.
//! - Every parked waiter can be withdrawn (`cancel*`). Withdrawing is how
//!   `Eio.Cancel`, `Fiber.first` and `Time.with_timeout` are built.
//!
//! The libuv binding is ~20 lines (references/eio-to-libuv.md §2): a
//! `uv_idle_t` is started from `RunQueue.on_wake` and its callback calls
//! `drain()`, stopping itself when the queue is empty.

const std = @import("std");
const List = std.DoublyLinkedList;

// ---------------------------------------------------------------- RunQueue

/// A continuation scheduled to run later on the loop thread.
pub const Task = struct {
    node: List.Node = .{},
    run: *const fn (*Task) void,
    queued: bool = false,
};

pub const RunQueue = struct {
    list: List = .{},
    count: usize = 0,
    /// Called when the queue goes from empty to non-empty, so the event loop
    /// can arm the handle that will call `drain` (an idle handle in libuv).
    on_wake: ?*const fn (*RunQueue) void = null,
    wake_context: ?*anyopaque = null,

    /// Idempotent: posting an already-queued task does nothing.
    pub fn post(self: *RunQueue, task: *Task) void {
        if (task.queued) return;
        task.queued = true;
        self.list.append(&task.node);
        self.count += 1;
        if (self.count == 1) if (self.on_wake) |wake| wake(self);
    }

    /// Withdraws a queued task; a no-op when it is not queued.
    pub fn withdraw(self: *RunQueue, task: *Task) void {
        if (!task.queued) return;
        self.list.remove(&task.node);
        task.queued = false;
        self.count -= 1;
    }

    /// Runs the tasks that were queued when it was called. Tasks posted while
    /// draining run on the next call, so one busy fiber cannot starve the
    /// loop's I/O (Eio's fairness). Returns the number of tasks run.
    pub fn drain(self: *RunQueue) usize {
        var budget = self.count;
        var ran: usize = 0;
        while (budget > 0) : (budget -= 1) {
            const node = self.list.popFirst() orelse break;
            self.count -= 1;
            const task: *Task = @fieldParentPtr("node", node);
            task.queued = false;
            task.run(task);
            ran += 1;
        }
        return ran;
    }

    pub fn isEmpty(self: *const RunQueue) bool {
        return self.count == 0;
    }
};

// ------------------------------------------------------------------ Cancel

/// `Eio.Cancel.t`: a cancellation context. Parked operations register a
/// hook; `cancel` fires every hook once. Hooks run inline (they only
/// withdraw waiters and post tasks; they must not run user continuations).
pub const Cancel = struct {
    hooks: List = .{},
    canceled: bool = false,

    pub const Hook = struct {
        node: List.Node = .{},
        fire: *const fn (*Hook) void,
        registered: bool = false,
    };

    /// Fails with `error.Canceled` when the context is already canceled, so
    /// an operation is never started under a dead context.
    pub fn register(self: *Cancel, hook: *Hook) error{Canceled}!void {
        if (self.canceled) return error.Canceled;
        std.debug.assert(!hook.registered);
        hook.registered = true;
        self.hooks.append(&hook.node);
    }

    pub fn unregister(self: *Cancel, hook: *Hook) void {
        if (!hook.registered) return;
        self.hooks.remove(&hook.node);
        hook.registered = false;
    }

    /// Idempotent. Each hook is unlinked before it fires, so a hook may
    /// unregister other hooks safely.
    pub fn cancel(self: *Cancel) void {
        if (self.canceled) return;
        self.canceled = true;
        while (self.hooks.popFirst()) |node| {
            const hook: *Hook = @fieldParentPtr("node", node);
            hook.registered = false;
            hook.fire(hook);
        }
    }
};

// ----------------------------------------------------------------- Promise

/// `Eio.Promise`: resolved at most once; any number of waiters.
pub fn Promise(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const Waiter = struct {
            task: Task,
            link: List.Node = .{},
            parked: bool = false,
            /// Set before `task.run` is called.
            value: T = undefined,
        };

        queue: *RunQueue,
        value: ?T = null,
        waiters: List = .{},

        pub fn init(queue: *RunQueue) Self {
            return .{ .queue = queue };
        }

        pub fn isResolved(self: *const Self) bool {
            return self.value != null;
        }

        /// `Promise.await`: the value now, or `null` after parking `waiter`.
        pub fn wait(self: *Self, waiter: *Waiter) ?T {
            if (self.value) |v| return v;
            std.debug.assert(!waiter.parked);
            waiter.parked = true;
            self.waiters.append(&waiter.link);
            return null;
        }

        /// Withdraws a parked or already-woken waiter (cancellation).
        pub fn withdraw(self: *Self, waiter: *Waiter) void {
            if (waiter.parked) {
                self.waiters.remove(&waiter.link);
                waiter.parked = false;
            }
            self.queue.withdraw(&waiter.task);
        }

        /// `Promise.try_resolve`: false when already resolved.
        pub fn tryResolve(self: *Self, v: T) bool {
            if (self.value != null) return false;
            self.value = v;
            while (self.waiters.popFirst()) |node| {
                const waiter: *Waiter = @fieldParentPtr("link", node);
                waiter.parked = false;
                waiter.value = v;
                self.queue.post(&waiter.task);
            }
            return true;
        }

        /// `Promise.resolve`: resolving twice is a programming error
        /// (Eio raises Invalid_argument).
        pub fn resolve(self: *Self, v: T) void {
            if (!self.tryResolve(v)) @panic("Promise resolved twice");
        }
    };
}

// --------------------------------------------------------------- Condition

/// `Eio.Condition` (the `_no_mutex` variants: single-threaded state).
pub const Condition = struct {
    queue: *RunQueue,
    waiters: List = .{},

    pub const Waiter = struct {
        task: Task,
        link: List.Node = .{},
        parked: bool = false,
    };

    pub fn init(queue: *RunQueue) Condition {
        return .{ .queue = queue };
    }

    /// `await_no_mutex`: always parks; re-check the predicate when woken.
    pub fn wait(self: *Condition, waiter: *Waiter) void {
        std.debug.assert(!waiter.parked);
        waiter.parked = true;
        self.waiters.append(&waiter.link);
    }

    pub fn withdraw(self: *Condition, waiter: *Waiter) void {
        if (waiter.parked) {
            self.waiters.remove(&waiter.link);
            waiter.parked = false;
        }
        self.queue.withdraw(&waiter.task);
    }

    pub fn broadcast(self: *Condition) void {
        while (self.waiters.popFirst()) |node| {
            const waiter: *Waiter = @fieldParentPtr("link", node);
            waiter.parked = false;
            self.queue.post(&waiter.task);
        }
    }
};

// --------------------------------------------------------------- Semaphore

/// `Eio.Semaphore`; `Eio.Mutex` is a Semaphore of 1 held across suspension
/// points (a plain bool is NOT enough once the holder can park).
pub const Semaphore = struct {
    queue: *RunQueue,
    available: usize,
    waiters: List = .{},

    pub const Waiter = struct {
        task: Task,
        link: List.Node = .{},
        parked: bool = false,
    };

    pub fn init(queue: *RunQueue, permits: usize) Semaphore {
        return .{ .queue = queue, .available = permits };
    }

    /// True when acquired now; false after parking (woken holding a permit).
    pub fn acquire(self: *Semaphore, waiter: *Waiter) bool {
        if (self.available > 0 and self.waiters.first == null) {
            self.available -= 1;
            return true;
        }
        std.debug.assert(!waiter.parked);
        waiter.parked = true;
        self.waiters.append(&waiter.link);
        return false;
    }

    /// A waiter withdrawn after it was woken already holds a permit: this
    /// gives it back, so cancellation never leaks a permit.
    pub fn withdraw(self: *Semaphore, waiter: *Waiter) void {
        if (waiter.parked) {
            self.waiters.remove(&waiter.link);
            waiter.parked = false;
        } else if (waiter.task.queued) {
            self.queue.withdraw(&waiter.task);
            self.release();
        }
    }

    pub fn release(self: *Semaphore) void {
        if (self.waiters.popFirst()) |node| {
            const waiter: *Waiter = @fieldParentPtr("link", node);
            waiter.parked = false;
            self.queue.post(&waiter.task); // the permit passes directly
        } else {
            self.available += 1;
        }
    }
};

// ------------------------------------------------------------------ Stream

/// `Eio.Stream`: bounded FIFO. Capacity 0 is a rendezvous (an add completes
/// only when a taker takes the item), as in Eio.
pub fn Stream(comptime T: type) type {
    return struct {
        const Self = @This();

        pub const Taker = struct {
            task: Task,
            link: List.Node = .{},
            parked: bool = false,
            item: T = undefined,
        };

        pub const Putter = struct {
            task: Task,
            link: List.Node = .{},
            parked: bool = false,
            item: T = undefined,
        };

        queue: *RunQueue,
        ring: []T,
        head: usize = 0,
        len: usize = 0,
        takers: List = .{},
        putters: List = .{},

        /// The ring is allocated once: adding never allocates.
        pub fn init(allocator: std.mem.Allocator, queue: *RunQueue, capacity: usize) !Self {
            return .{ .queue = queue, .ring = try allocator.alloc(T, capacity) };
        }

        /// Parked waiters must have been withdrawn first.
        pub fn deinit(self: *Self, allocator: std.mem.Allocator) void {
            std.debug.assert(self.takers.first == null and self.putters.first == null);
            allocator.free(self.ring);
        }

        /// Items buffered (Eio.Stream.length).
        pub fn length(self: *const Self) usize {
            return self.len;
        }

        fn push(self: *Self, item: T) void {
            self.ring[(self.head + self.len) % self.ring.len] = item;
            self.len += 1;
        }

        fn pop(self: *Self) T {
            const item = self.ring[self.head];
            self.head = (self.head + 1) % self.ring.len;
            self.len -= 1;
            return item;
        }

        /// `Stream.add`: true when the item was handed off or buffered now;
        /// false after parking `putter` (its task runs once the item is in).
        /// A putter withdrawn while parked has NOT added its item.
        pub fn add(self: *Self, item: T, putter: *Putter) bool {
            if (self.takers.popFirst()) |node| {
                const taker: *Taker = @fieldParentPtr("link", node);
                taker.parked = false;
                taker.item = item;
                self.queue.post(&taker.task);
                return true;
            }
            if (self.len < self.ring.len) {
                self.push(item);
                return true;
            }
            std.debug.assert(!putter.parked);
            putter.item = item;
            putter.parked = true;
            self.putters.append(&putter.link);
            return false;
        }

        /// `Stream.take_nonblocking`.
        pub fn tryTake(self: *Self) ?T {
            if (self.len > 0) {
                const item = self.pop();
                self.admitPutter();
                return item;
            }
            // Rendezvous (capacity 0) or a putter racing an empty buffer.
            if (self.putters.popFirst()) |node| {
                const putter: *Putter = @fieldParentPtr("link", node);
                putter.parked = false;
                self.queue.post(&putter.task);
                return putter.item;
            }
            return null;
        }

        /// `Stream.take`: the item now, or null after parking `taker`.
        pub fn take(self: *Self, taker: *Taker) ?T {
            if (self.tryTake()) |item| return item;
            std.debug.assert(!taker.parked);
            taker.parked = true;
            self.takers.append(&taker.link);
            return null;
        }

        fn admitPutter(self: *Self) void {
            if (self.len >= self.ring.len) return;
            const node = self.putters.popFirst() orelse return;
            const putter: *Putter = @fieldParentPtr("link", node);
            putter.parked = false;
            self.push(putter.item);
            self.queue.post(&putter.task);
        }

        /// A taker withdrawn after being woken already received an item:
        /// returns it so the caller can decide (Eio would not lose it).
        pub fn withdrawTaker(self: *Self, taker: *Taker) ?T {
            if (taker.parked) {
                self.takers.remove(&taker.link);
                taker.parked = false;
                return null;
            }
            if (taker.task.queued) {
                self.queue.withdraw(&taker.task);
                return taker.item;
            }
            return null;
        }

        /// Returns true when the item was NOT added (withdrawn while parked).
        pub fn withdrawPutter(self: *Self, putter: *Putter) bool {
            if (putter.parked) {
                self.putters.remove(&putter.link);
                putter.parked = false;
                return true;
            }
            self.queue.withdraw(&putter.task);
            return false;
        }
    };
}

// ------------------------------------------------------------------- Clock

/// `_ Eio.Time.Mono.t`: monotonic nanoseconds plus one-shot timers. The
/// production implementation wraps `uv_timer_t` (eio-to-libuv.md §7); tests
/// use `MockClock`, the `Eio_mock.Clock` equivalent. Code under test never
/// reads a real clock and never sleeps.
pub const Clock = struct {
    context: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        now_ns: *const fn (*anyopaque) u64,
        arm: *const fn (*anyopaque, *Timer) void,
        disarm: *const fn (*anyopaque, *Timer) void,
    };

    pub const Timer = struct {
        task: Task,
        link: List.Node = .{},
        deadline_ns: u64 = 0,
        armed: bool = false,
    };

    pub fn now(self: Clock) u64 {
        return self.vtable.now_ns(self.context);
    }

    /// `Time.Mono.sleep_until`: `timer.task` runs once the deadline passes.
    pub fn sleepUntil(self: Clock, timer: *Timer, deadline_ns: u64) void {
        timer.deadline_ns = deadline_ns;
        self.vtable.arm(self.context, timer);
    }

    pub fn sleep(self: Clock, timer: *Timer, duration_ns: u64) void {
        self.sleepUntil(timer, self.now() +| duration_ns);
    }

    /// Withdraws an armed timer, or its already-posted task.
    pub fn cancel(self: Clock, timer: *Timer) void {
        self.vtable.disarm(self.context, timer);
    }
};

/// Armed timers sorted by deadline (FIFO among equal deadlines). Shared by
/// `MockClock` and the libuv clock so both fire timers identically.
pub const TimerQueue = struct {
    timers: List = .{},

    pub fn insert(self: *TimerQueue, timer: *Clock.Timer) void {
        std.debug.assert(!timer.armed);
        timer.armed = true;
        var it = self.timers.first;
        while (it) |node| : (it = node.next) {
            const other: *Clock.Timer = @fieldParentPtr("link", node);
            if (other.deadline_ns > timer.deadline_ns) {
                self.timers.insertBefore(node, &timer.link);
                return;
            }
        }
        self.timers.append(&timer.link);
    }

    pub fn remove(self: *TimerQueue, timer: *Clock.Timer) void {
        if (!timer.armed) return;
        self.timers.remove(&timer.link);
        timer.armed = false;
    }

    pub fn earliest(self: *const TimerQueue) ?u64 {
        const node = self.timers.first orelse return null;
        const timer: *Clock.Timer = @fieldParentPtr("link", node);
        return timer.deadline_ns;
    }

    /// Posts every timer due at `now_ns`, in deadline order.
    pub fn postDue(self: *TimerQueue, now_ns: u64, queue: *RunQueue) void {
        while (self.timers.first) |node| {
            const timer: *Clock.Timer = @fieldParentPtr("link", node);
            if (timer.deadline_ns > now_ns) break;
            _ = self.timers.popFirst();
            timer.armed = false;
            queue.post(&timer.task);
        }
    }
};

/// Deterministic clock for tests (`Eio_mock.Clock`): time moves only
/// through `advance`/`set`; code under test never sleeps.
pub const MockClock = struct {
    queue: *RunQueue,
    now_ns: u64 = 0,
    timers: TimerQueue = .{},

    pub fn init(queue: *RunQueue) MockClock {
        return .{ .queue = queue };
    }

    pub fn clock(self: *MockClock) Clock {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable: Clock.VTable = .{ .now_ns = nowFn, .arm = armFn, .disarm = disarmFn };

    fn nowFn(context: *anyopaque) u64 {
        const self: *MockClock = @ptrCast(@alignCast(context));
        return self.now_ns;
    }

    fn armFn(context: *anyopaque, timer: *Clock.Timer) void {
        const self: *MockClock = @ptrCast(@alignCast(context));
        if (timer.deadline_ns <= self.now_ns) {
            self.queue.post(&timer.task);
            return;
        }
        self.timers.insert(timer);
    }

    fn disarmFn(context: *anyopaque, timer: *Clock.Timer) void {
        const self: *MockClock = @ptrCast(@alignCast(context));
        self.timers.remove(timer);
        self.queue.withdraw(&timer.task);
    }

    /// Moves time to `now_ns` and posts every timer now due. Call
    /// `RunQueue.drain` afterwards to run them.
    pub fn set(self: *MockClock, now_ns: u64) void {
        std.debug.assert(now_ns >= self.now_ns);
        self.now_ns = now_ns;
        self.timers.postDue(now_ns, self.queue);
    }

    pub fn advance(self: *MockClock, duration_ns: u64) void {
        self.set(self.now_ns + duration_ns);
    }
};

// =================================================================== tests

const testing = std.testing;

/// A test "fiber" that records the order in which continuations ran.
const Recorder = struct {
    log: [16]u8 = undefined,
    n: usize = 0,
    fn note(self: *Recorder, c: u8) void {
        self.log[self.n] = c;
        self.n += 1;
    }
    fn get(self: *const Recorder) []const u8 {
        return self.log[0..self.n];
    }
};

test "RunQueue: posted tasks run on drain, in order, never inline" {
    var queue: RunQueue = .{};
    const T = struct {
        task: Task = .{ .run = run },
        rec: *Recorder,
        tag: u8,
        fn run(task: *Task) void {
            const self: *@This() = @fieldParentPtr("task", task);
            self.rec.note(self.tag);
        }
    };
    var rec: Recorder = .{};
    var a: T = .{ .rec = &rec, .tag = 'a' };
    var b: T = .{ .rec = &rec, .tag = 'b' };
    queue.post(&a.task);
    queue.post(&b.task);
    queue.post(&a.task); // idempotent
    try testing.expectEqualStrings("", rec.get());
    try testing.expectEqual(@as(usize, 2), queue.drain());
    try testing.expectEqualStrings("ab", rec.get());
    try testing.expect(queue.isEmpty());
}

test "RunQueue: a task posted while draining runs on the next drain" {
    var queue: RunQueue = .{};
    const T = struct {
        task: Task = .{ .run = run },
        queue: *RunQueue,
        runs: usize = 0,
        fn run(task: *Task) void {
            const self: *@This() = @fieldParentPtr("task", task);
            self.runs += 1;
            if (self.runs < 3) self.queue.post(&self.task);
        }
    };
    var t: T = .{ .queue = &queue };
    queue.post(&t.task);
    try testing.expectEqual(@as(usize, 1), queue.drain());
    try testing.expectEqual(@as(usize, 1), queue.drain());
    try testing.expectEqual(@as(usize, 1), queue.drain());
    try testing.expectEqual(@as(usize, 0), queue.drain());
    try testing.expectEqual(@as(usize, 3), t.runs);
}

test "Promise: waiters are woken through the queue, late waiters get it now" {
    var queue: RunQueue = .{};
    var p = Promise(u32).init(&queue);
    const W = struct {
        w: Promise(u32).Waiter = .{ .task = .{ .run = run } },
        got: ?u32 = null,
        fn run(task: *Task) void {
            const waiter: *Promise(u32).Waiter = @fieldParentPtr("task", task);
            const self: *@This() = @fieldParentPtr("w", waiter);
            self.got = waiter.value;
        }
    };
    var x: W = .{};
    var y: W = .{};
    try testing.expectEqual(@as(?u32, null), p.wait(&x.w));
    try testing.expectEqual(@as(?u32, null), p.wait(&y.w));
    p.resolve(42);
    try testing.expectEqual(@as(?u32, null), x.got); // not inline
    _ = queue.drain();
    try testing.expectEqual(@as(?u32, 42), x.got);
    try testing.expectEqual(@as(?u32, 42), y.got);
    var z: W = .{};
    try testing.expectEqual(@as(?u32, 42), p.wait(&z.w)); // fast path
    try testing.expect(!p.tryResolve(7));
}

test "Promise: a withdrawn waiter is never run" {
    var queue: RunQueue = .{};
    var p = Promise(u8).init(&queue);
    var ran = false;
    const W = struct {
        w: Promise(u8).Waiter = .{ .task = .{ .run = run } },
        ran: *bool,
        fn run(task: *Task) void {
            const waiter: *Promise(u8).Waiter = @fieldParentPtr("task", task);
            const self: *@This() = @fieldParentPtr("w", waiter);
            self.ran.* = true;
        }
    };
    var a: W = .{ .ran = &ran };
    _ = p.wait(&a.w);
    p.withdraw(&a.w);
    p.resolve(1);
    _ = queue.drain();
    try testing.expect(!ran);

    // Withdrawn after resolve but before the drain: also never run.
    var p2 = Promise(u8).init(&queue);
    _ = p2.wait(&a.w);
    p2.resolve(2);
    p2.withdraw(&a.w);
    _ = queue.drain();
    try testing.expect(!ran);
}

test "Cancel: hooks fire once, registering on a canceled context fails" {
    var ctx: Cancel = .{};
    const H = struct {
        hook: Cancel.Hook = .{ .fire = fire },
        fired: usize = 0,
        fn fire(hook: *Cancel.Hook) void {
            const self: *@This() = @fieldParentPtr("hook", hook);
            self.fired += 1;
        }
    };
    var a: H = .{};
    var b: H = .{};
    try ctx.register(&a.hook);
    try ctx.register(&b.hook);
    ctx.unregister(&b.hook);
    ctx.cancel();
    ctx.cancel();
    try testing.expectEqual(@as(usize, 1), a.fired);
    try testing.expectEqual(@as(usize, 0), b.fired);
    var c: H = .{};
    try testing.expectError(error.Canceled, ctx.register(&c.hook));
}

test "Stream: bounded buffering, back-pressure and FIFO admission" {
    var queue: RunQueue = .{};
    var s = try Stream(u8).init(testing.allocator, &queue, 2);
    defer s.deinit(testing.allocator);
    var p1: Stream(u8).Putter = .{ .task = .{ .run = noop } };
    try testing.expect(s.add(10, &p1));
    try testing.expect(s.add(20, &p1));
    try testing.expect(!s.add(30, &p1)); // full: parked
    try testing.expectEqual(@as(usize, 2), s.length());
    try testing.expectEqual(@as(?u8, 10), s.tryTake()); // admits 30
    try testing.expect(p1.task.queued);
    _ = queue.drain();
    try testing.expectEqual(@as(?u8, 20), s.tryTake());
    try testing.expectEqual(@as(?u8, 30), s.tryTake());
    try testing.expectEqual(@as(?u8, null), s.tryTake());
}

test "Stream: capacity 0 is a rendezvous in both directions" {
    var queue: RunQueue = .{};
    var s = try Stream(u8).init(testing.allocator, &queue, 0);
    defer s.deinit(testing.allocator);
    var putter: Stream(u8).Putter = .{ .task = .{ .run = noop } };
    try testing.expect(!s.add(7, &putter)); // no taker yet: parks
    try testing.expectEqual(@as(?u8, 7), s.tryTake()); // takes from the putter
    try testing.expect(putter.task.queued);
    _ = queue.drain();

    var taker: Stream(u8).Taker = .{ .task = .{ .run = noop } };
    try testing.expectEqual(@as(?u8, null), s.take(&taker)); // parks
    try testing.expect(s.add(9, &putter)); // hands off directly
    try testing.expectEqual(@as(u8, 9), taker.item);
    try testing.expect(taker.task.queued);
    _ = queue.drain();
}

test "Stream: a withdrawn putter did not add its item" {
    var queue: RunQueue = .{};
    var s = try Stream(u8).init(testing.allocator, &queue, 1);
    defer s.deinit(testing.allocator);
    var putter: Stream(u8).Putter = .{ .task = .{ .run = noop } };
    try testing.expect(s.add(1, &putter));
    try testing.expect(!s.add(2, &putter));
    try testing.expect(s.withdrawPutter(&putter));
    try testing.expectEqual(@as(?u8, 1), s.tryTake());
    try testing.expectEqual(@as(?u8, null), s.tryTake());
}

test "Semaphore: permits pass to waiters in order; withdraw never leaks" {
    var queue: RunQueue = .{};
    var sem = Semaphore.init(&queue, 1);
    var a: Semaphore.Waiter = .{ .task = .{ .run = noop } };
    var b: Semaphore.Waiter = .{ .task = .{ .run = noop } };
    var c: Semaphore.Waiter = .{ .task = .{ .run = noop } };
    try testing.expect(sem.acquire(&a));
    try testing.expect(!sem.acquire(&b));
    try testing.expect(!sem.acquire(&c));
    sem.release(); // to b
    try testing.expect(b.task.queued);
    sem.withdraw(&b); // b canceled after wake: its permit goes to c
    try testing.expect(c.task.queued);
    _ = queue.drain();
    sem.release(); // c done
    try testing.expectEqual(@as(usize, 1), sem.available);
}

test "Condition: broadcast wakes every parked waiter once" {
    var queue: RunQueue = .{};
    var cond = Condition.init(&queue);
    var a: Condition.Waiter = .{ .task = .{ .run = noop } };
    var b: Condition.Waiter = .{ .task = .{ .run = noop } };
    cond.wait(&a);
    cond.wait(&b);
    cond.broadcast();
    try testing.expect(a.task.queued and b.task.queued);
    try testing.expectEqual(@as(usize, 2), queue.drain());
    cond.broadcast();
    try testing.expect(queue.isEmpty());
}

test "MockClock: timers fire in deadline order only when time advances" {
    var queue: RunQueue = .{};
    var mock = MockClock.init(&queue);
    const clock = mock.clock();
    var rec: Recorder = .{};
    const T = struct {
        timer: Clock.Timer = .{ .task = .{ .run = run } },
        rec: *Recorder,
        tag: u8,
        fn run(task: *Task) void {
            const timer: *Clock.Timer = @fieldParentPtr("task", task);
            const self: *@This() = @fieldParentPtr("timer", timer);
            self.rec.note(self.tag);
        }
    };
    var late: T = .{ .rec = &rec, .tag = 'l' };
    var early: T = .{ .rec = &rec, .tag = 'e' };
    var canceled: T = .{ .rec = &rec, .tag = 'x' };
    clock.sleep(&late.timer, 2_000);
    clock.sleep(&early.timer, 1_000);
    clock.sleep(&canceled.timer, 1_500);
    clock.cancel(&canceled.timer);
    mock.advance(999);
    _ = queue.drain();
    try testing.expectEqualStrings("", rec.get());
    mock.advance(1_001);
    _ = queue.drain();
    try testing.expectEqualStrings("el", rec.get());
    try testing.expectEqual(@as(u64, 2_000), clock.now());
}

test "timeout = race of a promise and a timer, loser withdrawn" {
    // Eio.Time.with_timeout / Fiber.first: whichever continuation runs first
    // withdraws the other; the fiber struct is finished exactly once.
    var queue: RunQueue = .{};
    var mock = MockClock.init(&queue);
    const clock = mock.clock();
    var p = Promise(u32).init(&queue);
    const Fiber = struct {
        waiter: Promise(u32).Waiter = .{ .task = .{ .run = onValue } },
        timer: Clock.Timer = .{ .task = .{ .run = onTimeout } },
        promise: *Promise(u32),
        clock: Clock,
        result: ?anyerror!u32 = null,
        fn onValue(task: *Task) void {
            const w: *Promise(u32).Waiter = @fieldParentPtr("task", task);
            const self: *@This() = @fieldParentPtr("waiter", w);
            self.clock.cancel(&self.timer);
            self.finish(w.value);
        }
        fn onTimeout(task: *Task) void {
            const t: *Clock.Timer = @fieldParentPtr("task", task);
            const self: *@This() = @fieldParentPtr("timer", t);
            self.promise.withdraw(&self.waiter);
            self.finish(error.Timeout);
        }
        fn finish(self: *@This(), r: anyerror!u32) void {
            std.debug.assert(self.result == null);
            self.result = r;
        }
    };
    var f: Fiber = .{ .promise = &p, .clock = clock };
    try testing.expectEqual(@as(?u32, null), p.wait(&f.waiter));
    clock.sleep(&f.timer, 5_000);
    mock.advance(5_000);
    p.resolve(1); // both ready in the same tick: the first posted wins
    _ = queue.drain();
    try testing.expectError(error.Timeout, f.result.?);
}

fn noop(_: *Task) void {}
