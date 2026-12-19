//! Prepare and atomically persist an authenticated uplink.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("../../../lib/result.zig").Result;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const Auth = @import("uplink_auth.zig");
const Frame = @import("data_frame.zig").Frame;
const Crypto = @import("../../../lib/lorawan/crypto.zig");

pub const Rejection = union(enum) {
    counter: enum { replay, retransmission, conflict, gap_too_large, exhausted, mismatch },
    invalid_ack_expiry,
    decrypt: Frame.DecryptError,
    storage: Store.Error,
};

pub const Accepted = struct {
    persisted: Store.UplinkTx.Accepted,
    decrypted: Frame.Decrypted,
};

/// Decrypt and persist the authenticated uplink. `received_at` and ACK
/// expiry are supplied by the runtime clock; Class B periodicity comes from
/// the active device profile resolved during authentication. Store.UplinkTx.accept performs the frame,
/// reception, counter, ACK and application event writes in one transaction.
pub fn accept(
    arena: Allocator,
    db: *Store.T,
    authenticated: Auth.Authenticated,
    correlation_id: Domain.CorrelationId,
    received_at: []const u8,
    ack_expires_at_ms: ?i64,
) Allocator.Error!Result(Accepted, Rejection) {
    const counter = switch (Domain.FcntUp.decide(
        authenticated.uplink_counter,
        authenticated.frame.data.fhdr.fcnt16,
        authenticated.frame.fingerprint(),
    )) {
        .fresh => |value| if (value == authenticated.fcnt) value else return .{ .err = .{ .counter = .mismatch } },
        .retransmission => return .{ .err = .{ .counter = .retransmission } },
        .replay => return .{ .err = .{ .counter = .replay } },
        .conflict => return .{ .err = .{ .counter = .conflict } },
        .gap_too_large => return .{ .err = .{ .counter = .gap_too_large } },
        .exhausted => return .{ .err = .{ .counter = .exhausted } },
    };

    const keys = Store.loadSessionKeys(db, arena, authenticated.candidate.tenant_id, authenticated.candidate.activation_id);
    const session_keys = switch (keys) {
        .ok => |value| value,
        .err => |err| return .{ .err = .{ .storage = err } },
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
    var application = switch (Crypto.Key.ofString(session_keys.application_session_key)) {
        .ok => |key| key,
        .err => return .{ .err = .{ .storage = .unavailable } },
    };
    defer application.wipe();

    const decrypted = switch (try authenticated.frame.decrypt(arena, counter, &network, &application)) {
        .ok => |value| value,
        .err => |err| return .{ .err = .{ .decrypt = err } },
    };
    const application_payload: ?Store.UplinkTx.ApplicationPayload = if (decrypted.application_payload) |payload|
        .{ .port = payload.port, .payload = payload.bytes }
    else
        null;
    const acknowledgment: Store.UplinkTx.Acknowledgment = if (authenticated.frame.confirmed()) blk: {
        const expiry = ack_expires_at_ms orelse return .{ .err = .invalid_ack_expiry };
        if (expiry <= 0) return .{ .err = .invalid_ack_expiry };
        break :blk .{ .confirmed = .{ .expires_at_ms = expiry } };
    } else .unconfirmed;

    const receptions = try arena.alloc(@import("../../../lib/lorawan/gateway_core.zig").Uplink, 1 + authenticated.other_receptions.len);
    receptions[0] = authenticated.best.uplink;
    for (authenticated.other_receptions, 1..) |reception, index| receptions[index] = reception.uplink;

    const persisted = switch (Store.UplinkTx.accept(
        db,
        arena,
        .{ .bit = authenticated.frame.classB(), .periodicity = authenticated.class_b_periodicity },
        authenticated.candidate.tenant_id,
        .{ .id = authenticated.candidate.activation_id, .expected_version = authenticated.activation_version },
        .{
            .correlation_id = correlation_id,
            .fcnt_up = counter,
            .fingerprint = authenticated.frame.fingerprint(),
            .phy_payload = authenticated.frame.wire(),
            .application_payload = application_payload,
            .acknowledgment = acknowledgment,
            .received_at = received_at,
        },
        receptions,
    )) {
        .ok => |value| value,
        .err => |err| return .{ .err = .{ .storage = err } },
    };
    return .{ .ok = .{ .persisted = persisted, .decrypted = decrypted } };
}

// PORT STATUS
// source: post-authentication stage in lib/lns_runtime/lns_runtime.ml
// status: fresh counter check, payload decryption and atomic UplinkTx adapter ported;
//         clock and profile values are supplied by the lifecycle caller.
