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
const core = @import("uv").async_core;
const mailbox_mod = @import("mailbox.zig");
const behavior = @import("behavior.zig");
const actor_ref = @import("actor_ref.zig");
const context_mod = @import("context.zig");
const DeadLetters = @import("dead_letters.zig");
const Scope = @import("scope.zig");
const log = @import("log.zig");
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

pub const WatchError = error{TooManyWatchers};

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

    pub fn add(self: *Watchers, w: *Watcher) WatchError!void {
        if (self.count >= self.max) return error.TooManyWatchers;
        w.active = true;
        w.list = self;
        self.list.append(&w.node);
        self.count += 1;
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
    target.send(make(term)) catch |e|
        log.warn("termination_notice_undelivered", .{ .id = term.id, .generation = term.generation, .watcher = target.id(), .@"error" = @errorName(e) });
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
        pub fn watch(self: *Self, w: *Watcher) WatchError!void {
            if (self.exit) |reason| {
                w.active = true;
                w.fire(self.termination(reason));
                return;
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

// Port of test/eio_actor/actor_test.ml (ADR-0004 §5, §6, §8) on the
// deterministic loop. Handlers that suspended in OCaml (`Promise.await`,
// `Fiber.yield` inside `handle`) suspend in a pending `onEffect` here:
// `handle` is synchronous (ADR §5.2).
const testing = std.testing;
const L = @import("../actor.zig");
const H = @import("test/harness.zig");
const A = L.Actor;
const B = L.Behavior;
const Command = union(enum) { increment, decrement, get: *?i64, stop };
const PingerMsg = union(enum) { start: i64, pong: i64 };
const PongerMsg = struct { n: i64, reply_to: A.Actor(PingerMsg).Ref };

fn expectNormal(reason: ?A.ExitReason, text: []const u8) !void {
    try testing.expect(reason != null and reason.?.isNormal(text));
}

// --- the counter actor from ADR §5.4 ----------------------------------------

const Counter = struct {
    pub const Msg = Command;
    pub const State = i64;
    pub const Eff = void;
    stopped_with: [4]?i64 = undefined,
    stops: usize = 0,

    pub fn init(_: *Counter, _: *A.Actor(Msg).Ctx, out: *i64) anyerror!A.Completion {
        out.* = 0;
        return .done;
    }
    pub fn handle(_: *Counter, state: i64, msg: Command) anyerror!B.Transition(i64, void) {
        return switch (msg) {
            .increment => .{ .@"continue" = state + 1 },
            .decrement => .{ .@"continue" = state - 1 },
            .get => |slot| blk: {
                slot.* = state;
                break :blk .{ .@"continue" = state };
            },
            .stop => .{ .stop = "stop requested" },
        };
    }
    pub fn onStop(self: *Counter, _: *A.Actor(Msg).Ctx, st: ?i64, _: A.ExitReason) anyerror!void {
        self.stopped_with[self.stops] = st;
        self.stops += 1;
    }
};

fn get(loop: *H.Loop, r: A.Actor(Command).Ref) ?i64 {
    var slot: ?i64 = null;
    r.send(.{ .get = &slot }) catch return null;
    loop.settle();
    return slot;
}

test "actor counter" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Counter = .{};
    const counter = try A.spawn(Counter, testing.allocator, &loop.queue, &loop.scope, &impl, .{ .name = "counter", .capacity = 16 });
    defer counter.destroy();
    const r = counter.ref();
    try testing.expect(counter.generation() == 1 and r.generation == 1);
    try testing.expect(counter.lifecycle == .running);
    for ([_]Command{ .increment, .increment, .increment, .decrement }) |m| try r.send(m);
    try testing.expectEqual(@as(?i64, 2), get(&loop, r));
    try r.send(.stop);
    loop.settle();
    try expectNormal(counter.exitReason(), "stop requested");
    try testing.expect(counter.lifecycle == .stopped);
    try testing.expectEqual(@as(usize, 1), impl.stops);
    try testing.expectEqual(@as(?i64, 2), impl.stopped_with[0]);
    try testing.expectError(error.Stopped, r.send(.increment));
    try testing.expectEqual(@as(?i64, null), get(&loop, r));
    try testing.expect(loop.scope.isIdle());
}

// --- two actors exchanging typed messages -----------------------------------

const Ponger = struct {
    pub const Msg = PongerMsg;
    pub const State = void;
    pub const Eff = PongerMsg;
    buf: [1]PongerMsg = undefined,
    pub fn init(_: *Ponger, _: *A.Actor(Msg).Ctx, _: *void) anyerror!A.Completion {
        return .done;
    }
    pub fn handle(self: *Ponger, _: void, m: PongerMsg) anyerror!B.Transition(void, PongerMsg) {
        self.buf[0] = m;
        return .{ .continue_with = .{ .state = {}, .effects = &self.buf } };
    }
    pub fn onEffect(_: *Ponger, _: *A.Actor(Msg).Ctx, m: PongerMsg) anyerror!A.Completion {
        try m.reply_to.send(.{ .pong = m.n });
        return .done;
    }
};

const Pinger = struct {
    pub const Msg = PingerMsg;
    pub const State = struct { self: A.Actor(PingerMsg).Ref, limit: i64 };
    pub const Eff = PongerMsg;
    ponger: A.Actor(PongerMsg).Ref,
    pongs: i64 = 0,
    buf: [1]PongerMsg = undefined,
    pub fn init(_: *Pinger, ctx: *A.Actor(Msg).Ctx, out: *State) anyerror!A.Completion {
        out.* = .{ .self = ctx.selfRef(), .limit = 0 };
        return .done;
    }
    pub fn handle(self: *Pinger, st: State, msg: PingerMsg) anyerror!B.Transition(State, PongerMsg) {
        switch (msg) {
            .start => |limit| {
                self.buf[0] = .{ .n = 1, .reply_to = st.self };
                return .{ .continue_with = .{ .state = .{ .self = st.self, .limit = limit }, .effects = &self.buf } };
            },
            .pong => |n| {
                self.pongs += 1;
                if (n >= st.limit) return .{ .stop = "done" };
                self.buf[0] = .{ .n = n + 1, .reply_to = st.self };
                return .{ .continue_with = .{ .state = st, .effects = &self.buf } };
            },
        }
    }
    pub fn onEffect(self: *Pinger, _: *A.Actor(Msg).Ctx, m: PongerMsg) anyerror!A.Completion {
        try self.ponger.send(m);
        return .done;
    }
};

test "actor ping pong" {
    var loop: H.Loop = undefined;
    loop.init();
    var pong_impl: Ponger = .{};
    const ponger = try A.spawn(Ponger, testing.allocator, &loop.queue, &loop.scope, &pong_impl, .{ .name = "ponger", .capacity = 4 });
    defer ponger.destroy();
    var ping_impl: Pinger = .{ .ponger = ponger.ref() };
    const pinger = try A.spawn(Pinger, testing.allocator, &loop.queue, &loop.scope, &ping_impl, .{ .name = "pinger", .capacity = 4 });
    defer pinger.destroy();
    try pinger.ref().send(.{ .start = 5 });
    loop.settle();
    try expectNormal(pinger.exitReason(), "done");
    try testing.expectEqual(@as(i64, 5), ping_impl.pongs);
    try testing.expect(ponger.lifecycle == .running);
    ponger.stop(null);
    loop.settle();
    try expectNormal(ponger.exitReason(), "stopped");
    try testing.expect(!std.mem.eql(u8, ponger.id, pinger.id));
}

// --- effects are interpreted in order before the next message ---------------

const EffectOrder = struct {
    pub const Msg = u8;
    pub const State = void;
    pub const Eff = [2]u8;
    log: std.ArrayList([2]u8) = .empty,
    buf: [2][2]u8 = undefined,
    ctx: ?*A.Actor(u8).Ctx = null,
    yield_task: core.Task = .{ .run = resumeAfterYield },
    pending: [2]u8 = undefined,
    queue: *core.RunQueue,

    pub fn init(self: *EffectOrder, ctx: *A.Actor(u8).Ctx, _: *void) anyerror!A.Completion {
        self.ctx = ctx;
        return .done;
    }
    pub fn handle(self: *EffectOrder, _: void, n: u8) anyerror!B.Transition(void, [2]u8) {
        try self.log.append(testing.allocator, .{ 'h', n });
        self.buf = .{ .{ n, 'a' }, .{ n, 'b' } };
        return .{ .continue_with = .{ .state = {}, .effects = &self.buf } };
    }
    /// `Eio.Fiber.yield (); log := e :: !log`
    pub fn onEffect(self: *EffectOrder, _: *A.Actor(u8).Ctx, e: [2]u8) anyerror!A.Completion {
        self.pending = e;
        self.queue.post(&self.yield_task);
        return .pending;
    }
    fn resumeAfterYield(task: *core.Task) void {
        const self: *EffectOrder = @fieldParentPtr("yield_task", task);
        self.log.append(testing.allocator, self.pending) catch unreachable;
        self.ctx.?.complete({});
    }
};

test "actor effect order" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: EffectOrder = .{ .queue = &loop.queue };
    defer impl.log.deinit(testing.allocator);
    const a = try A.spawn(EffectOrder, testing.allocator, &loop.queue, &loop.scope, &impl, .{ .name = "effects", .capacity = 4 });
    defer a.destroy();
    a.ref().send(1) catch {};
    a.ref().send(2) catch {};
    a.stop(null);
    loop.settle();
    try testing.expect(a.exitReason() != null);
    try testing.expectEqualSlices([2]u8, &.{ .{ 'h', 1 }, .{ 1, 'a' }, .{ 1, 'b' }, .{ 'h', 2 }, .{ 2, 'a' }, .{ 2, 'b' } }, impl.log.items);
}

// --- at most one handler (and its effects) runs at a time -------------------

const Serial = struct {
    pub const Msg = [2]u8;
    pub const State = void;
    pub const Eff = [2]u8;
    queue: *core.RunQueue,
    ctx: ?*A.Actor([2]u8).Ctx = null,
    active: usize = 0,
    max_active: usize = 0,
    seen: std.ArrayList([2]u8) = .empty,
    buf: [1][2]u8 = undefined,
    yields: usize = 0,
    current: [2]u8 = undefined,
    yield_task: core.Task = .{ .run = onYield },

    pub fn init(self: *Serial, ctx: *A.Actor([2]u8).Ctx, _: *void) anyerror!A.Completion {
        self.ctx = ctx;
        return .done;
    }
    pub fn handle(self: *Serial, _: void, m: [2]u8) anyerror!B.Transition(void, [2]u8) {
        self.buf[0] = m;
        return .{ .continue_with = .{ .state = {}, .effects = &self.buf } };
    }
    pub fn onEffect(self: *Serial, _: *A.Actor([2]u8).Ctx, m: [2]u8) anyerror!A.Completion {
        self.active += 1;
        self.max_active = @max(self.max_active, self.active);
        self.current = m;
        self.yields = 3;
        self.queue.post(&self.yield_task);
        return .pending;
    }
    fn onYield(task: *core.Task) void {
        const self: *Serial = @fieldParentPtr("yield_task", task);
        if (self.yields > 1) {
            self.yields -= 1;
            return self.queue.post(&self.yield_task);
        }
        self.seen.append(testing.allocator, self.current) catch unreachable;
        self.active -= 1;
        self.ctx.?.complete({});
    }
};

/// `for i = 1 to per_sender do send_wait; yield done`
const SerialSender = struct {
    task: core.Task = .{ .run = run },
    waiter: core.Condition.Waiter = .{ .task = .{ .run = wake } },
    queue: *core.RunQueue,
    target: A.Actor([2]u8).Ref,
    id: u8,
    i: u8 = 1,
    failures: usize = 0,

    fn step(self: *SerialSender) void {
        if (self.i > 10) return;
        const r = self.target.sendWait(.{ self.id, self.i }, &self.waiter) orelse return;
        r catch {
            self.failures += 1;
        };
        self.i += 1;
        self.queue.post(&self.task);
    }
    fn run(task: *core.Task) void {
        const self: *SerialSender = @fieldParentPtr("task", task);
        self.step();
    }
    fn wake(task: *core.Task) void {
        const w: *core.Condition.Waiter = @fieldParentPtr("task", task);
        const self: *SerialSender = @fieldParentPtr("waiter", w);
        self.step();
    }
};

test "actor one handler at a time" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Serial = .{ .queue = &loop.queue };
    defer impl.seen.deinit(testing.allocator);
    const a = try A.spawn(Serial, testing.allocator, &loop.queue, &loop.scope, &impl, .{ .name = "serial", .capacity = 64, .overflow = .wait });
    defer a.destroy();
    var senders: [4]SerialSender = undefined;
    for (&senders, 0..) |*s, id| {
        s.* = .{ .queue = &loop.queue, .target = a.ref(), .id = @intCast(id) };
        s.step();
    }
    loop.settle();
    for (senders) |s| try testing.expect(s.i == 11 and s.failures == 0);
    a.stop(null);
    loop.settle();
    try testing.expectEqual(@as(usize, 1), impl.max_active);
    try testing.expectEqual(@as(usize, 40), impl.seen.items.len);
    for (0..4) |s| {
        var next: u8 = 1;
        for (impl.seen.items) |m| if (m[0] == s) {
            try testing.expectEqual(next, m[1]);
            next += 1;
        };
        try testing.expectEqual(@as(u8, 11), next);
    }
}

