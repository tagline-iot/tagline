//! LoRaWAN 1.0.4 join cryptography (TS001-1.0.4 sections 6.2.5 and 6.2.6).

const std = @import("std");
const Aes128 = std.crypto.core.aes.Aes128;
const Result = @import("../../result.zig").Result;
const Key = @import("key.zig");
const cmac = @import("cmac.zig");

pub const Error = union(enum) {
    invalid_request_length: struct { length: usize },
    invalid_accept_length: struct { length: usize },
    invalid_join_nonce: i64,
    invalid_net_id: i64,
    invalid_dev_nonce: i64,
};

pub const SessionKeys = struct { nwk_s_key: Key, app_s_key: Key };

/// A Join-Accept PHYPayload: 17 bytes, or 33 with a CFList.
pub const AcceptPhy = struct {
    buffer: [33]u8,
    len: u8,

    pub fn bytes(self: *const AcceptPhy) []const u8 {
        return self.buffer[0..self.len];
    }
};

/// Returns the first four CMAC bytes over the original 19 wire bytes
/// [MHDR | JoinEUI | DevEUI | DevNonce]. The caller validates frame structure.
pub fn requestMic(app_key: *const Key, message: []const u8) Result([4]u8, Error) {
    if (message.len != 19) return .{ .err = .{ .invalid_request_length = .{ .length = message.len } } };
    return .{ .ok = cmac.mic(app_key, message) };
}

const accept_mhdr: u8 = 0x20;

/// Returns the first four CMAC bytes over [0x20 | body]. Pass the 12-byte
/// plaintext body [JoinNonce | NetID | DevAddr | DLSettings | RXDelay] in
/// wire order, followed by the optional 16-byte CFList.
pub fn acceptMic(app_key: *const Key, body: []const u8) Result([4]u8, Error) {
    if (body.len != 12 and body.len != 28) return .{ .err = .{ .invalid_accept_length = .{ .length = body.len } } };
    var message: [29]u8 = undefined;
    message[0] = accept_mhdr;
    @memcpy(message[1..][0..body.len], body);
    return .{ .ok = cmac.mic(app_key, message[0 .. body.len + 1]) };
}

/// Takes the same plaintext body as `acceptMic`. Computes and appends the
/// MIC, then applies AES-128 ECB decryption to [body | MIC] to produce the
/// over-the-air ciphertext. Returns the full PHYPayload with the clear [0x20]
/// MHDR prepended. The end device applies AES-128 ECB encryption to the
/// ciphertext to recover the body and MIC.
pub fn encryptAccept(app_key: *const Key, body: []const u8) Result(AcceptPhy, Error) {
    const mic = switch (acceptMic(app_key, body)) {
        .ok => |m| m,
        .err => |e| return .{ .err = e },
    };
    var phy: AcceptPhy = .{ .buffer = undefined, .len = @intCast(body.len + 5) };
    phy.buffer[0] = accept_mhdr;
    const plain = phy.buffer[1..phy.len];
    @memcpy(plain[0..body.len], body);
    @memcpy(plain[body.len..][0..4], &mic);
    const aes = Aes128.initDec(app_key.unsafeBytes().*);
    var offset: usize = 0;
    while (offset < plain.len) : (offset += 16) {
        const block = plain[offset..][0..16];
        aes.decrypt(block, block);
    }
    return .{ .ok = phy };
}

/// Derives the 1.0.x NwkSKey and AppSKey. `join_nonce` and `net_id` must be
/// unsigned 24-bit values and `dev_nonce` an unsigned 16-bit value. All three
/// are encoded little-endian in the derivation block.
pub fn deriveSessionKeys(app_key: *const Key, join_nonce: i64, net_id: i64, dev_nonce: i64) Result(SessionKeys, Error) {
    if (join_nonce < 0 or join_nonce > 0xffffff) return .{ .err = .{ .invalid_join_nonce = join_nonce } };
    if (net_id < 0 or net_id > 0xffffff) return .{ .err = .{ .invalid_net_id = net_id } };
    if (dev_nonce < 0 or dev_nonce > 0xffff) return .{ .err = .{ .invalid_dev_nonce = dev_nonce } };
    const aes = Aes128.initEnc(app_key.unsafeBytes().*);
    var block: [16]u8 = @splat(0);
    std.mem.writeInt(u24, block[1..4], @intCast(join_nonce), .little);
    std.mem.writeInt(u24, block[4..7], @intCast(net_id), .little);
    std.mem.writeInt(u16, block[7..9], @intCast(dev_nonce), .little);
    defer std.crypto.secureZero(u8, &block);
    var keys: SessionKeys = undefined;
    block[0] = 0x01;
    aes.encrypt(&keys.nwk_s_key.bytes, &block);
    block[0] = 0x02;
    aes.encrypt(&keys.app_s_key.bytes, &block);
    return .{ .ok = keys };
}

// PORT STATUS
// source: lib/lorawan_crypto/join.ml (+ .mli)
// todos: 0    confidence: high
// note: OCaml `int` params kept as i64 so out-of-range values are reported, as in the OCaml
