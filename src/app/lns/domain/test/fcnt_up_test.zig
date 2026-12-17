//! Port of test/lns_domain/fcnt_up_test.ml.

const std = @import("std");
const testing = std.testing;
const FcntUp = @import("../../domain.zig").FcntUp;
const State = FcntUp.State;
const Decision = FcntUp.Decision;

fn accepted(fcnt: i64) State {
    return .{ .accepted = .{ .fcnt = fcnt, .fingerprint = "accepted" } };
}

fn check(label: []const u8, state: State, received: i64, fingerprint: []const u8, expected: Decision) !void {
    const actual = FcntUp.decide(state, received, fingerprint);
    if (!std.meta.eql(actual, expected)) {
        std.debug.print("{s}, wire={x}: expected {any}, got {any}\n", .{ label, received, expected, actual });
        return error.TestUnexpectedResult;
    }
}

const Case = struct { []const u8, State, i64, []const u8, Decision };

const cases = [_]Case{
    .{ "first zero", .uninitialized, 0, "new", .{ .fresh = 0 } },
    .{ "first max wire", .uninitialized, 0xffff, "new", .{ .fresh = 0xffff } },
    .{ "accepted zero", accepted(0), 0, "accepted", .retransmission },
    .{ "zero conflict", accepted(0), 0, "new", .conflict },
    .{ "same epoch", accepted(0x2_0000), 7, "new", .{ .fresh = 0x2_0007 } },
    .{ "max gap", accepted(1), 16_385, "new", .{ .fresh = 16_385 } },
    .{ "over max gap", accepted(1), 16_386, "new", .gap_too_large },
    .{ "lower wire far away", accepted(5), 4, "new", .gap_too_large },
    .{ "rollover", accepted(0xffff), 0, "new", .{ .fresh = 0x1_0000 } },
    .{ "max gap at rollover", accepted(0xc000), 0, "new", .{ .fresh = 0x1_0000 } },
    .{ "over max gap at rollover", accepted(0xbfff), 0, "new", .gap_too_large },
    .{ "last fresh", accepted(0xffff_fffe), 0xffff, "new", .{ .fresh = 0xffff_ffff } },
    .{ "exhausted rollover", accepted(0xffff_ffff), 0, "new", .exhausted },
    .{ "exhaustion before gap", accepted(0xffff_8000), 0, "new", .exhausted },
    .{ "last retry", accepted(0xffff_ffff), 0xffff, "accepted", .retransmission },
    .{ "last conflict", accepted(0xffff_ffff), 0xffff, "new", .conflict },
    .{ "negative wire", .uninitialized, -1, "new", .replay },
    .{ "oversized wire", accepted(0), 0x1_0000, "new", .replay },
    .{ "negative stored counter", accepted(-1), 0, "new", .replay },
    .{ "oversized stored counter", accepted(0x1_0000_0000), 0, "new", .exhausted },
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
            try check("increasing", accepted(fcnt), received, "new", .{ .fresh = next });
            try check("increasing", accepted(next), received, "accepted", .retransmission);
            try check("increasing", accepted(next), received, "new", .conflict);
            fcnt = next;
        }
    }
}