// --- a stopped actor rejects sends; stop is idempotent ----------------------

const Plain = struct {
    pub const Msg = void;
    pub const State = void;
    handled: usize = 0,
    stops: usize = 0,
    pub fn init(_: *Plain, _: *A.Actor(void).Ctx, _: *void) anyerror!A.Completion {
        return .done;
    }
    pub fn handle(self: *Plain, _: void, _: void) anyerror!B.Transition(void, void) {
        self.handled += 1;
        return .{ .@"continue" = {} };
    }
    pub fn onStop(self: *Plain, _: *A.Actor(void).Ctx, _: ?void, _: A.ExitReason) anyerror!void {
        self.stops += 1;
    }
};

/// A handler blocked on a gate (`Eio.Promise.await gate` → pending effect
/// completed by the test).
const Gated = struct {
    pub const Msg = void;
    pub const State = void;
    pub const Eff = void;
    ctx: ?*A.Actor(void).Ctx = null,
    blocked: bool = false,
    hook: core.Cancel.Hook = .{ .fire = onCancel },
    buf: [1]void = .{{}},
    pub fn init(self: *Gated, ctx: *A.Actor(void).Ctx, _: *void) anyerror!A.Completion {
        self.ctx = ctx;
        return .done;
    }
    pub fn handle(self: *Gated, _: void, _: void) anyerror!B.Transition(void, void) {
        return .{ .continue_with = .{ .state = {}, .effects = &self.buf } };
    }
    pub fn onEffect(self: *Gated, ctx: *A.Actor(void).Ctx, _: void) anyerror!A.Completion {
        self.blocked = true;
        try ctx.cancel.register(&self.hook);
        return .pending;
    }
    fn open(self: *Gated) void {
        self.blocked = false;
        self.ctx.?.cancel.unregister(&self.hook);
        self.ctx.?.complete({});
    }
    fn onCancel(hook: *core.Cancel.Hook) void {
        const self: *Gated = @fieldParentPtr("hook", hook);
        self.blocked = false;
        self.ctx.?.complete(error.Canceled);
    }
};

