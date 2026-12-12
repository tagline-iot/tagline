const std = @import("std");
const binary = @import("../binary.zig");
const eui = @import("../eui.zig");
const frame = @import("../frame.zig");
const join = @import("../join.zig");
const crypto = @import("../crypto.zig");

test "binary widths, bitfields, and capacity errors are explicit" {
    var bytes: [10]u8 = undefined;
    try binary.putU8(bytes[0..], 0xaa);
    try binary.putU16le(bytes[1..], 0x1234);
    try binary.putU24le(bytes[3..], 0x563412);
    try binary.putU32le(bytes[6..], 0xdec0ffee);
    try std.testing.expectEqual(@as(u8, 0xaa), try binary.readU8(&bytes, 0));
    try std.testing.expectEqual(@as(u16, 0x1234), try binary.u16le(&bytes, 1));
    try std.testing.expectEqual(@as(u24, 0x563412), try binary.u24le(&bytes, 3));
    try std.testing.expectEqual(@as(u32, 0xdec0ffee), try binary.u32le(&bytes, 6));
    try std.testing.expectError(error.Truncated, binary.u32le(&bytes, 7));
    try std.testing.expectError(error.Truncated, binary.putU24le(bytes[0..2], 1));

    const fctrl = binary.FCtrl{ .adr = true, .ack = true, .fopts_len = 9, .fpending = true };
    try std.testing.expectEqual(fctrl, binary.parseFctrl(binary.encodeFctrl(fctrl, true), true));
    try std.testing.expectEqual(@as(u8, 0x65), binary.encodeMhdr(3, 1, 1));
    try std.testing.expectError(error.InvalidValue, binary.extractBits(0, 7, 2));
}

test "EUI and DevAddr conversion is reversed, lowercase, and fail-closed" {
    var wire: [8]u8 = undefined;
    try eui.hexToWire(&wire, "0123456789abcdef");
    try std.testing.expectEqualSlices(u8, &wire, &[_]u8{ 0xef, 0xcd, 0xab, 0x89, 0x67, 0x45, 0x23, 0x01 });
    var text: [16]u8 = undefined;
    try eui.wireToHex(&text, &wire);
    try std.testing.expectEqualStrings("0123456789abcdef", &text);
    try std.testing.expectError(error.InvalidHex, eui.hexToWire(&wire, "0123456789abcdeg"));
    try std.testing.expectError(error.InvalidLength, eui.hexToWire(wire[0..4], "0102"));
    try std.testing.expect(eui.isValidEui(&wire));
    try std.testing.expect(eui.isValidDevAddr(wire[0..4]));
}

test "data frame build and parse preserve absent versus present FPort" {
    var out: [64]u8 = @splat(0xcc);
    const mic = [_]u8{ 1, 2, 3, 4 };
    const n = try frame.buildDataPayload(&out, .{
        .mtype_id = 2,
        .dev_addr = 0x26011bda,
        .fcnt16 = 0x1234,
        .fopts = "abc",
        .fport = 1,
        .frm_payload = "hello",
        .adr = true,
        .ack = true,
    }, &mic);
    const parsed = try frame.parsePhyPayload(out[0..n]);
    try std.testing.expectEqual(frame.MType.unconfirmed_data_up, parsed.mtype);
    try std.testing.expectEqual(@as(u32, 0x26011bda), parsed.dev_addr.?);
    try std.testing.expectEqualStrings("abc", parsed.fopts);
    try std.testing.expectEqual(@as(u8, 1), parsed.fport.?);
    try std.testing.expectEqualStrings("hello", parsed.frm_payload);
    try std.testing.expectEqualSlices(u8, &mic, parsed.mic);

    const no_port = try frame.buildDataPayload(&out, .{ .mtype_id = 2, .dev_addr = 1, .fopts = "x" }, &mic);
    const no_port_parsed = try frame.parsePhyPayload(out[0..no_port]);
    try std.testing.expect(no_port_parsed.fport == null);
    try std.testing.expectEqualStrings("x", no_port_parsed.fopts);

    var unchanged: [32]u8 = @splat(0xa5);
    try std.testing.expectError(error.Fport0WithFopts, frame.buildDataPayload(&unchanged, .{ .mtype_id = 2, .dev_addr = 1, .fopts = "x", .fport = 0 }, null));
    try std.testing.expectEqualSlices(u8, &@as([32]u8, @splat(0xa5)), &unchanged);
    try std.testing.expectError(error.TruncatedFopts, frame.parsePhyPayload(&[_]u8{ 0x40, 1, 2, 3, 4, 0x0f, 0, 0, 1, 2, 3, 4 }));
    try std.testing.expectError(error.UnsupportedMajorVersion, frame.parsePhyPayload(&[_]u8{ 0x41, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }));
}

