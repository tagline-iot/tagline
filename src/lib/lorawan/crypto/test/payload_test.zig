//! Port of test/lorawan_crypto/payload_test.ml.

const std = @import("std");
const crypto = @import("../../crypto.zig");
const Key = crypto.Key;
const Payload = crypto.Payload;

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

fn key(byte: u8) Key {
    const bytes: [16]u8 = @splat(byte);
    return Key.ofString(&bytes).ok;
}

const app_s_key = key(0x01);
const nwk_s_key = key(0x02);
const dev_addr: u32 = 0x01020304;

fn vector(direction: Payload.Direction, fcnt: u32, fport: i64, plaintext: []const u8, ciphertext: []const u8) !void {
    var buffer: [64]u8 = undefined;
    const out = buffer[0..plaintext.len];
    try std.testing.expect(Payload.encrypt(out, direction, &app_s_key, &nwk_s_key, dev_addr, fcnt, fport, plaintext).isOk());
    try std.testing.expectEqualSlices(u8, ciphertext, out);
    try std.testing.expect(Payload.decrypt(out, direction, &app_s_key, &nwk_s_key, dev_addr, fcnt, fport, ciphertext).isOk());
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
                try std.testing.expect(Payload.encrypt(ciphertext[0..length], direction, &app_s_key, &nwk_s_key, addr, fcnt, fport, payload[0..length]).isOk());
                try std.testing.expect(Payload.decrypt(plain[0..length], direction, &app_s_key, &nwk_s_key, addr, fcnt, fport, ciphertext[0..length]).isOk());
                try std.testing.expectEqualSlices(u8, payload[0..length], plain[0..length]);
            }
        }
    }
}

test "test_limits" {
    var empty: [0]u8 = .{};
    for ([_]i64{ -1, 256 }) |fport| {
        const r = Payload.encrypt(&empty, .uplink, &app_s_key, &nwk_s_key, dev_addr, 0, fport, "");
        try std.testing.expectEqual(fport, r.err.invalid_fport.fport);
    }
    const zeros: [4081]u8 = @splat(0);
    var out: [4081]u8 = undefined;
    var back: [4080]u8 = undefined;
    try std.testing.expect(Payload.encrypt(out[0..4080], .uplink, &app_s_key, &nwk_s_key, dev_addr, 0, 1, zeros[0..4080]).isOk());
    try std.testing.expect(Payload.decrypt(&back, .uplink, &app_s_key, &nwk_s_key, dev_addr, 0, 1, out[0..4080]).isOk());
    try std.testing.expectEqualSlices(u8, zeros[0..4080], &back);
    const r = Payload.encrypt(&out, .uplink, &app_s_key, &nwk_s_key, dev_addr, 0, 1, &zeros);
    try std.testing.expectEqual(@as(usize, 4081), r.err.payload_too_long.length);
}