const Waiting = struct {
    waiter: core.Condition.Waiter = .{ .task = .{ .run = wake } },
    target: A.Actor(void).Ref,
    result: ?L.ActorRef.SendResult = null,
    fn start(self: *Waiting) void {
        self.result = self.target.sendWait({}, &self.waiter);
    }
    fn wake(task: *core.Task) void {
        const w: *core.Condition.Waiter = @fieldParentPtr("task", task);
        const self: *Waiting = @fieldParentPtr("waiter", w);
        self.start();
    }
};

test "actor stop rejects" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Plain = .{};
    const a = try A.spawn(Plain, testing.allocator, &loop.queue, &loop.scope, &impl, .{ .name = "drain", .capacity = 8 });
    defer a.destroy();
    const r = a.ref();
    for (0..3) |_| r.send({}) catch {};
    a.stop("first");
    try testing.expect(a.lifecycle == .stopping);
    a.stop("second");
    try testing.expectError(error.Stopped, r.send({}));
    var dummy: core.Condition.Waiter = .{ .task = .{ .run = undefined } };
    try testing.expectError(error.Stopped, r.sendWait({}, &dummy).?);
    loop.settle();
    try expectNormal(a.exitReason(), "first");
    a.stop(null);
    try testing.expectEqual(@as(usize, 3), impl.handled);
    try testing.expectEqual(@as(usize, 1), impl.stops);
    try testing.expectEqual(@as(u64, 2), a.mailboxStats().stopped);

    // Discard drops what is queued.
    var dimpl: Plain = .{};
    const d = try A.spawn(Plain, testing.allocator, &loop.queue, &loop.scope, &dimpl, .{ .name = "discard", .capacity = 8, .shutdown = .discard });
    defer d.destroy();
    for (0..3) |_| d.ref().send({}) catch {};
    d.stop(null);
    loop.settle();
    try expectNormal(d.exitReason(), "stopped");
    try testing.expectEqual(@as(usize, 0), dimpl.handled);
    try testing.expectEqual(@as(u64, 3), d.mailboxStats().discarded);

    // A sender blocked by Wait wakes with Stopped.
    var gimpl: Gated = .{};
    const w = try A.spawn(Gated, testing.allocator, &loop.queue, &loop.scope, &gimpl, .{ .name = "wait", .capacity = 1, .overflow = .wait, .shutdown = .discard });
    defer w.destroy();
    w.ref().send({}) catch {};
    loop.settle(); // the handler now waits on the gate
    try testing.expect(gimpl.blocked);
    w.ref().send({}) catch {}; // the mailbox is full
    try testing.expectError(error.MailboxFull, w.ref().send({}));
    var blocked: Waiting = .{ .target = w.ref() };
    blocked.start();
    loop.settle();
    try testing.expect(blocked.result == null);
    w.stop(null);
    loop.settle();
    try testing.expectError(error.Stopped, blocked.result.?);
    try testing.expect(w.exitReason() == null);
    gimpl.open();
    loop.settle();
    try expectNormal(w.exitReason(), "stopped");
}

