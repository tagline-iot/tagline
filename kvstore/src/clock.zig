//! The wall clock for expiry and `updated_at_ms`.

const std = @import("std");

/// Milliseconds since the Unix epoch.
///
/// `Store` carries no `Io`, so this reads the clock through std's global
/// `Io` instance. Reading a clock does not block, keeps no state and is safe
/// from any thread, which is all that instance is used for here.
pub fn nowMs() i64 {
    const io = std.Io.Threaded.global_single_threaded.io();
    return @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_ms));
}

test "nowMs is after 2020 and does not go back between two reads" {
    const first = nowMs();
    try std.testing.expect(first > 1_577_836_800_000);
    try std.testing.expect(nowMs() >= first);
}
