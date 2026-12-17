//! AES-128 CMAC as specified by RFC 4493.
//!
//! Delegates to the existing `src/lib/lorawan/cmac.zig` (PORTING.md §3:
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
// note: merged onto lib/lorawan/cmac.zig; RFC 4493 vectors in test/cmac_test.zig
