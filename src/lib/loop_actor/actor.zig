//! Port of lib/eio_actor/actor.ml: spawn, lifecycle and stop
//! (ADR-0004 §5.3, §6, §8).
//!
//! An actor is one state machine on the loop (OCaml: one Eio fiber) that
//! owns a bounded mailbox, a private state and a behavior. It handles one
//! message at a time in mailbox order: the next message is taken only after
//! `handle` and all of its effects have returned. After each message the
//! actor yields (reposts itself), so a busy actor cannot starve the loop.
//!
//! The behavior is a struct type `Impl` with
//!   `pub const Msg`, `pub const State`, `pub const Eff` (may be void),
//!   `fn init(*Impl, *Ctx, out: *State) anyerror!Completion`,
//!   `fn handle(*Impl, State, Msg) anyerror!Transition(State, Eff)` (pure,
//!     synchronous: ADR §5.2),
//! and optionally
//!   `fn onEffect(*Impl, *Ctx, Eff) anyerror!Completion`,
//!   `fn onStop(*Impl, *Ctx, ?State, ExitReason) anyerror!void`,
//!   `fn describe(*Impl, *const Msg, buf: []u8) anyerror![]const u8`.
//! `init` and `onEffect` may return `.pending` (they would suspend in Eio)
//! and later resume the actor with `ctx.complete(result)`. Pending work must
//! watch `ctx.cancel`: on cancellation it should finish promptly and complete
//! with `error.Canceled`. The actor never terminates while such work is
//! outstanding (Eio unwinds a cancelled fiber at its suspension point).
//!
//! Failure isolation: an error from `init`, `handle` or `onEffect` ends only
//! that actor (`crashed`); `error.Canceled` is never swallowed and is
//! reported as `cancelled`. `onStop` runs exactly once per incarnation.
//!
//! Lifetime (no GC): `spawn` heap-allocates the incarnation; an
//! unsupervised actor is freed by `destroy` after it has terminated, and its
//! references must not be used afterwards.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../async/async_core.zig");
const mailbox_mod = @import("mailbox.zig");
const behavior = @import("behavior.zig");
const actor_ref = @import("actor_ref.zig");
const context_mod = @import("context.zig");
const DeadLetters = @import("dead_letters.zig");
const Scope = @import("scope.zig");
const log = @import("log.zig");
const result_mod = @import("../result.zig");
const List = std.DoublyLinkedList;

pub const default_max_watchers = 64;
pub const default_max_pending_asks = 1024;

pub const Completion = enum { done, pending };

pub const Lifecycle = union(enum) {
    starting,
    running,
    stopping,
    stopped,
    failed: anyerror,
    restarting,

    pub fn eql(a: Lifecycle, b: Lifecycle) bool {
        return std.meta.eql(a, b);
    }
};

pub const ExitReason = union(enum) {
    /// The reason given to `stop` or carried by a `stop` transition.
    normal: []const u8,
    crashed: anyerror,
    /// The actor's scope was cancelled; not a failure.
    cancelled,

    /// `pp_exit_reason`.
    pub fn format(self: ExitReason, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .normal => |r| try w.print("normal ({s})", .{r}),
            .crashed => |e| try w.print("crashed ({s})", .{@errorName(e)}),
            .cancelled => try w.writeAll("cancelled"),
        }
    }

    pub fn isNormal(self: ExitReason, reason: []const u8) bool {
        return self == .normal and std.mem.eql(u8, self.normal, reason);
    }
};

/// A termination notice; never carries state or payloads.
pub const Termination = struct {
    id: []const u8,
    name: []const u8,
    generation: u64,
    reason: ExitReason,
};

pub const WatchError = enum { too_many_watchers };

/// A watch registration, owned by the watcher (intrusive).
pub const Watcher = struct {
    node: List.Node = .{},
    active: bool = false,
    list: ?*Watchers = null,
    notify: *const fn (*Watcher, Termination) void,

    /// `unwatch`: idempotent; nothing after the notice was delivered.
    pub fn unwatch(self: *Watcher) void {
        self.active = false;
        if (self.list) |l| {
            l.list.remove(&self.node);
            l.count -= 1;
            self.list = null;
        }
    }

    /// `notify_one`.
    pub fn fire(self: *Watcher, term: Termination) void {
        if (!self.active) return;
        self.active = false;
        self.notify(self, term);
    }
};

