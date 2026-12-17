//! LoRaWAN cryptography: the `lorawan_crypto` library root.
//!
//! The re-exports below are the port of the OCaml library (docs/lns-port,
//! authoritative per PORTING.md D4). The buffer-based functions further down
//! predate the port and are kept for their existing callers.

const std = @import("std");
const aes = std.crypto.core.aes.Aes128;
const cmac_impl = @import("cmac.zig");

pub const Key = @import("crypto/key.zig");
pub const Cmac = @import("crypto/cmac.zig");
pub const Join = @import("crypto/join.zig");
pub const Mic = @import("crypto/mic.zig");
pub const Payload = @import("crypto/payload.zig");
pub const PingSlot = @import("crypto/ping_slot.zig");

pub const Error = error{ InvalidKeyLength, InvalidMessageLength, InvalidNonceLength, InvalidDirection, InvalidCounter, InvalidDevAddr, InvalidOutput, InvalidJoinAcceptLength, BadMic };
pub const Direction = enum(u8) { up = 0, down = 1 };

fn keyArray(key: []const u8) Error![16]u8 {
    if (key.len != 16) return error.InvalidKeyLength;
    return key[0..16].*;
}
fn constantTimeEqual(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}
pub fn ctEqual(a: []const u8, b: []const u8) bool {
    return constantTimeEqual(a, b);
}

pub fn aes128Cmac(out: *[16]u8, key: []const u8, message: []const u8) Error!void {
    const k = try keyArray(key);
    cmac(out, k, message);
}

fn aesEncrypt(out: *[16]u8, key: [16]u8, input: *const [16]u8) void {
    aes.initEnc(key).encrypt(out, input);
}
fn aesDecrypt(out: *[16]u8, key: [16]u8, input: *const [16]u8) void {
    aes.initDec(key).decrypt(out, input);
}

fn cmac(out: *[16]u8, key: [16]u8, message: []const u8) void {
    cmac_impl.create(out, message, &key);
}

pub fn deriveSessionKeys10x(nwk: *[16]u8, app: *[16]u8, app_key: []const u8, join_nonce: []const u8, net_id: []const u8, dev_nonce: []const u8) Error!void {
    const k = try keyArray(app_key);
    if (join_nonce.len != 3 or net_id.len != 3 or dev_nonce.len != 2) return error.InvalidNonceLength;
    var block: [16]u8 = @splat(0);
    @memcpy(block[1..4], join_nonce);
    @memcpy(block[4..7], net_id);
    @memcpy(block[7..9], dev_nonce);
    block[0] = 1;
    aesEncrypt(nwk, k, &block);
    block[0] = 2;
    aesEncrypt(app, k, &block);
}

pub fn joinRequestMic(out: *[4]u8, app_key: []const u8, message: []const u8) Error!void {
    if (message.len != 19) return error.InvalidMessageLength;
    var full: [16]u8 = undefined;
    try aes128Cmac(&full, app_key, message);
    @memcpy(out, full[0..4]);
}
pub fn verifyJoinRequestMic(app_key: []const u8, payload: []const u8) Error!bool {
    if (payload.len != 23) return error.InvalidMessageLength;
    var mic: [4]u8 = undefined;
    try joinRequestMic(&mic, app_key, payload[0..19]);
    return ctEqual(&mic, payload[19..23]);
}

pub fn dataMic10x(out: *[4]u8, nwk_key: []const u8, direction: Direction, dev_addr: u32, fcnt32: u32, message: []const u8) Error!void {
    if (message.len > 255) return error.InvalidMessageLength;
    const k = try keyArray(nwk_key);
    var b0: [16]u8 = @splat(0);
    b0[0] = 0x49;
    b0[5] = @backingInt(direction);
    std.mem.writeInt(u32, b0[6..10], dev_addr, .little);
    std.mem.writeInt(u32, b0[10..14], fcnt32, .little);
    b0[15] = @truncate(message.len);
    var combined: [271]u8 = undefined;
    @memcpy(combined[0..16], &b0);
    @memcpy(combined[16..][0..message.len], message);
    var full: [16]u8 = undefined;
    cmac(&full, k, combined[0 .. 16 + message.len]);
    @memcpy(out, full[0..4]);
}
pub fn verifyDataMic10x(nwk_key: []const u8, direction: Direction, dev_addr: u32, fcnt32: u32, message: []const u8, expected: []const u8) Error!bool {
    if (expected.len != 4) return error.InvalidMessageLength;
    var mic: [4]u8 = undefined;
    try dataMic10x(&mic, nwk_key, direction, dev_addr, fcnt32, message);
    return ctEqual(&mic, expected);
}

