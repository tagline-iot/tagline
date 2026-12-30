//! The wall clock and sleeps of the functions runtime.
//!
//! Zig's clocks need an `Io`. These go through std's global `Io` instance:
//! a clock read or a sleep keeps no state in it and is safe from any thread.

const std = @import("std");

fn io() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

/// Wall-clock milliseconds since the Unix epoch; 0 if the clock fails.
pub fn unixMs() i64 {
    return @intCast(@divFloor(std.Io.Clock.real.now(io()).nanoseconds, std.time.ns_per_ms));
}

/// Blocks the calling thread for `ms` milliseconds of monotonic time.
pub fn sleepMs(ms: u64) void {
    // Only a cancelled task's sleep ends early with an error, and nothing
    // cancels the global `Io`.
    std.Io.sleep(io(), .fromMilliseconds(@intCast(ms)), .awake) catch |err| switch (err) {
        error.Canceled => unreachable,
    };
}

test "unixMs is after 2020" {
    try std.testing.expect(unixMs() > 1_577_836_800_000);
}

test "sleepMs waits at least the duration" {
    const start = std.Io.Clock.awake.now(io()).nanoseconds;
    sleepMs(2);
    try std.testing.expect(std.Io.Clock.awake.now(io()).nanoseconds - start >= 2 * std.time.ns_per_ms);
}