/// Registered watchers in registration order.
pub const Watchers = struct {
    list: List = .{},
    count: usize = 0,
    max: usize,

    pub fn add(self: *Watchers, w: *Watcher) ?WatchError {
        if (self.count >= self.max) return .too_many_watchers;
        w.active = true;
        w.list = self;
        self.list.append(&w.node);
        self.count += 1;
        return null;
    }

    /// Notifies every watcher once and unregisters them all.
    pub fn fireAll(self: *Watchers, term: Termination) void {
        while (self.list.popFirst()) |node| {
            const w: *Watcher = @fieldParentPtr("node", node);
            w.list = null;
            self.count -= 1;
            w.fire(term);
        }
    }

    /// Notifies every active watcher, keeping them registered (supervised
    /// children: one notice per incarnation).
    pub fn notifyEach(self: *Watchers, term: Termination) void {
        var it = self.list.first;
        while (it) |node| {
            it = node.next;
            const w: *Watcher = @fieldParentPtr("node", node);
            if (w.active) w.notify(w, term);
        }
    }

    pub fn clear(self: *Watchers) void {
        while (self.list.popFirst()) |node| {
            const w: *Watcher = @fieldParentPtr("node", node);
            w.list = null;
            w.active = false;
        }
        self.count = 0;
    }
};

/// `watch_ref`: sends `make(notice)` to `target`; an undeliverable notice
/// is logged at warning level (and dead-lettered by the target's slot).
pub fn RefWatcher(comptime W: type) type {
    return struct {
        const Self = @This();
        watcher: Watcher = .{ .notify = notify },
        target: actor_ref.Ref(W),
        make: *const fn (Termination) W,

        fn notify(w: *Watcher, term: Termination) void {
            const self: *Self = @fieldParentPtr("watcher", w);
            noticeTo(W, self.target, self.make, term);
        }
    };
}

/// `Private.notice_to`.
pub fn noticeTo(comptime W: type, target: actor_ref.Ref(W), make: *const fn (Termination) W, term: Termination) void {
    switch (target.send(make(term))) {
        .ok => {},
        .err => |e| log.warn("termination_notice_undelivered", .{ .id = term.id, .generation = term.generation, .watcher = target.id(), .@"error" = @tagName(e) }),
    }
}

pub const Options = struct {
    name: []const u8,
    capacity: usize,
    overflow: mailbox_mod.Overflow = .reject,
    shutdown: mailbox_mod.Shutdown = .drain,
    dead_letters: ?*DeadLetters = null,
    max_watchers: usize = default_max_watchers,
    clock: ?core.Clock = null,
    max_pending_asks: usize = default_max_pending_asks,
    max_timers: usize = context_mod.default_max_timers,
};

pub const FailureAction = enum { @"resume", terminate };

/// `?on_failure` of `Private.spawn_in` (supervision `Resume`).
pub const OnFailure = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, anyerror) FailureAction,
};

var next_id: std.atomic.Value(u64) = .init(1);

/// `Private.fresh_id`: a process-unique "NAME#N" (caller frees).
pub fn freshId(gpa: Allocator, name: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa, "{s}#{d}", .{ name, next_id.fetchAdd(1, .monotonic) });
}

pub const SpawnError = error{ InvalidArgument, Canceled } || Allocator.Error;

/// The dead-letter hook of a slot (`Private.dead_letter_fn`).
pub fn DeadLetterFn(comptime Impl: type) type {
    return struct {
        const Self = @This();
        dead_letters: ?*DeadLetters,
        impl: *Impl,
        id: []const u8,

        pub fn hook(self: *Self) actor_ref.Slot(Impl.Msg).DeadFn {
            return .{ .context = self, .call = call };
        }

        pub fn record(self: *Self, generation: u64, cause: DeadLetters.Cause, msg: *const Impl.Msg) void {
            const dl = self.dead_letters orelse return;
            var buf: [DeadLetters.max_message]u8 = undefined;
            const message: ?[]const u8 = if (@hasDecl(Impl, "describe"))
                (self.impl.describe(msg, &buf) catch |e| if (e == error.Canceled) "<cancelled>" else "<describe raised>")
            else
                null;
            dl.record(.init(self.id, generation, cause, message));
        }

        fn call(ctx: *anyopaque, generation: u64, cause: DeadLetters.Cause, msg: *const Impl.Msg) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            self.record(generation, cause, msg);
        }
    };
}

