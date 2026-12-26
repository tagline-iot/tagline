//! Port of lib/eio_actor/context.ml: the limited per-incarnation context
//! (ADR-0004 §9, §11). It describes the incarnation and owns its timers.
//!
//! Timers deliver their message to the incarnation's own mailbox, handled
//! in mailbox order. Delays are measured on the monotonic clock given at
//! spawn. Starting a timer with an active key replaces it; cancellation
//! takes effect at once, also for queued timer messages (dropped when
//! taken). All timers end with the incarnation, before `onStop`. A
//! `fixed_delay` timer starts its next delay only after its previous message
//! was taken (or lost), so at most one message per timer is queued. At most
//! `max_timers` timers are active.
//!
//! OCaml timer fibers → one heap entry per timer holding a `core.Clock.Timer`;
//! an entry lives while it is in the table, armed, or has a tick queued.
//!
//! Single thread: call only from the actor's own callbacks.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../async/async_core.zig");
const actor_ref = @import("actor_ref.zig");
const result_mod = @import("../result.zig");
const log = @import("log.zig");
const List = std.DoublyLinkedList;

pub const default_max_timers = 64;

pub const TimerMode = union(enum) {
    /// Deliver once, after the initial delay.
    once,
    /// Deliver after the initial delay, then each time `d` seconds after the
    /// previous message was taken for delivery.
    fixed_delay: f64,
};

pub const TimerError = enum {
    /// `max_timers` timers are already active.
    too_many_timers,
    /// The actor was spawned without a clock.
    no_clock,
    /// The incarnation has terminated.
    terminated,
};

pub const TimerResult = result_mod.Result(void, TimerError);
pub const Error = error{InvalidArgument} || Allocator.Error;

pub const EnqueueResult = enum { accepted, lost, closed };

/// Seconds → nanoseconds, truncated like Eio's float conversion.
pub fn toNs(seconds: f64) u64 {
    const ns = seconds * 1e9;
    if (ns >= @as(f64, @floatFromInt(std.math.maxInt(u64)))) return std.math.maxInt(u64);
    return @intFromFloat(ns);
}

fn checkDelay(d: f64) error{InvalidArgument}!void {
    if (!(std.math.isFinite(d) and d >= 0)) return error.InvalidArgument;
}

