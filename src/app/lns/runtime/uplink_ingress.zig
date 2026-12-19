//! Bounded deduplication coordinator that submits completed uplinks to Store.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const Pipeline = @import("uplink_pipeline.zig");

pub const Metadata = struct {
    correlation_id: Domain.CorrelationId,
    received_at: []const u8,
    ack_expires_at_ms: ?i64,
    class_b_periodicity: ?i64,
};

pub const MetadataProvider = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, Allocator, Domain.Dedup.LogicalUplink) anyerror!Metadata,
};

pub const Completion = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, Outcome) void,
};

pub const Outcome = union(enum) {
    processed: Pipeline.Outcome,
    queue_rejected: enum { overloaded, unavailable },
    worker_failed: anyerror,
};

pub const Ingested = enum { started, aggregated, dropped_observation_limit, dropped_capacity };

const WorkerOp = Store.Service.Op(*Submitted, Pipeline.Outcome, void);

const Submitted = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    request: Pipeline.Request,
    completion: Completion,
    operation: *WorkerOp,

    fn run(self: *Submitted, db: *Store.T) Allocator.Error!@import("../../../lib/result.zig").Result(Pipeline.Outcome, void) {
        return .{ .ok = try Pipeline.process(
            self.request.arena,
            db,
            self.request.logical,
            self.request.correlation_id,
            self.request.received_at,
            self.request.ack_expires_at_ms,
            self.request.class_b_periodicity,
        ) };
    }

    fn done(self: *Submitted, outcome: WorkerOp.Outcome) void {
        const result = outcome catch |err| {
            self.completion.call(self.completion.context, .{ .worker_failed = err });
            self.destroy();
            return;
        };
        switch (result) {
            .ok => |processed| self.completion.call(self.completion.context, .{ .processed = processed }),
            .err => |err| switch (err) {
                .overloaded => self.completion.call(self.completion.context, .{ .queue_rejected = .overloaded }),
                .unavailable => self.completion.call(self.completion.context, .{ .queue_rejected = .unavailable }),
                .job_error => self.completion.call(self.completion.context, .{ .worker_failed = error.UnexpectedJobError }),
            },
        }
        self.destroy();
    }

    fn destroy(self: *Submitted) void {
        const gpa = self.gpa;
        self.arena.deinit();
        gpa.destroy(self.operation);
        gpa.destroy(self);
    }
};

