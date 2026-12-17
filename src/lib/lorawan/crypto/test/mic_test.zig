//! Port of test/lorawan_crypto/mic_test.ml.

const std = @import("std");
const crypto = @import("../../crypto.zig");
const Key = crypto.Key;
const Mic = crypto.Mic;

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

fn key(comptime text: []const u8) Key {
    return Key.ofString(&hex(text)).ok;
}

const dev_addr: u32 = 0x01020304;

const Compute = fn (*const Key, u32, u32, []const u8) @import("../../../result.zig").Result([4]u8, Mic.Error);
const Verify = fn (*const Key, u32, u32, []const u8, []const u8) @import("../../../result.zig").Result(void, Mic.Error);

fn checkVector(compute: Compute, verify: Verify, nwk_s_key: Key, fcnt: u32, message: []const u8, expected: []const u8) !void {
    try std.testing.expectEqualSlices(u8, expected, &compute(&nwk_s_key, dev_addr, fcnt, message).ok);
    try std.testing.expect(verify(&nwk_s_key, dev_addr, fcnt, expected, message).isOk());
}

test "test_vectors" {
    // Pigeon test_main.c, test_data_mic_10x, ChirpStack cross-implementation KATs.
    try checkVector(Mic.dataUplink, Mic.verifyUplink, key("02020202020202020202020202020202"), 1, &hex("400403020180010001a694642615"), &hex("d6c3b582"));
    try checkVector(Mic.dataUplink, Mic.verifyUplink, key("01010101010101010101010101010101"), 0, &hex("4004030201030000020305016a3798f5"), &hex("b64dc039"));
    // TS001 section 4.4, OpenSSL AES-128-CMAC over
    // 49000000000104030201010023f1000e | 600403020180010001a694642615.
    try checkVector(Mic.dataDownlink, Mic.verifyDownlink, key("02020202020202020202020202020202"), 0xf1230001, &hex("600403020180010001a694642615"), &hex("2f15fbe5"));
}

fn flipBit(comptime n: usize, bytes: [n]u8, bit: usize) [n]u8 {
    var modified = bytes;
    modified[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
    return modified;
}

fn expectMismatch(result: @import("../../../result.zig").Result(void, Mic.Error)) !void {
    try std.testing.expect(result == .err and result.err == .mic_mismatch);
}

test "test_mutations" {
    const nwk_s_key = key("02020202020202020202020202020202");
    const fcnt: u32 = 1;
    const message = hex("400403020180010001a694642615");
    const mic = hex("d6c3b582");
    for (0..8 * message.len) |bit| {
        try expectMismatch(Mic.verifyUplink(&nwk_s_key, dev_addr, fcnt, &mic, &flipBit(message.len, message, bit)));
    }
    for (0..32) |bit| {
        const mask = @as(u32, 1) << @intCast(bit);
        try expectMismatch(Mic.verifyUplink(&nwk_s_key, dev_addr, fcnt ^ mask, &mic, &message));
        try expectMismatch(Mic.verifyUplink(&nwk_s_key, dev_addr ^ mask, fcnt, &mic, &message));
        try expectMismatch(Mic.verifyUplink(&nwk_s_key, dev_addr, fcnt, &flipBit(4, mic, bit), &message));
    }
    try expectMismatch(Mic.verifyDownlink(&nwk_s_key, dev_addr, fcnt, &mic, &message));
}

test "test_lengths" {
    const nwk_s_key = key("02020202020202020202020202020202");
    const zeros: [256]u8 = @splat(0);
    for ([_]usize{ 0, 3, 5 }) |length| {
        const r = Mic.verifyUplink(&nwk_s_key, dev_addr, 1, zeros[0..length], "");
        try std.testing.expectEqual(length, r.err.invalid_mic_length.length);
    }
    const max_message = zeros[0..255];
    const mic = Mic.dataUplink(&nwk_s_key, dev_addr, 1, max_message).ok;
    try std.testing.expect(Mic.verifyUplink(&nwk_s_key, dev_addr, 1, &mic, max_message).isOk());
    const oversized = zeros[0..256];
    try std.testing.expectEqual(@as(usize, 256), Mic.dataUplink(&nwk_s_key, dev_addr, 1, oversized).err.message_too_long.length);
    try std.testing.expectEqual(@as(usize, 256), Mic.verifyUplink(&nwk_s_key, dev_addr, 1, zeros[0..4], oversized).err.message_too_long.length);
}
