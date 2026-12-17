//! Pure LoRaWAN 1.0.4 Class B timing and mode policy.
//!
//! Port of lib/lns_domain/class_b.ml.

const std = @import("std");
const MacCommand = @import("../../../lib/lorawan/codec.zig").MacCommand;

const us_per_second: i64 = 1_000_000;

pub const GpsTime = struct {
    us: i64,

    /// Accepts nonnegative microseconds since the GPS epoch.
    pub fn ofUs(us: i64) ?GpsTime {
        return if (us < 0) null else .{ .us = us };
    }

    pub fn toUs(self: GpsTime) i64 {
        return self.us;
    }

    /// Truncates sub-millisecond precision.
    pub fn toMs(self: GpsTime) i64 {
        return @divTrunc(self.us, 1_000);
    }

    /// Whole GPS seconds modulo 2^32.
    pub fn beaconTime(self: GpsTime) u32 {
        return @truncate(@as(u64, @intCast(@divTrunc(self.us, us_per_second))));
    }
};

// TS001-1.0.4 §11.1, §12.1 and §13.5.
pub const beacon_period_us: i64 = 128_000_000;
const beacon_reserved_us: i64 = 2_120_000;
const slot_us: i64 = 30_000;
/// TS001-1.0.4 §13.5 transmit delay relative to the nominal slot grid.
pub const beacon_delay_us: i64 = 1_500;

pub fn periodIndex(time: GpsTime) i64 {
    return @divTrunc(time.us, beacon_period_us);
}

pub fn periodStart(time: GpsTime) GpsTime {
    return .{ .us = periodIndex(time) * beacon_period_us };
}

fn validPeriodicity(periodicity: i64) bool {
    return periodicity >= 0 and periodicity <= 7;
}

fn pingPeriod(periodicity: i64) i64 {
    return @as(i64, 1) << @intCast(5 + periodicity);
}

fn addUs(time: i64, delta: i64) ?i64 {
    return if (time > std.math.maxInt(i64) - delta) null else time + delta;
}

/// At most 128 slots per beacon period (periodicity 0).
pub const Slots = struct {
    len: usize = 0,
    items: [128]GpsTime = undefined,

    pub fn slice(self: *const Slots) []const GpsTime {
        return self.items[0..self.len];
    }
};

/// Nominal whole-millisecond slot starts in ascending order. Periodicity
/// must be in 0–7, the offset in [0 .. (2^(5 + periodicity) - 1)], and the
/// start on a beacon boundary. Invalid inputs give no slots. Instants
/// beyond the representable GPS range are omitted. Apply
/// `beacon_delay_us` when translating the nominal grid to radio timing.
pub fn slots(ping_offset: i64, periodicity: i64, period_start: GpsTime) Slots {
    var out: Slots = .{};
    if (!validPeriodicity(periodicity) or period_start.us != periodStart(period_start).us) return out;
    const step = pingPeriod(periodicity);
    if (ping_offset < 0 or ping_offset >= step) return out;
    const count = @as(usize, 1) << @intCast(7 - periodicity);
    for (0..count) |index| {
        const offset_us = (ping_offset + @as(i64, @intCast(index)) * step) * slot_us;
        if (addUs(period_start.us, beacon_reserved_us + offset_us)) |us| {
            out.items[out.len] = .{ .us = us };
            out.len += 1;
        }
    }
    return out;
}

/// First nominal slot at or after `after + min_lead`, with lead in
/// microseconds. `offset(context, beacon_time)` receives the period's
/// beacon `Time` field and must return a valid ping offset. An invalid
/// offset skips the period. Searches the period containing the threshold
/// and, if necessary, the following period. Negative lead, invalid
/// periodicity or absence of a representable slot returns null.
pub fn nextSlot(context: anytype, comptime offset: fn (@TypeOf(context), u32) i64, periodicity: i64, after: GpsTime, min_lead: i64) ?GpsTime {
    if (min_lead < 0 or !validPeriodicity(periodicity)) return null;
    const earliest = addUs(after.us, min_lead) orelse return null;
    const Search = struct {
        fn inPeriod(ctx: @TypeOf(context), p: i64, start: GpsTime, threshold: i64) ?GpsTime {
            const found = slots(offset(ctx, start.beaconTime()), p, start);
            for (found.slice()) |slot| if (slot.us >= threshold) return slot;
            return null;
        }
    };
    const start = periodStart(.{ .us = earliest });
    if (Search.inPeriod(context, periodicity, start, earliest)) |slot| return slot;
    const next = addUs(start.us, beacon_period_us) orelse return null;
    return Search.inPeriod(context, periodicity, .{ .us = next }, earliest);
}

/// Quantizes to the nearest 1/256 second, ties up, with carry into the
/// unsigned 32-bit seconds field.
pub fn deviceTimeAns(time: GpsTime) MacCommand.Downlink {
    // TS001-1.0.4 §5.9: unsigned seconds and 1/256-second ticks.
    // Round the fractional part to the nearest tick, carrying into seconds.
    const seconds = time.beaconTime();
    const remainder_us = @rem(time.us, us_per_second);
    const ticks = @divTrunc(remainder_us * 256 + 500_000, 1_000_000);
    const gps_seconds, const fractional: u8 = if (ticks == 256) .{ seconds +% 1, 0 } else .{ seconds, @intCast(ticks) };
    return .{ .device_time_ans = .{ .gps_seconds = gps_seconds, .fractional_seconds = fractional } };
}

pub const Mode = struct {
    pub const ProfileClass = enum { a, b };

    /// ADR-0013 §2.4. `last_class_b_uplink` is non-null only if the last
    /// accepted uplink had ClassB set. Timestamps and timeout use the same
    /// units, on a shared nonnegative timeline. The timeout boundary is
    /// inclusive. `periodicity` is the effective activation or profile
    /// value.
    pub fn eligible(profile_class: ProfileClass, last_class_b_uplink: ?i64, timeout: i64, periodicity: ?i64, now: i64) bool {
        if (profile_class != .b) return false;
        const last = last_class_b_uplink orelse return false;
        const p = periodicity orelse return false;
        return validPeriodicity(p) and last >= 0 and now >= last and now - last <= timeout;
    }
};

// PORT STATUS
// source: lib/lns_domain/class_b.ml (+ .mli)
// status: complete
// divergences: `Gps_time.t` → `GpsTime` (an `i64` wrapper); `beacon_time`
//   returns the `u32` the MAC codec carries; slot lists → `Slots` (≤128);
//   the `offset` closure → a context plus a comptime function.
