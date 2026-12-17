//! Port of test/lorawan_region/eu868_test.ml.

const std = @import("std");
const testing = std.testing;
const E = @import("../../region.zig").Eu868;
const DataRate = @import("../../gateway_core.zig").DataRate;
const Bs = @import("../../basic_station.zig");
const yojson = @import("../../../compat/yojson.zig");

const min_int = std.math.minInt(i64);
const max_int = std.math.maxInt(i64);

fn lora(sf: i64, bw: i64) DataRate {
    return .{ .lora = .{ .spreading_factor = sf, .bandwidth_hz = bw } };
}

// Verified against RP002-1.0.4 §2.4.3 table 8.
test "eu868 data rates" {
    const rates = [_]DataRate{ lora(12, 125_000), lora(11, 125_000), lora(10, 125_000), lora(9, 125_000), lora(8, 125_000), lora(7, 125_000), lora(7, 250_000), .{ .fsk = .{ .bitrate = 50_000 } } };
    for (rates, 0..) |rate, i| {
        const dr: i64 = @intCast(i);
        try testing.expect(E.dataRateOfDr(dr).?.eql(rate));
        try testing.expectEqual(@as(?i64, dr), E.drOfDataRate(rate));
        try testing.expect(E.validUplinkDr(dr) and E.validDownlinkDr(dr));
    }
    for ([_]i64{ min_int, -1, 8, 14, 15, max_int }) |dr| {
        try testing.expect(E.dataRateOfDr(dr) == null);
        try testing.expect(!E.validUplinkDr(dr) and !E.validDownlinkDr(dr));
    }
    try testing.expectEqual(@as(?i64, null), E.drOfDataRate(lora(7, 500_000)));
    try testing.expectEqual(@as(?i64, null), E.drOfDataRate(.{ .fsk = .{ .bitrate = 49_999 } }));
}

fn verifySizes(repeater: E.Repeater, sizes: []const [2]i64) !void {
    for (sizes, 0..) |s, i| {
        const dr: i64 = @intCast(i);
        const mac, const frm = s;
        try testing.expectEqual(@as(?i64, mac), E.maxPayloadSize(0, repeater, .mac_payload, dr));
        try testing.expectEqual(@as(?i64, frm), E.maxPayloadSize(0, repeater, .frm_payload, dr));
        for ([_]struct { E.PayloadKind, i64 }{ .{ .mac_payload, mac }, .{ .frm_payload, frm } }) |k| {
            const kind, const limit = k;
            try testing.expect(!E.payloadFits(0, repeater, kind, dr, -1));
            try testing.expect(E.payloadFits(0, repeater, kind, dr, 0));
            try testing.expect(E.payloadFits(0, repeater, kind, dr, limit));
            try testing.expect(!E.payloadFits(0, repeater, kind, dr, limit + 1));
        }
        try testing.expect(E.payloadFits(15, repeater, .frm_payload, dr, frm - 15));
        try testing.expect(!E.payloadFits(15, repeater, .frm_payload, dr, frm - 14));
    }
    try testing.expectEqual(@as(?i64, null), E.maxPayloadSize(0, repeater, .frm_payload, 8));
    try testing.expectEqual(@as(?i64, null), E.maxPayloadSize(-1, repeater, .frm_payload, 0));
    try testing.expectEqual(@as(?i64, null), E.maxPayloadSize(16, repeater, .frm_payload, 0));
}

// Verified against RP002-1.0.4 tables 12 and 13.
test "eu868 payload sizes" {
    try verifySizes(.repeater_compatible, &.{ .{ 59, 51 }, .{ 59, 51 }, .{ 59, 51 }, .{ 123, 115 }, .{ 230, 222 }, .{ 230, 222 }, .{ 230, 222 }, .{ 230, 222 } });
    try verifySizes(.without_repeater, &.{ .{ 59, 51 }, .{ 59, 51 }, .{ 59, 51 }, .{ 123, 115 }, .{ 250, 242 }, .{ 250, 242 }, .{ 250, 242 }, .{ 250, 242 } });
}

// Verified against RP002-1.0.4 table 14, rows DR0–DR7.
test "eu868 rx1 mapping" {
    const rows = [8][6]i64{
        .{ 0, 0, 0, 0, 0, 0 }, .{ 1, 0, 0, 0, 0, 0 }, .{ 2, 1, 0, 0, 0, 0 }, .{ 3, 2, 1, 0, 0, 0 },
        .{ 4, 3, 2, 1, 0, 0 }, .{ 5, 4, 3, 2, 1, 0 }, .{ 6, 5, 4, 3, 2, 1 }, .{ 7, 6, 5, 4, 3, 2 },
    };
    for (rows, 0..) |row, up| {
        const uplink_dr: i64 = @intCast(up);
        for (row, 0..) |expected, offset| try testing.expectEqual(@as(?i64, expected), E.rx1Dr(uplink_dr, @intCast(offset)));
        for ([_]i64{ min_int, -1, 6, 7, max_int }) |offset| try testing.expectEqual(@as(?i64, null), E.rx1Dr(uplink_dr, offset));
    }
    for ([_]i64{ min_int, -1, 8, 15, max_int }) |dr| try testing.expectEqual(@as(?i64, null), E.rx1Dr(dr, 0));
}

