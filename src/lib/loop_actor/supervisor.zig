//! Port of lib/eio_actor/supervisor.ml: restart policies, failure
//! strategies, restart limits and backoff (ADR-0004 §8).
//!
//! Two layers: a pure decision layer (`decide`, `backoffDelay`, `History`)
//! that reads no clock and no global random; and a runner (`Supervisor`,
//! `startChild`) that owns child actors and applies the decisions on the
//! loop. See the OCaml interface for the decision rules; they are unchanged.
//!
//! Runner: each child has a management state machine (OCaml: a fiber on the
//! supervisor's switch). Incarnations run on the supervisor's scope; a failed
//! incarnation never fails the scope. Restart decisions are taken after the
//! incarnation has completely terminated. Cancellation of the scope cancels
//! every incarnation, is reported as `cancelled`, and counts neither as a
//! failure nor as a restart.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../async/async_core.zig");
const actor_mod = @import("actor.zig");
const actor_ref = @import("actor_ref.zig");
const context_mod = @import("context.zig");
const mailbox_mod = @import("mailbox.zig");
const DeadLetters = @import("dead_letters.zig");
const Scope = @import("scope.zig");
const log = @import("log.zig");
const result_mod = @import("../result.zig");
const List = std.DoublyLinkedList;

const ExitReason = actor_mod.ExitReason;
const Termination = actor_mod.Termination;

pub const RestartPolicy = enum {
    /// Restart after any termination except cancellation.
    permanent,
    /// Restart after a failure, not after a normal exit.
    transient,
    /// Never restart.
    temporary,
};

pub const FailureStrategy = enum {
    /// Drop the failing message and keep the last committed state.
    @"resume",
    restart,
    /// The default for unexpected errors (ADR §8).
    stop,
    escalate,
};

pub const RestartLimit = struct { max_restarts: usize, window: f64 };

pub const Backoff = struct {
    initial_delay: f64,
    max_delay: f64,
    multiplier: f64,
    jitter: f64,
};

pub const OnLimit = enum { stop, escalate };

pub const Config = struct {
    restart: RestartPolicy = .transient,
    strategy: FailureStrategy = .stop,
    limit: RestartLimit = default_limit,
    backoff: Backoff = default_backoff,
    on_limit: OnLimit = .escalate,
};

pub const default_limit: RestartLimit = .{ .max_restarts = 5, .window = 60 };
pub const default_backoff: Backoff = .{ .initial_delay = 0.1, .max_delay = 30, .multiplier = 2, .jitter = 0.2 };
pub const default_config: Config = .{};

/// The history keeps at most this many restart instants, so
/// `limit.max_restarts` may not exceed it.
pub const max_history = 64;

fn finite(x: f64) bool {
    return std.math.isFinite(x);
}

pub fn validateConfig(c: Config) error{InvalidArgument}!void {
    const l = c.limit;
    const b = c.backoff;
    if (l.max_restarts == 0 or l.max_restarts > max_history) return error.InvalidArgument;
    if (!(finite(l.window) and l.window > 0)) return error.InvalidArgument;
    if (!(finite(b.initial_delay) and b.initial_delay >= 0)) return error.InvalidArgument;
    if (!(finite(b.max_delay) and b.max_delay >= b.initial_delay)) return error.InvalidArgument;
    if (!(finite(b.multiplier) and b.multiplier >= 1)) return error.InvalidArgument;
    if (!(b.jitter >= 0 and b.jitter <= 1)) return error.InvalidArgument;
}

// --- pure decisions --------------------------------------------------------

/// Restart instants (monotonic ns) within the window, newest first.
pub const History = struct {
    buf: [max_history]u64 = undefined,
    len: usize = 0,

    pub const empty: History = .{};

    pub fn items(self: *const History) []const u64 {
        return self.buf[0..self.len];
    }

    fn prune(self: History, c: Config, now: u64) History {
        var out: History = .{};
        for (self.items()) |t| if (secondsBetween(now, t) < c.limit.window) {
            out.buf[out.len] = t;
            out.len += 1;
        };
        return out;
    }

    fn push(self: History, now: u64) History {
        var out: History = .{};
        out.buf[0] = now;
        const keep = @min(self.len, max_history - 1);
        @memcpy(out.buf[1 .. keep + 1], self.buf[0..keep]);
        out.len = keep + 1;
        return out;
    }
};