// --- stop during init, and a self-send from init ------------------------------

const SlowInit = struct {
    pub const Msg = []const u8;
    pub const State = void;
    ctx: ?*A.Actor([]const u8).Ctx = null,
    handled: std.ArrayList([]const u8) = .empty,
    pub fn init(self: *SlowInit, ctx: *A.Actor([]const u8).Ctx, _: *void) anyerror!A.Completion {
        self.ctx = ctx;
        ctx.selfRef().send("from init") catch {};
        return .pending;
    }
    pub fn handle(self: *SlowInit, _: void, m: []const u8) anyerror!B.Transition(void, void) {
        try self.handled.append(testing.allocator, m);
        return .{ .@"continue" = {} };
    }
};

test "actor stop during init" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: SlowInit = .{};
    defer impl.handled.deinit(testing.allocator);
    const a = try A.spawn(SlowInit, testing.allocator, &loop.queue, &loop.scope, &impl, .{ .name = "slow-init", .capacity = 4 });
    defer a.destroy();
    try testing.expect(a.lifecycle == .starting);
    a.stop(null);
    try testing.expect(a.lifecycle == .stopping);
    impl.ctx.?.complete({});
    loop.settle();
    try expectNormal(a.exitReason(), "stopped");
    try testing.expectEqual(@as(usize, 1), impl.handled.items.len);
    try testing.expectEqualStrings("from init", impl.handled.items[0]);
}

