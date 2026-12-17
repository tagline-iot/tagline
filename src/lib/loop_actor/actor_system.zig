//! Port of lib/eio_actor/actor_system.ml (ADR-0004 §4): a tree of
//! supervisors with a shared registry and dead-letter sink, ordered
//! shutdown with a deadline, and runtime metrics.
//!
//! Shutdown is post-order: nested supervisors (newest first) before their
//! parent, and every child of one supervisor has terminated before the next
//! supervisor is stopped. If the deadline passes first, the system's scope
//! is failed with `error.ShutdownDeadline`, which cancels the stragglers.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../async/async_core.zig");
const result_mod = @import("../result.zig");
const actor_mod = @import("actor.zig");
const S = @import("supervisor.zig");
const Scope = @import("scope.zig");
const DeadLetters = @import("dead_letters.zig");
const Registry = @import("registry.zig").Registry;
const context_mod = @import("context.zig");
const log = @import("log.zig");

const Supervisor = S.Supervisor;
const Termination = actor_mod.Termination;

pub const Metrics = struct {
    actor_count: usize = 0,
    mailbox_depth: usize = 0,
    restart_total: u64 = 0,
    failure_total: u64 = 0,
    dead_letters_total: u64 = 0,
    send_rejected_total: u64 = 0,

    /// `pp_metrics`.
    pub fn format(m: Metrics, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("actors={d} mailbox_depth={d} restarts={d} failures={d} dead_letters={d} send_rejected={d}", .{ m.actor_count, m.mailbox_depth, m.restart_total, m.failure_total, m.dead_letters_total, m.send_rejected_total });
    }
};

pub const Report = struct { graceful: bool, cancelled: usize };

/// Called with the name of the supervisor that escalated.
pub const OnEscalate = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, []const u8, Termination) void,
};

pub const CreateOptions = struct {
    name: []const u8 = "system",
    max_children: usize = 1024,
    max_supervisors: usize = 64,
    registry_capacity: usize = 4096,
    dead_letter_capacity: usize = 1024,
    shutdown_timeout: f64 = 5.0,
    random: ?S.Random = null,
    on_escalate: ?OnEscalate = null,
};

/// A supervisor of the tree. `children` are the nested supervisors in
/// creation order; they are stopped newest first.
const Node = struct {
    system: *System,
    sup: *Supervisor,
    children: std.ArrayList(*Node) = .empty,

    fn escalated(ctx: *anyopaque, n: Termination) void {
        const node: *Node = @ptrCast(@alignCast(ctx));
        if (node.system.on_escalate) |f| f.call(f.context, node.sup.name, n);
    }
};

fn validTimeout(x: f64) bool {
    return std.math.isFinite(x) and x > 0;
}

