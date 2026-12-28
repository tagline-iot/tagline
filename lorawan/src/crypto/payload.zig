//! LoRaWAN 1.0.4 FRMPayload encryption (TS001-1.0.4 section 4.3.3). FOpts are
//! carried in cleartext in this version.

const std = @import("std");
const Aes128 = std.crypto.core.aes.Aes128;
const Result = @import("compat").Result;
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

// Port of test/lorawan_crypto/payload_test.ml.
const crypto = @import("../crypto.zig");
const hex = @import("test/hex.zig").hex;
const Payload = crypto.Payload;
const sample_app_s_key = filledKey(0x01);
const sample_nwk_s_key = filledKey(0x02);

fn filledKey(byte: u8) Key {
    const bytes: [16]u8 = @splat(byte);
    return Key.ofString(&bytes).ok;
}

const sample_dev_addr: u32 = 0x01020304;

fn vector(direction: Payload.Direction, fcnt: u32, fport: i64, plaintext: []const u8, ciphertext: []const u8) !void {
    var buffer: [64]u8 = undefined;
    const out = buffer[0..plaintext.len];
    try std.testing.expect(Payload.encrypt(out, direction, &sample_app_s_key, &sample_nwk_s_key, sample_dev_addr, fcnt, fport, plaintext).isOk());
    try std.testing.expectEqualSlices(u8, ciphertext, out);
    try std.testing.expect(Payload.decrypt(out, direction, &sample_app_s_key, &sample_nwk_s_key, sample_dev_addr, fcnt, fport, ciphertext).isOk());
    try std.testing.expectEqualSlices(u8, plaintext, out);
}

test "test_vectors" {
    // Pigeon test_main.c, test_frmpayload: ChirpStack cross-implementation KATs.
    try vector(.uplink, 1, 1, "hello", &hex("a694642615"));
    try vector(.uplink, 0, 255, "\x01\x02\x03\x04", &hex("6a3798f5"));
    // TS001 section 4.3.3, OpenSSL AES-128-ECB with NwkSKey over A1 and A2:
    // 01000000000104030201010023f10001
    // 01000000000104030201010023f10002
    var plain: [23]u8 = undefined;
    for (&plain, 0..) |*b, i| b.* = @intCast(i);
    try vector(.downlink, 0xf1230001, 0, &plain, &hex("14d41cfa84d5cdcd55871b80bb8a01d3ad15e4475cb543"));
}

test "test_round_trips" {
    // Property kept, generator differs from OCaml's Random (semantic-gotchas.md).
    const seed = 0x43_03;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var payload: [242]u8 = undefined;
    var ciphertext: [242]u8 = undefined;
    var plain: [242]u8 = undefined;
    for (0..243) |length| {
        rng.bytes(payload[0..length]);
        const addr = rng.int(u32);
        const fcnt = rng.int(u32);
        for ([_]Payload.Direction{ .uplink, .downlink }) |direction| {
            for ([_]i64{ 0, 1 }) |fport| {
                try std.testing.expect(Payload.encrypt(ciphertext[0..length], direction, &sample_app_s_key, &sample_nwk_s_key, addr, fcnt, fport, payload[0..length]).isOk());
                try std.testing.expect(Payload.decrypt(plain[0..length], direction, &sample_app_s_key, &sample_nwk_s_key, addr, fcnt, fport, ciphertext[0..length]).isOk());
                try std.testing.expectEqualSlices(u8, payload[0..length], plain[0..length]);
            }
        }
    }
}

test "test_limits" {
    var empty: [0]u8 = .{};
    for ([_]i64{ -1, 256 }) |fport| {
        const r = Payload.encrypt(&empty, .uplink, &sample_app_s_key, &sample_nwk_s_key, sample_dev_addr, 0, fport, "");
        try std.testing.expectEqual(fport, r.err.invalid_fport.fport);
    }
    const zeros: [4081]u8 = @splat(0);
    var out: [4081]u8 = undefined;
    var back: [4080]u8 = undefined;
    try std.testing.expect(Payload.encrypt(out[0..4080], .uplink, &sample_app_s_key, &sample_nwk_s_key, sample_dev_addr, 0, 1, zeros[0..4080]).isOk());
    try std.testing.expect(Payload.decrypt(&back, .uplink, &sample_app_s_key, &sample_nwk_s_key, sample_dev_addr, 0, 1, out[0..4080]).isOk());
    try std.testing.expectEqualSlices(u8, zeros[0..4080], &back);
    const r = Payload.encrypt(&out, .uplink, &sample_app_s_key, &sample_nwk_s_key, sample_dev_addr, 0, 1, &zeros);
    try std.testing.expectEqual(@as(usize, 4081), r.err.payload_too_long.length);
}
