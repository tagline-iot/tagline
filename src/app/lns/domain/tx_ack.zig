//! Semtech TX_ACK outcome mapping (LID-007).
//!
//! Port of lib/lns_domain/tx_ack.ml.

const std = @import("std");
const Outcome = @import("attempt.zig").Outcome;

const table = std.StaticStringMap(Outcome).initComptime(.{
    .{ "NONE", Outcome.accepted },
    .{ "TOO_LATE", Outcome{ .rejected = .too_late } },
    .{ "TOO_EARLY", Outcome{ .rejected = .too_early } },
    .{ "COLLISION_PACKET", Outcome{ .rejected = .collision_packet } },
    .{ "COLLISION_BEACON", Outcome{ .rejected = .collision_beacon } },
    .{ "TX_FREQ", Outcome{ .rejected = .tx_freq } },
    .{ "TX_POWER", Outcome{ .rejected = .tx_power } },
    .{ "GPS_UNLOCKED", Outcome{ .rejected = .gps_unlocked } },
});

/// Maps a decoded protocol error string. Unrecognized values are preserved
/// verbatim (borrowed) in `.rejected = .{ .unknown = code }`. The transport
/// decoder handles absent bodies and malformed packets before calling this.
pub fn ofString(code: []const u8) Outcome {
    // LID-007: Semtech UDP outcome table, with unknown codes rejected per
    // Slice 5.
    return table.get(code) orelse .{ .rejected = .{ .unknown = code } };
}

// PORT STATUS
// source: lib/lns_domain/tx_ack.ml (+ .mli)
// status: complete
