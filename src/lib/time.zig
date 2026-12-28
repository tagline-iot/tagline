//! Clocks for code that has no `Io` at hand: log records, expiry,
//! deadlines and measurements.
//!
//! Zig's clocks need an `Io` (`std.Io.Clock.now`). These read them through
//! std's global `Io` instance: a clock read does not block, keeps no state
//! and is safe from any thread, which is all that instance is used for
//! here. Code that already holds an `Io` can call `std.Io.Clock` directly.

const std = @import("std");
const Clock = std.Io.Clock;

fn now(clock: Clock) i96 {
    return clock.now(std.Io.Threaded.global_single_threaded.io()).nanoseconds;
}

/// Wall-clock milliseconds since the Unix epoch.
pub fn milliTimestamp() i64 {
    return @intCast(@divFloor(nanoTimestamp(), std.time.ns_per_ms));
}

/// Wall-clock microseconds since the Unix epoch.
pub fn microTimestamp() i64 {
    return @intCast(@divFloor(nanoTimestamp(), std.time.ns_per_us));
}

/// Wall-clock nanoseconds since the Unix epoch; 0 if the clock fails.
pub fn nanoTimestamp() i128 {
    return now(.real);
}

/// Time that never goes back, for measuring and deadlines
/// (`CLOCK_MONOTONIC` on Linux).
pub fn monotonicNs() u64 {
    return @intCast(now(.awake));
}

pub fn monotonicMs() i64 {
    return @intCast(monotonicNs() / std.time.ns_per_ms);
}

test "the wall clock is after 2020 and its units agree" {
    const ms = milliTimestamp();
    try std.testing.expect(ms > 1_577_836_800_000);
    try std.testing.expect(@divFloor(microTimestamp(), 1000) >= ms);
    try std.testing.expect(@divFloor(nanoTimestamp(), std.time.ns_per_ms) >= ms);
}

test "the monotonic clock does not go back" {
    const first = monotonicNs();
    try std.testing.expect(first > 0);
    try std.testing.expect(monotonicNs() >= first);
    try std.testing.expect(monotonicMs() >= @as(i64, @intCast(first / std.time.ns_per_ms)));
}
