//! Port of test/lorawan_crypto/join_test.ml.

const std = @import("std");
const Aes128 = std.crypto.core.aes.Aes128;
const crypto = @import("../../crypto.zig");
const Key = crypto.Key;
const Join = crypto.Join;

fn hex(comptime text: []const u8) [text.len / 2]u8 {
    var out: [text.len / 2]u8 = undefined;
    _ = std.fmt.hexToBytes(&out, text) catch unreachable;
    return out;
}

const app_key_bytes = hex("2b7e151628aed2a6abf7158809cf4f3c");
const app_key = Key.ofString(&app_key_bytes).ok;

// Inputs from Pigeon test_main.c (Join-Request parse fixture,
// test_join_accept_10x and test_derive_10x). Expected bytes generated
// independently with OpenSSL 3 AES-128 CMAC and unpadded AES-128 ECB,
// using the constructions in TS001-1.0.4 sections 6.2.5 and 6.2.6.
test "test_request_mic" {
    const request = hex("000807060504030201a8a7a6a5a4a3a2a16655");
    const mic = Join.requestMic(&app_key, &request).ok;
    try std.testing.expectEqualSlices(u8, &hex("5fc4c0a7"), &mic);
}

fn testAccept(body: []const u8, expected_mic: []const u8, expected_phy: []const u8) !void {
    const mic = Join.acceptMic(&app_key, body).ok;
    try std.testing.expectEqualSlices(u8, expected_mic, &mic);
    const phy = Join.encryptAccept(&app_key, body).ok;
    try std.testing.expectEqualSlices(u8, expected_phy, phy.bytes());
    // Round trip: the device ECB-encrypts the ciphertext to recover body|MIC.
    const aes = Aes128.initEnc(app_key_bytes);
    var recovered: [32]u8 = undefined;
    const ciphertext = phy.bytes()[1..];
    var offset: usize = 0;
    while (offset < ciphertext.len) : (offset += 16)
        aes.encrypt(recovered[offset..][0..16], ciphertext[offset..][0..16]);
    try std.testing.expectEqualSlices(u8, body, recovered[0..body.len]);
    try std.testing.expectEqualSlices(u8, &mic, recovered[body.len..][0..4]);
}

test "test_accept: Join-Accept without CFList" {
    try testAccept(&hex("010203abcdef040302010001"), &hex("23a3ae8c"), &hex("200ea5b90367a7731b89f53f74c0337b73"));
}

test "test_accept: Join-Accept with CFList" {
    try testAccept(
        &hex("1122334455667856341201050102030405060708090a0b0c0d0e0f10"),
        &hex("f35b9805"),
        &hex("20d0872b3702d51a7054258151cdb951768d0a0c573bb8471c4578c74b1bd9002d"),
    );
}

test "test_derivation" {
    const keys = Join.deriveSessionKeys(&app_key, 0x030201, 0xefcdab, 0x1122).ok;
    try std.testing.expectEqualSlices(u8, &hex("45f187edcfb26b36e4b56150d71a00d8"), keys.nwk_s_key.unsafeBytes());
    try std.testing.expectEqualSlices(u8, &hex("634bf851a71ee169f6aac8bf768f73c5"), keys.app_s_key.unsafeBytes());
}

test "test_invalid_inputs" {
    const zeros: [33]u8 = @splat(0);
    for (0..34) |length| {
        const body = zeros[0..length];
        if (length != 19) {
            try std.testing.expectEqual(length, Join.requestMic(&app_key, body).err.invalid_request_length.length);
        }
        if (length != 12 and length != 28) {
            try std.testing.expectEqual(length, Join.acceptMic(&app_key, body).err.invalid_accept_length.length);
            try std.testing.expectEqual(length, Join.encryptAccept(&app_key, body).err.invalid_accept_length.length);
        }
    }
    for ([_]i64{ -1, 0x1000000 }) |value| {
        try std.testing.expectEqual(value, Join.deriveSessionKeys(&app_key, value, 0, 0).err.invalid_join_nonce);
        try std.testing.expectEqual(value, Join.deriveSessionKeys(&app_key, 0, value, 0).err.invalid_net_id);
    }
    for ([_]i64{ -1, 0x10000 }) |value| {
        try std.testing.expectEqual(value, Join.deriveSessionKeys(&app_key, 0, 0, value).err.invalid_dev_nonce);
    }
    try std.testing.expect(Join.deriveSessionKeys(&app_key, 0xffffff, 0xffffff, 0xffff).isOk());
}
