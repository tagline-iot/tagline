//! Clocks and sleeps for code that has no `Io` at hand: log records,
//! expiry, deadlines, measurements and polling waits.
//!
//! Zig's clocks need an `Io` (`std.Io.Clock.now`). These read them through
//! std's global `Io` instance: a clock read or a sleep keeps no state in it
//! and is safe from any thread, which is all that instance is used for
//! here. Code that already holds an `Io` can call `std.Io.Clock` directly.

const std = @import("std");
const Clock = std.Io.Clock;

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn now(clock: Clock) i96 {
    return clock.now(io()).nanoseconds;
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

/// Blocks the calling thread for `ns` nanoseconds of monotonic time, the
/// whole time also when a signal interrupts it. Never on the libuv loop.
pub fn sleepNs(ns: u64) void {
    // Only a cancelled task's sleep ends early with an error, and nothing
    // cancels the global `Io`.
    std.Io.sleep(io(), .fromNanoseconds(ns), .awake) catch |err| switch (err) {
        error.Canceled => unreachable,
    };
}

pub fn sleepMs(ms: u64) void {
    sleepNs(ms * std.time.ns_per_ms);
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

test "sleepNs waits at least the duration" {
    const start = monotonicNs();
    sleepNs(2 * std.time.ns_per_ms);
    sleepMs(1);
    try std.testing.expect(monotonicNs() - start >= 3 * std.time.ns_per_ms);
}