/// The type-erased incarnation (`'msg t`).
pub fn Actor(comptime Msg: type) type {
    return struct {
        const Self = @This();
        pub const Ref = actor_ref.Ref(Msg);
        pub const Slot = actor_ref.Slot(Msg);
        pub const Ctx = context_mod.Context(Msg);
        pub const Env = actor_ref.Envelope(Msg);
        const Mbox = Slot.Mbox;

        const VTable = struct {
            step: *const fn (*Self) void,
            destroy: *const fn (*Self) void,
            dead_letter: *const fn (*Self, DeadLetters.Cause, *const Msg) void,
        };

        pub const Phase = enum { init, init_pending, take, effects, effect_pending, done };

        gpa: Allocator,
        queue: *core.RunQueue,
        scope: *Scope,
        vtable: *const VTable,
        name: []u8,
        id: []const u8,
        self_ref: Ref,
        mailbox: Mbox,
        pending: actor_ref.Pending,
        shutdown: mailbox_mod.Shutdown,
        watchers: Watchers,
        lifecycle: Lifecycle = .starting,
        stop_reason: ?[]const u8 = null,
        exit: ?ExitReason = null,
        terminated: core.Promise(ExitReason),
        task: core.Task = .{ .run = onTask },
        take_waiter: core.Condition.Waiter = .{ .task = .{ .run = onTake } },
        cancel_ctx: core.Cancel = .{},
        scope_hook: core.Cancel.Hook = .{ .fire = onScopeCancel },
        cancelled: bool = false,
        ctx: Ctx = undefined,
        phase: Phase = .init,
        completion_result: ?anyerror!void = null,
        on_failure: ?OnFailure = null,

        fn onTask(task: *core.Task) void {
            const self: *Self = @fieldParentPtr("task", task);
            self.vtable.step(self);
        }

        fn onTake(task: *core.Task) void {
            const w: *core.Condition.Waiter = @fieldParentPtr("task", task);
            const self: *Self = @fieldParentPtr("take_waiter", w);
            self.vtable.step(self);
        }

        /// The actor's scope was cancelled (Eio: Cancelled raised at the
        /// fiber's suspension point). Runs inline from `Cancel.cancel`:
        /// only flags, cancels pending work and posts the actor.
        fn onScopeCancel(hook: *core.Cancel.Hook) void {
            const self: *Self = @fieldParentPtr("scope_hook", hook);
            self.cancelled = true;
            self.cancel_ctx.cancel();
            if (self.take_waiter.parked) self.mailbox.not_empty.withdraw(&self.take_waiter);
            self.queue.post(&self.task);
        }

        fn onComplete(ctx: *anyopaque, result: anyerror!void) void {
            const self: *Self = @ptrCast(@alignCast(ctx));
            std.debug.assert(self.phase == .init_pending or self.phase == .effect_pending or self.phase == .init or self.phase == .effects);
            std.debug.assert(self.completion_result == null);
            self.completion_result = result;
            self.queue.post(&self.task);
        }

        /// The reference to the current incarnation.
        pub fn ref(self: *const Self) Ref {
            return self.self_ref;
        }

        pub fn generation(self: *const Self) u64 {
            return self.self_ref.generation;
        }

        /// The exit reason once terminated, without waiting.
        pub fn exitReason(self: *const Self) ?ExitReason {
            return self.exit;
        }

        pub fn mailboxStats(self: *const Self) mailbox_mod.Stats {
            return self.mailbox.stats();
        }

        /// `await_termination`: the reason now, or null after parking
        /// `waiter` (its task runs once terminated). Withdraw with
        /// `self.terminated.withdraw(waiter)` to cancel the wait.
        pub fn awaitTermination(self: *Self, waiter: *core.Promise(ExitReason).Waiter) ?ExitReason {
            return self.terminated.wait(waiter);
        }

        fn deadLetterEnvelopes(self: *Self, it: *Mbox.Discarded) void {
            while (it.next()) |env| switch (env) {
                .message => |m| self.vtable.dead_letter(self, .discarded, &m),
                // Not dead letters: their timers end with the incarnation.
                .timer => |t| t.tick.lost(t.tick.context),
            };
        }

        pub fn discardQueue(self: *Self) void {
            var it = self.mailbox.close(.discard);
            self.deadLetterEnvelopes(&it);
        }

        /// Requests a normal stop and returns without waiting: closes the
        /// mailbox with the configured shutdown policy. A running handler
        /// finishes; under drain the queued messages are handled first.
        /// Idempotent; may be called from the actor's own callbacks.
        pub fn stop(self: *Self, reason: ?[]const u8) void {
            switch (self.lifecycle) {
                .stopping, .stopped, .failed => return,
                .starting, .running, .restarting => {},
            }
            self.stop_reason = reason orelse "stopped";
            self.lifecycle = .stopping;
            log.debug("actor_stopping", .{ .id = self.id });
            var it = self.mailbox.close(self.shutdown);
            self.deadLetterEnvelopes(&it);
        }

        /// `watch`: `w.notify` is called exactly once, when this
        /// incarnation terminates (after `onStop`, after the termination
        /// promise resolved); at once if already terminated.
        pub fn watch(self: *Self, w: *Watcher) ?WatchError {
            if (self.exit) |reason| {
                w.active = true;
                w.fire(self.termination(reason));
                return null;
            }
            return self.watchers.add(w);
        }

        pub fn termination(self: *const Self, reason: ExitReason) Termination {
            return .{ .id = self.id, .name = self.name, .generation = self.self_ref.generation, .reason = reason };
        }

        /// Frees a terminated incarnation (an unsupervised actor's owner, or
        /// the supervisor). Its references must not be used afterwards
        /// unless the slot outlives it (supervised children).
        pub fn destroy(self: *Self) void {
            std.debug.assert(self.phase == .done);
            self.vtable.destroy(self);
        }
    };
}