// Verified against RP002-1.0.4 tables 2, 6 and 10 and §§2.3 and 2.4.7,
// ETSI EN 300 220-2 V3.2.1 table B.1, and TS001-1.0.4 DlChannelReq.
test "eu868 defaults" {
    try testing.expectEqual(@as(i64, 863_000_000), E.min_frequency_hz);
    try testing.expectEqual(@as(i64, 870_000_000), E.max_frequency_hz);
    for (E.default_channels, [_]i64{ 868_100_000, 868_300_000, 868_500_000 }) |c, hz|
        try testing.expectEqual(E.Channel{ .frequency_hz = hz, .min_dr = 0, .max_dr = 5 }, c);
    try testing.expectEqual(3, E.default_channels.len);
    for ([_]i64{ 863_000_000, 868_300_000, 870_000_000 }) |hz| {
        try testing.expect(E.frequencyInBand(hz));
        try testing.expectEqual(@as(?i64, hz), E.rx1FrequencyHz(null, hz));
    }
    for ([_]i64{ min_int, 862_999_999, 870_000_001, max_int }) |hz| {
        try testing.expect(!E.frequencyInBand(hz));
        try testing.expectEqual(@as(?i64, null), E.rx1FrequencyHz(null, hz));
    }
    try testing.expectEqual(@as(?i64, 869_100_000), E.rx1FrequencyHz(869_100_000, 868_100_000));
    try testing.expectEqual(@as(?i64, null), E.rx1FrequencyHz(870_000_001, 868_100_000));
    try testing.expectEqual(@as(?i64, null), E.rx1FrequencyHz(869_100_000, 862_999_999));
    try testing.expectEqual(@as(i64, 0), E.default_rx1_dr_offset);
    try testing.expectEqual(@as(i64, 869_525_000), E.rx2_frequency_hz);
    try testing.expectEqual(@as(i64, 0), E.rx2_dr);
    try testing.expectEqual(@as(i64, 16), E.default_max_eirp_dbm);
    for ([_]i64{ 0, -2, -4, -6, -8, -10, -12, -14 }, 0..) |offset, i| try testing.expectEqual(@as(?i64, offset), E.txPowerOffsetDb(@intCast(i)));
    for ([_]i64{ min_int, -1, 8, 14, 15, max_int }) |i| try testing.expectEqual(@as(?i64, null), E.txPowerOffsetDb(i));
    const bands = [_][3]i64{
        .{ 863_000_000, 865_000_000, 1 },   .{ 865_000_000, 868_000_000, 10 },  .{ 868_000_000, 868_600_000, 10 },
        .{ 868_700_000, 869_200_000, 1 },   .{ 869_400_000, 869_650_000, 100 }, .{ 869_700_000, 870_000_000, 10 },
    };
    try testing.expectEqual(bands.len, E.duty_cycle_sub_bands.len);
    for (bands, E.duty_cycle_sub_bands) |b, band| try testing.expectEqual(b, [3]i64{ band.lower_hz, band.upper_hz, band.duty_cycle_per_mille });
    try testing.expectEqual([2]i64{ 1, 2 }, [2]i64{ E.receive_delay1_s, E.receive_delay2_s });
    try testing.expectEqual([2]i64{ 5, 6 }, [2]i64{ E.join_accept_delay1_s, E.join_accept_delay2_s });
}

fn expectInts(expected: []const i64, v: yojson.Value) !void {
    try testing.expectEqual(expected.len, v.list.len);
    for (expected, v.list) |e, x| try testing.expectEqual(e, x.int);
}

// Wire fields verified against Semtech tcproto.html and the Station v2.0.6
// s2e.c convention for unavailable DRs. The concentrator is a test fixture.
test "eu868 router config" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var data_rates: [16]Bs.DataRate = undefined;
    for (&data_rates, 0..) |*slot, i| {
        const dr: i64 = @intCast(i);
        slot.* = if (E.dataRateOfDr(dr)) |rate| switch (rate) {
            .lora => |l| .{ .lora = .{ .spreading_factor = l.spreading_factor, .bandwidth_khz = @divTrunc(l.bandwidth_hz, 1000), .downlink_only = !E.validUplinkDr(dr) } },
            .fsk => .{ .fsk = .{ .downlink_only = !E.validUplinkDr(dr) } },
        } else .unavailable;
    }
    const radio_hz: i64 = 868_300_000;
    var multi: [8]?Bs.Channel = @splat(null);
    for (E.default_channels, 0..) |c, i| multi[i] = .{ .radio_index = 0, .if_hz = c.frequency_hz - radio_hz };
    const chip: Bs.Sx1301Conf = .{ .radio_0 = radio_hz, .radio_1 = null, .chan_fsk = null, .chan_lora_std = null, .chan_multi_sf = &multi };
    const config = switch (try Bs.routerConfig(a, .{
        .region = "EU868",
        .max_eirp = @floatFromInt(E.default_max_eirp_dbm),
        .freq_range = .{ E.min_frequency_hz, E.max_frequency_hz },
        .data_rates = &data_rates,
        .concentrators = &.{chip},
    })) {
        .ok => |c| c,
        .err => return error.TestUnexpectedResult, // router_config rejected caller-supplied EU868 values
    };
    const json = try yojson.fromString(a, try Bs.encodeServerMessage(a, .{ .router_config = config }));
    try testing.expectEqualStrings("EU868", json.member("region").?.string);
    try testing.expectEqual(@as(f64, 16), json.member("max_eirp").?.float);
    try expectInts(&.{ 863_000_000, 870_000_000 }, json.member("freq_range").?);
    const drs = json.member("DRs").?.list;
    try testing.expectEqual(16, drs.len);
    const expected = [8][3]i64{ .{ 12, 125, 0 }, .{ 11, 125, 0 }, .{ 10, 125, 0 }, .{ 9, 125, 0 }, .{ 8, 125, 0 }, .{ 7, 125, 0 }, .{ 7, 250, 0 }, .{ 0, 0, 0 } };
    for (drs, 0..) |dr, i| try expectInts(if (i < 8) &expected[i] else &.{ -1, 0, 0 }, dr);
}

// PORT STATUS
// source: test/lorawan_region/eu868_test.ml
// status: complete