// --- stale references never reach a newer generation ------------------------

test "actor stale reference" {
    var q: core.RunQueue = .{};
    const S = L.ActorRef.Slot([]const u8);
    var slot = S.init(&q, "stale#0", null, null);
    var mb1 = try S.Mbox.init(testing.allocator, &q, 4, .reject);
    defer mb1.deinit(testing.allocator);
    var mb2 = try S.Mbox.init(testing.allocator, &q, 4, .reject);
    defer mb2.deinit(testing.allocator);
    var p1: L.ActorRef.Pending = .{ .max = 1 };
    var p2: L.ActorRef.Pending = .{ .max = 1 };
    const r0 = slot.install(&mb1, &p1);
    try testing.expectEqual(@as(u64, 1), r0.generation);
    const r1 = slot.install(&mb2, &p2);
    try testing.expectEqual(@as(u64, 2), r1.generation);
    try testing.expectEqualStrings(r0.id(), r1.id());
    try testing.expect(!r0.eql(r1));
    try testing.expectError(error.Stopped, r0.send("x"));
    var dummy: core.Condition.Waiter = .{ .task = .{ .run = undefined } };
    try testing.expectError(error.Stopped, r0.sendWait("x", &dummy).?);
    try testing.expectEqual(@as(usize, 0), mb1.depth());
    try r1.send("y");
    try testing.expectEqual(@as(usize, 1), mb2.depth());
}