/// The concrete incarnation for a behavior `Impl`.
pub fn Cell(comptime Impl: type) type {
    return struct {
        const Self = @This();
        pub const Msg = Impl.Msg;
        pub const State = Impl.State;
        pub const Eff = if (@hasDecl(Impl, "Eff")) Impl.Eff else void;
        const Base = Actor(Msg);
        const T = behavior.Transition(State, Eff);
        const DLF = DeadLetterFn(Impl);

        base: Base,
        impl: *Impl,
        /// The last committed state (`last_state`).
        committed: ?State = null,
        working: State = undefined,
        next_state: State = undefined,
        effects: []const Eff = &.{},
        effect_index: usize = 0,
        /// Unsupervised actors own their slot and dead-letter hook.
        own_slot: ?*Base.Slot = null,
        own_dead: ?*DLF = null,
        dead: *DLF,

        const vtable: Base.VTable = .{ .step = stepErased, .destroy = destroyErased, .dead_letter = deadLetterErased };

        fn of(base: *Base) *Self {
            return @fieldParentPtr("base", base);
        }

        fn stepErased(base: *Base) void {
            of(base).step();
        }

        fn deadLetterErased(base: *Base, cause: DeadLetters.Cause, msg: *const Msg) void {
            of(base).dead.record(base.self_ref.generation, cause, msg);
        }

        fn destroyErased(base: *Base) void {
            const self = of(base);
            const gpa = base.gpa;
            base.queue.withdraw(&base.task);
            base.queue.withdraw(&base.take_waiter.task);
            base.mailbox.deinit(gpa);
            gpa.free(base.name);
            if (self.own_slot) |slot| {
                gpa.free(slot.id);
                gpa.destroy(slot);
            }
            if (self.own_dead) |d| gpa.destroy(d);
            gpa.destroy(self);
        }

        fn enqueue(ctx: *anyopaque, env: Base.Env) context_mod.EnqueueResult {
            const base: *Base = @ptrCast(@alignCast(ctx));
            return switch (base.mailbox.send(env)) {
                .accepted => .accepted,
                .dropped_oldest => |old| blk: {
                    base.self_ref.evicted(old);
                    break :blk .accepted;
                },
                .mailbox_full, .dropped_newest => .lost,
                .stopped => .closed,
            };
        }

        fn commit(self: *Self, s: State) void {
            self.committed = s;
        }

        /// One run of the actor "fiber": proceeds until it suspends, yields
        /// or terminates.
        fn step(self: *Self) void {
            const b = &self.base;
            while (true) switch (b.phase) {
                .done => return,
                .init => {
                    const r = self.impl.init(&b.ctx, &self.working) catch |e| return self.initFailed(e);
                    switch (r) {
                        .done => self.initDone(),
                        .pending => {
                            b.phase = .init_pending;
                            if (b.completion_result == null) return;
                        },
                    }
                },
                .init_pending => {
                    const r = b.completion_result orelse return;
                    b.completion_result = null;
                    r catch |e| return self.initFailed(e);
                    self.initDone();
                },
                .take => {
                    if (b.cancelled) return self.finishCancelled();
                    switch (b.mailbox.take(&b.take_waiter)) {
                        .parked => return,
                        .closed => return self.finish(.{ .normal = b.stop_reason orelse "stopped" }),
                        .item => |env| switch (env) {
                            .timer => |t| {
                                if (t.generation != b.self_ref.generation or !t.tick.accept(t.tick.context)) {
                                    // Cancelled, replaced or an earlier generation.
                                    log.debug("stale_timer_message_dropped", .{ .id = b.id });
                                    continue;
                                }
                                if (!self.handle(t.msg)) return;
                            },
                            .message => |m| if (!self.handle(m)) return,
                        },
                    }
                },
                .effects => {
                    if (self.effect_index == self.effects.len) {
                        self.commit(self.next_state);
                        b.phase = .take;
                        // Let other fibers run between messages.
                        b.queue.post(&b.task);
                        return;
                    }
                    if (b.cancelled) return self.finishCancelled();
                    const eff = self.effects[self.effect_index];
                    self.effect_index += 1;
                    const r: Completion = if (@hasDecl(Impl, "onEffect"))
                        self.impl.onEffect(&b.ctx, eff) catch |e| return self.handlerFailed(e)
                    else
                        .done;
                    if (r == .pending) {
                        b.phase = .effect_pending;
                        if (b.completion_result == null) return;
                    }
                },
                .effect_pending => {
                    const r = b.completion_result orelse return;
                    b.completion_result = null;
                    r catch |e| return self.handlerFailed(e);
                    b.phase = .effects;
                },
            };
        }

        fn initDone(self: *Self) void {
            const b = &self.base;
            self.commit(self.working);
            if (b.lifecycle == .starting) b.lifecycle = .running;
            log.debug("actor_running", .{ .id = b.id });
            b.phase = .take;
        }

        /// Handles one message; false when the step must return.
        fn handle(self: *Self, msg: Msg) bool {
            const b = &self.base;
            const state = self.committed.?;
            const t: T = self.impl.handle(state, msg) catch |e| {
                self.handlerFailed(e);
                return false;
            };
            switch (t) {
                .@"continue" => |s| {
                    self.commit(s);
                    b.queue.post(&b.task);
                    return false;
                },
                .continue_with => |c| {
                    self.next_state = c.state;
                    self.effects = c.effects;
                    self.effect_index = 0;
                    b.phase = .effects;
                    return true;
                },
                .stop => |reason| {
                    b.lifecycle = .stopping;
                    b.discardQueue();
                    self.finish(.{ .normal = reason });
                    return false;
                },
            }
        }

        fn initFailed(self: *Self, e: anyerror) void {
            if (e == error.Canceled) return self.finishCancelled();
            self.crash(e);
        }

        /// A failure of `handle` or `onEffect`.
        fn handlerFailed(self: *Self, e: anyerror) void {
            const b = &self.base;
            if (e == error.Canceled) return self.finishCancelled();
            if (b.on_failure) |f| if (f.call(f.context, e) == .@"resume") {
                log.warn("actor_resumed", .{ .id = b.id, .@"error" = @errorName(e) });
                // Keep the last committed state; drop the failing message.
                b.phase = .take;
                b.queue.post(&b.task);
                return;
            };
            self.crash(e);
        }

        fn crash(self: *Self, e: anyerror) void {
            const b = &self.base;
            log.err("actor_failed", .{ .id = b.id, .@"error" = @errorName(e) });
            b.lifecycle = .stopping;
            b.discardQueue();
            self.finish(.{ .crashed = e });
        }

        fn finishCancelled(self: *Self) void {
            const b = &self.base;
            b.lifecycle = .stopping;
            b.discardQueue();
            self.finish(.cancelled);
        }

        /// Runs exactly once per incarnation, whatever ended it.
        fn finish(self: *Self, reason: ExitReason) void {
            const b = &self.base;
            b.phase = .done;
            b.scope.cancel_ctx.unregister(&b.scope_hook);
            // Timers and pending asks end with the incarnation, first.
            b.ctx.terminate();
            b.self_ref.closePending();
            if (@hasDecl(Impl, "onStop")) {
                self.impl.onStop(&b.ctx, self.committed, reason) catch |e|
                    log.err("on_stop_failed", .{ .id = b.id, .@"error" = @errorName(e) });
            }
            b.lifecycle = switch (reason) {
                .normal, .cancelled => .stopped,
                .crashed => |e| .{ .failed = e },
            };
            b.exit = reason;
            log.debug("actor_terminated", .{ .id = b.id, .reason = @tagName(reason) });
            b.terminated.resolve(reason);
            b.watchers.fireAll(b.termination(reason));
            b.scope.exit();
        }
    };
}