pub fn Context(comptime Msg: type) type {
    return struct {
        const Self = @This();
        const Ref = actor_ref.Ref(Msg);
        const Env = actor_ref.Envelope(Msg);

        pub const Enqueue = struct {
            context: *anyopaque,
            call: *const fn (*anyopaque, Env) EnqueueResult,
        };

        const Key = union(enum) { named: []u8, anonymous: u64 };

        const Entry = struct {
            node: List.Node = .{},
            owner: *Self,
            key: Key,
            in_table: bool = true,
            timer: core.Clock.Timer = .{ .task = .{ .run = onFire } },
            mode: TimerMode,
            msg: Msg,
            generation: u64,
            tick_out: bool = false,

            fn isLive(e: *const Entry) bool {
                return e.in_table;
            }

            fn keyEql(e: *const Entry, key: Key) bool {
                return switch (key) {
                    .named => |n| e.key == .named and std.mem.eql(u8, e.key.named, n),
                    .anonymous => |a| e.key == .anonymous and e.key.anonymous == a,
                };
            }

            fn arm(e: *Entry, delay: f64) void {
                e.owner.clock.?.sleep(&e.timer, toNs(delay));
            }

            /// The timer fiber's `fire` step.
            fn onFire(task: *core.Task) void {
                const timer: *core.Clock.Timer = @fieldParentPtr("task", task);
                const e: *Entry = @fieldParentPtr("timer", timer);
                const t = e.owner;
                if (!e.isLive()) return t.maybeFree(e);
                const tick: actor_ref.Tick = .{ .context = e, .accept = accept, .lost = lost };
                switch (t.enqueue.call(t.enqueue.context, .{ .timer = .{ .msg = e.msg, .generation = e.generation, .tick = tick } })) {
                    .closed => t.removeEntry(e),
                    .lost => {
                        log.warn("timer_message_lost", .{ .actor = t.self.id(), .generation = t.self.generation });
                        switch (e.mode) {
                            .once => t.removeEntry(e),
                            .fixed_delay => |d| e.arm(d),
                        }
                    },
                    // Fixed delay: the next delay starts once this tick has
                    // been delivered (or lost), never in a burst.
                    .accepted => e.tick_out = true,
                }
            }

            fn accept(ctx: *anyopaque) bool {
                const e: *Entry = @ptrCast(@alignCast(ctx));
                const t = e.owner;
                e.tick_out = false;
                const live = e.isLive();
                if (live) switch (e.mode) {
                    .once => t.removeEntry(e),
                    .fixed_delay => |d| e.arm(d),
                } else t.maybeFree(e);
                return live;
            }

            fn lost(ctx: *anyopaque) void {
                const e: *Entry = @ptrCast(@alignCast(ctx));
                const t = e.owner;
                e.tick_out = false;
                if (e.isLive()) switch (e.mode) {
                    // OCaml: a lost Once tick leaves the timer active.
                    .once => {},
                    .fixed_delay => |d| e.arm(d),
                } else t.maybeFree(e);
            }
        };

        gpa: Allocator,
        name: []const u8,
        self: Ref,
        clock: ?core.Clock,
        /// The incarnation's cancellation context (`Eio.Cancel` of its
        /// fiber): pending `init`/`onEffect` work registers hooks here.
        cancel: *core.Cancel,
        max_timers: usize,
        enqueue: Enqueue,
        table: List = .{},
        count: usize = 0,
        next_anonymous: u64 = 0,
        closed: bool = false,
        /// Completion of a pending `init`/`onEffect` (see Actor).
        completion: Completion,

        pub const Completion = struct {
            context: *anyopaque,
            call: *const fn (*anyopaque, anyerror!void) void,
        };

        pub fn init(gpa: Allocator, name: []const u8, self_ref: Ref, clock: ?core.Clock, cancel: *core.Cancel, max_timers: usize, enqueue: Enqueue, completion: Completion) error{InvalidArgument}!Self {
            if (max_timers == 0) return error.InvalidArgument;
            return .{ .gpa = gpa, .name = name, .self = self_ref, .clock = clock, .cancel = cancel, .max_timers = max_timers, .enqueue = enqueue, .completion = completion };
        }

        /// The reference to this incarnation.
        pub fn selfRef(self: *const Self) Ref {
            return self.self;
        }

        pub fn generation(self: *const Self) u64 {
            return self.self.generation;
        }

        /// Resumes the actor after `init` or `onEffect` returned `.pending`:
        /// exactly once per pending call. `error.Canceled` reports the
        /// cancellation; any other error is a failure of that callback.
        /// Never runs the actor inline.
        pub fn complete(self: *Self, result: anyerror!void) void {
            self.completion.call(self.completion.context, result);
        }

        fn find(self: *Self, key: Key) ?*Entry {
            var it = self.table.first;
            while (it) |node| : (it = node.next) {
                const e: *Entry = @fieldParentPtr("node", node);
                if (e.keyEql(key)) return e;
            }
            return null;
        }

        fn removeEntry(self: *Self, e: *Entry) void {
            if (e.in_table) {
                self.table.remove(&e.node);
                e.in_table = false;
                self.count -= 1;
            }
            self.maybeFree(e);
        }

        fn cancelEntry(self: *Self, e: *Entry) void {
            if (self.clock) |c| c.cancel(&e.timer);
            self.removeEntry(e);
        }

        fn maybeFree(self: *Self, e: *Entry) void {
            if (e.in_table or e.timer.armed or e.timer.task.queued or e.tick_out) return;
            if (e.key == .named) self.gpa.free(e.key.named);
            self.gpa.destroy(e);
        }

        fn addTimer(self: *Self, key: Key, delay: f64, mode: TimerMode, msg: Msg) Allocator.Error!TimerResult {
            if (self.closed) return .{ .err = .terminated };
            if (self.clock == null) return .{ .err = .no_clock };
            const existing = self.find(key);
            if (existing == null and self.count >= self.max_timers) return .{ .err = .too_many_timers };
            const e = try self.gpa.create(Entry);
            errdefer self.gpa.destroy(e);
            const owned: Key = switch (key) {
                .named => |n| .{ .named = try self.gpa.dupe(u8, n) },
                .anonymous => key,
            };
            if (existing) |old| self.cancelEntry(old);
            e.* = .{ .owner = self, .key = owned, .mode = mode, .msg = msg, .generation = self.self.generation };
            self.table.append(&e.node);
            self.count += 1;
            e.arm(delay);
            return .{ .ok = {} };
        }

        /// `start_timer ~key ~mode ~delay msg`. `error.InvalidArgument` if
        /// `delay` is negative or not finite, or `fixed_delay d` with `d`
        /// not finite and positive.
        pub fn startTimer(self: *Self, key: []const u8, mode: TimerMode, delay: f64, msg: Msg) Error!TimerResult {
            try checkDelay(delay);
            switch (mode) {
                .once => {},
                .fixed_delay => |d| if (!(std.math.isFinite(d) and d > 0)) return error.InvalidArgument,
            }
            return self.addTimer(.{ .named = @constCast(key) }, delay, mode, msg);
        }

        /// An anonymous `once` timer, cancelled only by `cancelAllTimers`
        /// and termination.
        pub fn scheduleOnce(self: *Self, delay: f64, msg: Msg) Error!TimerResult {
            try checkDelay(delay);
            const n = self.next_anonymous;
            const r = try self.addTimer(.{ .anonymous = n }, delay, .once, msg);
            if (r == .ok) self.next_anonymous = n + 1;
            return r;
        }

        /// Cancels the named timer, if active. Idempotent.
        pub fn cancelTimer(self: *Self, key: []const u8) void {
            if (self.find(.{ .named = @constCast(key) })) |e| self.cancelEntry(e);
        }

        /// Cancels every active timer; new ones may be started afterwards.
        pub fn cancelAllTimers(self: *Self) void {
            while (self.table.first) |node| {
                const e: *Entry = @fieldParentPtr("node", node);
                self.cancelEntry(e);
            }
        }

        pub fn isTimerActive(self: *Self, key: []const u8) bool {
            return self.find(.{ .named = @constCast(key) }) != null;
        }

        pub fn activeTimers(self: *const Self) usize {
            return self.count;
        }

        /// `Private.terminate`: cancels every timer and refuses new ones.
        pub fn terminate(self: *Self) void {
            self.closed = true;
            self.cancelAllTimers();
        }
    };
}

// PORT STATUS
// source: lib/eio_actor/context.ml
// status: complete
// deviations: timer fibers → heap entries with a `core.Clock.Timer` (freed
//   when no longer in the table, armed or queued); Invalid_argument →
//   error.InvalidArgument, allocation failure → error.OutOfMemory; the
//   switch argument is replaced by the incarnation's `cancel` context;
//   `complete` added for pending init/onEffect (Eio direct-style suspension).