// --- failure isolation --------------------------------------------------------

const Crashing = struct {
    pub const Msg = enum { inc, boom };
    pub const State = i64;
    calls: usize = 0,
    last: ?i64 = null,
    reason: ?A.ExitReason = null,
    pub fn init(_: *Crashing, _: *A.Actor(Msg).Ctx, out: *i64) anyerror!A.Completion {
        out.* = 10;
        return .done;
    }
    pub fn handle(_: *Crashing, st: i64, m: Msg) anyerror!B.Transition(i64, void) {
        return switch (m) {
            .inc => .{ .@"continue" = st + 1 },
            .boom => error.Boom,
        };
    }
    pub fn onStop(self: *Crashing, _: *A.Actor(Msg).Ctx, st: ?i64, r: A.ExitReason) anyerror!void {
        self.calls += 1;
        self.last = st;
        self.reason = r;
    }
};

const BadInit = struct {
    pub const Msg = void;
    pub const State = void;
    stops: usize = 0,
    last: ?void = {},
    pub fn init(_: *BadInit, _: *A.Actor(void).Ctx, _: *void) anyerror!A.Completion {
        return error.Init;
    }
    pub fn handle(_: *BadInit, _: void, _: void) anyerror!B.Transition(void, void) {
        return .{ .@"continue" = {} };
    }
    pub fn onStop(self: *BadInit, _: *A.Actor(void).Ctx, st: ?void, _: A.ExitReason) anyerror!void {
        self.stops += 1;
        self.last = st;
    }
};

const BadEffect = struct {
    pub const Msg = void;
    pub const State = void;
    pub const Eff = void;
    buf: [1]void = .{{}},
    pub fn init(_: *BadEffect, _: *A.Actor(void).Ctx, _: *void) anyerror!A.Completion {
        return .done;
    }
    pub fn handle(self: *BadEffect, _: void, _: void) anyerror!B.Transition(void, void) {
        return .{ .continue_with = .{ .state = {}, .effects = &self.buf } };
    }
    pub fn onEffect(_: *BadEffect, _: *A.Actor(void).Ctx, _: void) anyerror!A.Completion {
        return error.Effect;
    }
};

const BadCleanup = struct {
    pub const Msg = void;
    pub const State = void;
    pub fn init(_: *BadCleanup, _: *A.Actor(void).Ctx, _: *void) anyerror!A.Completion {
        return .done;
    }
    pub fn handle(_: *BadCleanup, _: void, _: void) anyerror!B.Transition(void, void) {
        return .{ .stop = "bye" };
    }
    pub fn onStop(_: *BadCleanup, _: *A.Actor(void).Ctx, _: ?void, _: A.ExitReason) anyerror!void {
        return error.Cleanup;
    }
};

