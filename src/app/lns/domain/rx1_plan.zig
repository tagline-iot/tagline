//! Class A RX1 planning for the EU868 default channel plan (LID-006,
//! LID-014).
//!
//! Port of lib/lns_domain/rx1_plan.ml.

const std = @import("std");
const gateway_core = @import("../../../lib/lorawan/gateway_core.zig");
const Eu868 = @import("../../../lib/lorawan/region.zig").Eu868;

pub const Kind = enum { data, join_accept };

pub const Timing = union(enum) {
    tmst: i64,
    xtime: struct { xtime: i64, rctx: i64, rx_delay_s: i64 },
};

pub const Error = error{
    MissingCounter,
    InvalidTmst,
    UnsupportedFrequency,
    UnsupportedDataRate,
};

const Rx1Plan = @This();

timing: Timing,
frequency_hz: i64,
data_rate: gateway_core.DataRate,
delay_ns: i64,

/// Uses RX1 offset zero and a delay of one second for data or five seconds
/// for Join-Accept. `.tmst` carries the transmit counter after adding the
/// delay modulo 2^32 microseconds. `.xtime` carries the original Station
/// timestamp and radio context plus the delay in whole seconds. The Station
/// computes the transmit time. `error.MissingCounter` indicates that no
/// local counter was supplied, even if the uplink carries a GPS
/// observation.
pub fn plan(kind: Kind, uplink: gateway_core.Uplink) Error!Rx1Plan {
    // LID-006 and LID-014: RX1 only, on the default EU868 channels at
    // offset zero.
    const delay_s = switch (kind) {
        .data => Eu868.receive_delay1_s,
        .join_accept => Eu868.join_accept_delay1_s,
    };
    const counter = uplink.counter orelse return error.MissingCounter;
    const timing: Timing = switch (counter) {
        .tmst => |t| blk: {
            if (t.counter_us < 0 or t.counter_us > 0xffff_ffff) return error.InvalidTmst;
            break :blk .{ .tmst = (t.counter_us + delay_s * 1_000_000) & 0xffff_ffff };
        },
        .xtime => |x| .{ .xtime = .{ .xtime = x.xtime, .rctx = x.rctx, .rx_delay_s = delay_s } },
    };
    const channel = for (Eu868.default_channels) |channel| {
        if (channel.frequency_hz == uplink.frequency_hz) break channel;
    } else return error.UnsupportedFrequency;
    const frequency_hz = Eu868.rx1FrequencyHz(null, uplink.frequency_hz) orelse return error.UnsupportedFrequency;
    const uplink_dr = Eu868.drOfDataRate(uplink.data_rate) orelse return error.UnsupportedDataRate;
    if (uplink_dr < channel.min_dr or uplink_dr > channel.max_dr) return error.UnsupportedDataRate;
    const rx1_dr = Eu868.rx1Dr(uplink_dr, Eu868.default_rx1_dr_offset) orelse return error.UnsupportedDataRate;
    const data_rate = Eu868.dataRateOfDr(rx1_dr) orelse return error.UnsupportedDataRate;
    return .{ .timing = timing, .frequency_hz = frequency_hz, .data_rate = data_rate, .delay_ns = delay_s * 1_000_000_000 };
}

pub const Feasibility = enum { feasible, missed_window };

/// 100 milliseconds.
pub const default_guard_ns: i64 = 100_000_000;

/// Times and guard are in nanoseconds (null guard: `default_guard_ns`).
/// Exactly the requested guard remaining is feasible. Negative guards and
/// times preceding receipt return `.missed_window`.
pub fn feasible(self: *const Rx1Plan, guard_ns: ?i64, now_mono: i64, received_mono: i64) Feasibility {
    // LID-006: check the handoff budget before committing the counter.
    const guard = guard_ns orelse default_guard_ns;
    if (guard < 0 or guard > self.delay_ns or now_mono < received_mono) return .missed_window;
    const elapsed: u64 = @bitCast(now_mono -% received_mono);
    const budget: u64 = @intCast(self.delay_ns - guard);
    return if (elapsed <= budget) .feasible else .missed_window;
}

// PORT STATUS
// source: lib/lns_domain/rx1_plan.ml (+ .mli)
// status: complete
// divergences: `?guard` → `?i64`; `feasible` is a method.