pub const System = struct {
    gpa: Allocator,
    queue: *core.RunQueue,
    clock: core.Clock,
    /// The system's actor switch; attached to the caller's scope.
    scope: Scope,
    random: ?S.Random,
    on_escalate: ?OnEscalate,
    max_children: usize,
    max_supervisors: usize,
    root: *Node,
    /// Every node, root included, in creation order.
    nodes: std.ArrayList(*Node) = .empty,
    registry: Registry,
    dead_letters: DeadLetters,
    shutdown_timeout: f64,
    shutting: bool = false,

    // Shutdown machinery.
    order: std.ArrayList(*Node) = .empty,
    next: usize = 0,
    stopping: bool = false,
    graceful: bool = true,
    cancelled: usize = 0,
    sup_waiter: core.Promise(S.Outcome).Waiter = .{ .task = .{ .run = onSupEnded } },
    deadline: core.Clock.Timer = .{ .task = .{ .run = onDeadline } },
    idle_waiter: core.Condition.Waiter = .{ .task = .{ .run = onIdle } },
    report: core.Promise(Report),

    pub const Error = error{ InvalidArgument, Canceled } || Allocator.Error;

    /// `create ~sw ~clock ()`. Heap-allocated (nodes and actors point at
    /// it); free with `destroy` once `shutdown` has completed.
    pub fn create(gpa: Allocator, queue: *core.RunQueue, parent: *Scope, clock: core.Clock, opts: CreateOptions) Error!*System {
        if (opts.max_children == 0 or opts.max_supervisors == 0 or opts.registry_capacity == 0 or opts.dead_letter_capacity == 0) return error.InvalidArgument;
        if (!validTimeout(opts.shutdown_timeout)) return error.InvalidArgument;
        const self = try gpa.create(System);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .queue = queue,
            .clock = clock,
            .scope = .init(queue),
            .random = opts.random,
            .on_escalate = opts.on_escalate,
            .max_children = opts.max_children,
            .max_supervisors = opts.max_supervisors,
            .root = undefined,
            .registry = try .init(gpa, opts.registry_capacity),
            .dead_letters = undefined,
            .shutdown_timeout = opts.shutdown_timeout,
            .report = .init(queue),
        };
        errdefer self.registry.deinit();
        self.dead_letters = try .init(gpa, opts.dead_letter_capacity);
        errdefer self.dead_letters.deinit(gpa);
        try self.scope.attachTo(parent);
        errdefer self.scope.detachFromParent();
        self.root = try self.newNode(opts.name, opts.max_children);
        log.debug("actor_system_started", .{ .name = opts.name });
        return self;
    }

    fn newNode(self: *System, name: []const u8, max_children: usize) Error!*Node {
        const node = try self.gpa.create(Node);
        errdefer self.gpa.destroy(node);
        node.* = .{ .system = self, .sup = undefined };
        node.sup = try Supervisor.create(self.gpa, self.queue, &self.scope, self.clock, .{
            .name = name,
            .max_children = max_children,
            .random = self.random,
            .on_escalate = .{ .context = node, .call = Node.escalated },
        });
        errdefer node.sup.destroy();
        try self.nodes.append(self.gpa, node);
        return node;
    }

    /// Frees the tree. The shutdown must have completed (`report` resolved).
    pub fn destroy(self: *System) void {
        std.debug.assert(self.report.isResolved() and self.scope.isIdle());
        for (self.nodes.items) |node| {
            node.sup.destroy();
            node.children.deinit(self.gpa);
            self.gpa.destroy(node);
        }
        self.nodes.deinit(self.gpa);
        self.order.deinit(self.gpa);
        self.registry.deinit();
        self.dead_letters.deinit(self.gpa);
        self.scope.detachFromParent();
        self.gpa.destroy(self);
    }

    pub fn rootSupervisor(self: *System) *Supervisor {
        return self.root.sup;
    }

    pub fn isShutDown(self: *const System) bool {
        return self.shutting;
    }

    fn findNode(self: *System, sup: *Supervisor) error{InvalidArgument}!*Node {
        for (self.nodes.items) |n| if (n.sup == sup) return n;
        return error.InvalidArgument;
    }

    /// A nested supervisor under `parent` (default: the root).
    pub fn supervisor(self: *System, parent: ?*Supervisor, name: ?[]const u8, max_children: ?usize) Error!result_mod.Result(*Supervisor, S.StartError) {
        if (max_children) |m| if (m == 0) return error.InvalidArgument;
        const p = if (parent) |s| try self.findNode(s) else self.root;
        if (self.shutting or p.sup.outcome() != null) return .{ .err = .supervisor_stopped };
        if (self.nodes.items.len - 1 >= self.max_supervisors) return .{ .err = .too_many_children };
        try p.children.ensureUnusedCapacity(self.gpa, 1);
        var buf: [256]u8 = undefined;
        const n = name orelse std.fmt.bufPrint(&buf, "{s}/{d}", .{ p.sup.name, self.nodes.items.len }) catch return error.InvalidArgument;
        const node = try self.newNode(n, max_children orelse self.max_children);
        p.children.appendAssumeCapacity(node);
        return .{ .ok = node.sup };
    }

    /// `start_child`: under `sup` (default: the root). The system's dead
    /// letter sink is used unless `opts.dead_letters` is set.
    pub fn startChild(
        self: *System,
        comptime Impl: type,
        impl: *Impl,
        sup: ?*Supervisor,
        config: S.Config,
        opts: actor_mod.Options,
    ) actor_mod.SpawnError!result_mod.Result(*S.Child(Impl), S.StartError) {
        const node = if (sup) |s| try self.findNode(s) else self.root;
        if (self.shutting) return .{ .err = .supervisor_stopped };
        var o = opts;
        if (o.dead_letters == null) o.dead_letters = &self.dead_letters;
        return node.sup.startChild(Impl, impl, config, o);
    }

    fn sumChildren(self: *System) usize {
        var n: usize = 0;
        for (self.nodes.items) |node| n += node.sup.childCount();
        return n;
    }

    pub fn metrics(self: *System) Metrics {
        var m: Metrics = .{ .dead_letters_total = self.dead_letters.total() };
        for (self.nodes.items) |node| {
            m.actor_count += node.sup.childCount();
            m.mailbox_depth += node.sup.mailboxDepth();
            m.restart_total += node.sup.restart_total;
            m.failure_total += node.sup.failure_total;
            m.send_rejected_total += node.sup.send_rejected_total;
        }
        return m;
    }

    fn postOrder(self: *System, node: *Node) Allocator.Error!void {
        var i = node.children.items.len;
        while (i > 0) {
            i -= 1;
            try self.postOrder(node.children.items[i]);
        }
        try self.order.append(self.gpa, node);
    }

    /// `shutdown ?timeout t`: the report now, or null after parking
    /// `waiter` (its task runs once the tree has terminated). Idempotent: a
    /// later call yields the same report.
    pub fn shutdown(self: *System, timeout: ?f64, waiter: *core.Promise(Report).Waiter) Error!?Report {
        const secs = timeout orelse self.shutdown_timeout;
        if (!validTimeout(secs)) return error.InvalidArgument;
        if (!self.shutting) {
            try self.order.ensureTotalCapacity(self.gpa, self.nodes.items.len);
            self.postOrder(self.root) catch unreachable;
            self.shutting = true;
            self.stopping = true;
            log.debug("actor_system_shutting_down", .{ .name = self.root.sup.name });
            self.clock.sleep(&self.deadline, context_mod.toNs(secs));
            self.step();
        }
        return self.report.wait(waiter);
    }

    /// Stops the next supervisor of the post-order once the previous one
    /// has ended.
    fn step(self: *System) void {
        while (self.next < self.order.items.len) : (self.next += 1) {
            const sup = self.order.items[self.next].sup;
            sup.stop();
            if (sup.wait(&self.sup_waiter) == null) return;
        }
        self.stopping = false;
        self.clock.cancel(&self.deadline);
        self.finishTree();
    }

    fn onSupEnded(task: *core.Task) void {
        const w: *core.Promise(S.Outcome).Waiter = @fieldParentPtr("task", task);
        const self: *System = @fieldParentPtr("sup_waiter", w);
        if (!self.stopping) return;
        self.next += 1;
        self.step();
    }

    fn onDeadline(task: *core.Task) void {
        const t: *core.Clock.Timer = @fieldParentPtr("task", task);
        const self: *System = @fieldParentPtr("deadline", t);
        if (!self.stopping) return;
        self.stopping = false;
        if (self.next < self.order.items.len) self.order.items[self.next].sup.ended.withdraw(&self.sup_waiter);
        self.graceful = false;
        self.cancelled = self.sumChildren();
        log.warn("actor_system_shutdown_deadline", .{ .name = self.root.sup.name, .cancelled = self.cancelled });
        self.scope.fail(error.ShutdownDeadline);
        self.finishTree();
    }

    /// Waits for every actor of the system's scope to end, then reports.
    fn finishTree(self: *System) void {
        if (!self.scope.isIdle()) {
            self.scope.idle.wait(&self.idle_waiter);
            return;
        }
        log.debug("actor_system_terminated", .{ .name = self.root.sup.name });
        self.report.resolve(.{ .graceful = self.graceful, .cancelled = self.cancelled });
    }

    fn onIdle(task: *core.Task) void {
        const w: *core.Condition.Waiter = @fieldParentPtr("task", task);
        const self: *System = @fieldParentPtr("idle_waiter", w);
        self.finishTree();
    }
};

// PORT STATUS
// source: lib/eio_actor/actor_system.ml
// status: complete
// deviations: no `run` (no blocking fibers: callers create, use, then drive
//   `shutdown` to completion on the loop and `destroy`); `shutdown` parks a
//   caller-owned Promise waiter instead of blocking; caller cancellation of
//   a pending shutdown is not modelled (failing the parent scope cancels the
//   tree, as in OCaml); `create`/`supervisor`/`start_child` validation
//   failures are `error.InvalidArgument`.
