//! Port of test/lorawan_crypto/ping_slot_acceptance.ml.
//!
//! Known answers generated with OpenSSL enc -aes-128-ecb -nopad and a zero
//! key. The block and 16-bit reduction were cross-checked against
//! LoRaMac-node ComputePingOffset and TS001-1.0.4 §11.2.

const std = @import("std");
const PingSlot = @import("../../crypto.zig").PingSlot;

test "ping slot offsets" {
    const cases = [_]struct { u32, u32, [8]u32 }{
        .{ 0, 0, .{ 6, 38, 102, 102, 358, 358, 358, 2406 } },
        .{ 128, 0x26011bda, .{ 13, 13, 77, 77, 333, 845, 1869, 1869 } },
        .{ 256, 0x26011bda, .{ 25, 57, 57, 185, 441, 953, 953, 3001 } },
        .{ 0xffffff80, 0xfedcba98, .{ 24, 56, 56, 184, 440, 440, 440, 2488 } },
    };
    for (cases) |c| {
        for (c[2], 0..) |expected, periodicity| {
            try std.testing.expectEqual(expected, PingSlot.offset(c[0], c[1], @intCast(periodicity)));
        }
    }
}
