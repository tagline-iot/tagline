//! Class A downlink frame validation, encoding and deadline queries.
//! OCaml `lib/lns_runtime/class_a.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("../../../lib/result.zig").Result;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const Crypto = @import("../../../lib/lorawan/crypto.zig");
const Phy = @import("../../../lib/lorawan/codec.zig").PhyPayload;
const Eu868 = @import("../../../lib/lorawan/region/eu868.zig");
const Storage = @import("../../../lib/db/lns_storage.zig");

/// EU868 regional payload-limit check for a downlink frame.
pub fn fits(data_rate: @import("../../../lib/lorawan/gateway_core.zig").DataRate, has_port: bool, payload_length: i64, fopts_length: i64) bool {
    if (fopts_length > 15) return false;
    const dr = Eu868.drOfDataRate(data_rate) orelse return false;
    return if (has_port)
        Eu868.payloadFits(fopts_length, .without_repeater, .frm_payload, dr, payload_length)
    else
        Eu868.payloadFits(0, .without_repeater, .mac_payload, dr, 7 + fopts_length);
}

/// Encodes and authenticates a claimed downlink. The returned bytes belong
/// to `arena`; secret key copies are wiped before returning.
pub fn frame(
    arena: Allocator,
    claim: Store.DownlinkTx.Claimed,
    data_rate: @import("../../../lib/lorawan/gateway_core.zig").DataRate,
    fopts: []const u8,
    dev_addr: Domain.DevAddr,
    counter: i64,
    network: []const u8,
    application: []const u8,
) Allocator.Error!Result([]const u8, Store.Error) {
    if (counter > 0xffff_ffff) return .{ .err = .counter_exhausted };
    if (!fits(data_rate, claim.fport != null, @intCast(claim.payload.len), @intCast(fopts.len))) return .{ .err = .invalid_frame };

    var network_key = switch (Crypto.Key.ofString(network)) {
        .ok => |key| key,
        .err => return .{ .err = .invalid_frame },
    };
    defer network_key.wipe();
    var application_key = switch (Crypto.Key.ofString(application)) {
        .ok => |key| key,
        .err => return .{ .err = .invalid_frame },
    };
    defer application_key.wipe();

    const ciphertext = try arena.alloc(u8, claim.payload.len);
    const encrypted = Crypto.Payload.encrypt(
        ciphertext,
        .downlink,
        &application_key,
        &network_key,
        dev_addr.bits,
        @truncate(@as(u64, @bitCast(counter))),
        claim.fport orelse 0,
        claim.payload,
    );
    if (encrypted == .err) return .{ .err = .invalid_frame };

    const data = switch (Phy.data(
        Phy.DownlinkFlags,
        .{ .adr = false, .ack = claim.ack_required, .f_pending = false },
        dev_addr.bits,
        @intCast(@as(u64, @bitCast(counter)) & 0xffff),
        fopts,
        claim.fport,
        ciphertext,
    )) {
        .ok => |value| value,
        .err => return .{ .err = .invalid_frame },
    };
    const zero_mic = [_]u8{ 0, 0, 0, 0 };
    const packet = switch (Phy.make(&zero_mic, .{ .unconfirmed_data_down = data })) {
        .ok => |value| value,
        .err => return .{ .err = .invalid_frame },
    };
    var wire_buffer: [Phy.max_phy_payload_bytes]u8 = undefined;
    const unsigned = Phy.encode(packet, &wire_buffer);
    const body = unsigned[0 .. unsigned.len - 4];
    const mic = switch (Crypto.Mic.dataDownlink(&network_key, dev_addr.bits, @truncate(@as(u64, @bitCast(counter))), body)) {
        .ok => |value| value,
        .err => return .{ .err = .invalid_frame },
    };
    const output = try arena.alloc(u8, body.len + mic.len);
    @memcpy(output[0..body.len], body);
    @memcpy(output[body.len..], &mic);
    return .{ .ok = output };
}

pub const Deadline = struct { tenant: Domain.TenantId, monotonic_ms: i64 };

const deadline_sql =
    "SELECT tenant_id, MIN(deadline) FROM ( " ++
    "SELECT a.tenant_id, CASE a.status WHEN 'planned' THEN " ++
    "a.handoff_deadline_monotonic_ms ELSE a.deadline_monotonic_ms END AS deadline " ++
    "FROM downlink_attempts a JOIN downlink_queue q ON q.tenant_id = a.tenant_id " ++
    "AND q.id = a.downlink_id WHERE (a.status = 'planned' AND q.status = 'scheduled') " ++
    "OR (a.status = 'submitted' AND q.status = 'sent') UNION ALL " ++
    "SELECT tenant_id, mac_deadline_monotonic_ms FROM downlink_queue " ++
    "WHERE status = 'claimed' AND mac_deadline_monotonic_ms IS NOT NULL) " ++
    "GROUP BY tenant_id";

fn queryDeadlines(arena: Allocator, db: *Store.T) anyerror![]Deadline {
    var rows = try db.query(deadline_sql, &.{});
    defer rows.deinit();
    var out: std.ArrayList(Deadline) = .empty;
    while (try rows.next()) {
        const tenant = Domain.TenantId.ofString(rows.columnText(0)) catch return db.fail(Storage.Db.Error.storageText("invalid downlink tenant"));
        try out.append(arena, .{ .tenant = tenant, .monotonic_ms = rows.columnInt(1) });
    }
    return out.toOwnedSlice(arena);
}

/// Earliest durable radio deadline for each tenant. Storage/decoding faults
/// map to `unavailable`, as in `Storage.Db.protect` in the OCaml service.
pub fn deadlines(arena: Allocator, db: *Store.T) Result([]Deadline, Store.Error) {
    return switch (Storage.Db.protect(db, []Deadline, queryDeadlines(arena, db))) {
        .ok => |items| .{ .ok = items },
        .err => .{ .err = .unavailable },
    };
}

// PORT STATUS
// source: lib/lns_runtime/class_a.ml
// status: frame encoding, EU868 size checks and durable tenant deadlines ported.
