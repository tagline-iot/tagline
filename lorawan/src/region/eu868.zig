//! EU863-870 parameters for LoRaWAN 1.0.4 with RP002-1.0.4, limited to LoRa
//! and FSK data rates DR0–DR7.
//!
//! Port of lib/lorawan_region/eu868.ml. Verified against RP002-1.0.4 §2.4,
//! with timing defaults from §2.3.

const DataRate = @import("../gateway_core.zig").DataRate;

pub const min_frequency_hz: i64 = 863_000_000;
pub const max_frequency_hz: i64 = 870_000_000;

/// Checks the inclusive frequency bounds in Hz. Channel assignment and
/// occupied bandwidth are separate checks.
pub fn frequencyInBand(hz: i64) bool {
    return hz >= min_frequency_hz and hz <= max_frequency_hz;
}

pub const Channel = struct { frequency_hz: i64, min_dr: i64, max_dr: i64 };

/// Channels 0–2 in index order.
pub const default_channels = [_]Channel{
    .{ .frequency_hz = 868_100_000, .min_dr = 0, .max_dr = 5 },
    .{ .frequency_hz = 868_300_000, .min_dr = 0, .max_dr = 5 },
    .{ .frequency_hz = 868_500_000, .min_dr = 0, .max_dr = 5 },
};

fn lora(sf: i64, bw: i64) DataRate {
    return .{ .lora = .{ .spreading_factor = sf, .bandwidth_hz = bw } };
}

const data_rates = [_]DataRate{
    lora(12, 125_000), lora(11, 125_000), lora(10, 125_000), lora(9, 125_000),
    lora(8, 125_000),  lora(7, 125_000),  lora(7, 250_000),  .{ .fsk = .{ .bitrate = 50_000 } },
};

pub fn dataRateOfDr(dr: i64) ?DataRate {
    return if (dr < 0 or dr >= data_rates.len) null else data_rates[@intCast(dr)];
}

pub fn drOfDataRate(rate: DataRate) ?i64 {
    for (data_rates, 0..) |r, i| if (r.eql(rate)) return @intCast(i);
    return null;
}

pub fn validUplinkDr(dr: i64) bool {
    return dataRateOfDr(dr) != null;
}

/// Both directions support DR0–DR7 at the regional level. The actual channel
/// and radio configuration can restrict this set.
pub const validDownlinkDr = validUplinkDr;

pub const PayloadKind = enum { mac_payload, frm_payload };
pub const Repeater = enum { repeater_compatible, without_repeater };

/// Maximum size in bytes for the given DR. `mac_payload` includes FHDR,
/// optional FPort and FRMPayload. `frm_payload` assumes FPort is present and
/// subtracts the header, FPort and `fopts_length` (OCaml default 0).
/// Returns null for unsupported DRs or FOpts lengths outside 0–15.
pub fn maxPayloadSize(fopts_length: i64, repeater: Repeater, kind: PayloadKind, dr: i64) ?i64 {
    if (!validUplinkDr(dr) or fopts_length < 0 or fopts_length > 15) return null;
    const mac: i64 = switch (dr) {
        0, 1, 2 => 59,
        3 => 123,
        else => switch (repeater) {
            .repeater_compatible => 230,
            .without_repeater => 250,
        },
    };
    return switch (kind) {
        .mac_payload => mac,
        .frm_payload => mac - 8 - fopts_length,
    };
}

/// Checks a nonnegative byte count against `maxPayloadSize`. Frame layout
/// and port validation belong to the codec.
pub fn payloadFits(fopts_length: i64, repeater: Repeater, kind: PayloadKind, dr: i64, size: i64) bool {
    const limit = maxPayloadSize(fopts_length, repeater, kind, dr) orelse return false;
    return size >= 0 and size <= limit;
}

pub const default_rx1_dr_offset: i64 = 0;

/// Returns null for unsupported DRs or offsets outside 0–5.
pub fn rx1Dr(uplink_dr: i64, offset: i64) ?i64 {
    // For DR0–DR7, every row of table 14 is the uplink DR minus the offset,
    // floored at DR0.
    if (validUplinkDr(uplink_dr) and offset >= 0 and offset <= 5) return @max(0, uplink_dr - offset);
    return null;
}

/// Takes the preceding uplink channel frequency in Hz. `downlink_hz`, when
/// supplied, is the configured downlink frequency for that channel. An
/// out-of-band input frequency returns null.
pub fn rx1FrequencyHz(downlink_hz: ?i64, uplink_hz: i64) ?i64 {
    const hz = downlink_hz orelse uplink_hz;
    return if (frequencyInBand(uplink_hz) and frequencyInBand(hz)) hz else null;
}