test "join codecs round-trip request, accept, and CFList" {
    var request: [23]u8 = undefined;
    const mic = [_]u8{ 0xde, 0xad, 0xbe, 0xef };
    const n = try join.buildJoinRequest(&request, "0102030405060708", "1020304050607080", 0x1234, &mic);
    try std.testing.expectEqual(@as(usize, 23), n);
    const parsed = try join.parseJoinRequest(&request);
    try std.testing.expectEqual(@as(u16, 0x1234), parsed.dev_nonce);
    try std.testing.expectEqualSlices(u8, &mic, parsed.mic);
    try std.testing.expectError(error.InvalidJoinRequestLength, join.parseJoinRequest(request[0..22]));

    var body: [28]u8 = undefined;
    const cflist = [_]u8{ 0x10, 0x27, 0x00, 0x20, 0x4e, 0x00, 0x30, 0x75, 0x00, 0x40, 0x9c, 0x00, 0x50, 0xc3, 0x00, 0 };
    const body_len = try join.buildJoinAcceptBody(&body, .{ .join_nonce = 0x010203, .net_id = 0x040506, .dev_addr = 0x26011bda, .rx1_dr_offset = 3, .rx2_dr = 5, .opt_neg = true, .rx_delay = 7, .cflist = cflist });
    const accept = try join.parseJoinAcceptBody(body[0..body_len]);
    try std.testing.expectEqual(@as(u24, 0x010203), accept.join_nonce);
    try std.testing.expectEqual(@as(u32, 0x26011bda), accept.dev_addr);
    try std.testing.expect(accept.opt_neg);
    try std.testing.expectEqual(@as(u32, 1_000_000), accept.cflist.?.frequencies_hz[0]);
    try std.testing.expectError(error.UnknownCflistType, join.parseCflist(&(@as([15]u8, @splat(0)) ++ [_]u8{2})));
}

test "crypto known answers, round trips, and failed verification do not publish output" {
    const key = [_]u8{ 0x2b, 0x7e, 0x15, 0x16, 0x28, 0xae, 0xd2, 0xa6, 0xab, 0xf7, 0x15, 0x88, 0x09, 0xcf, 0x4f, 0x3c };
    var nwk: [16]u8 = undefined;
    var app: [16]u8 = undefined;
    try crypto.deriveSessionKeys10x(&nwk, &app, &key, &[_]u8{ 1, 2, 3 }, &[_]u8{ 0x11, 0x22, 0x33 }, &[_]u8{ 0x44, 0x55 });
    try std.testing.expectEqualSlices(u8, &nwk, &[_]u8{ 0x5c, 0x36, 0x7d, 0x67, 0xeb, 0xf8, 0xe2, 0x61, 0xe8, 0x69, 0xe8, 0xa8, 0x5c, 0x21, 0x45, 0x9f });
    try std.testing.expectEqualSlices(u8, &app, &[_]u8{ 0x56, 0x98, 0x58, 0x2a, 0xf4, 0xbc, 0xc0, 0x3d, 0x82, 0x0f, 0x2f, 0x13, 0x46, 0xdc, 0x63, 0x54 });
    var cmac: [16]u8 = undefined;
    try crypto.aes128Cmac(&cmac, &key, "");
    try std.testing.expectEqualSlices(u8, &cmac, &[_]u8{ 0xbb, 0x1d, 0x69, 0x29, 0xe9, 0x59, 0x37, 0x28, 0x7f, 0xa3, 0x7d, 0x12, 0x9b, 0x75, 0x67, 0x46 });

    const plain = "payload with two blocks";
    var encrypted: [plain.len]u8 = undefined;
    var decrypted: [plain.len]u8 = undefined;
    try crypto.cryptFrmPayload(&encrypted, &nwk, .up, 0x26011bda, 0x10203040, plain);
    try crypto.cryptFrmPayload(&decrypted, &nwk, .up, 0x26011bda, 0x10203040, &encrypted);
    try std.testing.expectEqualStrings(plain, &decrypted);
    var mic: [4]u8 = undefined;
    try crypto.dataMic10x(&mic, &nwk, .up, 0x26011bda, 0x10203040, plain);
    try std.testing.expect(try crypto.verifyDataMic10x(&nwk, .up, 0x26011bda, 0x10203040, plain, &mic));
    var bad = mic;
    bad[0] ^= 1;
    try std.testing.expect(!(try crypto.verifyDataMic10x(&nwk, .up, 0x26011bda, 0x10203040, plain, &bad)));
    bad = mic;
    bad[3] ^= 1;
    try std.testing.expect(!(try crypto.verifyDataMic10x(&nwk, .up, 0x26011bda, 0x10203040, plain, &bad)));

    var sealed: [33]u8 = undefined;
    const body: [28]u8 = @splat(0);
    const sealed_len = try crypto.sealJoinAccept10x(&sealed, &key, &body);
    var opened: [28]u8 = @splat(0xa5);
    try std.testing.expectEqual(@as(usize, 28), try crypto.openJoinAccept10x(&opened, &key, sealed[0..sealed_len]));
    try std.testing.expectEqualSlices(u8, &body, &opened);
    sealed[sealed_len - 1] ^= 1;
    const before = opened;
    try std.testing.expectError(error.BadMic, crypto.openJoinAccept10x(&opened, &key, sealed[0..sealed_len]));
    try std.testing.expectEqualSlices(u8, &before, &opened);
    try std.testing.expectError(error.InvalidKeyLength, crypto.aes128Cmac(&cmac, "short", ""));
    var too_small: [2]u8 = @splat(0);
    try std.testing.expectError(error.InvalidOutput, crypto.cryptFrmPayload(&too_small, &nwk, .up, 1, 1, "123"));
}