pub fn cryptFrmPayload(out: []u8, key: []const u8, direction: Direction, dev_addr: u32, fcnt32: u32, payload: []const u8) Error!void {
    if (out.len < payload.len) return error.InvalidOutput;
    const k = try keyArray(key);
    var a: [16]u8 = @splat(0);
    a[0] = 1;
    a[5] = @backingInt(direction);
    std.mem.writeInt(u32, a[6..10], dev_addr, .little);
    std.mem.writeInt(u32, a[10..14], fcnt32, .little);
    var i: usize = 0;
    while (i < payload.len) : (i += 16) {
        a[15] = @truncate(i / 16 + 1);
        var stream: [16]u8 = undefined;
        aesEncrypt(&stream, k, &a);
        const n = @min(16, payload.len - i);
        for (0..n) |j| out[i + j] = payload[i + j] ^ stream[j];
    }
}

pub fn sealJoinAccept10x(out: []u8, app_key: []const u8, body: []const u8) Error!usize {
    if (body.len != 12 and body.len != 28) return error.InvalidJoinAcceptLength;
    if (out.len < body.len + 5) return error.InvalidOutput;
    const k = try keyArray(app_key);
    out[0] = 0x20;
    @memcpy(out[1..][0..body.len], body);
    var mic: [16]u8 = undefined;
    try aes128Cmac(&mic, &k, out[0 .. body.len + 1]);
    @memcpy(out[body.len + 1 .. body.len + 5], mic[0..4]);
    var i: usize = 1;
    while (i < body.len + 5) : (i += 16) {
        var block: [16]u8 = undefined;
        @memcpy(&block, out[i..][0..16]);
        var encrypted: [16]u8 = undefined;
        aesDecrypt(&encrypted, k, &block);
        @memcpy(out[i..][0..16], &encrypted);
    }
    return body.len + 5;
}
pub fn openJoinAccept10x(out: []u8, app_key: []const u8, payload: []const u8) Error!usize {
    if (payload.len != 17 and payload.len != 33) return error.InvalidJoinAcceptLength;
    if (out.len < payload.len - 5) return error.InvalidOutput;
    const k = try keyArray(app_key);
    var decrypted: [32]u8 = undefined;
    var i: usize = 1;
    while (i < payload.len) : (i += 16) {
        var block: [16]u8 = undefined;
        @memcpy(&block, payload[i..][0..16]);
        var plain: [16]u8 = undefined;
        aesEncrypt(&plain, k, &block);
        @memcpy(decrypted[i - 1 ..][0..16], &plain);
    }
    var plain_phy: [33]u8 = undefined;
    plain_phy[0] = 0x20;
    @memcpy(plain_phy[1..][0 .. payload.len - 1], decrypted[0..][0 .. payload.len - 1]);
    var expected: [16]u8 = undefined;
    try aes128Cmac(&expected, &k, plain_phy[0 .. payload.len - 4]);
    if (!ctEqual(expected[0..4], decrypted[payload.len - 5 .. payload.len - 1])) return error.BadMic;
    @memcpy(out[0..][0 .. payload.len - 5], decrypted[0..][0 .. payload.len - 5]);
    return payload.len - 5;
}

test "RFC 4493 CMAC and constant-time equality" {
    var mac: [16]u8 = undefined;
    const key = [_]u8{ 0x2b, 0x7e, 0x15, 0x16, 0x28, 0xae, 0xd2, 0xa6, 0xab, 0xf7, 0x15, 0x88, 0x09, 0xcf, 0x4f, 0x3c };
    try aes128Cmac(&mac, &key, "");
    try std.testing.expectEqualSlices(u8, &mac, &[_]u8{ 0xbb, 0x1d, 0x69, 0x29, 0xe9, 0x59, 0x37, 0x28, 0x7f, 0xa3, 0x7d, 0x12, 0x9b, 0x75, 0x67, 0x46 });
    try std.testing.expect(ctEqual("abcd", "abcd"));
    try std.testing.expect(!ctEqual("abcd", "abce"));
}