pub const rx2_frequency_hz: i64 = 869_525_000;
pub const rx2_dr: i64 = 0;
pub const default_max_eirp_dbm: i64 = 16;

/// Signed EIRP offset from the end-device's Max EIRP, indexed by TXPower.
/// Returns null outside 0–7. Index 15 is the LinkADRReq no-change value.
pub fn txPowerOffsetDb(index: i64) ?i64 {
    return if (index >= 0 and index <= 7) -2 * index else null;
}

pub const DutyCycleSubBand = struct { lower_hz: i64, upper_hz: i64, duty_cycle_per_mille: i64 };

/// Reference data from ETSI EN 300 220-2 V3.2.1 table B.1, rows K, L, M, N,
/// P (869.4 MHz) and Q. Bounds are the published band edges. This table
/// describes the duty-cycle entries and does not enforce spectrum access.
pub const duty_cycle_sub_bands = [_]DutyCycleSubBand{
    .{ .lower_hz = 863_000_000, .upper_hz = 865_000_000, .duty_cycle_per_mille = 1 },
    .{ .lower_hz = 865_000_000, .upper_hz = 868_000_000, .duty_cycle_per_mille = 10 },
    .{ .lower_hz = 868_000_000, .upper_hz = 868_600_000, .duty_cycle_per_mille = 10 },
    .{ .lower_hz = 868_700_000, .upper_hz = 869_200_000, .duty_cycle_per_mille = 1 },
    .{ .lower_hz = 869_400_000, .upper_hz = 869_650_000, .duty_cycle_per_mille = 100 },
    .{ .lower_hz = 869_700_000, .upper_hz = 870_000_000, .duty_cycle_per_mille = 10 },
};

pub const receive_delay1_s: i64 = 1;
pub const receive_delay2_s: i64 = 2;
pub const join_accept_delay1_s: i64 = 5;
pub const join_accept_delay2_s: i64 = 6;

// RP002-1.0.4 §2.4.8 and §4.1.3 (SF9 beacon layout).
pub const beacon_frequency_hz: i64 = 869_525_000;
pub const beacon_dr: i64 = 3;
pub const default_ping_slot_frequency_hz: i64 = 869_525_000;

// ADR-0013 §2.4 selects the beacon DR for ping slots, consistent with
// EU868_PING_SLOT_CHANNEL_DR in Semtech LoRaMac-node RegionEU868.h.
pub const default_ping_slot_dr: i64 = beacon_dr;
pub const beacon_frame_length: i64 = 17;

/// Basic Station `bcning` layout: byte offsets of `Time` and `GwSpecific`,
/// then the beacon PDU length (Basic Station 2.0.6 LNS Protocol,
/// router_config.bcning).
pub const beacon_layout = [3]i64{ 2, 8, beacon_frame_length };

// PORT STATUS
// source: lib/lorawan_region/eu868.ml (+ .mli)
// status: complete
// divergences: `?fopts_length`/`?downlink_hz` → explicit arguments (0 /
//   null); `beacon_layout` is a `[3]i64`.

// Port of test/lorawan_region/eu868_test.ml.
const std = @import("std");
const testing = std.testing;
const E = @import("../region.zig").Eu868;
const Bs = @import("../basic_station.zig");
const yojson = @import("compat").yojson;
const min_int = std.math.minInt(i64);
const max_int = std.math.maxInt(i64);

fn test_lora(sf: i64, bw: i64) DataRate {
    return .{ .lora = .{ .spreading_factor = sf, .bandwidth_hz = bw } };
}

// Verified against RP002-1.0.4 §2.4.3 table 8.
test "eu868 data rates" {
    const rates = [_]DataRate{ test_lora(12, 125_000), test_lora(11, 125_000), test_lora(10, 125_000), test_lora(9, 125_000), test_lora(8, 125_000), test_lora(7, 125_000), test_lora(7, 250_000), .{ .fsk = .{ .bitrate = 50_000 } } };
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
    try testing.expectEqual(@as(?i64, null), E.drOfDataRate(test_lora(7, 500_000)));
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
        .{ 863_000_000, 865_000_000, 1 }, .{ 865_000_000, 868_000_000, 10 },  .{ 868_000_000, 868_600_000, 10 },
        .{ 868_700_000, 869_200_000, 1 }, .{ 869_400_000, 869_650_000, 100 }, .{ 869_700_000, 870_000_000, 10 },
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
    var rates: [16]Bs.DataRate = undefined;
    for (&rates, 0..) |*slot, i| {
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
        .data_rates = &rates,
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
