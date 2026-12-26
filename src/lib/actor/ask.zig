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
const core = @import("../async/async_core.zig");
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
            if (p.register(&self.entry)) |e| return .{ .err = switch (e) {
                .closed => .stopped,
                .full => .too_many_pending,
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
            switch (r.send(msg)) {
                .ok => {},
                .err => |e| {
                    self.abandon();
                    return .{ .err = switch (e) {
                        .stopped => .stopped,
                        .mailbox_full => .mailbox_full,
                    } };
                },
            }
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
