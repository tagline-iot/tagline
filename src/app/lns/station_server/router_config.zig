//! Pure conversion of the tenant's network policy to a Station channel
//! plan.
//!
//! Port of lib/basic_station_server/router_config.ml.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Bs = @import("../../../lib/lorawan/basic_station.zig");
const Eu868 = @import("../../../lib/lorawan/region.zig").Eu868;
const Result = @import("../../../lib/result.zig").Result;

pub const Error = error{ InvalidNetId, UnsupportedRegion, UnsupportedChannelPlan };

/// The encoded configuration (owned) and the exact advertised DR table for
/// normalizing subsequent uplinks on the same connection.
pub const Built = struct {
    config: Bs.RouterConfig,
    data_rates: [16]Bs.DataRate,

    pub fn deinit(self: Built, gpa: Allocator) void {
        self.config.deinit(gpa);
    }
};

fn stationRate(dr: i64) Error!Bs.DataRate {
    const downlink_only = !Eu868.validUplinkDr(dr);
    const rate = Eu868.dataRateOfDr(dr) orelse return .unavailable;
    return switch (rate) {
        .lora => |l| if (@mod(l.bandwidth_hz, 1000) == 0)
            .{ .lora = .{ .spreading_factor = l.spreading_factor, .bandwidth_khz = @divTrunc(l.bandwidth_hz, 1000), .downlink_only = downlink_only } }
        else
            error.UnsupportedChannelPlan,
        .fsk => |f| if (f.bitrate == 50_000) .{ .fsk = .{ .downlink_only = downlink_only } } else error.UnsupportedChannelPlan,
    };
}

fn isHex(c: u8) bool {
    return switch (c) {
        '0'...'9', 'a'...'f', 'A'...'F' => true,
        else => false,
    };
}

/// Like `build`, with the EU868 beacon configuration when enabled.
pub fn buildWithBeacon(gpa: Allocator, beacon_enabled: bool, region: []const u8, net_id_text: []const u8) (Allocator.Error || Error)!Built {
    if (!std.mem.eql(u8, region, "EU868")) return error.UnsupportedRegion;
    if (net_id_text.len != 6) return error.InvalidNetId;
    for (net_id_text) |c| if (!isHex(c)) return error.InvalidNetId;
    const net_id = std.fmt.parseInt(i64, net_id_text, 16) catch unreachable;
    var data_rates: [16]Bs.DataRate = undefined;
    for (&data_rates, 0..) |*rate, dr| rate.* = try stationRate(@intCast(dr));
    // EU868 has exactly three default channels: the middle one is the
    // radio centre.
    const channels = Eu868.default_channels;
    comptime std.debug.assert(channels.len == 3);
    const center = channels[1].frequency_hz;
    var multi_sf: [8]?Bs.Channel = @splat(null);
    for (channels, 0..) |ch, i| multi_sf[i] = .{ .radio_index = 0, .if_hz = ch.frequency_hz - center };
    const chip: Bs.Sx1301Conf = .{ .radio_0 = center, .radio_1 = null, .chan_fsk = null, .chan_lora_std = null, .chan_multi_sf = &multi_sf };
    const freqs = [_]i64{Eu868.beacon_frequency_hz};
    const result = try Bs.routerConfig(gpa, .{
        .beacon = if (beacon_enabled) .{ .dr = Eu868.beacon_dr, .layout = Eu868.beacon_layout, .freqs = &freqs } else null,
        .region = region,
        .net_ids = &.{net_id},
        .max_eirp = @floatFromInt(Eu868.default_max_eirp_dbm),
        .freq_range = .{ Eu868.min_frequency_hz, Eu868.max_frequency_hz },
        .data_rates = &data_rates,
        .concentrators = &.{chip},
    });
    return switch (result) {
        .ok => |config| .{ .config = config, .data_rates = data_rates },
        .err => error.UnsupportedChannelPlan,
    };
}

/// Returns the encoded configuration input and the exact advertised DR
/// table for normalizing subsequent uplinks on the same connection.
pub fn build(gpa: Allocator, region: []const u8, net_id: []const u8) (Allocator.Error || Error)!Built {
    return buildWithBeacon(gpa, false, region, net_id);
}

// PORT STATUS
// source: lib/basic_station_server/router_config.ml (+ .mli)
// status: complete
// divergences: the result owns the encoded config (`deinit`); the DR list is
//   a `[16]Bs.DataRate`; errors are a Zig error set.
