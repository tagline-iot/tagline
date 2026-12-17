//! Pure uplink frame counter policy for one activation (LID-004).
//!
//! Port of lib/lns_domain/fcnt_up.ml.

const std = @import("std");

pub const State = union(enum) {
    uninitialized,
    /// A uint32 counter and the fingerprint of its authenticated frame.
    accepted: struct { fcnt: i64, fingerprint: []const u8 },
};

pub const Decision = union(enum) {
    fresh: i64,
    retransmission,
    replay,
    conflict,
    gap_too_large,
    exhausted,
};

const low_word_mask: i64 = 0xffff;
const epoch_size: i64 = 0x1_0000;
const max_counter: i64 = 0xffff_ffff;
const max_gap: i64 = 16_384;

/// Reconstructs the full counter from the 16-bit wire value. The first
/// frame may use any wire value, including zero. A lower wire value advances
/// one 16-bit epoch. Once initialized, a fresh counter may advance by at
/// most 16,384 and must fit in uint32. Equal counters return
/// `.retransmission` for matching fingerprints and `.conflict` otherwise.
///
/// Out-of-range wire values and negative stored counters return `.replay`.
/// A stored counter above uint32 returns `.exhausted`.
///
/// Apply this policy to authenticated frames. A `.fresh` decision leaves
/// persistence of the new counter and fingerprint to the caller.
pub fn decide(state: State, received: i64, fingerprint: []const u8) Decision {
    // LID-004
    if (received < 0 or received > 0xffff) return .replay;
    const accepted = switch (state) {
        .uninitialized => return .{ .fresh = received },
        .accepted => |a| a,
    };
    const fcnt = accepted.fcnt;
    if (fcnt < 0) return .replay;
    if (fcnt > max_counter) return .exhausted;
    const low_word = fcnt & low_word_mask;
    if (received == low_word) {
        return if (std.mem.eql(u8, fingerprint, accepted.fingerprint)) .retransmission else .conflict;
    }
    const delta = received - low_word;
    const gap = if (received < low_word) epoch_size + delta else delta;
    const candidate = fcnt + gap;
    if (candidate > max_counter) return .exhausted;
    if (gap > max_gap) return .gap_too_large;
    return .{ .fresh = candidate };
}

// PORT STATUS
// source: lib/lns_domain/fcnt_up.ml (+ .mli)
// status: complete
// divergences: `state` → `State` (the fingerprint borrows).
