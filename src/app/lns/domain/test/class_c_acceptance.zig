//! Port of test/lns_domain/class_c_acceptance.ml.

const std = @import("std");
const testing = std.testing;
const domain = @import("../../domain.zig");
const ClassC = domain.ClassC;
const JoinPolicy = domain.JoinPolicy;
const TxReservation = domain.TxReservation;

fn tag() TxReservation.Tag {
    return .{ .tenant = domain.TenantId.ofString("alpha") catch unreachable, .attempt = 1 };
}

test "class c acceptance rx2" {
    const rx2 = JoinPolicy.rx2;
    try testing.expect(JoinPolicy.dl_settings == 0x00 and rx2.dr == JoinPolicy.dl_settings & 0xf);
    // RP002-1.0.4 §2.4.7: default EU863-870 RX2 channel.
    try testing.expect(rx2.frequency_hz == 869_525_000 and rx2.dr == 0);
}

fn holdWith(guard_us: i64, rx1_airtime_us: ?i64) ClassC.Rx1Hold {
    return ClassC.rx1Hold(1_000_000, 1_000_000, guard_us, 300_000, rx1_airtime_us);
}

fn check(profile: ClassC.ProfileClass, has_accepted_uplink: bool, hold: ?ClassC.Rx1Hold, start: i64, stop: i64, expected: ClassC.Eligibility) !void {
    const actual = ClassC.eligibility(profile, has_accepted_uplink, hold, .{ .start = start, .stop = stop, .tag = tag() });
    if (!std.meta.eql(actual, expected)) {
        std.debug.print("Eligibility for [{d},{d}): expected {any}, got {any}\n", .{ start, stop, expected, actual });
        return error.TestUnexpectedResult;
    }
}

fn checkClassC(hold: ClassC.Rx1Hold, start: i64, stop: i64, expected: ClassC.Eligibility) !void {
    return check(.c, true, hold, start, stop, expected);
}

test "class c acceptance eligibility" {
    const hold = holdWith(100_000, null);
    try testing.expectEqual(@as(i64, 1_900_000), hold.start);
    try testing.expectEqual(@as(i64, 2_300_000), hold.stop);
    const committed = holdWith(100_000, 500_000);
    try testing.expectEqual(hold.start, committed.start);
    try testing.expectEqual(@as(i64, 2_500_000), committed.stop);
    try checkClassC(hold, 1_800_000, hold.start, .eligible);
    try checkClassC(hold, 1_800_000, 1_900_001, .{ .held_until = hold.stop });
    try checkClassC(hold, hold.start, 1_900_001, .{ .held_until = hold.stop });
    try checkClassC(hold, 2_299_999, hold.stop, .{ .held_until = hold.stop });
    try checkClassC(hold, hold.stop, 2_300_001, .eligible);
    try checkClassC(committed, hold.stop, 2_300_001, .{ .held_until = committed.stop });
    try checkClassC(committed, committed.stop, 2_500_001, .eligible);
    const short_commit = holdWith(100_000, 50_000);
    try testing.expectEqual(@as(i64, 2_050_000), short_commit.stop);
    try checkClassC(short_commit, short_commit.stop, hold.stop, .eligible);
    const empty_hold = holdWith(0, 0);
    try checkClassC(empty_hold, 1_900_000, 2_100_000, .eligible);
    try check(.c, true, null, 2_000_000, 2_100_000, .eligible);
    try check(.c, false, hold, 2_000_000, 2_100_000, .ineligible);
    for ([_]ClassC.ProfileClass{ .a, .b }) |profile| try check(profile, true, null, 2_000_000, 2_100_000, .ineligible);
}

test "class c acceptance timing" {
    const handoff_us: i64 = 10_000_000;
    const immediate_slack_us: i64 = 500_000;
    const airtime_us: i64 = 2_500_000;
    const reserved = ClassC.reservation(handoff_us, immediate_slack_us, airtime_us, 100_000, tag());
    try testing.expectEqual(handoff_us, reserved.start);
    try testing.expectEqual(@as(i64, 13_100_000), reserved.stop);
    try testing.expect(reserved.tag.eql(tag()));
    try testing.expectEqual(@as(i64, 18_000_000), ClassC.outcomeTimeout(handoff_us, immediate_slack_us, airtime_us));
}

test "class c acceptance payload" {
    // RP002-1.0.4 §2.4.6, Table 13: DR0 permits 51 bytes without FOpts.
    const Case = struct { i64, bool };
    for ([_]Case{ .{ -1, false }, .{ 0, true }, .{ 50, true }, .{ 51, true }, .{ 52, false } }) |case| {
        const length, const expected = case;
        try testing.expectEqual(expected, ClassC.payloadFits(length));
    }
}