fn secondsBetween(a: u64, b: u64) f64 {
    const d = if (a > b) a - b else b - a;
    return @as(f64, @floatFromInt(d)) / 1e9;
}

pub fn restartsInWindow(c: Config, h: History, now: u64) usize {
    return h.prune(c, now).len;
}

pub const Decision = union(enum) {
    resume_child,
    /// `attempt` counts the restarts in the window including this one.
    restart_child: struct { delay: f64, attempt: usize },
    stop_child,
    escalate_failure,
    limit_exceeded: OnLimit,

    /// `pp_decision`.
    pub fn format(self: Decision, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .resume_child => try w.writeAll("resume"),
            .restart_child => |r| {
                try w.print("restart (attempt {d}, after ", .{r.attempt});
                try @import("../compat/ocaml_fmt.zig").writeG(w, r.delay, 6);
                try w.writeAll("s)");
            },
            .stop_child => try w.writeAll("stop"),
            .escalate_failure => try w.writeAll("escalate"),
            .limit_exceeded => |l| try w.print("limit exceeded: {s}", .{@tagName(l)}),
        }
    }
};

fn checkRandom(r: f64) error{InvalidArgument}!void {
    if (!(r >= 0 and r <= 1)) return error.InvalidArgument;
}

/// `min max_delay (base * (1 + jitter * (2 random - 1)))`, at least 0,
/// with `base = min max_delay (initial_delay * multiplier^(attempt-1))`.
pub fn backoffDelay(b: Backoff, attempt: usize, random: f64) error{InvalidArgument}!f64 {
    if (attempt < 1) return error.InvalidArgument;
    try checkRandom(random);
    const base = @min(b.max_delay, b.initial_delay * std.math.pow(f64, b.multiplier, @floatFromInt(attempt - 1)));
    const jittered = base * (1 + b.jitter * (2 * random - 1));
    return @max(0, @min(b.max_delay, jittered));
}

pub const Decided = struct { decision: Decision, history: History };

/// `decide config history ~now ~random ?resumable reason`.
pub fn decide(c: Config, h0: History, now: u64, random: f64, resumable: bool, reason: ExitReason) error{InvalidArgument}!Decided {
    try validateConfig(c);
    try checkRandom(random);
    const h = h0.prune(c, now);
    const Restart = struct {
        fn go(cc: Config, hh: History, n: u64, r: f64) error{InvalidArgument}!Decided {
            if (hh.len >= cc.limit.max_restarts) return .{ .decision = .{ .limit_exceeded = cc.on_limit }, .history = hh };
            const attempt = hh.len + 1;
            return .{ .decision = .{ .restart_child = .{ .delay = try backoffDelay(cc.backoff, attempt, r), .attempt = attempt } }, .history = hh.push(n) };
        }
    };
    return switch (reason) {
        .cancelled => .{ .decision = .stop_child, .history = h },
        .normal => switch (c.restart) {
            .permanent => Restart.go(c, h, now, random),
            .transient, .temporary => .{ .decision = .stop_child, .history = h },
        },
        .crashed => switch (c.strategy) {
            .@"resume" => .{ .decision = if (resumable) .resume_child else .stop_child, .history = h },
            .stop => .{ .decision = .stop_child, .history = h },
            .escalate => .{ .decision = .escalate_failure, .history = h },
            .restart => switch (c.restart) {
                .temporary => .{ .decision = .stop_child, .history = h },
                .permanent, .transient => Restart.go(c, h, now, random),
            },
        },
    };
}

// --- runner ----------------------------------------------------------------

pub const Outcome = union(enum) {
    /// `stop` was called.
    shut_down,
    /// A child escalated; its last incarnation's notice.
    escalated: Termination,
    cancelled_by_switch,
};

pub const StartError = enum { supervisor_stopped, too_many_children };

/// The type-erased view of a child the supervisor needs.
const ChildBase = struct {
    live_node: List.Node = .{},
    all_node: List.Node = .{},
    live: bool = false,
    stop_entry: *const fn (*ChildBase, []const u8) void,
    depth_entry: *const fn (*ChildBase) usize,
    destroy_entry: *const fn (*ChildBase) void,
};

