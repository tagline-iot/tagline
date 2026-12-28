//! AES-128 CMAC as specified by RFC 4493.
//!
//! Delegates to the existing `cmac.zig` (PORTING.md §3:
//! one CMAC implementation).

const Key = @import("key.zig");
const impl = @import("../cmac.zig");

/// Returns the 16-byte MAC of a message, including an empty message.
pub fn mac(key: *const Key, message: []const u8) [16]u8 {
    var out: [16]u8 = undefined;
    impl.create(&out, message, key.unsafeBytes());
    return out;
}

/// Returns the first four bytes of `mac` in wire order.
pub fn mic(key: *const Key, message: []const u8) [4]u8 {
    return mac(key, message)[0..4].*;
}

// PORT STATUS
// source: lib/lorawan_crypto/cmac.ml (+ .mli)
// todos: 0    confidence: high
// note: merged onto ../cmac.zig; RFC 4493 vectors in the tests below

// Port of test/lorawan_crypto/cmac_test.ml.
const std = @import("std");
const crypto = @import("../crypto.zig");
const hex = @import("test/hex.zig").hex;
const Cmac = crypto.Cmac;

test "test_key" {
    const zeros: [32]u8 = @splat(0);
    for ([_]usize{ 0, 1, 15, 17, 24, 32 }) |length| {
        switch (Key.ofString(zeros[0..length])) {
            .err => |e| try std.testing.expectEqual(length, e.invalid_length.length),
            .ok => return error.AcceptedInvalidKeyLength,
        }
    }
    var bytes: [16]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @intCast(i * 17);
    const key = Key.ofString(&bytes).ok;
    try std.testing.expectEqualSlices(u8, &bytes, key.unsafeBytes());
}

test "test_rfc_4493" {
    // RFC 4493 section 4, examples 1–4. Each message is a prefix of example 4.
    const key = Key.ofString(&hex("2b7e151628aed2a6abf7158809cf4f3c")).ok;
    const message = hex("6bc1bee22e409f96e93d7e117393172aae2d8a571e03ac9c9eb76fac45af8e5130c81c46a35ce411e5fbc1191a0a52eff69f2445df4f9b17ad2b417be66c3710");
    const vectors = .{
        .{ 0, hex("bb1d6929e95937287fa37d129b756746") },
        .{ 16, hex("070a16b46b4d4144f79bdd9dd04a287c") },
        .{ 40, hex("dfa66747de9ae63030ca32611497c827") },
        .{ 64, hex("51f0bebf7e3b9d92fc49741779363cfe") },
    };
    for (0..3) |_| {
        inline for (vectors) |v| {
            const input = message[0..v[0]];
            try std.testing.expectEqualSlices(u8, &v[1], &Cmac.mac(&key, input));
            try std.testing.expectEqualSlices(u8, v[1][0..4], &Cmac.mic(&key, input));
        }
    }
}
