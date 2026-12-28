//! LoRaWAN 1.0.4 data-frame MIC (TS001-1.0.4 section 4.4).

const std = @import("std");
const Result = @import("compat").Result;
const Key = @import("key.zig");
const cmac = @import("cmac.zig");

pub const Error = union(enum) {
    message_too_long: struct { length: usize },
    invalid_mic_length: struct { length: usize },
    mic_mismatch,
};

fn data(direction: u8, nwk_s_key: *const Key, dev_addr: u32, fcnt: u32, message: []const u8) Result([4]u8, Error) {
    if (message.len > 255) return .{ .err = .{ .message_too_long = .{ .length = message.len } } };
    var block: [16 + 255]u8 = undefined;
    const b0 = block[0..16];
    b0.* = @splat(0);
    b0[0] = 0x49;
    b0[5] = direction;
    std.mem.writeInt(u32, b0[6..10], dev_addr, .little);
    std.mem.writeInt(u32, b0[10..14], fcnt, .little);
    b0[15] = @intCast(message.len);
    @memcpy(block[16..][0..message.len], message);
    return .{ .ok = cmac.mic(nwk_s_key, block[0 .. 16 + message.len]) };
}

/// Returns the four MIC bytes in wire order. Pass the original MHDR, FHDR and
/// any FPort and encrypted FRMPayload as one string. `dev_addr` and the full
/// 32-bit `fcnt` are unsigned bit patterns. The message must fit the one-byte
/// B0 length field. Frame and regional validation are the caller's
/// responsibility.
pub fn dataUplink(nwk_s_key: *const Key, dev_addr: u32, fcnt: u32, message: []const u8) Result([4]u8, Error) {
    return data(0, nwk_s_key, dev_addr, fcnt, message);
}

/// Like `dataUplink` with the downlink direction.
pub fn dataDownlink(nwk_s_key: *const Key, dev_addr: u32, fcnt: u32, message: []const u8) Result([4]u8, Error) {
    return data(1, nwk_s_key, dev_addr, fcnt, message);
}

fn verify(direction: u8, nwk_s_key: *const Key, dev_addr: u32, fcnt: u32, mic: []const u8, message: []const u8) Result(void, Error) {
    if (mic.len != 4) return .{ .err = .{ .invalid_mic_length = .{ .length = mic.len } } };
    const expected = switch (data(direction, nwk_s_key, dev_addr, fcnt, message)) {
        .ok => |m| m,
        .err => |e| return .{ .err = e },
    };
    if (std.crypto.timing_safe.eql([4]u8, expected, mic[0..4].*)) return .{ .ok = {} };
    return .{ .err = .mic_mismatch };
}

/// Checks the received MIC length, computes the MIC as in `dataUplink`, and
/// compares the four MIC bytes in constant time.
pub fn verifyUplink(nwk_s_key: *const Key, dev_addr: u32, fcnt: u32, mic: []const u8, message: []const u8) Result(void, Error) {
    return verify(0, nwk_s_key, dev_addr, fcnt, mic, message);
}

/// Like `verifyUplink` with the downlink direction.
pub fn verifyDownlink(nwk_s_key: *const Key, dev_addr: u32, fcnt: u32, mic: []const u8, message: []const u8) Result(void, Error) {
    return verify(1, nwk_s_key, dev_addr, fcnt, mic, message);
}

// PORT STATUS
// source: lib/lorawan_crypto/mic.ml (+ .mli)
// todos: 0    confidence: high
// note: int32 bit patterns → u32

// Port of test/lorawan_crypto/mic_test.ml.
const crypto = @import("../crypto.zig");
const hex = @import("test/hex.zig").hex;
const Mic = crypto.Mic;
const Compute = fn (*const Key, u32, u32, []const u8) @import("compat").Result([4]u8, Mic.Error);
const Verify = fn (*const Key, u32, u32, []const u8, []const u8) @import("compat").Result(void, Mic.Error);

fn keyOfHex(comptime text: []const u8) Key {
    return Key.ofString(&hex(text)).ok;
}