pub const Random = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque) f64,
};

pub const OnEscalate = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, Termination) void,
};

pub const CreateOptions = struct {
    name: []const u8 = "supervisor",
    max_children: usize = 1024,
    /// Jitter values in [0, 1]; default: a supervisor-private PRNG.
    random: ?Random = null,
    on_escalate: ?OnEscalate = null,
};

pub const Supervisor = struct {
    gpa: Allocator,
    queue: *core.RunQueue,
    scope: *Scope,
    clock: core.Clock,
    name: []u8,
    random: ?Random,
    prng: std.Random.DefaultPrng,
    max_children: usize,
    on_escalate: ?OnEscalate,
    live: List = .{},
    live_count: usize = 0,
    all: List = .{},
    ending: ?Outcome = null,
    restart_total: u64 = 0,
    failure_total: u64 = 0,
    send_rejected_total: u64 = 0,
    ended: core.Promise(Outcome),

    /// `create ~sw ~clock ()`. `error.InvalidArgument` if `max_children`
    /// is zero. Heap-allocated: children point at it.
    pub fn create(gpa: Allocator, queue: *core.RunQueue, scope: *Scope, clock: core.Clock, opts: CreateOptions) (error{InvalidArgument} || Allocator.Error)!*Supervisor {
        if (opts.max_children == 0) return error.InvalidArgument;
        const self = try gpa.create(Supervisor);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .queue = queue,
            .scope = scope,
            .clock = clock,
            .name = try gpa.dupe(u8, opts.name),
            .random = opts.random,
            .prng = .init(clock.now() ^ @intFromPtr(self)),
            .max_children = opts.max_children,
            .on_escalate = opts.on_escalate,
            .ended = .init(queue),
        };
        return self;
    }

    /// Frees the supervisor and every child handle. Every child must have
    /// terminated for good (`outcome() != null` or no child started).
    pub fn destroy(self: *Supervisor) void {
        std.debug.assert(self.live_count == 0);
        while (self.all.popFirst()) |node| {
            const c: *ChildBase = @fieldParentPtr("all_node", node);
            c.destroy_entry(c);
        }
        self.gpa.free(self.name);
        self.gpa.destroy(self);
    }

    fn drawRandom(self: *Supervisor) f64 {
        if (self.random) |r| return r.call(r.context);
        return self.prng.random().float(f64);
    }

    pub fn outcome(self: *const Supervisor) ?Outcome {
        return if (self.ended.isResolved()) self.ending else null;
    }

    /// `await`: the outcome now, or null after parking `waiter`.
    pub fn wait(self: *Supervisor, waiter: *core.Promise(Outcome).Waiter) ?Outcome {
        return self.ended.wait(waiter);
    }

    pub fn childCount(self: *const Supervisor) usize {
        return self.live_count;
    }

    pub fn mailboxDepth(self: *Supervisor) usize {
        var n: usize = 0;
        var it = self.live.first;
        while (it) |node| : (it = node.next) {
            const c: *ChildBase = @fieldParentPtr("live_node", node);
            n += c.depth_entry(c);
        }
        return n;
    }

    fn checkEnded(self: *Supervisor) void {
        if (self.ending) |o| if (self.live_count == 0) {
            _ = self.ended.tryResolve(o);
        };
    }

    fn stopAll(self: *Supervisor, reason: []const u8) void {
        var it = self.live.first;
        while (it) |node| {
            it = node.next;
            const c: *ChildBase = @fieldParentPtr("live_node", node);
            c.stop_entry(c, reason);
        }
    }

    /// Stops every child (no restarts) and refuses new children; idempotent.
    pub fn stop(self: *Supervisor) void {
        if (self.ending == null) {
            self.ending = .shut_down;
            log.debug("supervisor_stopping", .{ .name = self.name });
            self.stopAll("supervisor stopped");
        }
        self.checkEnded();
    }

    fn escalate(self: *Supervisor, notice: Termination) void {
        if (self.ending == null) {
            self.ending = .{ .escalated = notice };
            log.err("supervisor_escalated", .{ .name = self.name, .id = notice.id, .generation = notice.generation, .reason = @tagName(notice.reason) });
            if (self.on_escalate) |f| f.call(f.context, notice);
            self.stopAll("supervisor escalated");
        }
        self.checkEnded();
    }

    /// `start_child`: a supervised child (generation 1). `opts.clock` is
    /// ignored: timers run on the supervisor's clock. The first incarnation
    /// runs before this returns, so `ref` is valid.
    pub fn startChild(
        self: *Supervisor,
        comptime Impl: type,
        impl: *Impl,
        config: Config,
        opts: actor_mod.Options,
    ) (actor_mod.SpawnError)!result_mod.Result(*Child(Impl), StartError) {
        try validateConfig(config);
        if (opts.capacity == 0 or opts.max_watchers == 0 or opts.max_pending_asks == 0 or opts.max_timers == 0) return error.InvalidArgument;
        if (self.ending != null) return .{ .err = .supervisor_stopped };
        if (self.live_count >= self.max_children) return .{ .err = .too_many_children };
        try self.scope.check();
        const c = try Child(Impl).create(self, impl, config, opts);
        self.all.append(&c.base.all_node);
        self.live.append(&c.base.live_node);
        c.base.live = true;
        self.live_count += 1;
        self.scope.enter();
        try self.scope.cancel_ctx.register(&c.scope_hook);
        c.incarnation();
        return .{ .ok = c };
    }
};