test "actor failure isolation" {
    var loop: H.Loop = undefined;
    loop.init();
    var sib_impl: Counter = .{};
    const sibling = try A.spawn(Counter, testing.allocator, &loop.queue, &loop.scope, &sib_impl, .{ .name = "sibling", .capacity = 4 });
    defer sibling.destroy();
    var cimpl: Crashing = .{};
    const crashing = try A.spawn(Crashing, testing.allocator, &loop.queue, &loop.scope, &cimpl, .{ .name = "crashing", .capacity = 4 });
    defer crashing.destroy();
    const r = crashing.ref();
    r.send(.inc) catch {};
    r.send(.boom) catch {};
    r.send(.inc) catch {};
    loop.settle();
    try testing.expectEqual(error.Boom, crashing.exitReason().?.crashed);
    try testing.expectEqual(error.Boom, crashing.lifecycle.failed);
    try testing.expect(cimpl.calls == 1 and cimpl.last.? == 11 and cimpl.reason.? == .crashed);
    try testing.expectError(error.Stopped, r.send(.inc));
    try testing.expectEqual(@as(u64, 1), crashing.mailboxStats().discarded);
    sibling.ref().send(.increment) catch {};
    try testing.expectEqual(@as(?i64, 1), get(&loop, sibling.ref()));

    var bimpl: BadInit = .{};
    const bad_init = try A.spawn(BadInit, testing.allocator, &loop.queue, &loop.scope, &bimpl, .{ .name = "bad-init", .capacity = 4 });
    defer bad_init.destroy();
    try testing.expectEqual(error.Init, bad_init.exitReason().?.crashed);
    try testing.expect(bimpl.stops == 1 and bimpl.last == null);

    var eimpl: BadEffect = .{};
    const bad_effect = try A.spawn(BadEffect, testing.allocator, &loop.queue, &loop.scope, &eimpl, .{ .name = "bad-effect", .capacity = 4 });
    defer bad_effect.destroy();
    bad_effect.ref().send({}) catch {};
    loop.settle();
    try testing.expectEqual(error.Effect, bad_effect.exitReason().?.crashed);

    var climpl: BadCleanup = .{};
    const bad_cleanup = try A.spawn(BadCleanup, testing.allocator, &loop.queue, &loop.scope, &climpl, .{ .name = "bad-cleanup", .capacity = 4 });
    defer bad_cleanup.destroy();
    bad_cleanup.ref().send({}) catch {};
    loop.settle();
    try expectNormal(bad_cleanup.exitReason(), "bye");
    try testing.expect(sibling.lifecycle == .running);
    sibling.stop(null);
    loop.settle();
    try testing.expect(loop.scope.isIdle() and loop.scope.failure == null);
}

// --- on_stop exactly once under stop, failure and cancellation --------------

const Blocking = struct {
    pub const Msg = void;
    pub const State = void;
    pub const Eff = void;
    gate: Gated = .{},
    name: []const u8 = "",
    stops: *std.ArrayList(A.ExitReason),
    buf: [1]void = .{{}},
    pub fn init(self: *Blocking, ctx: *A.Actor(void).Ctx, _: *void) anyerror!A.Completion {
        self.gate.ctx = ctx;
        return .done;
    }
    pub fn handle(self: *Blocking, _: void, _: void) anyerror!B.Transition(void, void) {
        return .{ .continue_with = .{ .state = {}, .effects = &self.buf } };
    }
    /// Blocks forever: only cancellation ends this effect.
    pub fn onEffect(self: *Blocking, ctx: *A.Actor(void).Ctx, e: void) anyerror!A.Completion {
        return self.gate.onEffect(ctx, e);
    }
    pub fn onStop(self: *Blocking, _: *A.Actor(void).Ctx, _: ?void, r: A.ExitReason) anyerror!void {
        try self.stops.append(testing.allocator, r);
    }
};

const Failing = struct {
    pub const Msg = void;
    pub const State = void;
    count: usize = 0,
    pub fn init(_: *Failing, _: *A.Actor(void).Ctx, _: *void) anyerror!A.Completion {
        return .done;
    }
    pub fn handle(_: *Failing, _: void, _: void) anyerror!B.Transition(void, void) {
        return error.X;
    }
    pub fn onStop(self: *Failing, _: *A.Actor(void).Ctx, _: ?void, _: A.ExitReason) anyerror!void {
        self.count += 1;
    }
};

