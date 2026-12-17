//! Port of lib/eio_actor/actor_ref.ml: typed actor references
//! (ADR-0004 §5.1).
//!
//! A reference carries the actor's slot and the generation it was issued
//! for. A send through a reference whose generation is no longer current
//! returns `stopped`: a stale reference never reaches a restarted
//! incarnation. References are plain values and may be copied freely, but
//! (no GC) they must not be used after the slot's owner — the unsupervised
//! actor, or the supervisor — has been destroyed.

const std = @import("std");
const core = @import("../async/async_core.zig");
const mailbox_mod = @import("mailbox.zig");
const DeadLetters = @import("dead_letters.zig");
const result_mod = @import("../result.zig");
const List = std.DoublyLinkedList;

pub const SendError = enum {
    /// The incarnation has stopped, failed, been cancelled or replaced, or
    /// its mailbox is closed.
    stopped,
    /// The mailbox is at capacity (reject, wait with `send`, drop_newest).
    mailbox_full,
};

pub const SendResult = result_mod.Result(void, SendError);

/// The timer-side handle of a timer message (see Context).
pub const Tick = struct {
    context: *anyopaque,
    /// Taken from the mailbox: true if the timer is still the live one for
    /// its key (the message is handled), false if cancelled or replaced.
    accept: *const fn (*anyopaque) bool,
    /// Evicted or discarded before delivery.
    lost: *const fn (*anyopaque) void,
};

/// Correlation ids are process-wide so they stay unique across actors.
var next_correlation: std.atomic.Value(u64) = .init(1);

/// A pending ask registered with an incarnation. Owned by the asker
/// (intrusive: registering never allocates).
pub const PendingEntry = struct {
    node: List.Node = .{},
    correlation_id: u64 = 0,
    registered: bool = false,
    /// Called once if the incarnation terminates while registered. Must not
    /// block, and must not run user continuations inline.
    fail: *const fn (*PendingEntry) void,
};

/// A termination hook (registry removal). Owned by the registrant.
pub const Hook = struct {
    node: List.Node = .{},
    registered: bool = false,
    owner: ?*Pending = null,
    run: *const fn (*Hook) void,

    /// Cancels the registration (the function `on_terminate` returns).
    /// Idempotent.
    pub fn cancel(hook: *Hook) void {
        if (!hook.registered) return;
        hook.owner.?.hooks.remove(&hook.node);
        hook.registered = false;
        hook.owner = null;
    }
};

/// The pending asks and termination hooks of one incarnation.
pub const Pending = struct {
    max: usize,
    count: usize = 0,
    entries: List = .{},
    hooks: List = .{},
    closed: bool = false,

    pub const RegisterError = enum { closed, full };

    /// Records `entry` under a fresh, process-unique correlation id.
    pub fn register(self: *Pending, entry: *PendingEntry) ?RegisterError {
        if (self.closed) return .closed;
        if (self.count >= self.max) return .full;
        entry.correlation_id = next_correlation.fetchAdd(1, .monotonic);
        entry.registered = true;
        self.entries.append(&entry.node);
        self.count += 1;
        return null;
    }

    /// The registered entry with this correlation id, if any (linear in
    /// the pending asks, bounded by `max`).
    pub fn find(self: *Pending, correlation_id: u64) ?*PendingEntry {
        var it = self.entries.first;
        while (it) |node| : (it = node.next) {
            const entry: *PendingEntry = @fieldParentPtr("node", node);
            if (entry.correlation_id == correlation_id) return entry;
        }
        return null;
    }

    /// Idempotent.
    pub fn unregister(self: *Pending, entry: *PendingEntry) void {
        if (!entry.registered) return;
        self.entries.remove(&entry.node);
        entry.registered = false;
        self.count -= 1;
    }

    /// Refuses new registrations, fails every registered ask in
    /// correlation-id (= registration) order, then runs the hooks in
    /// registration order.
    fn close(self: *Pending) void {
        if (self.closed) return;
        self.closed = true;
        while (self.entries.popFirst()) |node| {
            const entry: *PendingEntry = @fieldParentPtr("node", node);
            entry.registered = false;
            self.count -= 1;
            entry.fail(entry);
        }
        while (self.hooks.popFirst()) |node| {
            const hook: *Hook = @fieldParentPtr("node", node);
            hook.registered = false;
            hook.owner = null;
            hook.run(hook);
        }
    }
};

