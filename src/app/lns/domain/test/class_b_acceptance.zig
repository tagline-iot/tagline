//! Port of test/lns_domain/class_b_acceptance.ml.

const std = @import("std");
const testing = std.testing;
const ClassB = @import("../../domain.zig").ClassB;
const GpsTime = ClassB.GpsTime;

fn gps(us: i64) GpsTime {
    return GpsTime.ofUs(us).?;
}

/// The OCaml offset closure: beacon Time 128 → 4095, 256 → 1, else fail.
const Offset = struct {
    unexpected: ?u32 = null,

    fn call(self: *Offset, time: u32) i64 {
        return switch (time) {
            128 => 4095,
            256 => 1,
            else => {
                self.unexpected = time;
                return -1;
            },
        };
    }
};

fn constant4095(_: void, _: u32) i64 {
    return 4095;
}

test "class b acceptance" {
    try testing.expectEqual(@as(?GpsTime, null), GpsTime.ofUs(-1));
    try testing.expectEqual(@as(i64, 1), gps(1_999).toMs());
    try testing.expectEqual(@as(u32, 1), gps(4_294_967_297_999_999).beaconTime());
    const start = gps(128_000_000);
    const time = gps(255_999_999);
    try testing.expectEqual(@as(i64, 128_000_000), ClassB.periodStart(time).toUs());
    try testing.expectEqual(@as(i64, 1), ClassB.periodIndex(time));
    const dense = ClassB.slots(31, 0, start);
    try testing.expectEqual(@as(usize, 128), dense.len);
    try testing.expectEqual(@as(i64, 252_970_000), dense.slice()[127].toUs());
    const sparse = ClassB.slots(4095, 7, start);
    try testing.expectEqual(@as(usize, 1), sparse.len);
    try testing.expectEqual(@as(i64, 252_970_000), sparse.slice()[0].toUs());

    var offset: Offset = .{};
    const inclusive = ClassB.nextSlot(&offset, Offset.call, 7, gps(252_969_000), 1_000).?;
    try testing.expectEqual(@as(i64, 252_970_000), inclusive.toUs());
    const after_last = ClassB.nextSlot(&offset, Offset.call, 7, gps(252_970_001), 0).?;
    try testing.expectEqual(@as(i64, 258_150_000), after_last.toUs());
    try testing.expectEqual(@as(?u32, null), offset.unexpected);
    const max_int = std.math.maxInt(i64);
    try testing.expectEqual(@as(?GpsTime, null), ClassB.nextSlot(&offset, Offset.call, 7, gps(max_int), 1));
    try testing.expectEqual(@as(?GpsTime, null), ClassB.nextSlot({}, constant4095, 7, gps(max_int), 0));

    // Same seed as the OCaml test, but std.Random, not OCaml's generator.
    var prng: std.Random.DefaultPrng = .init(0xb << 8 | 128);
    const random = prng.random();
    for (0..1_000) |_| {
        const periodicity = random.intRangeLessThan(i64, 0, 8);
        const ping_offset = random.intRangeLessThan(i64, 0, @as(i64, 1) << @intCast(5 + periodicity));
        const base = random.intRangeLessThan(i64, 0, 100_000_000) * 128_000_000;
        const values = ClassB.slots(ping_offset, periodicity, gps(base));
        try testing.expectEqual(@as(usize, 1) << @intCast(7 - periodicity), values.len);
        for (values.slice()) |slot| {
            const us = slot.toUs();
            const delta = us - base;
            if (delta < 2_120_000 or delta >= 125_000_000 or @rem(us, 1_000) != 0) {
                std.debug.print("base={d} periodicity={d} offset={d} invalid slot={d}\n", .{ base, periodicity, ping_offset, us });
                return error.TestUnexpectedResult;
            }
        }
    }

    const Case = struct { i64, u32, u8 };
    for ([_]Case{
        .{ 123_001_953, 123, 0 },
        .{ 123_001_954, 123, 1 },
        .{ 123_500_000, 123, 128 },
        .{ 123_998_046, 123, 255 },
        .{ 123_998_047, 124, 0 },
        .{ 4_294_967_295_999_999, 0, 0 },
    }) |case| {
        const us, const seconds, const ticks = case;
        const answer = ClassB.deviceTimeAns(gps(us)).device_time_ans;
        try testing.expectEqual(seconds, answer.gps_seconds);
        try testing.expectEqual(ticks, answer.fractional_seconds);
    }

    const Mode = ClassB.Mode;
    const Row = struct { Mode.ProfileClass, ?i64, ?i64, i64, bool };
    for ([_]Row{
        .{ .b, 10, 7, 7_200_010, true },
        .{ .b, 10, 7, 7_200_011, false },
        .{ .a, 10, 7, 10, false },
        .{ .b, null, 0, 10, false },
        .{ .b, 10, null, 10, false },
        .{ .b, 10, 8, 10, false },
        .{ .b, 10, 7, 9, false },
    }) |row| {
        const profile_class, const last, const periodicity, const now, const expected = row;
        try testing.expectEqual(expected, Mode.eligible(profile_class, last, 7_200_000, periodicity, now));
    }
}
