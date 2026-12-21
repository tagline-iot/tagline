//! Bounded deduplication coordinator that submits completed uplinks to Store.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const Pipeline = @import("uplink_pipeline.zig");
const ClassC = @import("class_c.zig");

pub const Metadata = struct {
    correlation_id: Domain.CorrelationId,
    received_at: []const u8,
    now_ms: i64,
    ack_expires_at_ms: ?i64,
};

pub const MetadataProvider = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, Allocator, Domain.Dedup.LogicalUplink) anyerror!Metadata,
};

pub const Completion = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, Outcome) void,
};

/// Borrowed join aggregates and Class C work remain valid for the duration
/// of the callback. Consumers that retain them must copy the payload and receptions.
pub const Outcome = union(enum) {
    processed: Pipeline.Outcome,
    join_requested: struct { logical: Domain.Dedup.LogicalUplink, correlation_id: Domain.CorrelationId },
    class_c_discovered: struct { accepted: Pipeline.Accepted, work: ?ClassC.Work },
    class_c_discovery_failed: Store.Error,
    queue_rejected: enum { overloaded, unavailable },
    worker_failed: anyerror,
};

pub const Ingested = enum { started, aggregated, dropped_observation_limit, dropped_capacity, dropped_allocation_failure };

const WorkerOp = Store.Service.Op(*Submitted, Pipeline.Outcome, void);

const OwnedAggregate = struct {
    value: Domain.Dedup,
    phy_payload: []u8,
};

