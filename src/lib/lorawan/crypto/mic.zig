//! LoRaWAN 1.0.4 data-frame MIC (TS001-1.0.4 section 4.4).

const std = @import("std");
const Result = @import("../../result.zig").Result;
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