pub fn Envelope(comptime Msg: type) type {
    return union(enum) {
        message: Msg,
        timer: struct { msg: Msg, generation: u64, tick: Tick },
    };
}

pub fn Slot(comptime Msg: type) type {
    return struct {
        const Self = @This();
        pub const Mbox = mailbox_mod.Mailbox(Envelope(Msg));
        pub const Incarnation = struct { mailbox: *Mbox, pending: *Pending };
        pub const DeadFn = struct {
            context: *anyopaque,
            call: *const fn (*anyopaque, generation: u64, DeadLetters.Cause, *const Msg) void,
        };
        pub const RejectedFn = struct {
            context: *anyopaque,
            call: *const fn (*anyopaque) void,
        };

        id: []const u8,
        queue: *core.RunQueue,
        /// 0 until the first incarnation is installed.
        current: u64 = 0,
        incarnation: ?Incarnation = null,
        on_dead: ?DeadFn = null,
        on_rejected: ?RejectedFn = null,

        /// `Private.slot`: no incarnation installed, every send `stopped`.
        /// `id` must outlive the slot.
        pub fn init(queue: *core.RunQueue, id: []const u8, on_dead: ?DeadFn, on_rejected: ?RejectedFn) Self {
            return .{ .id = id, .queue = queue, .on_dead = on_dead, .on_rejected = on_rejected };
        }

        /// `Private.install`: `mailbox` and `pending` become the current
        /// incarnation's under the next generation.
        pub fn install(self: *Self, mailbox: *Mbox, pending: *Pending) Ref(Msg) {
            self.current += 1;
            self.incarnation = .{ .mailbox = mailbox, .pending = pending };
            return .{ .slot = self, .generation = self.current };
        }

        /// Forgets the incarnation's storage before it is freed; sends
        /// through its references return `stopped` from then on.
        pub fn uninstall(self: *Self, generation: u64) void {
            if (self.current == generation) self.incarnation = null;
        }

        /// The open pending table of `generation`, if it is the current,
        /// live incarnation (reply lookup; type-erased for `Ask.ReplyTo`).
        pub fn pendingFor(ctx: *anyopaque, generation: u64) ?*Pending {
            const self: *Self = @ptrCast(@alignCast(ctx));
            if (generation != self.current) return null;
            const inc = self.incarnation orelse return null;
            if (inc.pending.closed) return null;
            return inc.pending;
        }

        /// `Private.current`.
        pub fn currentRef(self: *Self) ?Ref(Msg) {
            if (self.current == 0) return null;
            return .{ .slot = self, .generation = self.current };
        }
    };
}

