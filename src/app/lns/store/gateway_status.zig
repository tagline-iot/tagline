//! Writes the observed state of Semtech UDP gateways (`gateway_status`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Db = @import("../../../lib/db/lns_storage.zig").Db;
const Eui64 = @import("../domain.zig").Eui64;
const Timestamp = @import("../rpc/timestamp.zig");

/// What a gateway did since the previous batch. Times are ms since epoch;
/// null leaves the stored value unchanged. Counts are added to the row.
pub const Activity = struct {
    gateway: Eui64,
    /// "udp://HOST:PORT", at most 64 bytes.
    remote_endpoint: ?[]const u8 = null,
    last_seen_ms: i64,
    last_pull_ms: ?i64 = null,
    last_tx_ack_ms: ?i64 = null,
    packets_received: i64 = 0,
    packets_transmitted: i64 = 0,
    tx_failures: i64 = 0,
};

/// Unregistered gateways select no row, so nothing is stored for them.
/// `gps_locked` stays unset: Class B treats an unknown lock as usable.
const upsert =
    \\INSERT INTO gateway_status (gateway_eui, tenant_id, remote_endpoint, last_seen_at, last_pull_at,
    \\  last_tx_ack_at, packets_received, packets_transmitted, tx_failures, updated_at)
    \\SELECT gateway_eui, tenant_id, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?3
    \\  FROM gateways WHERE gateway_eui = ?1 AND transport = 'semtech_udp'
    \\ON CONFLICT (gateway_eui) DO UPDATE SET
    \\  remote_endpoint = coalesce(excluded.remote_endpoint, remote_endpoint),
    \\  last_seen_at = excluded.last_seen_at,
    \\  last_pull_at = coalesce(excluded.last_pull_at, last_pull_at),
    \\  last_tx_ack_at = coalesce(excluded.last_tx_ack_at, last_tx_ack_at),
    \\  packets_received = packets_received + excluded.packets_received,
    \\  packets_transmitted = packets_transmitted + excluded.packets_transmitted,
    \\  tx_failures = tx_failures + excluded.tx_failures,
    \\  updated_at = excluded.updated_at
;

fn sqlTime(arena: Allocator, ms: ?i64) !Db.Data {
    var buf: [23]u8 = undefined;
    return Db.text(try arena.dupe(u8, try Timestamp.toSql(ms orelse return Db.optText(null), &buf)));
}

/// Store one batch in a single transaction.
pub fn record(db: *Db, arena: Allocator, batch: []const Activity) !void {
    try db.begin();
    errdefer db.rollback();
    for (batch) |activity| {
        const eui = activity.gateway.toString();
        try db.run(upsert, &.{
            Db.text(&eui),
            Db.optText(activity.remote_endpoint),
            try sqlTime(arena, activity.last_seen_ms),
            try sqlTime(arena, activity.last_pull_ms),
            try sqlTime(arena, activity.last_tx_ack_ms),
            Db.int(activity.packets_received),
            Db.int(activity.packets_transmitted),
            Db.int(activity.tx_failures),
        });
    }
    try db.commit();
}
