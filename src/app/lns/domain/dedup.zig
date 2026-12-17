//! Pure aggregation of CRC-valid gateway uplinks with identical wire bytes.
//!
//! Port of lib/lns_domain/dedup.ml. An aggregate is a value: `add` returns
//! the updated copy and leaves its argument unchanged, as the OCaml
//! record does. Receptions are kept in a fixed array of
//! `max_observations`, so nothing allocates. Uplinks borrow their payload
//! bytes from the caller.

const std = @import("std");
const Uplink = @import("../../../lib/lorawan/gateway_core.zig").Uplink;

pub const Reception = struct { uplink: Uplink, received_mono_ns: i64 };

/// 16 distinct gateways.
pub const max_observations = 16;

pub const LogicalUplink = struct {
    phy_payload: []const u8,
    /// Best first; see `finalize`.
    receptions: Receptions,
    best: Reception,

    pub const Receptions = struct {
        len: usize = 0,
        items: [max_observations]Reception = undefined,

        pub fn slice(self: *const Receptions) []const Reception {
            return self.items[0..self.len];
        }
    };
};

pub const AddError = error{ PayloadMismatch, WindowClosed, ObservationLimit };

/// 200 milliseconds.
pub const default_window_ns: i64 = 200_000_000;

const Dedup = @This();

// LID-013
started_at: i64,
window_ns: i64,
phy_payload: []const u8,
first: Reception,
others_len: usize,
others: [max_observations - 1]Reception,

/// Starts with the first reception at monotonic nanoseconds `now`. A
/// nonpositive `window_ns` (OCaml `Invalid_argument`) is
/// `error.InvalidArgument`; null means `default_window_ns`.
pub fn start(window_ns: ?i64, now: i64, uplink: Uplink) error{InvalidArgument}!Dedup {
    const window = window_ns orelse default_window_ns;
    if (window <= 0) return error.InvalidArgument;
    return .{
        .started_at = now,
        .window_ns = window,
        .phy_payload = uplink.phy_payload,
        .first = .{ .uplink = uplink, .received_mono_ns = now },
        .others_len = 0,
        .others = undefined,
    };
}

/// True at and beyond the window boundary measured from `start`.
pub fn due(self: *const Dedup, now: i64) bool {
    const elapsed: u64 = @bitCast(now -% self.started_at);
    return now >= self.started_at and elapsed >= @as(u64, @intCast(self.window_ns));
}

fn numericMetric(metric: ?f64) ?f64 {
    const value = metric orelse return null;
    return if (std.math.isNan(value)) null else value;
}

/// `Option.compare Float.compare b a`: descending, with absent below.
fn compareMetric(a: ?f64, b: ?f64) std.math.Order {
    const x = numericMetric(b);
    const y = numericMetric(a);
    if (x == null) return if (y == null) .eq else .lt;
    if (y == null) return .gt;
    return std.math.order(x.?, y.?);
}

fn compareReception(a: Reception, b: Reception) std.math.Order {
    const snr = compareMetric(a.uplink.snr_db, b.uplink.snr_db);
    if (snr != .eq) return snr;
    const rssi = compareMetric(a.uplink.rssi_dbm, b.uplink.rssi_dbm);
    if (rssi != .eq) return rssi;
    const receipt = std.math.order(a.received_mono_ns, b.received_mono_ns);
    if (receipt != .eq) return receipt;
    return std.math.order(a.uplink.gateway, b.uplink.gateway);
}

fn lessThan(_: void, a: Reception, b: Reception) bool {
    return compareReception(a, b) == .lt;
}

fn better(incoming: Reception, existing: Reception) Reception {
    return if (compareReception(incoming, existing) == .lt) incoming else existing;
}

/// Rejects different wire bytes and receipts at or beyond the deadline.
/// Keeps the best observation per gateway, retaining the existing one on an
/// exact tie. At capacity, a new gateway is rejected and an existing
/// gateway can still improve its reception.
pub fn add(self: Dedup, incoming: Reception) AddError!Dedup {
    if (!std.mem.eql(u8, self.phy_payload, incoming.uplink.phy_payload)) return error.PayloadMismatch;
    if (self.due(incoming.received_mono_ns)) return error.WindowClosed;
    var next = self;
    if (incoming.uplink.gateway == self.first.uplink.gateway) {
        next.first = better(incoming, self.first);
        return next;
    }
    for (next.others[0..next.others_len]) |*existing| {
        if (incoming.uplink.gateway == existing.uplink.gateway) {
            existing.* = better(incoming, existing.*);
            return next;
        }
    }
    if (next.others_len == next.others.len) return error.ObservationLimit;
    next.others[next.others_len] = incoming;
    next.others_len += 1;
    return next;
}

/// Returns receptions best first by descending SNR, descending RSSI,
/// ascending receipt time and ascending gateway EUI. Missing and NaN signal
/// metrics rank below numeric values. The caller owns scheduling and
/// removes the aggregate when it emits the result.
pub fn finalize(self: *const Dedup) LogicalUplink {
    var receptions: LogicalUplink.Receptions = .{ .len = self.others_len + 1 };
    receptions.items[0] = self.first;
    @memcpy(receptions.items[1..receptions.len], self.others[0..self.others_len]);
    // Gateways are distinct, so the order is total and `List.merge`'s
    // stability needs no special care.
    std.sort.insertion(Reception, receptions.items[0..receptions.len], {}, lessThan);
    return .{ .phy_payload = self.phy_payload, .receptions = receptions, .best = receptions.items[0] };
}

// PORT STATUS
// source: lib/lns_domain/dedup.ml (+ .mli)
// status: complete
// divergences: `?window_ns` → `?i64`; `Invalid_argument` →
//   `error.InvalidArgument`; reception lists → fixed arrays; `finalize`
//   sorts all receptions at once (same total order as sort + merge).