pub fn Ref(comptime Msg: type) type {
    return struct {
        const Self = @This();
        const S = Slot(Msg);
        const E = Envelope(Msg);

        slot: *S,
        generation: u64,

        fn target(self: Self) ?S.Incarnation {
            if (self.generation != self.slot.current) return null;
            return self.slot.incarnation;
        }

        fn dead(self: Self, cause: DeadLetters.Cause, msg: *const Msg) void {
            if (self.slot.on_dead) |f| f.call(f.context, self.generation, cause, msg);
        }

        /// `Private.evicted`: a user message evicted under drop_oldest is a
        /// dead letter; a timer tick is released.
        pub fn evicted(self: Self, env: E) void {
            switch (env) {
                .message => |m| self.dead(.dropped_oldest, &m),
                .timer => |t| t.tick.lost(t.tick.context),
            }
        }

        fn resultOf(self: Self, msg: *const Msg, r: S.Mbox.Result) SendResult {
            return switch (r) {
                .accepted => .{ .ok = {} },
                .dropped_oldest => |old| blk: {
                    self.evicted(old);
                    break :blk .{ .ok = {} };
                },
                .dropped_newest => blk: {
                    self.dead(.dropped_newest, msg);
                    break :blk .{ .err = .mailbox_full };
                },
                .mailbox_full => blk: {
                    if (self.slot.on_rejected) |f| f.call(f.context);
                    break :blk .{ .err = .mailbox_full };
                },
                .stopped => self.stale(msg),
            };
        }

        fn stale(self: Self, msg: *const Msg) SendResult {
            self.dead(.stopped_recipient, msg);
            return .{ .err = .stopped };
        }

        /// Never blocks or yields.
        pub fn send(self: Self, msg: Msg) SendResult {
            const inc = self.target() orelse return self.stale(&msg);
            return self.resultOf(&msg, inc.mailbox.send(.{ .message = msg }));
        }

        /// `send`, except under the `wait` policy at capacity: parks
        /// `waiter` and returns null; call again with the same message when
        /// its task runs (a waiting sender wakes with `stopped` when the
        /// actor stops). Withdraw the waiter from the mailbox to cancel with
        /// `cancelWait`.
        pub fn sendWait(self: Self, msg: Msg, waiter: *core.Condition.Waiter) ?SendResult {
            const inc = self.target() orelse return self.stale(&msg);
            const r = inc.mailbox.sendWait(.{ .message = msg }, waiter) orelse return null;
            return self.resultOf(&msg, r);
        }

        /// Cancels a parked `sendWait` (Eio cancellation of the sender).
        pub fn cancelWait(self: Self, waiter: *core.Condition.Waiter) void {
            // Parked only in the current incarnation's mailbox: a closed
            // (older) mailbox has already woken its waiters.
            if (waiter.parked) self.target().?.mailbox.not_full.withdraw(waiter) else self.slot.queue.withdraw(&waiter.task);
        }

        /// The actor's identity "NAME#N", the same for every generation.
        pub fn id(self: Self) []const u8 {
            return self.slot.id;
        }

        /// Same actor and same generation.
        pub fn eql(a: Self, b: Self) bool {
            return a.slot == b.slot and a.generation == b.generation;
        }

        /// `pp`: "NAME#N/gG"; never a payload.
        pub fn format(self: Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.print("{s}/g{d}", .{ self.slot.id, self.generation });
        }

        /// `Private.pending`: the open pending table of the reference's
        /// incarnation, or null if stale or terminated.
        pub fn pending(self: Self) ?*Pending {
            const inc = self.target() orelse return null;
            if (inc.pending.closed) return null;
            return inc.pending;
        }

        pub fn pendingCount(self: Self) usize {
            const inc = self.target() orelse return 0;
            return inc.pending.count;
        }

        /// `Private.close_pending`: once, when the incarnation terminates.
        pub fn closePending(self: Self) void {
            const inc = self.target() orelse return;
            inc.pending.close();
        }

        /// `Private.is_live`.
        pub fn isLive(self: Self) bool {
            return self.pending() != null;
        }

        /// `Private.on_terminate`: `hook.run` is called once when the
        /// incarnation terminates. False if the reference is not live.
        /// Cancel with `hook.cancel()`.
        pub fn onTerminate(self: Self, hook: *Hook) bool {
            const p = self.pending() orelse return false;
            std.debug.assert(!hook.registered);
            hook.registered = true;
            hook.owner = p;
            p.hooks.append(&hook.node);
            return true;
        }
    };
}

// PORT STATUS
// source: lib/eio_actor/actor_ref.ml
// status: complete
// deviations: `send_wait` suspension → parked waiter + retry; pending asks
//   and termination hooks are intrusive caller-owned nodes (no Hashtbl, no
//   allocation; registration order = correlation order); `Private.*` are
//   methods on `Slot`/`Ref`; `pp` → `format`; references must not outlive
//   the slot owner (no GC).
