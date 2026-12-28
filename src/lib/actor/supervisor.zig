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
const core = @import("uv").async_core;
const actor_mod = @import("actor.zig");
const context_mod = @import("context.zig");
const mailbox_mod = @import("mailbox.zig");
const Scope = @import("scope.zig");
const log = @import("log.zig");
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
                try @import("compat").fmt.writeG(w, r.delay, 6);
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

pub const StartError = error{ SupervisorStopped, TooManyChildren };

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
    ) (actor_mod.SpawnError || StartError)!*Child(Impl) {
        try validateConfig(config);
        if (opts.capacity == 0 or opts.max_watchers == 0 or opts.max_pending_asks == 0 or opts.max_timers == 0) return error.InvalidArgument;
        if (self.ending != null) return error.SupervisorStopped;
        if (self.live_count >= self.max_children) return error.TooManyChildren;
        try self.scope.check();
        const c = try Child(Impl).create(self, impl, config, opts);
        self.all.append(&c.base.all_node);
        self.live.append(&c.base.live_node);
        c.base.live = true;
        self.live_count += 1;
        self.scope.enter();
        try self.scope.cancel_ctx.register(&c.scope_hook);
        c.incarnation();
        return c;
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
        pub fn watch(c: *Self, w: *actor_mod.Watcher) actor_mod.WatchError!void {
            if (c.final != null) if (c.last_notice) |n| {
                w.active = true;
                w.fire(n);
                return;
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

// Port of test/eio_actor/supervisor_test.ml (ADR-0004 §8): pure decision
// tables, then the runner on the deterministic loop and mock clock.
const testing = std.testing;
const L = @import("../actor.zig");
const H = @import("test/harness.zig");
const Actor = L.Actor;
const B = L.Behavior;
const S = L.Supervisor;
const D = L.DeadLetters;
const Kind = enum { @"resume", restart, stop, escalate, limit_stop, limit_escalate };
const Message = union(enum) { incr, get: *?i64, crash, finish };
const Ctx = Actor.Actor(Message).Ctx;
const StopRecord = struct { generation: u64, state: ?i64, reason: Actor.ExitReason };
const CounterChild = S.Child(Counter);
const default_restart = restartConfig(5, .escalate, .transient);
const T = @import("test/timer_test.zig");

fn at(s: f64) u64 {
    return @intFromFloat(s * 1e9);
}

fn near(a: f64, b: f64) bool {
    return @abs(a - b) < 1e-9;
}

// --- pure decide tables -----------------------------------------------------

fn kindOf(d: S.Decision) Kind {
    return switch (d) {
        .resume_child => .@"resume",
        .restart_child => .restart,
        .stop_child => .stop,
        .escalate_failure => .escalate,
        .limit_exceeded => |l| if (l == .stop) .limit_stop else .limit_escalate,
    };
}

/// The expected table, written out independently of the implementation.
fn expected(policy: S.RestartPolicy, strategy: S.FailureStrategy, reason: Actor.ExitReason, resumable: bool) Kind {
    return switch (reason) {
        .cancelled => .stop,
        .normal => if (policy == .permanent) .restart else .stop,
        .crashed => switch (strategy) {
            .@"resume" => if (resumable) .@"resume" else .stop,
            .stop => .stop,
            .escalate => .escalate,
            .restart => if (policy == .temporary) .stop else .restart,
        },
    };
}

test "actor supervisor decide table" {
    var cases: usize = 0;
    const reasons = [_]Actor.ExitReason{ .{ .normal = "done" }, .{ .crashed = error.Exit }, .cancelled };
    for ([_]S.RestartPolicy{ .permanent, .transient, .temporary }) |policy| {
        for ([_]S.FailureStrategy{ .@"resume", .restart, .stop, .escalate }) |strategy| {
            for (reasons) |reason| for ([_]bool{ false, true }) |resumable| {
                cases += 1;
                var config = S.default_config;
                config.restart = policy;
                config.strategy = strategy;
                const d = try S.decide(config, .empty, at(1), 0.5, resumable, reason);
                const want = expected(policy, strategy, reason, resumable);
                try testing.expectEqual(want, kindOf(d.decision));
                try testing.expectEqual(@as(usize, if (want == .restart) 1 else 0), S.restartsInWindow(config, d.history, at(1)));
            };
        }
    }
    try testing.expectEqual(@as(usize, 3 * 4 * 3 * 2), cases);
}

test "actor supervisor decide defaults" {
    const c = S.default_config;
    try testing.expectEqual(S.FailureStrategy.stop, c.strategy);
    try testing.expect(c.limit.max_restarts == 5 and c.limit.window == 60);
    try testing.expect(c.backoff.initial_delay == 0.1 and c.backoff.max_delay == 30 and c.backoff.multiplier == 2 and c.backoff.jitter > 0);
    const d = try S.decide(c, .empty, at(0), 0.5, false, .{ .crashed = error.Exit });
    try testing.expect(d.decision == .stop_child);
}

test "actor supervisor decide limit" {
    var base = S.default_config;
    base.restart = .permanent;
    base.strategy = .restart;
    base.limit = .{ .max_restarts = 2, .window = 10 };
    base.backoff.jitter = 0;
    const crash: Actor.ExitReason = .{ .crashed = error.Exit };
    const d1 = try S.decide(base, .empty, at(0), 0.5, false, crash);
    const d2 = try S.decide(base, d1.history, at(1), 0.5, false, crash);
    const d3 = try S.decide(base, d2.history, at(2), 0.5, false, crash);
    try testing.expectEqual(@as(usize, 1), d1.decision.restart_child.attempt);
    try testing.expectEqual(@as(usize, 2), d2.decision.restart_child.attempt);
    try testing.expectEqual(S.OnLimit.escalate, d3.decision.limit_exceeded);
    try testing.expectEqual(@as(usize, 2), S.restartsInWindow(base, d3.history, at(2)));
    var stop_cfg = base;
    stop_cfg.on_limit = .stop;
    try testing.expectEqual(S.OnLimit.stop, (try S.decide(stop_cfg, d2.history, at(2), 0.5, false, crash)).decision.limit_exceeded);
    // The window moved past the first restart: one slot is free.
    const d4 = try S.decide(base, d2.history, at(10.5), 0.5, false, crash);
    try testing.expectEqual(@as(usize, 2), d4.decision.restart_child.attempt);
    try testing.expectEqual(@as(usize, 2), S.restartsInWindow(base, d4.history, at(10.5)));
    const d5 = try S.decide(base, d4.history, at(25), 0.5, false, crash);
    try testing.expectEqual(@as(usize, 1), d5.decision.restart_child.attempt);
    try testing.expect(near(d5.decision.restart_child.delay, 0.1));
    // Normal exits of permanent children count against the same limit.
    const n1 = try S.decide(base, .empty, at(0), 0, false, .{ .normal = "x" });
    const n2 = try S.decide(base, n1.history, at(0), 0, false, .{ .normal = "x" });
    const n3 = try S.decide(base, n2.history, at(0), 0, false, .{ .normal = "x" });
    try testing.expectEqual(S.OnLimit.escalate, n3.decision.limit_exceeded);
    // Cancellation never consumes the limit.
    const cn = try S.decide(base, .empty, at(0), 0, false, .cancelled);
    try testing.expectEqual(@as(usize, 0), S.restartsInWindow(base, cn.history, at(0)));
}

test "actor supervisor validation" {
    const c = S.default_config;
    var bad: [7]S.Config = @splat(c);
    bad[0].limit.max_restarts = 0;
    bad[1].limit.window = 0;
    bad[2].backoff.initial_delay = -1;
    bad[3].backoff.max_delay = 0.01;
    bad[4].backoff.multiplier = 0.5;
    bad[5].backoff.jitter = 1.5;
    bad[6].backoff.jitter = std.math.nan(f64);
    for (bad) |cfg| try testing.expectError(error.InvalidArgument, S.validateConfig(cfg));
    try S.validateConfig(c);
    try testing.expectError(error.InvalidArgument, S.decide(c, .empty, at(0), 1.5, false, .{ .normal = "" }));
    try testing.expectError(error.InvalidArgument, S.backoffDelay(c.backoff, 0, 0));
    try testing.expectError(error.InvalidArgument, S.backoffDelay(c.backoff, 1, -0.1));
}

test "actor supervisor backoff" {
    var b = S.default_backoff;
    b.jitter = 0;
    for ([_]f64{ 0.1, 0.2, 0.4, 0.8, 1.6, 3.2 }, 1..) |want, attempt| try testing.expect(near(try S.backoffDelay(b, attempt, 0.3), want));
    try testing.expect(near(try S.backoffDelay(b, 20, 0), 30) and near(try S.backoffDelay(b, 100_000, 1), 30));
    var j = S.default_backoff;
    j.jitter = 0.5;
    try testing.expect(near(try S.backoffDelay(j, 2, 0), 0.1));
    try testing.expect(near(try S.backoffDelay(j, 2, 1), 0.3));
    try testing.expect(try S.backoffDelay(j, 30, 1) <= 30);
    // Property: every delay lies within the documented bounds (fixed seed).
    var prng = std.Random.DefaultPrng.init(20261118);
    const rng = prng.random();
    for (0..2000) |_| {
        const attempt = 1 + rng.uintLessThan(usize, 25);
        var bb = S.default_backoff;
        bb.jitter = rng.float(f64);
        const random = rng.float(f64);
        const base = @min(30, 0.1 * std.math.pow(f64, 2, @floatFromInt(attempt - 1)));
        const d = try S.backoffDelay(bb, attempt, random);
        const lo = base * (1 - bb.jitter);
        const hi = @min(30, base * (1 + bb.jitter));
        try testing.expect(d >= lo - 1e-12 and d <= hi + 1e-12);
    }
}

// --- runner -----------------------------------------------------------------

const Counter = struct {
    pub const Msg = Message;
    pub const State = i64;
    inits: usize = 0,
    /// Initial state = generation * this.
    gen_factor: i64 = 0,
    /// Fixed storage: `onStop` may run after the test body (Env.deinit).
    stop_buf: [8]StopRecord = undefined,
    n_stops: usize = 0,
    init_fails: bool = false,

    pub fn init(self: *Counter, ctx: *Ctx, out: *i64) anyerror!Actor.Completion {
        if (self.init_fails) return error.Boom;
        self.inits += 1;
        out.* = @as(i64, @intCast(ctx.generation())) * self.gen_factor;
        return .done;
    }
    pub fn handle(_: *Counter, st: i64, m: Message) anyerror!B.Transition(i64, void) {
        return switch (m) {
            .incr => .{ .@"continue" = st + 1 },
            .get => |slot| blk: {
                slot.* = st;
                break :blk .{ .@"continue" = st };
            },
            .crash => error.Boom,
            .finish => .{ .stop = "finished" },
        };
    }
    pub fn onStop(self: *Counter, ctx: *Ctx, st: ?i64, reason: Actor.ExitReason) anyerror!void {
        self.stop_buf[self.n_stops] = .{ .generation = ctx.generation(), .state = st, .reason = reason };
        self.n_stops += 1;
    }
    pub fn describe(_: *Counter, m: *const Message, _: []u8) anyerror![]const u8 {
        return @tagName(m.*);
    }
    fn stops(self: *const Counter) []const StopRecord {
        return self.stop_buf[0..self.n_stops];
    }
    fn deinit(_: *Counter) void {}
};

fn restartConfig(max_restarts: usize, on_limit: S.OnLimit, restart: S.RestartPolicy) S.Config {
    var b = S.default_backoff;
    b.jitter = 0;
    return .{ .restart = restart, .strategy = .restart, .limit = .{ .max_restarts = max_restarts, .window = 60 }, .backoff = b, .on_limit = on_limit };
}

fn half(_: *anyopaque) f64 {
    return 0.5;
}
var dummy: u8 = 0;
const fixed_random: S.Random = .{ .context = &dummy, .call = half };

const Env = struct {
    loop: H.Loop = undefined,
    sup: *S.Supervisor = undefined,

    fn init(self: *Env, opts: S.CreateOptions) !void {
        self.loop.init();
        self.sup = try S.Supervisor.create(testing.allocator, &self.loop.queue, &self.loop.scope, self.loop.clock(), opts);
    }
    fn deinit(self: *Env) void {
        self.sup.stop();
        self.loop.settle();
        self.sup.destroy();
    }
    fn start(self: *Env, impl: *Counter, config: S.Config, name: []const u8, dl: ?*D) !*CounterChild {
        return try self.sup.startChild(Counter, impl, config, .{ .name = name, .capacity = 8, .dead_letters = dl });
    }
    fn get(self: *Env, r: Actor.Actor(Message).Ref) ?i64 {
        var slot: ?i64 = null;
        r.send(.{ .get = &slot }) catch return null;
        self.loop.settle();
        return slot;
    }
};

test "actor supervisor restart fresh state" {
    var env: Env = .{};
    try env.init(.{ .random = fixed_random });
    defer env.deinit();
    var impl: Counter = .{ .gen_factor = 1000 };
    defer impl.deinit();
    const c = try env.start(&impl, default_restart, "counter", null);
    const r1 = c.ref();
    try testing.expect(c.generation() == 1 and r1.generation == 1);
    for (0..3) |_| r1.send(.incr) catch {};
    try testing.expectEqual(@as(?i64, 1003), env.get(r1));
    try r1.send(.crash);
    env.loop.settle();
    try testing.expect(c.lifecycle() == .restarting);
    try testing.expect(impl.inits == 1 and c.restarts() == 0);
    try testing.expectError(error.Stopped, c.ref().send(.incr));
    try testing.expectEqual(@as(u64, 1), env.sup.failure_total);
    try testing.expect(env.loop.tryAdvance());
    try testing.expect(near(env.loop.seconds(), 0.1));
    try testing.expectEqual(@as(u64, 2), c.generation());
    try testing.expectEqual(@as(usize, 2), impl.inits);
    try testing.expect(c.lifecycle() == .running);
    try testing.expectEqual(@as(?i64, 2000), env.get(c.ref()));
    try testing.expect(c.restarts() == 1 and env.sup.restart_total == 1 and env.sup.failure_total == 1);
    try testing.expectEqual(@as(usize, 1), impl.stops().len);
    const s0 = impl.stops()[0];
    try testing.expect(s0.generation == 1 and s0.state.? == 1003 and s0.reason.crashed == error.Boom);
    // A second failure backs off exponentially.
    c.ref().send(.crash) catch {};
    try testing.expect(env.loop.tryAdvance());
    try testing.expect(near(env.loop.seconds(), 0.3));
    try testing.expectEqual(@as(u64, 3), c.generation());
    env.sup.stop();
    env.loop.settle();
    try testing.expect(env.sup.outcome().? == .shut_down);
    try testing.expectEqual(@as(usize, 3), impl.stops().len);
}

test "actor supervisor stale reference" {
    var env: Env = .{};
    try env.init(.{ .random = fixed_random });
    defer env.deinit();
    var dl = try D.init(testing.allocator, 8);
    defer dl.deinit(testing.allocator);
    var impl: Counter = .{};
    defer impl.deinit();
    const c = try env.start(&impl, default_restart, "stale", &dl);
    const old = c.ref();
    old.send(.crash) catch {};
    try testing.expect(env.loop.tryAdvance());
    const fresh = c.ref();
    try testing.expect(fresh.generation == 2 and old.generation == 1);
    try testing.expectEqualStrings(old.id(), fresh.id());
    try testing.expect(!fresh.eql(old));
    try testing.expectError(error.Stopped, old.send(.incr));
    var w: core.Condition.Waiter = .{ .task = .{ .run = undefined } };
    try testing.expectError(error.Stopped, old.sendWait(.incr, &w).?);
    try testing.expectEqual(@as(?i64, 0), env.get(fresh));
    var n: usize = 0;
    for (0..dl.length()) |i| {
        const e = dl.get(i);
        if (e.cause == .stopped_recipient and e.generation == 1) {
            try testing.expectEqualStrings("incr", e.message().?);
            n += 1;
        }
    }
    try testing.expectEqual(@as(usize, 2), n);
}

const Escalations = struct {
    notices: std.ArrayList(Actor.Termination) = .empty,
    fn call(ctx: *anyopaque, n: Actor.Termination) void {
        const self: *Escalations = @ptrCast(@alignCast(ctx));
        self.notices.append(testing.allocator, n) catch unreachable;
    }
    fn hook(self: *Escalations) S.OnEscalate {
        return .{ .context = self, .call = call };
    }
};

test "actor supervisor limit stop" {
    var esc: Escalations = .{};
    defer esc.notices.deinit(testing.allocator);
    var env: Env = .{};
    try env.init(.{ .random = fixed_random, .on_escalate = esc.hook() });
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    var simpl: Counter = .{};
    defer simpl.deinit();
    const c = try env.start(&impl, restartConfig(2, .stop, .transient), "flaky", null);
    const sibling = try env.start(&simpl, default_restart, "sibling", null);
    sibling.ref().send(.incr) catch {};
    for (0..2) |_| {
        c.ref().send(.crash) catch {};
        try testing.expect(env.loop.tryAdvance());
    }
    try testing.expect(c.restarts() == 2 and c.generation() == 3);
    c.ref().send(.crash) catch {};
    env.loop.settle();
    try testing.expectEqual(error.Boom, c.exitReason().?.crashed);
    try testing.expectEqual(error.Boom, c.lifecycle().failed);
    try testing.expectEqual(@as(usize, 2), c.restarts());
    try testing.expect(esc.notices.items.len == 0 and env.sup.outcome() == null);
    try testing.expectEqual(@as(?i64, 1), env.get(sibling.ref()));
    try testing.expectEqual(@as(usize, 1), env.sup.childCount());
    try testing.expect(env.sup.failure_total == 3 and env.sup.restart_total == 2);
    env.sup.stop();
    env.loop.settle();
    try testing.expect(env.sup.outcome().? == .shut_down);
}

test "actor supervisor limit escalate" {
    var esc: Escalations = .{};
    defer esc.notices.deinit(testing.allocator);
    var env: Env = .{};
    try env.init(.{ .random = fixed_random, .on_escalate = esc.hook() });
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    var simpl: Counter = .{};
    defer simpl.deinit();
    const c = try env.start(&impl, restartConfig(1, .escalate, .transient), "flaky", null);
    const sibling = try env.start(&simpl, default_restart, "sibling", null);
    c.ref().send(.crash) catch {};
    try testing.expect(env.loop.tryAdvance());
    c.ref().send(.crash) catch {};
    env.loop.settle();
    try testing.expectEqual(@as(usize, 1), esc.notices.items.len);
    const n = esc.notices.items[0];
    try testing.expect(n.generation == 2 and n.reason.crashed == error.Boom);
    try testing.expectEqualStrings(c.id(), n.id);
    try testing.expectEqual(@as(u64, 2), env.sup.outcome().?.escalated.generation);
    try testing.expect(sibling.exitReason().?.isNormal("supervisor escalated"));
    try testing.expectEqual(@as(usize, 0), sibling.restarts());
    var late: Counter = .{};
    defer late.deinit();
    try testing.expectError(error.SupervisorStopped, env.sup.startChild(Counter, &late, S.default_config, .{ .name = "late", .capacity = 1 }));
    try testing.expectEqual(@as(usize, 0), env.sup.childCount());
    try testing.expect(env.loop.scope.failure == null);
}

test "actor supervisor escalate strategy" {
    var env: Env = .{};
    try env.init(.{});
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    var config = S.default_config;
    config.strategy = .escalate;
    const c = try env.start(&impl, config, "escalator", null);
    c.ref().send(.crash) catch {};
    env.loop.settle();
    try testing.expect(env.sup.outcome().? == .escalated and c.restarts() == 0);
}

const NoticeLog = struct {
    watcher: Actor.Watcher = .{ .notify = notify },
    seen: std.ArrayList(Actor.Termination) = .empty,
    fn notify(w: *Actor.Watcher, n: Actor.Termination) void {
        const self: *NoticeLog = @fieldParentPtr("watcher", w);
        self.seen.append(testing.allocator, n) catch unreachable;
    }
};

test "actor supervisor scope cancellation" {
    var env: Env = .{};
    try env.init(.{});
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    const c = try env.start(&impl, restartConfig(5, .escalate, .permanent), "victim", null);
    var notices: NoticeLog = .{};
    defer notices.seen.deinit(testing.allocator);
    try c.watch(&notices.watcher);
    c.ref().send(.incr) catch {};
    env.loop.settle();
    env.loop.scope.fail(error.StopTest);
    env.loop.settle();
    try testing.expectEqual(error.StopTest, env.loop.scope.failure.?);
    try testing.expectEqual(@as(u64, 0), env.sup.failure_total);
    try testing.expect(env.sup.restart_total == 0 and c.restarts() == 0);
    try testing.expectEqual(@as(usize, 1), notices.seen.items.len);
    try testing.expect(notices.seen.items[0].reason == .cancelled and notices.seen.items[0].generation == 1);
    try testing.expectEqual(@as(usize, 1), impl.stops().len);
    try testing.expect(c.exitReason().? == .cancelled);
    try testing.expect(env.sup.outcome().? == .cancelled_by_switch);
    try testing.expect(c.lifecycle() == .stopped);
}

test "actor supervisor cancel during backoff" {
    var env: Env = .{};
    try env.init(.{});
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    const c = try env.start(&impl, default_restart, "backoff", null);
    c.ref().send(.crash) catch {};
    env.loop.settle();
    try testing.expect(c.lifecycle() == .restarting);
    env.loop.scope.fail(error.StopTest);
    env.loop.settle();
    try testing.expectEqual(@as(u64, 1), env.sup.failure_total);
    try testing.expectEqual(@as(u64, 0), env.sup.restart_total);
    try testing.expect(c.exitReason().? == .cancelled);
}

test "actor supervisor siblings untouched" {
    var env: Env = .{};
    try env.init(.{ .random = fixed_random });
    defer env.deinit();
    var impls: [3]Counter = @splat(.{});
    defer for (&impls) |*i| i.deinit();
    const a = try env.start(&impls[0], default_restart, "a", null);
    const b = try env.start(&impls[1], default_restart, "b", null);
    const c = try env.start(&impls[2], default_restart, "c", null);
    var wa: NoticeLog = .{};
    defer wa.seen.deinit(testing.allocator);
    var wc: NoticeLog = .{};
    defer wc.seen.deinit(testing.allocator);
    try a.watch(&wa.watcher);
    try c.watch(&wc.watcher);
    a.ref().send(.incr) catch {};
    c.ref().send(.incr) catch {};
    c.ref().send(.incr) catch {};
    b.ref().send(.crash) catch {};
    try testing.expect(env.loop.tryAdvance());
    try testing.expectEqual(@as(u64, 2), b.generation());
    try testing.expect(a.generation() == 1 and env.get(a.ref()).? == 1);
    try testing.expect(c.generation() == 1 and env.get(c.ref()).? == 2);
    try testing.expect(wa.seen.items.len == 0 and wc.seen.items.len == 0);
    try testing.expect(a.lifecycle() == .running and c.lifecycle() == .running);
    env.sup.stop();
    env.loop.settle();
    try testing.expect(env.sup.outcome().? == .shut_down);
}

test "actor supervisor resume" {
    var env: Env = .{};
    try env.init(.{});
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    var config = S.default_config;
    config.strategy = .@"resume";
    const c = try env.start(&impl, config, "resumer", null);
    const r = c.ref();
    for ([_]Message{ .incr, .incr, .crash, .incr }) |m| r.send(m) catch {};
    try testing.expectEqual(@as(?i64, 3), env.get(r));
    try testing.expect(c.generation() == 1 and impl.inits == 1);
    try r.send(.incr);
    try testing.expect(env.sup.failure_total == 1 and env.sup.restart_total == 0);
    // An init failure cannot be resumed.
    var bad: Counter = .{ .init_fails = true };
    defer bad.deinit();
    const b = try env.sup.startChild(Counter, &bad, config, .{ .name = "bad-init", .capacity = 1 });
    env.loop.settle();
    try testing.expectEqual(error.Boom, b.exitReason().?.crashed);
}

test "actor supervisor policies" {
    var env: Env = .{};
    try env.init(.{ .random = fixed_random });
    defer env.deinit();
    var impls: [3]Counter = @splat(.{});
    defer for (&impls) |*i| i.deinit();
    const perm = try env.start(&impls[0], restartConfig(5, .escalate, .permanent), "perm", null);
    const trans = try env.start(&impls[1], default_restart, "trans", null);
    const temp = try env.start(&impls[2], restartConfig(5, .escalate, .temporary), "temp", null);
    perm.ref().send(.finish) catch {};
    trans.ref().send(.finish) catch {};
    temp.ref().send(.crash) catch {};
    try testing.expect(env.loop.tryAdvance());
    try testing.expectEqual(@as(u64, 2), perm.generation());
    try testing.expect(trans.exitReason().?.isNormal("finished"));
    try testing.expectEqual(error.Boom, temp.exitReason().?.crashed);
    try testing.expect(env.sup.restart_total == 1 and env.sup.childCount() == 1);
    env.sup.stop();
    env.loop.settle();
    try testing.expect(perm.exitReason().?.isNormal("supervisor stopped") and perm.generation() == 2);
}

test "actor supervisor stop child during backoff" {
    var env: Env = .{};
    try env.init(.{});
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    const c = try env.start(&impl, default_restart, "c", null);
    c.ref().send(.crash) catch {};
    env.loop.settle();
    try testing.expect(c.lifecycle() == .restarting);
    c.stopChild(null);
    env.loop.settle();
    try testing.expectEqual(error.Boom, c.exitReason().?.crashed);
    try testing.expect(c.restarts() == 0 and env.sup.restart_total == 0);
    c.stopChild(null);
    var dimpl: Counter = .{};
    defer dimpl.deinit();
    const d = try env.start(&dimpl, default_restart, "d", null);
    d.stopChild("bye");
    env.loop.settle();
    try testing.expect(d.exitReason().?.isNormal("bye"));
    try testing.expectEqual(@as(usize, 0), env.sup.childCount());
    env.sup.stop();
    env.sup.stop();
    env.loop.settle();
    try testing.expect(env.sup.outcome().? == .shut_down);
}

const GenWatcher = struct {
    pub const Msg = Actor.Termination;
    pub const State = void;
    got: std.ArrayList(u64) = .empty,
    pub fn init(_: *GenWatcher, _: *Actor.Actor(Actor.Termination).Ctx, _: *void) anyerror!Actor.Completion {
        return .done;
    }
    pub fn handle(self: *GenWatcher, _: void, n: Actor.Termination) anyerror!B.Transition(void, void) {
        try self.got.append(testing.allocator, n.generation);
        return .{ .@"continue" = {} };
    }
};

fn identity(n: Actor.Termination) Actor.Termination {
    return n;
}

test "actor supervisor watch per incarnation" {
    var env: Env = .{};
    try env.init(.{ .random = fixed_random });
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    const c = try env.start(&impl, default_restart, "watched", null);
    var w: NoticeLog = .{};
    defer w.seen.deinit(testing.allocator);
    var w2: NoticeLog = .{};
    defer w2.seen.deinit(testing.allocator);
    try c.watch(&w.watcher);
    try c.watch(&w2.watcher);
    w2.watcher.unwatch();
    w2.watcher.unwatch();
    c.ref().send(.crash) catch {};
    try testing.expect(env.loop.tryAdvance());
    c.ref().send(.finish) catch {};
    env.loop.settle();
    try testing.expectEqual(@as(usize, 2), w.seen.items.len);
    try testing.expect(w.seen.items[0].generation == 1 and w.seen.items[0].reason.crashed == error.Boom);
    try testing.expect(w.seen.items[1].generation == 2 and w.seen.items[1].reason.isNormal("finished"));
    for (w.seen.items) |n| {
        try testing.expectEqualStrings(c.id(), n.id);
        try testing.expectEqualStrings("watched", n.name);
    }
    try testing.expectEqual(@as(usize, 0), w2.seen.items.len);
    var late: NoticeLog = .{};
    defer late.seen.deinit(testing.allocator);
    try c.watch(&late.watcher);
    try testing.expect(late.seen.items.len == 1 and late.seen.items[0].generation == 2);
    w.watcher.unwatch();
    // Bounded registrations.
    var dimpl: Counter = .{};
    defer dimpl.deinit();
    const d = try env.sup.startChild(Counter, &dimpl, S.default_config, .{ .name = "bounded", .capacity = 1, .max_watchers = 2 });
    var ws: [3]NoticeLog = @splat(.{});
    defer for (&ws) |*x| x.seen.deinit(testing.allocator);
    try d.watch(&ws[0].watcher);
    try d.watch(&ws[1].watcher);
    try testing.expectError(error.TooManyWatchers, d.watch(&ws[2].watcher));
    // watch_ref delivers notices to another actor.
    var gw: GenWatcher = .{};
    defer gw.got.deinit(testing.allocator);
    const watcher = try Actor.spawn(GenWatcher, testing.allocator, &env.loop.queue, &env.loop.scope, &gw, .{ .name = "watcher", .capacity = 4 });
    defer watcher.destroy();
    var eimpl: Counter = .{};
    defer eimpl.deinit();
    const e = try env.start(&eimpl, default_restart, "e", null);
    var rw: Actor.RefWatcher(Actor.Termination) = .{ .target = watcher.ref(), .make = identity };
    try e.watch(&rw.watcher);
    e.stopChild(null);
    env.loop.settle();
    try testing.expectEqualSlices(u64, &.{1}, gw.got.items);
    watcher.stop(null);
    // Stop before the deferred watcher logs are freed.
    env.sup.stop();
    env.loop.settle();
}

test "actor supervisor start errors" {
    var loop: H.Loop = undefined;
    loop.init();
    try testing.expectError(error.InvalidArgument, S.Supervisor.create(testing.allocator, &loop.queue, &loop.scope, loop.clock(), .{ .max_children = 0 }));
    var env: Env = .{};
    try env.init(.{ .max_children = 1 });
    defer env.deinit();
    var impl: Counter = .{};
    defer impl.deinit();
    try testing.expectError(error.InvalidArgument, env.sup.startChild(Counter, &impl, S.default_config, .{ .name = "x", .capacity = 0 }));
    _ = try env.sup.startChild(Counter, &impl, S.default_config, .{ .name = "x", .capacity = 1 });
    try testing.expectError(error.TooManyChildren, env.sup.startChild(Counter, &impl, S.default_config, .{ .name = "x", .capacity = 1 }));
    env.sup.stop();
    try testing.expectError(error.SupervisorStopped, env.sup.startChild(Counter, &impl, S.default_config, .{ .name = "x", .capacity = 1 }));
    env.loop.settle();
}

// --- timer_test.ml: test_no_stale_timer_after_restart -------------------------

fn startHeartbeat(t: *T.Timed, c: *T.Ctx) anyerror!void {
    _ = t;
    const label = switch (c.generation()) {
        1 => "g1",
        2 => "g2",
        else => "g?",
    };
    try c.startTimer("hb", .{ .fixed_delay = 1 }, 1, .{ .tick = label });
}

test "actor timer no stale timer after restart" {
    var env: Env = .{};
    try env.init(.{ .random = fixed_random });
    defer env.deinit();
    var config = S.default_config;
    config.strategy = .restart;
    config.backoff.initial_delay = 0.5;
    config.backoff.jitter = 0;
    var impl: T.Timed = .{ .loop = &env.loop, .on_init = startHeartbeat };
    defer impl.deinit();
    const c = try env.sup.startChild(T.Timed, &impl, config, .{ .name = "timed", .capacity = 8 });
    const r1 = c.ref();
    try testing.expect(env.loop.tryAdvance());
    try testing.expectEqual(@as(usize, 1), impl.ticks.items.len);
    try testing.expectEqualStrings("g1", impl.ticks.items[0].label);
    // Stall, queue a crash, and let the next g1 tick land behind it.
    r1.send(.stall) catch {};
    r1.send(.crash) catch {};
    try testing.expect(env.loop.tryAdvance());
    impl.open();
    env.loop.settle();
    try testing.expect(c.lifecycle() == .restarting);
    const crashed_at = env.loop.seconds();
    for (0..4) |_| _ = env.loop.tryAdvance();
    try testing.expectEqual(@as(u64, 2), c.generation());
    var after: usize = 0;
    var g1: usize = 0;
    for (impl.ticks.items) |t| {
        if (std.mem.eql(u8, t.label, "g1")) g1 += 1;
        if (t.at > crashed_at) {
            try testing.expect(std.mem.eql(u8, t.label, "g2") and t.generation == 2);
            try testing.expect(near(t.at, crashed_at + 0.5 + @as(f64, @floatFromInt(after + 1))));
            after += 1;
        }
    }
    try testing.expect(after >= 2);
    try testing.expectEqual(@as(usize, 1), g1);
    env.sup.stop();
    env.loop.settle();
    try testing.expect(!env.loop.tryAdvance());
}