/// A supervised child: a stable handle over all of its incarnations.
pub fn Child(comptime Impl: type) type {
    return struct {
        const Self = @This();
        const Msg = Impl.Msg;
        const A = actor_mod.Actor(Msg);

        base: ChildBase = .{ .stop_entry = stopEntry, .depth_entry = depthEntry, .destroy_entry = destroyEntry },
        sup: *Supervisor,
        cid: []u8,
        cname: []u8,
        config: Config,
        slot: A.Slot,
        dead: actor_mod.DeadLetterFn(Impl),
        impl: *Impl,
        opts: actor_mod.Options,
        current: ?*A = null,
        restarting: bool = false,
        stop_requested: ?[]const u8 = null,
        history: History = .empty,
        restart_count: usize = 0,
        last_notice: ?Termination = null,
        watchers: actor_mod.Watchers,
        final: ?ExitReason = null,
        finished: core.Promise(ExitReason),
        term_waiter: core.Promise(ExitReason).Waiter = .{ .task = .{ .run = onIncarnationEnded } },
        backoff_timer: core.Clock.Timer = .{ .task = .{ .run = onBackoffTimer } },
        wake_task: core.Task = .{ .run = onWake },
        last_reason: ?ExitReason = null,
        scope_hook: core.Cancel.Hook = .{ .fire = onScopeCancel },

        fn create(sup: *Supervisor, impl: *Impl, config: Config, opts: actor_mod.Options) Allocator.Error!*Self {
            const gpa = sup.gpa;
            const c = try gpa.create(Self);
            errdefer gpa.destroy(c);
            const cid = try actor_mod.freshId(gpa, opts.name);
            errdefer gpa.free(cid);
            const cname = try gpa.dupe(u8, opts.name);
            c.* = .{
                .sup = sup,
                .cid = cid,
                .cname = cname,
                .config = config,
                .slot = undefined,
                .dead = .{ .dead_letters = opts.dead_letters, .impl = impl, .id = cid },
                .impl = impl,
                .opts = opts,
                .watchers = .{ .max = opts.max_watchers },
                .finished = .init(sup.queue),
            };
            c.opts.clock = sup.clock;
            c.slot = .init(sup.queue, cid, c.dead.hook(), .{ .context = sup, .call = onRejected });
            return c;
        }

        fn onRejected(ctx: *anyopaque) void {
            const sup: *Supervisor = @ptrCast(@alignCast(ctx));
            sup.send_rejected_total += 1;
        }

        fn of(base: *ChildBase) *Self {
            return @fieldParentPtr("base", base);
        }

        fn stopEntry(base: *ChildBase, reason: []const u8) void {
            of(base).stopChild(reason);
        }

        fn depthEntry(base: *ChildBase) usize {
            const c = of(base);
            const a = c.current orelse return 0;
            return if (a.exitReason() == null) a.mailboxStats().depth else 0;
        }

        fn destroyEntry(base: *ChildBase) void {
            const c = of(base);
            const gpa = c.sup.gpa;
            if (c.current) |a| a.destroy();
            gpa.free(c.cid);
            gpa.free(c.cname);
            gpa.destroy(c);
        }

        /// The reference to the most recent incarnation.
        pub fn ref(c: *Self) A.Ref {
            return c.slot.currentRef().?;
        }

        pub fn id(c: *const Self) []const u8 {
            return c.cid;
        }

        pub fn childName(c: *const Self) []const u8 {
            return c.cname;
        }

        pub fn generation(c: *Self) u64 {
            return c.ref().generation;
        }

        pub fn restarts(c: *const Self) usize {
            return c.restart_count;
        }

        pub fn exitReason(c: *const Self) ?ExitReason {
            return c.final;
        }

        /// The most recent incarnation's lifecycle, or `restarting`.
        pub fn lifecycle(c: *const Self) actor_mod.Lifecycle {
            if (c.restarting) return .restarting;
            return if (c.current) |a| a.lifecycle else .starting;
        }

        pub fn mailboxStats(c: *const Self) mailbox_mod.Stats {
            return c.current.?.mailboxStats();
        }

        /// `await_child`: the final reason now, or null after parking.
        pub fn awaitChild(c: *Self, waiter: *core.Promise(ExitReason).Waiter) ?ExitReason {
            return c.finished.wait(waiter);
        }

        /// Stops the current incarnation (or cancels a pending restart) and
        /// never restarts the child. Idempotent.
        pub fn stopChild(c: *Self, reason: ?[]const u8) void {
            if (c.stop_requested != null or c.final != null) return;
            c.stop_requested = reason orelse "stopped";
            if (c.restarting) {
                // Wake the backoff wait (`Promise.await c.wake`).
                c.sup.clock.cancel(&c.backoff_timer);
                c.sup.queue.post(&c.wake_task);
            } else if (c.current) |a| a.stop(c.stop_requested);
        }

        /// `watch`: one notice per incarnation that terminates after the
        /// registration, until the child has terminated for good; at once
        /// with the last notice if it already has.
        pub fn watch(c: *Self, w: *actor_mod.Watcher) ?actor_mod.WatchError {
            if (c.final != null) if (c.last_notice) |n| {
                w.active = true;
                w.fire(n);
                return null;
            };
            return c.watchers.add(w);
        }

        fn notifyWatchers(c: *Self, notice: Termination) void {
            c.last_notice = notice;
            c.watchers.notifyEach(notice);
        }

        fn termination(c: *Self, a: *A, reason: ExitReason) Termination {
            return .{ .id = c.cid, .name = c.cname, .generation = a.generation(), .reason = reason };
        }

        /// The child has terminated for good. Never yields.
        fn finish(c: *Self, reason: ExitReason) void {
            const sup = c.sup;
            c.restarting = false;
            c.final = reason;
            c.watchers.clear();
            sup.scope.cancel_ctx.unregister(&c.scope_hook);
            if (c.base.live) {
                sup.live.remove(&c.base.live_node);
                c.base.live = false;
                sup.live_count -= 1;
            }
            _ = c.finished.tryResolve(reason);
            sup.checkEnded();
            sup.scope.exit();
        }

        fn onFailure(ctx: *anyopaque, e: anyerror) actor_mod.FailureAction {
            const c: *Self = @ptrCast(@alignCast(ctx));
            const sup = c.sup;
            const d = decide(c.config, c.history, sup.clock.now(), sup.drawRandom(), true, .{ .crashed = e }) catch return .terminate;
            if (d.decision == .resume_child) {
                sup.failure_total += 1;
                return .@"resume";
            }
            return .terminate;
        }

        /// Starts the next incarnation and waits for its termination.
        fn incarnation(c: *Self) void {
            const sup = c.sup;
            const on_failure: ?actor_mod.OnFailure = if (c.config.strategy == .@"resume") .{ .context = c, .call = onFailure } else null;
            if (c.current) |old| old.destroy();
            c.current = null;
            const a = actor_mod.spawnIn(Impl, sup.gpa, sup.queue, sup.scope, &c.slot, &c.dead, c.impl, c.opts, on_failure) catch |e| {
                // Allocation failure or a cancelled scope: the child ends.
                log.err("supervisor_spawn_failed", .{ .name = sup.name, .id = c.cid, .@"error" = @errorName(e) });
                return c.finish(if (e == error.Canceled) .cancelled else .{ .crashed = e });
            };
            c.current = a;
            c.restarting = false;
            if (c.stop_requested) |reason| a.stop(reason);
            if (a.awaitTermination(&c.term_waiter)) |reason| c.after(a, reason);
        }

        fn onIncarnationEnded(task: *core.Task) void {
            const w: *core.Promise(ExitReason).Waiter = @fieldParentPtr("task", task);
            const c: *Self = @fieldParentPtr("term_waiter", w);
            c.after(c.current.?, w.value);
        }

        fn after(c: *Self, a: *A, reason: ExitReason) void {
            const sup = c.sup;
            if (sup.scope.isCancelled()) return c.cancelled();
            if (reason == .crashed) sup.failure_total += 1;
            c.last_reason = reason;
            const notice = c.termination(a, reason);
            c.notifyWatchers(notice);
            if (c.stop_requested != null) return c.finish(reason);
            const d = decide(c.config, c.history, sup.clock.now(), sup.drawRandom(), false, reason) catch unreachable; // validated at start
            c.history = d.history;
            switch (d.decision) {
                .restart_child => |r| {
                    c.restarting = true;
                    log.info("supervisor_restarting", .{ .name = sup.name, .id = c.cid, .generation = notice.generation, .reason = @tagName(reason), .delay = r.delay, .attempt = r.attempt });
                    sup.clock.sleep(&c.backoff_timer, context_mod.toNs(r.delay));
                },
                .resume_child, .stop_child => c.finish(reason),
                .limit_exceeded => |l| {
                    log.warn("supervisor_restart_limit_exceeded", .{ .name = sup.name, .id = c.cid, .action = @tagName(l) });
                    c.finish(reason);
                    if (l == .escalate) sup.escalate(notice);
                },
                .escalate_failure => {
                    c.finish(reason);
                    sup.escalate(notice);
                },
            }
        }

        fn onBackoffTimer(task: *core.Task) void {
            const t: *core.Clock.Timer = @fieldParentPtr("task", task);
            const c: *Self = @fieldParentPtr("backoff_timer", t);
            c.afterBackoff();
        }

        fn onWake(task: *core.Task) void {
            const c: *Self = @fieldParentPtr("wake_task", task);
            c.afterBackoff();
        }

        /// `Fiber.first (sleep delay) (await wake)` has returned.
        fn afterBackoff(c: *Self) void {
            const sup = c.sup;
            if (!c.restarting or c.final != null) return;
            sup.clock.cancel(&c.backoff_timer);
            sup.queue.withdraw(&c.wake_task);
            if (sup.scope.isCancelled()) return c.cancelled();
            if (c.stop_requested == null) {
                c.restart_count += 1;
                sup.restart_total += 1;
                c.incarnation();
            } else c.finish(c.last_reason.?);
        }

        /// The management fiber was cancelled with the supervisor's scope.
        fn cancelled(c: *Self) void {
            const sup = c.sup;
            if (c.current) |a| if (c.final == null and !c.restarting) c.notifyWatchers(c.termination(a, .cancelled));
            if (sup.ending == null) sup.ending = .cancelled_by_switch;
            if (c.final == null) c.finish(.cancelled);
        }

        fn onScopeCancel(hook: *core.Cancel.Hook) void {
            const c: *Self = @fieldParentPtr("scope_hook", hook);
            // An incarnation in progress is cancelled by its own hook and
            // reports back through `term_waiter`; a pending restart is
            // cancelled here.
            if (c.restarting) {
                c.sup.clock.cancel(&c.backoff_timer);
                c.sup.queue.post(&c.wake_task);
            }
        }
    };
}

// PORT STATUS
// source: lib/eio_actor/supervisor.ml
// status: complete
// deviations: `Mtime.t` → monotonic u64 ns; `history` → a bounded value
//   (`max_restarts` ≤ 64); management fibers → per-child state machines
//   (`Fiber.first (sleep, wake)` → a clock timer + a posted wake task);
//   incarnations run on the supervisor's scope (no per-incarnation
//   `Switch.run`: an actor failure never fails a scope here); `await` /
//   `await_child` → promise waiters; closures → Impl struct and
//   `{context, call}` hooks; child handles are freed by `destroy`.