const sample_dev_addr: u32 = 0x01020304;

fn checkVector(compute: Compute, verify_fn: Verify, nwk_s_key: Key, fcnt: u32, message: []const u8, expected: []const u8) !void {
    try std.testing.expectEqualSlices(u8, expected, &compute(&nwk_s_key, sample_dev_addr, fcnt, message).ok);
    try std.testing.expect(verify_fn(&nwk_s_key, sample_dev_addr, fcnt, expected, message).isOk());
}

test "test_vectors" {
    // Pigeon test_main.c, test_data_mic_10x, ChirpStack cross-implementation KATs.
    try checkVector(Mic.dataUplink, Mic.verifyUplink, keyOfHex("02020202020202020202020202020202"), 1, &hex("400403020180010001a694642615"), &hex("d6c3b582"));
    try checkVector(Mic.dataUplink, Mic.verifyUplink, keyOfHex("01010101010101010101010101010101"), 0, &hex("4004030201030000020305016a3798f5"), &hex("b64dc039"));
    // TS001 section 4.4, OpenSSL AES-128-CMAC over
    // 49000000000104030201010023f1000e | 600403020180010001a694642615.
    try checkVector(Mic.dataDownlink, Mic.verifyDownlink, keyOfHex("02020202020202020202020202020202"), 0xf1230001, &hex("600403020180010001a694642615"), &hex("2f15fbe5"));
}

fn flipBit(comptime n: usize, bytes: [n]u8, bit: usize) [n]u8 {
    var modified = bytes;
    modified[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
    return modified;
}

fn expectMismatch(result: @import("compat").Result(void, Mic.Error)) !void {
    try std.testing.expect(result == .err and result.err == .mic_mismatch);
}

test "test_mutations" {
    const nwk_s_key = keyOfHex("02020202020202020202020202020202");
    const fcnt: u32 = 1;
    const message = hex("400403020180010001a694642615");
    const mic = hex("d6c3b582");
    for (0..8 * message.len) |bit| {
        try expectMismatch(Mic.verifyUplink(&nwk_s_key, sample_dev_addr, fcnt, &mic, &flipBit(message.len, message, bit)));
    }
    for (0..32) |bit| {
        const mask = @as(u32, 1) << @intCast(bit);
        try expectMismatch(Mic.verifyUplink(&nwk_s_key, sample_dev_addr, fcnt ^ mask, &mic, &message));
        try expectMismatch(Mic.verifyUplink(&nwk_s_key, sample_dev_addr ^ mask, fcnt, &mic, &message));
        try expectMismatch(Mic.verifyUplink(&nwk_s_key, sample_dev_addr, fcnt, &flipBit(4, mic, bit), &message));
    }
    try expectMismatch(Mic.verifyDownlink(&nwk_s_key, sample_dev_addr, fcnt, &mic, &message));
}

test "test_lengths" {
    const nwk_s_key = keyOfHex("02020202020202020202020202020202");
    const zeros: [256]u8 = @splat(0);
    for ([_]usize{ 0, 3, 5 }) |length| {
        const r = Mic.verifyUplink(&nwk_s_key, sample_dev_addr, 1, zeros[0..length], "");
        try std.testing.expectEqual(length, r.err.invalid_mic_length.length);
    }
    const max_message = zeros[0..255];
    const mic = Mic.dataUplink(&nwk_s_key, sample_dev_addr, 1, max_message).ok;
    try std.testing.expect(Mic.verifyUplink(&nwk_s_key, sample_dev_addr, 1, &mic, max_message).isOk());
    const oversized = zeros[0..256];
    try std.testing.expectEqual(@as(usize, 256), Mic.dataUplink(&nwk_s_key, sample_dev_addr, 1, oversized).err.message_too_long.length);
    try std.testing.expectEqual(@as(usize, 256), Mic.verifyUplink(&nwk_s_key, sample_dev_addr, 1, zeros[0..4], oversized).err.message_too_long.length);
}