test "actor on_stop under cancellation" {
    var loop: H.Loop = undefined;
    loop.init();
    var stops: std.ArrayList(A.ExitReason) = .empty;
    defer stops.deinit(testing.allocator);
    var idle_impl: Blocking = .{ .stops = &stops };
    var busy_impl: Blocking = .{ .stops = &stops };
    const idle = try A.spawn(Blocking, testing.allocator, &loop.queue, &loop.scope, &idle_impl, .{ .name = "idle", .capacity = 4 });
    defer idle.destroy();
    const busy = try A.spawn(Blocking, testing.allocator, &loop.queue, &loop.scope, &busy_impl, .{ .name = "busy", .capacity = 4 });
    defer busy.destroy();
    busy.ref().send({}) catch {};
    loop.yieldOnce();
    loop.scope.fail(error.Exit);
    loop.settle();
    try testing.expectEqual(error.Exit, loop.scope.failure.?);
    try testing.expect(loop.scope.isIdle());
    try testing.expectEqual(@as(usize, 2), stops.items.len);
    for (stops.items) |r| try testing.expect(r == .cancelled);
    for ([_]*A.Actor(void){ idle, busy }) |a| {
        try testing.expect(a.exitReason().? == .cancelled);
        try testing.expect(a.lifecycle == .stopped);
        try testing.expectError(error.Stopped, a.ref().send({}));
    }

    // stop and failure, called repeatedly
    var loop2: H.Loop = undefined;
    loop2.init();
    var fimpl: Failing = .{};
    const once = try A.spawn(Failing, testing.allocator, &loop2.queue, &loop2.scope, &fimpl, .{ .name = "once", .capacity = 4 });
    defer once.destroy();
    once.ref().send({}) catch {};
    loop2.settle();
    once.stop(null);
    once.stop(null);
    loop2.settle();
    try testing.expectEqual(@as(usize, 1), fimpl.count);

    // await_termination from a cancelled waiter: the actor is unaffected.
    var pimpl: Plain = .{};
    const a = try A.spawn(Plain, testing.allocator, &loop2.queue, &loop2.scope, &pimpl, .{ .name = "waited", .capacity = 4 });
    defer a.destroy();
    var waiter: core.Promise(A.ExitReason).Waiter = .{ .task = .{ .run = undefined } };
    try testing.expect(a.awaitTermination(&waiter) == null);
    a.terminated.withdraw(&waiter);
    loop2.settle();
    try testing.expect(a.lifecycle == .running);
    a.stop(null);
    loop2.settle();
    try testing.expect(loop2.scope.isIdle());
}

// --- no leaks: the scope is idle after stop ---------------------------------

test "actor no leak" {
    var loop: H.Loop = undefined;
    loop.init();
    var impls: [5]Plain = @splat(.{});
    var actors: [5]*A.Actor(void) = undefined;
    for (&actors, &impls, 0..) |*a, *impl, i| {
        var name_buf: [8]u8 = undefined;
        a.* = try A.spawn(Plain, testing.allocator, &loop.queue, &loop.scope, impl, .{ .name = try std.fmt.bufPrint(&name_buf, "a{d}", .{i}), .capacity = 2 });
    }
    defer for (actors) |a| a.destroy();
    for (actors) |a| a.stop(null);
    loop.settle();
    try testing.expect(loop.scope.isIdle());
    for (actors) |a| {
        try expectNormal(a.exitReason(), "stopped");
        try testing.expect(a.lifecycle == .stopped);
    }
}

test "actor invalid capacity" {
    var loop: H.Loop = undefined;
    loop.init();
    var impl: Plain = .{};
    try testing.expectError(error.InvalidArgument, A.spawn(Plain, testing.allocator, &loop.queue, &loop.scope, &impl, .{ .name = "bad", .capacity = 0 }));
}
