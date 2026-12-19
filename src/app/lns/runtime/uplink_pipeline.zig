//! Runtime handoff for a deduplicated uplink on the Store writer worker.

const Allocator = @import("std").mem.Allocator;
const Result = @import("../../../lib/result.zig").Result;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const Auth = @import("uplink_auth.zig");
const Commit = @import("uplink_commit.zig");

pub const Outcome = union(enum) {
    authentication_rejected: Auth.Rejection,
    persistence_rejected: Commit.Rejection,
    accepted: Accepted,
};

pub const Accepted = struct {
    persisted: Store.UplinkTx.Accepted,
    decrypted: @import("data_frame.zig").Frame.Decrypted,
    candidate: Domain.Resolution.Candidate,
    best_reception: Domain.Dedup.Reception,
    receptions: []const Domain.Dedup.Reception,
    gps_anchor: ?@import("class_b.zig").Anchor,
    profile_class: Domain.ClassC.ProfileClass,
};

/// Store.Service operation context. The caller must keep `logical`'s packet
/// bytes valid until the job completes.
pub const Request = struct {
    arena: Allocator,
    logical: Domain.Dedup.LogicalUplink,
    correlation_id: Domain.CorrelationId,
    received_at: []const u8,
    ack_expires_at_ms: ?i64,
};

/// Directly usable as the operation for `Store.Service.Op(Request, Outcome, void)`.
pub fn run(request: Request, db: *Store.T) Allocator.Error!Result(Outcome, void) {
    return .{ .ok = try process(
        request.arena,
        db,
        request.logical,
        request.correlation_id,
        request.received_at,
        request.ack_expires_at_ms,
    ) };
}

/// Process one completed deduplication aggregate. Run as a Store writer
/// operation: it resolves gateway evidence and session keys, then invokes
/// the transactional UplinkTx adapter on the same connection. The runtime
/// lifecycle supplies its UTC timestamp, correlation ID, ACK expiry and
/// Class B profile periodicity.
pub fn process(
    arena: Allocator,
    db: *Store.T,
    logical: Domain.Dedup.LogicalUplink,
    correlation_id: Domain.CorrelationId,
    received_at: []const u8,
    ack_expires_at_ms: ?i64,
) Allocator.Error!Outcome {
    const authenticated = switch (try Auth.authenticateFromStore(arena, db, logical)) {
        .ok => |value| value,
        .err => |err| return .{ .authentication_rejected = err },
    };
    return switch (try Commit.accept(
        arena,
        db,
        authenticated,
        correlation_id,
        received_at,
        ack_expires_at_ms,
    )) {
        .ok => |value| blk: {
            const receptions = try arena.alloc(Domain.Dedup.Reception, 1 + authenticated.other_receptions.len);
            receptions[0] = authenticated.best;
            @memcpy(receptions[1..], authenticated.other_receptions);
            break :blk .{ .accepted = .{ .persisted = value.persisted, .decrypted = value.decrypted, .candidate = authenticated.candidate, .best_reception = authenticated.best, .receptions = receptions, .gps_anchor = findGpsAnchor(authenticated.best, authenticated.other_receptions), .profile_class = authenticated.profile_class } };
        },
        .err => |err| .{ .persistence_rejected = err },
    };
}

fn findGpsAnchor(best: Domain.Dedup.Reception, others: []const Domain.Dedup.Reception) ?@import("class_b.zig").Anchor {
    if (best.uplink.gps_time_us) |gps_us| if (Domain.ClassB.GpsTime.ofUs(gps_us)) |gps| return .{ .gps_us = gps, .mono_ns = best.received_mono_ns };
    for (others) |reception| if (reception.uplink.gps_time_us) |gps_us| if (Domain.ClassB.GpsTime.ofUs(gps_us)) |gps| return .{ .gps_us = gps, .mono_ns = reception.received_mono_ns };
    return null;
}

// PORT STATUS
// source: gateway actor deduplicated-uplink stage in lib/lns_runtime/lns_runtime.ml
// status: authentication-to-transaction handoff ported; gateway actor and its
//         clock/identifier/profile providers remain to be ported.
