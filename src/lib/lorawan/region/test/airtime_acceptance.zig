//! Port of test/lorawan_region/airtime_acceptance.ml.

const std = @import("std");
const testing = std.testing;
const Region = @import("../../region.zig");
const Airtime = Region.Airtime;
const Eu868 = Region.Eu868;
const DataRate = @import("../../gateway_core.zig").DataRate;

fn lora(sf: i64, bw: i64) DataRate {
    return .{ .lora = .{ .spreading_factor = sf, .bandwidth_hz = bw } };
}

fn fsk(bitrate: i64) DataRate {
    return .{ .fsk = .{ .bitrate = bitrate } };
}

test "airtime acceptance" {
    // RP002-1.0.4 §2.4.5 and §4.1.2. Calculated independently with
    // LoRaMac-node's SX1276GetLoRaTimeOnAirNumerator, divided by 125 kHz.
    // PL=20, BW=125 kHz, CR=4/5, preamble=8, explicit header, no CRC.
    for ([_]i64{ 1_318_912, 659_456, 329_728, 185_344, 92_672, 51_456 }, 0..) |expected, dr| {
        try testing.expectEqual(@as(?i64, expected), Airtime.timeOnAirUs(.{ .data_rate = Eu868.dataRateOfDr(@intCast(dr)).?, .coding_rate = 5, .preamble = 8, .header = .explicit, .crc = false, .payload_length = 20 }));
    }
    // FSK variable length with CRC.
    try testing.expectEqual(@as(?i64, 4_960), Airtime.timeOnAirUs(.{ .data_rate = fsk(50_000), .coding_rate = 5, .preamble = 5, .header = .explicit, .crc = true, .payload_length = 20 }));
    // FSK fixed length without CRC, rounded up.
    try testing.expectEqual(@as(?i64, 4_481), Airtime.timeOnAirUs(.{ .data_rate = fsk(49_999), .coding_rate = 5, .preamble = 5, .header = .implicit, .crc = false, .payload_length = 20 }));
    // LoRa implicit header and CRC, CR 4/8.
    try testing.expectEqual(@as(?i64, 45_312), Airtime.timeOnAirUs(.{ .data_rate = lora(7, 125_000), .coding_rate = 8, .preamble = 8, .header = .implicit, .crc = true, .payload_length = 10 }));
    const Bad = struct { DataRate, i64, i64, i64 };
    // SF, bandwidth, coding rate, preamble, PHY size, bitrate.
    for ([_]Bad{
        .{ lora(13, 125_000), 5, 8, 20 },
        .{ lora(9, 0), 5, 8, 20 },
        .{ lora(9, 125_000), 9, 8, 20 },
        .{ lora(9, 125_000), 5, 0, 20 },
        .{ lora(9, 125_000), 5, 8, 256 },
        .{ fsk(0), 5, 5, 20 },
    }) |b| {
        try testing.expectEqual(@as(?i64, null), Airtime.timeOnAirUs(.{ .data_rate = b[0], .coding_rate = b[1], .preamble = b[2], .header = .explicit, .crc = false, .payload_length = b[3] }));
    }
    // EU868 Class B settings, ADR-0013 §2.1 and §2.4.
    try testing.expectEqual(@as(i64, 869_525_000), Eu868.beacon_frequency_hz);
    try testing.expectEqual(@as(i64, 3), Eu868.beacon_dr);
    try testing.expectEqual([3]i64{ 2, 8, 17 }, Eu868.beacon_layout);
    try testing.expectEqual(@as(i64, 17), Eu868.beacon_frame_length);
    try testing.expectEqual(@as(i64, 869_525_000), Eu868.default_ping_slot_frequency_hz);
    try testing.expectEqual(@as(i64, 3), Eu868.default_ping_slot_dr);
}

// PORT STATUS
// source: test/lorawan_region/airtime_acceptance.ml
// status: complete
