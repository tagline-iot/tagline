//! LoRaWAN 1.0.4 FRMPayload encryption (TS001-1.0.4 section 4.3.3). FOpts are
//! carried in cleartext in this version.

const std = @import("std");
const Aes128 = std.crypto.core.aes.Aes128;
const Result = @import("../../result.zig").Result;
const Key = @import("key.zig");

pub const Direction = enum { uplink, downlink };

pub const Error = union(enum) {
    invalid_fport: struct { fport: i64 },
    payload_too_long: struct { length: usize },
};

const block_size = 16;

/// Uses NwkSKey on port 0 and AppSKey on ports 1 through 255. `dev_addr` and
/// the full 32-bit `fcnt` are unsigned bit patterns. The output is the same
/// length as the input, including empty inputs and partial blocks. The
/// one-byte block index permits at most 4080 bytes. Frame and regional size
/// limits are the caller's responsibility.
///
/// Writes into `out`, which must be exactly `payload.len` bytes (the OCaml
/// returned a fresh string); `out` may alias `payload`.
pub fn encrypt(
    out: []u8,
    direction: Direction,
    app_s_key: *const Key,
    nwk_s_key: *const Key,
    dev_addr: u32,
    fcnt: u32,
    fport: i64,
    payload: []const u8,
) Result(void, Error) {
    std.debug.assert(out.len == payload.len);
    if (fport < 0 or fport > 255) return .{ .err = .{ .invalid_fport = .{ .fport = fport } } };
    if (payload.len > 255 * block_size) return .{ .err = .{ .payload_too_long = .{ .length = payload.len } } };
    if (payload.len == 0) return .{ .ok = {} };
    const session_key = if (fport == 0) nwk_s_key else app_s_key;
    const aes = Aes128.initEnc(session_key.unsafeBytes().*);
    var a: [block_size]u8 = @splat(0);
    a[0] = 0x01;
    a[5] = switch (direction) {
        .uplink => 0,
        .downlink => 1,
    };
    std.mem.writeInt(u32, a[6..10], dev_addr, .little);
    std.mem.writeInt(u32, a[10..14], fcnt, .little);
    const block_count = (payload.len + block_size - 1) / block_size;
    for (1..block_count + 1) |block| {
        a[15] = @intCast(block);
        var stream: [block_size]u8 = undefined;
        aes.encrypt(&stream, &a);
        const offset = (block - 1) * block_size;
        const count = @min(block_size, payload.len - offset);
        for (0..count) |i| out[offset + i] = payload[offset + i] ^ stream[i];
    }
    return .{ .ok = {} };
}

/// Applies the same XOR keystream as `encrypt`.
pub const decrypt = encrypt;

// PORT STATUS
// source: lib/lorawan_crypto/payload.ml (+ .mli)
// todos: 0    confidence: high
// note: caller-provided output buffer instead of a fresh string (no allocation on the radio path)