const Submitted = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    request: Pipeline.Request,
    completion: Completion,
    now_ms: i64,
    store: *Store.Service.Service,
    operation: *WorkerOp,
    owned_payload: []u8,

    fn run(self: *Submitted, db: *Store.T) Allocator.Error!@import("../../../lib/result.zig").Result(Pipeline.Outcome, void) {
        return .{ .ok = try Pipeline.process(
            self.request.arena,
            db,
            self.request.logical,
            self.request.correlation_id,
            self.request.received_at,
            self.request.ack_expires_at_ms,
        ) };
    }

    fn done(self: *Submitted, outcome: WorkerOp.Outcome) void {
        const result = outcome catch |err| {
            self.completion.call(self.completion.context, .{ .worker_failed = err });
            self.destroy();
            return;
        };
        switch (result) {
            .ok => |processed| switch (processed) {
                .accepted => |accepted| {
                    if (self.discoverClassC(accepted)) return;
                    self.destroy();
                    return;
                },
                else => self.completion.call(self.completion.context, .{ .processed = processed }),
            },
            .err => |err| switch (err) {
                .overloaded => self.completion.call(self.completion.context, .{ .queue_rejected = .overloaded }),
                .unavailable => self.completion.call(self.completion.context, .{ .queue_rejected = .unavailable }),
                .job_error => self.completion.call(self.completion.context, .{ .worker_failed = error.UnexpectedJobError }),
            },
        }
        self.destroy();
    }

    const DiscoveryOp = Store.Service.Op(*Discovery, ?ClassC.Work, Store.Error);
    const Discovery = struct {
        submitted: *Submitted,
        accepted: Pipeline.Accepted,
        arena: std.heap.ArenaAllocator,
        operation: *DiscoveryOp,

        fn run(self: *Discovery, db: *Store.T) anyerror!@import("../../../lib/result.zig").Result(?ClassC.Work, Store.Error) {
            return ClassC.queued(self.arena.allocator(), db, self.accepted.candidate.tenant_id, self.accepted.candidate.dev_eui, self.accepted.candidate.activation_id, self.submitted.now_ms);
        }

        fn done(self: *Discovery, outcome: DiscoveryOp.Outcome) void {
            const submitted = self.submitted;
            const result = outcome catch {
                submitted.completion.call(submitted.completion.context, .{ .worker_failed = error.UnexpectedJobError });
                self.cleanup();
                return;
            };
            switch (result) {
                .ok => |work| submitted.completion.call(submitted.completion.context, .{ .class_c_discovered = .{ .accepted = self.accepted, .work = work } }),
                .err => |err| switch (err) {
                    .job_error => |store_err| submitted.completion.call(submitted.completion.context, .{ .class_c_discovery_failed = store_err }),
                    .overloaded => submitted.completion.call(submitted.completion.context, .{ .worker_failed = error.StoreQueueOverloaded }),
                    .unavailable => submitted.completion.call(submitted.completion.context, .{ .worker_failed = error.StoreUnavailable }),
                },
            }
            self.cleanup();
        }

        fn cleanup(self: *Discovery) void {
            const submitted = self.submitted;
            self.arena.deinit();
            submitted.gpa.destroy(self.operation);
            submitted.gpa.destroy(self);
            submitted.destroy();
        }
    };

    fn discoverClassC(self: *Submitted, accepted: Pipeline.Accepted) bool {
        const discovery = self.gpa.create(Discovery) catch {
            self.completion.call(self.completion.context, .{ .worker_failed = error.OutOfMemory });
            return false;
        };
        const operation = self.gpa.create(DiscoveryOp) catch {
            self.gpa.destroy(discovery);
            self.completion.call(self.completion.context, .{ .worker_failed = error.OutOfMemory });
            return false;
        };
        discovery.* = .{ .submitted = self, .accepted = accepted, .arena = std.heap.ArenaAllocator.init(self.gpa), .operation = operation };
        operation.* = .{ .context = discovery, .operation = Discovery.run, .done = Discovery.done };
        if (operation.read(self.store)) |rejected| {
            self.gpa.destroy(operation);
            self.gpa.destroy(discovery);
            self.completion.call(self.completion.context, .{ .worker_failed = switch (rejected) {
                .overloaded => error.StoreQueueOverloaded,
                .unavailable => error.StoreUnavailable,
                .job_error => error.UnexpectedJobError,
            } });
            return false;
        }
        return true;
    }

    fn destroy(self: *Submitted) void {
        const gpa = self.gpa;
        self.arena.deinit();
        gpa.free(self.owned_payload);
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
    pending: []?OwnedAggregate,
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
        const pending = try gpa.alloc(?OwnedAggregate, max_pending);
        @memset(pending, null);
        return .{ .gpa = gpa, .store = store, .metadata = metadata, .window_ns = window_ns, .pending = pending };
    }

    pub fn deinit(self: *Ingress) void {
        for (self.pending) |slot| if (slot) |owned| self.gpa.free(owned.phy_payload);
        self.gpa.free(self.pending);
        self.* = undefined;
    }

    /// Earliest monotonic deadline for the event loop timer.
    pub fn nextDeadlineNs(self: *const Ingress) ?i64 {
        var earliest: ?i64 = null;
        for (self.pending) |slot| if (slot) |owned| {
            const aggregate = owned.value;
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
            const owned = self.pending[index] orelse {
                index += 1;
                continue;
            };
            const aggregate = owned.value;
            if (!aggregate.due(now_ns)) {
                index += 1;
                continue;
            }
            _ = self.remove(index);
            self.submit(owned, completion);
        }
    }

    /// Add one validated radio observation, first emitting windows already
    /// due at its monotonic receive time.
    pub fn ingest(self: *Ingress, uplink: @import("../../../lib/lorawan/gateway_core.zig").Uplink, received_mono_ns: i64, completion: Completion) Ingested {
        const payload = self.gpa.dupe(u8, uplink.phy_payload) catch return .dropped_allocation_failure;
        return self.ingestOwned(uplink, payload, received_mono_ns, completion);
    }

    /// Add an observation whose packet bytes are already owned by the caller.
    /// Ownership transfers to this function; the bytes are freed or retained
    /// by an aggregate regardless of the result.
    pub fn ingestOwned(
        self: *Ingress,
        uplink: @import("../../../lib/lorawan/gateway_core.zig").Uplink,
        owned_payload: []u8,
        received_mono_ns: i64,
        completion: Completion,
    ) Ingested {
        var payload_transferred = false;
        defer if (!payload_transferred) self.gpa.free(owned_payload);
        var owned_uplink = uplink;
        owned_uplink.phy_payload = owned_payload;
        self.expire(received_mono_ns, completion);
        for (self.pending) |*slot| if (slot.*) |*owned| {
            const aggregate = owned.value;
            if (!std.mem.eql(u8, aggregate.phy_payload, owned_payload)) continue;
            var reception = owned_uplink;
            reception.phy_payload = owned.phy_payload;
            owned.value = aggregate.add(.{ .uplink = reception, .received_mono_ns = received_mono_ns }) catch |err| switch (err) {
                error.ObservationLimit => return .dropped_observation_limit,
                error.PayloadMismatch, error.WindowClosed => unreachable,
            };
            return .aggregated;
        };
        if (self.count == self.pending.len) return .dropped_capacity;
        const aggregate = Domain.Dedup.start(self.window_ns, received_mono_ns, owned_uplink) catch unreachable;
        for (self.pending) |*slot| if (slot.* == null) {
            slot.* = .{ .value = aggregate, .phy_payload = owned_payload };
            self.count += 1;
            payload_transferred = true;
            return .started;
        };
        unreachable;
    }

    /// Flush all outstanding windows, for graceful shutdown.
    pub fn flushAll(self: *Ingress, completion: Completion) void {
        var index: usize = 0;
        while (index < self.pending.len) {
            if (self.pending[index]) |owned| {
                _ = self.remove(index);
                self.submit(owned, completion);
            } else index += 1;
        }
    }

    fn remove(self: *Ingress, index: usize) ?OwnedAggregate {
        const owned = self.pending[index];
        self.pending[index] = null;
        self.count -= 1;
        return owned;
    }

    fn submit(self: *Ingress, owned_aggregate: OwnedAggregate, completion: Completion) void {
        var payload_transferred = false;
        defer if (!payload_transferred) self.gpa.free(owned_aggregate.phy_payload);
        const logical = owned_aggregate.value.finalize();
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        var transferred = false;
        defer if (!transferred) arena.deinit();
        const allocator = arena.allocator();
        const metadata = self.metadata.call(self.metadata.context, allocator, logical) catch |err| {
            completion.call(completion.context, .{ .worker_failed = err });
            return;
        };
        const phy = @import("../../../lib/lorawan/codec/phy_payload.zig").decode(null, logical.phy_payload);
        if (phy == .ok and phy.ok.payload == .join_request) {
            completion.call(completion.context, .{ .join_requested = .{ .logical = logical, .correlation_id = metadata.correlation_id } });
            return;
        }
        const request: Pipeline.Request = .{
            .arena = allocator,
            .logical = logical,
            .correlation_id = metadata.correlation_id,
            .received_at = allocator.dupe(u8, metadata.received_at) catch {
                completion.call(completion.context, .{ .worker_failed = error.OutOfMemory });
                return;
            },
            .ack_expires_at_ms = metadata.ack_expires_at_ms,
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
        submitted.* = .{ .gpa = self.gpa, .arena = arena, .request = request, .completion = completion, .now_ms = metadata.now_ms, .store = self.store, .operation = operation, .owned_payload = owned_aggregate.phy_payload };
        // The allocator context must point to the arena in the heap-owned job.
        submitted.request.arena = submitted.arena.allocator();
        operation.* = .{ .context = submitted, .operation = Submitted.run, .done = Submitted.done };
        if (operation.write(self.store, .normal)) |rejected| switch (rejected) {
            .overloaded => completion.call(completion.context, .{ .queue_rejected = .overloaded }),
            .unavailable => completion.call(completion.context, .{ .queue_rejected = .unavailable }),
            .job_error => completion.call(completion.context, .{ .worker_failed = error.UnexpectedJobError }),
        } else {
            transferred = true;
            payload_transferred = true;
            return;
        }
        transferred = true;
        payload_transferred = true;
        submitted.destroy();
    }
};

// PORT STATUS
// source: gateway actor deduplication and Store handoff in lib/lns_runtime/lns_runtime.ml
// status: bounded aggregate lifecycle and asynchronous writer submission ported;
//         accepted uplinks now trigger async Class C queue discovery; the
//         completion consumer must still claim, schedule and transmit work.
