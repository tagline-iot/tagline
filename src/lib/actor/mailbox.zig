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
const core = @import("../async/async_core.zig");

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
