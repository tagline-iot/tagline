//! Pure conversion between Semtech UDP radio packets and gateway data.
//!
//! Port of lib/lorawan/udp_uplink.ml.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("../../result.zig").Result;
const yojson = @import("../../compat/yojson.zig");
const G = @import("../gateway_core.zig");
const Gwmp = @import("gwmp.zig");
const Json = @import("gwmp_json.zig");

pub const Error = union(enum) {
    crc_failed,
    /// Static field name.
    invalid_uplink_field: []const u8,
    unsupported_counter,
    gps_time_not_representable: i64,
    unsupported_lora_rate: G.DataRate,
    missing_lora_coding_rate,
    missing_fsk_deviation,
    invalid_txpk: Json.Error,
};

fn rxRate(m: Json.RxModulation) Result(struct { G.DataRate, ?f64 }, Error) {
    switch (m) {
        .rx_lora => |l| {
            if (!std.math.isFinite(l.lsnr)) return .{ .err = .{ .invalid_uplink_field = "lsnr" } };
            return .{ .ok = .{ .{ .lora = .{
                .spreading_factor = @backingInt(l.data_rate.spreading_factor),
                .bandwidth_hz = @as(i64, @backingInt(l.data_rate.bandwidth)) * 1000,
            } }, l.lsnr } };
        },
        .rx_fsk => |f| {
            if (f.bitrate <= 0) return .{ .err = .{ .invalid_uplink_field = "datr" } };
            return .{ .ok = .{ .{ .fsk = .{ .bitrate = f.bitrate } }, null } };
        },
    }
}

fn rxGps(tmms: ?i64) Result(?i64, Error) {
    const ms = tmms orelse return .{ .ok = null };
    if (ms < 0 or ms > @divTrunc(std.math.maxInt(i64), 1000)) return .{ .err = .{ .invalid_uplink_field = "tmms" } };
    return .{ .ok = ms * 1000 };
}

/// Accepts both valid CRC and no-CRC packets. Frequency is converted from
/// MHz to the nearest whole Hz. GPS milliseconds are converted exactly when
/// present. The wire UTC string is outside the radio timing model. The
/// payload must be 1–255 bytes and is carried as opaque radio data
/// (borrowed from `rx`).
pub fn toUplink(gateway: Gwmp.GatewayEui, rx: Json.Rxpk) Result(G.Uplink, Error) {
    const frequency = @round(rx.freq * 1_000_000.0);
    const length = rx.data.len;
    if (rx.stat == .crc_bad) return .{ .err = .crc_failed };
    if (!std.math.isFinite(frequency) or frequency < 1 or frequency > 0xffffffff) return .{ .err = .{ .invalid_uplink_field = "freq" } };
    if (rx.tmst < 0 or rx.tmst > 0xffffffff) return .{ .err = .{ .invalid_uplink_field = "tmst" } };
    if (rx.rfch < 0) return .{ .err = .{ .invalid_uplink_field = "rfch" } };
    if (rx.chan < 0) return .{ .err = .{ .invalid_uplink_field = "chan" } };
    if (length < 1 or length > Json.max_txpk_data_bytes) return .{ .err = .{ .invalid_uplink_field = "size" } };
    const gps_time_us = switch (rxGps(rx.tmms)) {
        .ok => |g| g,
        .err => |e| return .{ .err = e },
    };
    const data_rate, const snr_db = switch (rxRate(rx.modulation)) {
        .ok => |r| r,
        .err => |e| return .{ .err = e },
    };
    return .{ .ok = .{
        .gateway = gateway.toU64(),
        .phy_payload = rx.data,
        .frequency_hz = @intFromFloat(frequency),
        .data_rate = data_rate,
        .rssi_dbm = @floatFromInt(rx.rssi),
        .snr_db = snr_db,
        .counter = .{ .tmst = .{ .counter_us = rx.tmst, .rx_rf_chain = rx.rfch } },
        .gps_time_us = gps_time_us,
    } };
}

fn txTiming(timing: G.Timing) Result(Json.TxTiming, Error) {
    return switch (timing) {
        .immediate => .{ .ok = .immediate },
        .concentrator => |c| switch (c) {
            .tmst => |t| .{ .ok = .{ .tmst = t.counter_us } },
            .xtime => .{ .err = .unsupported_counter },
        },
        .gps => |us| if (us < 0 or @rem(us, 1000) != 0 or @divTrunc(us, 1000) > yojson.max_int)
            .{ .err = .{ .gps_time_not_representable = us } }
        else
            .{ .ok = .{ .tmms = @divTrunc(us, 1000) } },
    };
}

fn txModulation(coding_rate: ?Json.CodingRate, fdev: ?i64, rate: G.DataRate) Result(Json.TxModulation, Error) {
    switch (rate) {
        .fsk => |f| {
            const d = fdev orelse return .{ .err = .missing_fsk_deviation };
            return .{ .ok = .{ .tx_fsk = .{ .bitrate = f.bitrate, .fdev = d } } };
        },
        .lora => |l| {
            if (l.spreading_factor < 7 or l.spreading_factor > 12) return .{ .err = .{ .unsupported_lora_rate = rate } };
            const bw: Json.Bandwidth = switch (l.bandwidth_hz) {
                125_000 => .bw125,
                250_000 => .bw250,
                500_000 => .bw500,
                else => return .{ .err = .{ .unsupported_lora_rate = rate } },
            };
            const sf: Json.SpreadingFactor = @fromBackingInt(@intCast(l.spreading_factor));
            const cr = coding_rate orelse return .{ .err = .missing_lora_coding_rate };
            return .{ .ok = .{ .tx_lora = .{ .data_rate = .{ .spreading_factor = sf, .bandwidth = bw }, .coding_rate = cr } } };
        },
    }
}

pub const TxpkOptions = struct {
    powe: ?i64 = null,
    ipol: ?bool = null,
    prea: ?i64 = null,
    ncrc: ?bool = null,
    coding_rate: ?Json.CodingRate = null,
    fdev: ?i64 = null,
    rfch: i64,
};

/// Pass the returned packet to the destination identified by the downlink.
/// The caller supplies the transmit RF chain, LoRa coding rate or FSK
/// deviation as applicable, and any optional forwarder settings. GPS
/// scheduling requires exact millisecond alignment. The packet borrows the
/// downlink payload; error strings live in `arena`.
pub fn toTxpk(arena: Allocator, o: TxpkOptions, downlink: G.Downlink) Allocator.Error!Result(Json.Txpk, Error) {
    const timing = switch (txTiming(downlink.timing)) {
        .ok => |t| t,
        .err => |e| return .{ .err = e },
    };
    const modulation = switch (txModulation(o.coding_rate, o.fdev, downlink.data_rate)) {
        .ok => |m| m,
        .err => |e| return .{ .err = e },
    };
    const freq = @as(f64, @floatFromInt(downlink.frequency_hz)) / 1_000_000.0;
    return switch (try Json.txpk(arena, .{ .powe = o.powe, .ipol = o.ipol, .prea = o.prea, .ncrc = o.ncrc, .timing = timing, .freq = freq, .rfch = o.rfch, .modulation = modulation, .data = downlink.phy_payload })) {
        .ok => |t| .{ .ok = t },
        .err => |e| .{ .err = .{ .invalid_txpk = e } },
    };
}

// PORT STATUS
// source: lib/lorawan/udp_uplink.ml (+ .mli)
// status: complete
// divergences: optional arguments of `to_txpk` → `TxpkOptions`;
//   `to_txpk` takes an arena for `Gwmp_json` error strings; payloads are
//   borrowed.
