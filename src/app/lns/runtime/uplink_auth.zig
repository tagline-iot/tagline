//! Authenticate a deduplicated uplink against active device sessions.
//! Port slice from `lib/lns_runtime/lns_runtime.ml`'s `authenticate`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("../../../lib/result.zig").Result;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const Dedup = Domain.Dedup;
const Frame = @import("data_frame.zig").Frame;
const Crypto = @import("../../../lib/lorawan/crypto.zig");

pub const GatewayEvidence = struct {
    gateway: Domain.Eui64,
    tenant: Domain.Resolution.GatewayEvidence,
    revision: Domain.Revision,
};

pub const Rejection = union(enum) {
    invalid_frame,
    unsupported_frame,
    authentication_failed,
    ambiguous_session,
    candidate_limit,
    tenant_mismatch,
    storage: Store.Error,
};

pub const Authenticated = struct {
    candidate: Domain.Resolution.Candidate,
    frame: Frame,
    fcnt: i64,
    activation_version: Domain.Revision,
    uplink_counter: Domain.FcntUp.State,
    class_b_periodicity: ?i64,
    profile_class: Domain.ClassC.ProfileClass,
    best: Dedup.Reception,
    other_receptions: []const Dedup.Reception,
};

const CandidateAuth = struct {
    candidate: Domain.Resolution.Candidate,
    fcnt: ?i64,
    activation_version: Domain.Revision,
    uplink_counter: Domain.FcntUp.State,
};

/// Decode, identify candidate sessions by DevAddr, verify their MICs, resolve
/// tenant ownership once across the deduplicated gateways, and retain only
/// receptions from the selected tenant. Run this inside a Store read job.
pub fn authenticate(
    arena: Allocator,
    db: *Store.T,
    logical: Dedup.LogicalUplink,
    gateways: []const GatewayEvidence,
    first: GatewayEvidence,
) Allocator.Error!Result(Authenticated, Rejection) {
    const frame = switch (Frame.decode(logical.phy_payload)) {
        .ok => |value| value,
        .err => |err| return .{ .err = if (err == .malformed) .invalid_frame else .unsupported_frame },
    };
    const sessions = switch (Store.devAddrCandidates(db, arena, frame.devAddr())) {
        .ok => |value| value,
        .err => |err| return .{ .err = if (err == .candidate_limit) .candidate_limit else .{ .storage = err } },
    };
    var checked: [Domain.Resolution.max_candidates]Domain.Resolution.Checked = undefined;
    var authenticated: [Domain.Resolution.max_candidates]CandidateAuth = undefined;
    var auth_len: usize = 0;
    for (sessions) |session| {
        const keys = Store.loadSessionKeys(db, arena, session.candidate.tenant_id, session.candidate.activation_id);
        const session_keys = switch (keys) {
            .ok => |value| value,
            .err => |err| if (err == .not_found) continue else return .{ .err = .{ .storage = err } },
        };
        defer {
            std.crypto.secureZero(u8, @constCast(session_keys.network_session_key));
            std.crypto.secureZero(u8, @constCast(session_keys.application_session_key));
        }
        var network = switch (Crypto.Key.ofString(session_keys.network_session_key)) {
            .ok => |key| key,
            .err => return .{ .err = .{ .storage = .unavailable } },
        };
        defer network.wipe();
        const fcnt = frame.authenticate(session.uplink_counter, &network);
        authenticated[auth_len] = .{
            .candidate = session.candidate,
            .fcnt = fcnt,
            .activation_version = session.version,
            .uplink_counter = session.uplink_counter,
        };
        checked[auth_len] = .{ .candidate = session.candidate, .mic = if (fcnt != null) .verified else .failed };
        auth_len += 1;
    }

    const authorized = try arena.alloc(Domain.TenantId, gateways.len);
    for (gateways, authorized) |evidence, *tenant| tenant.* = evidence.tenant.owner;
    const resolution = Domain.Resolution.decide(.{ .owner = first.tenant.owner, .authorized_tenants = authorized }, checked[0..auth_len]);
    const selected = switch (resolution) {
        .selected => |candidate| candidate,
        .authentication_failed => return .{ .err = .authentication_failed },
        .ambiguous_session => return .{ .err = .ambiguous_session },
        .candidate_limit => return .{ .err = .candidate_limit },
        .tenant_mismatch => return .{ .err = .tenant_mismatch },
    };

    var fcnt: ?i64 = null;
    var activation_version: ?Domain.Revision = null;
    var uplink_counter: ?Domain.FcntUp.State = null;
    for (authenticated[0..auth_len]) |entry| {
        if (entry.candidate.tenant_id.eql(selected.tenant_id) and entry.candidate.activation_id.eql(selected.activation_id)) {
            fcnt = entry.fcnt;
            activation_version = entry.activation_version;
            uplink_counter = entry.uplink_counter;
            break;
        }
    }
    const accepted_fcnt = fcnt orelse return .{ .err = .authentication_failed };
    const accepted_version = activation_version orelse return .{ .err = .authentication_failed };
    const accepted_counter = uplink_counter orelse return .{ .err = .authentication_failed };
    const profile = Store.Management.DeviceSessions.get(db, arena, selected.tenant_id, selected.dev_eui);
    const class_b_periodicity = switch (profile) {
        .ok => |value| value.ping_slot_periodicity,
        .err => |err| return .{ .err = .{ .storage = switch (err) {
            .not_found => .not_found,
            .unavailable => .unavailable,
            else => .unavailable,
        } } },
    };
    const receptions = logical.receptions.slice();
    if (receptions.len != gateways.len) return .{ .err = .tenant_mismatch };
    var retained: std.ArrayList(Dedup.Reception) = .empty;
    for (receptions, gateways) |reception, evidence| {
        if (evidence.tenant.owner.eql(selected.tenant_id)) try retained.append(arena, reception);
    }
    if (retained.items.len == 0) return .{ .err = .tenant_mismatch };
    return .{ .ok = .{
        .candidate = selected,
        .frame = frame,
        .fcnt = accepted_fcnt,
        .activation_version = accepted_version,
        .uplink_counter = accepted_counter,
        .class_b_periodicity = class_b_periodicity,
        .profile_class = switch (profile) {
            .ok => |value| value.device_class,
            .err => unreachable,
        },
        .best = retained.items[0],
        .other_receptions = retained.items[1..],
    } };
}