/// Owns at most `max_pending` deduplication windows. The event-loop owner
/// calls `expire(now_ns)` when `nextDeadlineNs()` is due and calls `ingest`
/// for each CRC-valid uplink. Store work always runs asynchronously on its
/// writer; completion callbacks return on the loop through Store.Service.
pub const Ingress = struct {
    gpa: Allocator,
    store: *Store.Service.Service,
    metadata: MetadataProvider,
    window_ns: i64,
    pending: []?Domain.Dedup,
    count: usize = 0,

    pub const Error = Allocator.Error || error{InvalidArgument};

    pub fn create(
        gpa: Allocator,
        store: *Store.Service.Service,
        max_pending: usize,
        window_ns: i64,
        metadata: MetadataProvider,
    ) Error!Ingress {
        if (max_pending == 0 or window_ns <= 0) return error.InvalidArgument;
        const pending = try gpa.alloc(?Domain.Dedup, max_pending);
        @memset(pending, null);
        return .{ .gpa = gpa, .store = store, .metadata = metadata, .window_ns = window_ns, .pending = pending };
    }

    pub fn deinit(self: *Ingress) void {
        self.gpa.free(self.pending);
        self.* = undefined;
    }

    /// Earliest monotonic deadline for the event loop timer.
    pub fn nextDeadlineNs(self: *const Ingress) ?i64 {
        var earliest: ?i64 = null;
        for (self.pending) |slot| if (slot) |aggregate| {
            const deadline = std.math.add(i64, aggregate.started_at, aggregate.window_ns) catch std.math.maxInt(i64);
            if (earliest == null or deadline < earliest.?) earliest = deadline;
        };
        return earliest;
    }

    /// Flush every elapsed window. Call before sleeping until the next
    /// deadline and after each timer wake.
    pub fn expire(self: *Ingress, now_ns: i64, completion: Completion) void {
        var index: usize = 0;
        while (index < self.pending.len) {
            const aggregate = self.pending[index] orelse {
                index += 1;
                continue;
            };
            if (!aggregate.due(now_ns)) {
                index += 1;
                continue;
            }
            self.remove(index);
            self.submit(aggregate.finalize(), completion);
        }
    }

    /// Add one validated radio observation, first emitting windows already
    /// due at its monotonic receive time.
    pub fn ingest(self: *Ingress, uplink: @import("../../../lib/lorawan/gateway_core.zig").Uplink, received_mono_ns: i64, completion: Completion) Ingested {
        self.expire(received_mono_ns, completion);
        for (self.pending) |*slot| if (slot.*) |aggregate| {
            if (!std.mem.eql(u8, aggregate.phy_payload, uplink.phy_payload)) continue;
            slot.* = aggregate.add(.{ .uplink = uplink, .received_mono_ns = received_mono_ns }) catch |err| switch (err) {
                error.ObservationLimit => return .dropped_observation_limit,
                error.PayloadMismatch, error.WindowClosed => unreachable,
            };
            return .aggregated;
        };
        if (self.count == self.pending.len) return .dropped_capacity;
        const aggregate = Domain.Dedup.start(self.window_ns, received_mono_ns, uplink) catch unreachable;
        for (self.pending) |*slot| if (slot.* == null) {
            slot.* = aggregate;
            self.count += 1;
            return .started;
        };
        unreachable;
    }

    /// Flush all outstanding windows, for graceful shutdown.
    pub fn flushAll(self: *Ingress, completion: Completion) void {
        var index: usize = 0;
        while (index < self.pending.len) {
            if (self.pending[index]) |aggregate| {
                self.remove(index);
                self.submit(aggregate.finalize(), completion);
            } else index += 1;
        }
    }

    fn remove(self: *Ingress, index: usize) void {
        self.pending[index] = null;
        self.count -= 1;
    }

    fn submit(self: *Ingress, logical: Domain.Dedup.LogicalUplink, completion: Completion) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        var transferred = false;
        defer if (!transferred) arena.deinit();
        const allocator = arena.allocator();
        var owned = logical;
        const phy_payload = allocator.dupe(u8, logical.phy_payload) catch {
            completion.call(completion.context, .{ .worker_failed = error.OutOfMemory });
            return;
        };
        owned.phy_payload = phy_payload;
        for (owned.receptions.items[0..owned.receptions.len]) |*reception| reception.uplink.phy_payload = phy_payload;
        owned.best.uplink.phy_payload = phy_payload;
        const metadata = self.metadata.call(self.metadata.context, allocator, owned) catch |err| {
            completion.call(completion.context, .{ .worker_failed = err });
            return;
        };
        const request: Pipeline.Request = .{
            .arena = allocator,
            .logical = owned,
            .correlation_id = metadata.correlation_id,
            .received_at = allocator.dupe(u8, metadata.received_at) catch {
                completion.call(completion.context, .{ .worker_failed = error.OutOfMemory });
                return;
            },
            .ack_expires_at_ms = metadata.ack_expires_at_ms,
            .class_b_periodicity = metadata.class_b_periodicity,
        };
        const operation = self.gpa.create(WorkerOp) catch {
            completion.call(completion.context, .{ .worker_failed = error.OutOfMemory });
            return;
        };
        const submitted = self.gpa.create(Submitted) catch {
            self.gpa.destroy(operation);
            completion.call(completion.context, .{ .worker_failed = error.OutOfMemory });
            return;
        };
        submitted.* = .{ .gpa = self.gpa, .arena = arena, .request = request, .completion = completion, .operation = operation };
        operation.* = .{ .context = submitted, .operation = Submitted.run, .done = Submitted.done };
        if (operation.write(self.store, .normal)) |rejected| switch (rejected) {
            .overloaded => completion.call(completion.context, .{ .queue_rejected = .overloaded }),
            .unavailable => completion.call(completion.context, .{ .queue_rejected = .unavailable }),
        } else {
            transferred = true;
            return;
        }
        transferred = true;
        submitted.destroy();
    }
};

// PORT STATUS
// source: gateway actor deduplication and Store handoff in lib/lns_runtime/lns_runtime.ml
// status: bounded aggregate lifecycle and asynchronous writer submission ported;
//         the gateway actor must drive ingest/expire and provide runtime metadata.
