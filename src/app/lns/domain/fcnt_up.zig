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

// Port of test/lns_domain/fcnt_up_test.ml.
const testing = std.testing;
const FcntUp = @import("../domain.zig").FcntUp;
const test_State = FcntUp.State;
const test_Decision = FcntUp.Decision;
const Case = struct { []const u8, test_State, i64, []const u8, test_Decision };

fn test_accepted(fcnt: i64) test_State {
    return .{ .accepted = .{ .fcnt = fcnt, .fingerprint = "accepted" } };
}

fn check(label: []const u8, state: test_State, received: i64, fingerprint: []const u8, expected: test_Decision) !void {
    const actual = FcntUp.decide(state, received, fingerprint);
    if (!std.meta.eql(actual, expected)) {
        std.debug.print("{s}, wire={x}: expected {any}, got {any}\n", .{ label, received, expected, actual });
        return error.TestUnexpectedResult;
    }
}

const cases = [_]Case{
    .{ "first zero", .uninitialized, 0, "new", .{ .fresh = 0 } },
    .{ "first max wire", .uninitialized, 0xffff, "new", .{ .fresh = 0xffff } },
    .{ "accepted zero", test_accepted(0), 0, "accepted", .retransmission },
    .{ "zero conflict", test_accepted(0), 0, "new", .conflict },
    .{ "same epoch", test_accepted(0x2_0000), 7, "new", .{ .fresh = 0x2_0007 } },
    .{ "max gap", test_accepted(1), 16_385, "new", .{ .fresh = 16_385 } },
    .{ "over max gap", test_accepted(1), 16_386, "new", .gap_too_large },
    .{ "lower wire far away", test_accepted(5), 4, "new", .gap_too_large },
    .{ "rollover", test_accepted(0xffff), 0, "new", .{ .fresh = 0x1_0000 } },
    .{ "max gap at rollover", test_accepted(0xc000), 0, "new", .{ .fresh = 0x1_0000 } },
    .{ "over max gap at rollover", test_accepted(0xbfff), 0, "new", .gap_too_large },
    .{ "last fresh", test_accepted(0xffff_fffe), 0xffff, "new", .{ .fresh = 0xffff_ffff } },
    .{ "exhausted rollover", test_accepted(0xffff_ffff), 0, "new", .exhausted },
    .{ "exhaustion before gap", test_accepted(0xffff_8000), 0, "new", .exhausted },
    .{ "last retry", test_accepted(0xffff_ffff), 0xffff, "accepted", .retransmission },
    .{ "last conflict", test_accepted(0xffff_ffff), 0xffff, "new", .conflict },
    .{ "negative wire", .uninitialized, -1, "new", .replay },
    .{ "oversized wire", test_accepted(0), 0x1_0000, "new", .replay },
    .{ "negative stored counter", test_accepted(-1), 0, "new", .replay },
    .{ "oversized stored counter", test_accepted(0x1_0000_0000), 0, "new", .exhausted },
};

test "fcnt up cases" {
    for (cases) |case| {
        const label, const state, const received, const fingerprint, const expected = case;
        try check(label, state, received, fingerprint, expected);
    }
}

test "fcnt up increasing sequences" {
    // Same seed as the OCaml test, but std.Random, not OCaml's generator.
    var prng: std.Random.DefaultPrng = .init(0x4fc7);
    const random = prng.random();
    for ([_]i64{ 0, 0xfffe, 0x7fff_ffff, 0xfeff_ffff }) |start| {
        var fcnt = start;
        for (0..1024) |_| {
            const step: i64 = 1 + random.intRangeLessThan(i64, 0, 16_384);
            const next = fcnt + step;
            const received = next & 0xffff;
            try check("increasing", test_accepted(fcnt), received, "new", .{ .fresh = next });
            try check("increasing", test_accepted(next), received, "accepted", .retransmission);
            try check("increasing", test_accepted(next), received, "new", .conflict);
            fcnt = next;
        }
    }
}