fn expectCmacVector(key: []const u8, message: []const u8, expected: [16]u8) !void {
    var actual: [16]u8 = undefined;
    try crypto.aes128Cmac(&actual, key, message);
    try std.testing.expectEqualSlices(u8, &expected, &actual);
}

test "RFC 4493 all published CMAC vectors" {
    const key = [_]u8{ 0x2b, 0x7e, 0x15, 0x16, 0x28, 0xae, 0xd2, 0xa6, 0xab, 0xf7, 0x15, 0x88, 0x09, 0xcf, 0x4f, 0x3c };
    try expectCmacVector(&key, "", .{ 0xbb, 0x1d, 0x69, 0x29, 0xe9, 0x59, 0x37, 0x28, 0x7f, 0xa3, 0x7d, 0x12, 0x9b, 0x75, 0x67, 0x46 });
    try expectCmacVector(&key, "\x6b\xc1\xbe\xe2\x2e\x40\x9f\x96\xe9\x3d\x7e\x11\x73\x93\x17\x2a", .{ 0x07, 0x0a, 0x16, 0xb4, 0x6b, 0x4d, 0x41, 0x44, 0xf7, 0x9b, 0xdd, 0x9d, 0xd0, 0x4a, 0x28, 0x7c });
    try expectCmacVector(&key, "\x6b\xc1\xbe\xe2\x2e\x40\x9f\x96\xe9\x3d\x7e\x11\x73\x93\x17\x2a\xae\x2d\x8a\x57\x1e\x03\xac\x9c\x9e\xb7\x6f\xac\x45\xaf\x8e\x51\x30\xc8\x1c\x46\xa3\x5c\xe4\x11", .{ 0xdf, 0xa6, 0x67, 0x47, 0xde, 0x9a, 0xe6, 0x30, 0x30, 0xca, 0x32, 0x61, 0x14, 0x97, 0xc8, 0x27 });
    try expectCmacVector(&key, "\x6b\xc1\xbe\xe2\x2e\x40\x9f\x96\xe9\x3d\x7e\x11\x73\x93\x17\x2a\xae\x2d\x8a\x57\x1e\x03\xac\x9c\x9e\xb7\x6f\xac\x45\xaf\x8e\x51\x30\xc8\x1c\x46\xa3\x5c\xe4\x11\xe5\xfb\xc1\x19\x1a\x0a\x52\xef\xf6\x9f\x24\x45\xdf\x4f\x9b\x17\xad\x2b\x41\x7b\xe6\x6c\x37\x10", .{ 0x51, 0xf0, 0xbe, 0xbf, 0x7e, 0x3b, 0x9d, 0x92, 0xfc, 0x49, 0x74, 0x17, 0x79, 0x36, 0x3c, 0xfe });
}

test "codec and crypto failures preserve caller output" {
    var request: [23]u8 = @splat(0xa5);
    try std.testing.expectError(error.InvalidJoinEui, join.buildJoinRequest(&request, "not-hex", "0102030405060708", 1, null));
    try std.testing.expectEqualSlices(u8, &@as([23]u8, @splat(0xa5)), &request);

    var mac: [16]u8 = @splat(0xa5);
    try std.testing.expectError(error.InvalidKeyLength, crypto.aes128Cmac(&mac, "short", "message"));
    try std.testing.expectEqualSlices(u8, &@as([16]u8, @splat(0xa5)), &mac);

    var opened: [12]u8 = @splat(0xa5);
    try std.testing.expectError(error.InvalidKeyLength, crypto.openJoinAccept10x(&opened, "short", &@as([17]u8, @splat(0))));
    try std.testing.expectEqualSlices(u8, &@as([12]u8, @splat(0xa5)), &opened);

    try std.testing.expectError(error.InvalidMtype, frame.buildDataPayload(&request, .{ .mtype_id = 7, .dev_addr = 1 }, null));
    try std.testing.expectEqualSlices(u8, &@as([23]u8, @splat(0xa5)), &request);
}