/// `Private.spawn_in`: a new incarnation of the actor behind `slot` (the
/// next generation), on `scope`. Runs the new actor at once until it first
/// suspends (Eio `Fiber.fork`).
pub fn spawnIn(
    comptime Impl: type,
    gpa: Allocator,
    queue: *core.RunQueue,
    scope: *Scope,
    slot: *actor_ref.Slot(Impl.Msg),
    dead: *DeadLetterFn(Impl),
    impl: *Impl,
    opts: Options,
    on_failure: ?OnFailure,
) SpawnError!*Actor(Impl.Msg) {
    const C = Cell(Impl);
    if (opts.max_watchers == 0 or opts.max_pending_asks == 0 or opts.max_timers == 0) return error.InvalidArgument;
    try scope.check();
    const cell = try gpa.create(C);
    errdefer gpa.destroy(cell);
    const name = try gpa.dupe(u8, opts.name);
    errdefer gpa.free(name);
    cell.* = .{
        .base = .{
            .gpa = gpa,
            .queue = queue,
            .scope = scope,
            .vtable = &C.vtable,
            .name = name,
            .id = slot.id,
            .self_ref = undefined,
            .mailbox = try .init(gpa, queue, opts.capacity, opts.overflow),
            .pending = .{ .max = opts.max_pending_asks },
            .shutdown = opts.shutdown,
            .watchers = .{ .max = opts.max_watchers },
            .terminated = .init(queue),
            .on_failure = on_failure,
        },
        .impl = impl,
        .dead = dead,
    };
    const b = &cell.base;
    b.self_ref = slot.install(&b.mailbox, &b.pending);
    b.ctx = try .init(gpa, name, b.self_ref, opts.clock, &b.cancel_ctx, opts.max_timers, .{ .context = b, .call = C.enqueue }, .{ .context = b, .call = Actor(Impl.Msg).onComplete });
    scope.cancel_ctx.register(&b.scope_hook) catch unreachable; // checked above
    scope.enter();
    log.debug("actor_starting", .{ .id = b.id, .generation = b.self_ref.generation });
    cell.step();
    return b;
}

