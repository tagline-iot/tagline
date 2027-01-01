//! Prepare and atomically persist an authenticated uplink.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("compat").Result;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const Auth = @import("uplink_auth.zig");
const Frame = @import("data_frame.zig").Frame;
const Crypto = @import("lorawan").crypto;
const GatewayCore = @import("lorawan").gateway_core;

pub const Rejection = union(enum) {
    counter: enum { replay, retransmission, conflict, gap_too_large, exhausted, mismatch },
    invalid_ack_expiry,
    decrypt: Frame.DecryptError,
    storage: Store.Error,
};

pub const Accepted = struct {
    /// For a confirmed uplink that was sent again, the one stored before.
    persisted: Store.UplinkTx.Accepted,
    decrypted: Frame.Decrypted,
};

/// What the device asks for in a PingSlotInfoReq. Until it does, the
/// periodicity of its profile applies.
fn requestedPeriodicity(decrypted: Frame.Decrypted) ?i64 {
    for (decrypted.fopts.commands.items()) |command| if (command == .ping_slot_info_req) return command.ping_slot_info_req.periodicity;
    if (decrypted.port0) |port0| for (port0.commands.items()) |command| if (command == .ping_slot_info_req) return command.ping_slot_info_req.periodicity;
    return null;
}

/// Decrypt and persist the authenticated uplink. `received_at` and ACK
/// expiry are supplied by the runtime clock. Store.UplinkTx.accept performs the frame,
/// reception, counter, ACK and application event writes in one transaction.
/// A confirmed uplink that the device sends again is only acknowledged again.
pub fn accept(
    arena: Allocator,
    db: *Store.T,
    authenticated: Auth.Authenticated,
    correlation_id: Domain.CorrelationId,
    received_at: []const u8,
    ack_expires_at_ms: ?i64,
) Allocator.Error!Result(Accepted, Rejection) {
    const repeated = authenticated.frame.decide(authenticated.uplink_counter) == .retransmission;
    const counter = if (repeated) authenticated.fcnt else switch (Domain.FcntUp.decide(
        authenticated.uplink_counter,
        authenticated.frame.data.fhdr.fcnt16,
        authenticated.frame.fingerprint(),
    )) {
        .fresh => |value| if (value == authenticated.fcnt) value else return .{ .err = .{ .counter = .mismatch } },
        .retransmission => unreachable,
        .replay => return .{ .err = .{ .counter = .replay } },
        .conflict => return .{ .err = .{ .counter = .conflict } },
        .gap_too_large => return .{ .err = .{ .counter = .gap_too_large } },
        .exhausted => return .{ .err = .{ .counter = .exhausted } },
    };

    if (repeated and !authenticated.frame.confirmed()) return .{ .err = .{ .counter = .retransmission } };

    const session_keys = Store.loadSessionKeys(db, arena, authenticated.candidate.tenant_id, authenticated.candidate.activation_id) catch |err|
        return .{ .err = .{ .storage = err } };
    defer {
        std.crypto.secureZero(u8, @constCast(session_keys.network_session_key));
        std.crypto.secureZero(u8, @constCast(session_keys.application_session_key));
    }
    var network = switch (Crypto.Key.ofString(session_keys.network_session_key)) {
        .ok => |key| key,
        .err => return .{ .err = .{ .storage = error.Unavailable } },
    };
    defer network.wipe();
    var application = switch (Crypto.Key.ofString(session_keys.application_session_key)) {
        .ok => |key| key,
        .err => return .{ .err = .{ .storage = error.Unavailable } },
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

    if (repeated) {
        const uplink_id = Store.UplinkTx.acknowledgeAgain(
            db,
            arena,
            authenticated.candidate.tenant_id,
            authenticated.candidate.activation_id,
            authenticated.candidate.dev_eui,
            counter,
            @divTrunc(authenticated.best.received_mono_ns, std.time.ns_per_ms),
            acknowledgment.confirmed.expires_at_ms,
        ) catch |err| return .{ .err = .{ .storage = err } };
        return .{ .ok = .{ .persisted = .{
            .uplink_id = uplink_id orelse return .{ .err = .{ .counter = .retransmission } },
            .version = authenticated.activation_version,
            .application_sequence = null,
            .unexpected_class_b_bit = false,
        }, .decrypted = decrypted } };
    }

    const receptions = try arena.alloc(GatewayCore.Uplink, 1 + authenticated.other_receptions.len);
    receptions[0] = authenticated.best.uplink;
    for (authenticated.other_receptions, 1..) |reception, index| receptions[index] = reception.uplink;

    const persisted = Store.UplinkTx.accept(
        db,
        arena,
        .{ .bit = authenticated.frame.classB(), .periodicity = requestedPeriodicity(decrypted) },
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
    ) catch |err| return .{ .err = .{ .storage = err } };
    return .{ .ok = .{ .persisted = persisted, .decrypted = decrypted } };
}
