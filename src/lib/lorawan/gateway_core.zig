//! Pure gateway data and LoRa Basics Station adapters.
//!
//! Port of lib/gateway_core/gateway_core.ml.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("../result.zig").Result;
const Bs = @import("basic_station.zig");
const Phy = @import("codec.zig").PhyPayload;

/// EUI-64 bit pattern in conventional hexadecimal order.
pub const GatewayId = u64;

pub const DataRate = union(enum) {
    lora: struct { spreading_factor: i64, bandwidth_hz: i64 },
    /// Bits per second.
    fsk: struct { bitrate: i64 },

    pub fn eql(a: DataRate, b: DataRate) bool {
        return std.meta.eql(a, b);
    }
};

pub const Counter = union(enum) {
    /// Unsigned 32-bit counter. The receive RF chain, when available,
    /// describes the observation and does not select the transmit chain.
    tmst: struct { counter_us: i64, rx_rf_chain: ?i64 },
    /// Opaque Basic Station uplink timestamp and radio context.
    xtime: struct { xtime: i64, rctx: i64 },
};

pub const Timing = union(enum) {
    immediate,
    concentrator: Counter,
    /// Microseconds since the GPS epoch.
    gps: i64,
};

/// Raw PHYPayload bytes. A reception can carry both a local counter and a
/// GPS observation, and each can be absent independently.
pub const Uplink = struct {
    gateway: GatewayId,
    phy_payload: []const u8,
    frequency_hz: i64,
    data_rate: DataRate,
    rssi_dbm: ?f64,
    snr_db: ?f64,
    counter: ?Counter,
    gps_time_us: ?i64,
};

/// The gateway identifies the destination for the caller.
pub const Downlink = struct {
    gateway: GatewayId,
    phy_payload: []const u8,
    frequency_hz: i64,
    data_rate: DataRate,
    timing: Timing,
};