/// `spawn`: an unsupervised actor (generation 1) on `scope`.
/// `error.InvalidArgument` if `capacity`, `max_watchers`,
/// `max_pending_asks` or `max_timers` is zero; `error.Canceled` if the scope
/// is already cancelled.
pub fn spawn(
    comptime Impl: type,
    gpa: Allocator,
    queue: *core.RunQueue,
    scope: *Scope,
    impl: *Impl,
    opts: Options,
) SpawnError!*Actor(Impl.Msg) {
    const C = Cell(Impl);
    const S = actor_ref.Slot(Impl.Msg);
    if (opts.capacity == 0) return error.InvalidArgument;
    const id = try freshId(gpa, opts.name);
    errdefer gpa.free(id);
    const dead = try gpa.create(DeadLetterFn(Impl));
    errdefer gpa.destroy(dead);
    dead.* = .{ .dead_letters = opts.dead_letters, .impl = impl, .id = id };
    const slot = try gpa.create(S);
    errdefer gpa.destroy(slot);
    slot.* = .init(queue, id, dead.hook(), null);
    const base = try spawnIn(Impl, gpa, queue, scope, slot, dead, impl, opts, null);
    const cell: *C = @fieldParentPtr("base", base);
    cell.own_slot = slot;
    cell.own_dead = dead;
    return base;
}

// PORT STATUS
// source: lib/eio_actor/actor.ml
// status: complete
// deviations: the actor fiber → a step machine on the RunQueue; closures
//   (`init`/`handle`/`on_effect`/`on_stop`/`describe`) → an `Impl` struct
//   with static dispatch; `handle` is synchronous (ADR §5.2 pure), `init` and
//   `onEffect` may return `.pending` and resume via `ctx.complete` (Eio
//   direct-style suspension); `onStop` is synchronous; exceptions → Zig
//   errors (`error.Canceled` = Eio.Cancel.Cancelled); `await_termination` →
//   promise waiter; `watch` → caller-owned intrusive `Watcher`
//   (`RefWatcher` for `watch_ref`); `Eio.Switch` → `Scope`; incarnations
//   are freed explicitly with `destroy`.