/// Resolve trusted gateway ownership from the Store and authenticate a
/// deduplicated uplink. Call from the Store read worker; gateway lookup and
/// session/key reads then use the same read connection and arena.
pub fn authenticateFromStore(
    arena: Allocator,
    db: *Store.T,
    logical: Dedup.LogicalUplink,
) Allocator.Error!Result(Authenticated, Rejection) {
    const receptions = logical.receptions.slice();
    if (receptions.len == 0 or receptions.len > Domain.Dedup.max_observations) {
        return .{ .err = .tenant_mismatch };
    }
    var gateways: [Domain.Dedup.max_observations]GatewayEvidence = undefined;
    for (receptions, 0..) |reception, index| {
        const gateway_id: Domain.Eui64 = .{ .bits = reception.uplink.gateway };
        const row = switch (Store.resolveGateway(db, arena, gateway_id)) {
            .ok => |value| value,
            .err => |err| if (err == .not_found)
                return .{ .err = .tenant_mismatch }
            else
                return .{ .err = .{ .storage = err } },
        };
        gateways[index] = .{
            .gateway = row.gateway_eui,
            .tenant = .{ .owner = row.tenant_id, .authorized_tenants = &.{} },
            .revision = row.revision,
        };
    }
    const evidence = gateways[0..receptions.len];
    return authenticate(arena, db, logical, evidence, evidence[0]);
}

// PORT STATUS
// source: `authenticate` in lib/lns_runtime/lns_runtime.ml
// status: frame validation, session MIC resolution and tenant reception
// filtering ported; service queue/trace adaptation remains with the root.