pub const Station = struct {
    pub const Error = union(enum) {
        unsupported_message,
        /// Static field name.
        invalid_uplink_field: []const u8,
        invalid_join_payload: Phy.Error,
        invalid_station_message: Bs.DecodeError,
        unsupported_uplink_rate: i64,
        unsupported_downlink_rate: DataRate,
        unsupported_counter,
        missing_class_a_window,
    };

    fn configuredRate(fsk_bitrate: ?i64, uplink: bool, rate: Bs.DataRate) ?DataRate {
        switch (rate) {
            .fsk => |f| {
                if (uplink and f.downlink_only) return null;
                const bitrate = fsk_bitrate orelse return null;
                return if (bitrate > 0) .{ .fsk = .{ .bitrate = bitrate } } else null;
            },
            .lora => |l| {
                if (uplink and l.downlink_only) return null;
                if (l.spreading_factor < 7 or l.spreading_factor > 12) return null;
                if (l.bandwidth_khz != 125 and l.bandwidth_khz != 250 and l.bandwidth_khz != 500) return null;
                return .{ .lora = .{ .spreading_factor = l.spreading_factor, .bandwidth_hz = l.bandwidth_khz * 1000 } };
            },
            .unavailable => return null,
        }
    }

    /// The join request with its original MHDR byte, into `out`.
    fn joinPayload(join: Bs.Jreq, out: *[Phy.max_phy_payload_bytes]u8) Result([]const u8, Error) {
        if (join.mhdr & 0xe3 != 0) return .{ .err = .{ .invalid_uplink_field = "MHdr" } };
        var mic: [4]u8 = undefined;
        std.mem.writeInt(i32, &mic, join.mic, .little);
        const packet = switch (Phy.make(&mic, .{ .join_request = .{ .join_eui = join.join_eui, .dev_eui = join.dev_eui, .dev_nonce = join.dev_nonce } })) {
            .ok => |p| p,
            .err => |e| return .{ .err = .{ .invalid_join_payload = e } },
        };
        const bytes = Phy.encode(packet, out);
        bytes[0] = join.mhdr;
        return .{ .ok = bytes };
    }

    fn fromRadio(fsk_bitrate: ?i64, gateway: GatewayId, data_rates: []const Bs.DataRate, phy_payload: []const u8, radio: Bs.Radio) Result(Uplink, Error) {
        const up = radio.upinfo;
        const rate: ?DataRate = if (radio.dr > 15 or radio.dr >= data_rates.len) null else configuredRate(fsk_bitrate, true, data_rates[radio.dr]);
        const data_rate = rate orelse return .{ .err = .{ .unsupported_uplink_rate = radio.dr } };
        if (radio.freq == 0) return .{ .err = .{ .invalid_uplink_field = "Freq" } };
        if (up.gpstime < 0) return .{ .err = .{ .invalid_uplink_field = "gpstime" } };
        if (!std.math.isFinite(up.rssi)) return .{ .err = .{ .invalid_uplink_field = "rssi" } };
        if (!std.math.isFinite(up.snr)) return .{ .err = .{ .invalid_uplink_field = "snr" } };
        return .{ .ok = .{
            .gateway = gateway,
            .phy_payload = phy_payload,
            .frequency_hz = radio.freq,
            .data_rate = data_rate,
            .rssi_dbm = up.rssi,
            .snr_db = up.snr,
            .counter = .{ .xtime = .{ .xtime = up.xtime, .rctx = up.rctx } },
            .gps_time_us = if (up.gpstime == 0) null else up.gpstime,
        } };
    }

    /// Accepts `updf` and `jreq`. Use the DR table from the connection's
    /// router configuration. GPS time zero denotes an unavailable
    /// observation. `RefTime` measures round trips and is outside the radio
    /// timing model. The uplink's payload is copied into `arena`.
    pub fn toUplink(arena: Allocator, fsk_bitrate: ?i64, gateway: GatewayId, data_rates: []const Bs.DataRate, incoming: Bs.Incoming) Allocator.Error!Result(Uplink, Error) {
        var buf: [Phy.max_phy_payload_bytes]u8 = undefined;
        const payload, const radio = switch (incoming) {
            .updf => |updf| .{ switch (Bs.updfToPhyPayload(updf, &buf)) {
                .ok => |p| p,
                .err => |e| return .{ .err = .{ .invalid_station_message = e } },
            }, updf.radio },
            .jreq => |join| .{ switch (joinPayload(join, &buf)) {
                .ok => |p| p,
                .err => |e| return .{ .err = e },
            }, join.radio },
            else => return .{ .err = .unsupported_message },
        };
        return fromRadio(fsk_bitrate, gateway, data_rates, try arena.dupe(u8, payload), radio);
    }

    pub const ReceiveWindow = enum { rx1, rx2 };

    pub const ClassA = struct { window: ReceiveWindow, rx_delay: i64 };

    fn downlinkDr(fsk_bitrate: ?i64, data_rates: []const Bs.DataRate, target: DataRate) Result(i64, Error) {
        for (data_rates, 0..) |rate, index| {
            if (index > 15) break;
            if (configuredRate(fsk_bitrate, false, rate)) |r| if (r.eql(target)) return .{ .ok = @intCast(index) };
        }
        return .{ .err = .{ .unsupported_downlink_rate = target } };
    }

    pub const DnmsgOptions = struct {
        fsk_bitrate: ?i64 = null,
        class_a: ?ClassA = null,
        rctx: ?i64 = null,
        data_rates: []const Bs.DataRate,
        dev_eui: u64,
        diid: i64,
        priority: i64,
    };

    /// `Immediate` requests Class C and `Gps` requests Class B. `rctx`
    /// optionally prefers an antenna in either case. `Xtime` requests Class A
    /// and requires `class_a` with the selected window and the Station
    /// RxDelay field value. The uplink's `xtime` and `rctx` are passed
    /// through verbatim. The lowest matching configured DR index is used.
    pub fn toDnmsg(gpa: Allocator, o: DnmsgOptions, downlink: Downlink) Allocator.Error!Result(Bs.Dnmsg, Error) {
        const dr = switch (downlinkDr(o.fsk_bitrate, o.data_rates, downlink.data_rate)) {
            .ok => |d| d,
            .err => |e| return .{ .err = e },
        };
        const window: Bs.RxWindow = .{ .dr = dr, .freq = downlink.frequency_hz };
        const timing: Bs.DownlinkTiming = switch (downlink.timing) {
            .immediate => .{ .class_c = .{ .rx2 = window, .rctx = o.rctx } },
            .gps => |gpstime| .{ .class_b = .{ .window = window, .gpstime = gpstime, .rctx = o.rctx } },
            .concentrator => |counter| switch (counter) {
                .tmst => return .{ .err = .unsupported_counter },
                .xtime => |x| blk: {
                    const class_a = o.class_a orelse return .{ .err = .missing_class_a_window };
                    const windows: Bs.RxWindows = switch (class_a.window) {
                        .rx1 => .{ .rx1 = window },
                        .rx2 => .{ .rx2 = window },
                    };
                    break :blk .{ .class_a = .{ .rx_delay = class_a.rx_delay, .windows = windows, .xtime = x.xtime, .rctx = x.rctx } };
                },
            },
        };
        return switch (try Bs.dnmsg(gpa, o.dev_eui, o.diid, o.priority, timing, downlink.phy_payload)) {
            .ok => |d| .{ .ok = d },
            .err => |e| .{ .err = .{ .invalid_station_message = e } },
        };
    }
};

// PORT STATUS
// source: lib/gateway_core/gateway_core.ml (+ .mli)
// status: complete
// divergences: `?class_a:(window * rx_delay)` → `ClassA`; optional
//   arguments → `DnmsgOptions`; `to_uplink` copies the payload into an
//   arena; Station field types (`u8` MHdr, `u16` DevNonce, `u32` Freq)
//   make the OCaml range checks on them type-level (the MHdr bit check
//   stays).
