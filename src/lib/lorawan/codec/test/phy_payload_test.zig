//! Port of test/lorawan_codec/phy_payload_test.ml.

const std = @import("std");
const equal = @import("../../../compat/equal.zig").eql;
const P = @import("../../codec.zig").PhyPayload;

fn hex(comptime literal: []const u8) *const [hexLen(literal)]u8 {
    const out = comptime blk: {
        var digits: [literal.len]u8 = undefined;
        var n: usize = 0;
        for (literal) |c| if (c != ' ') {
            digits[n] = c;
            n += 1;
        };
        var bytes: [n / 2]u8 = undefined;
        _ = std.fmt.hexToBytes(&bytes, digits[0..n]) catch unreachable;
        break :blk bytes;
    };
    return &out;
}

fn hexLen(comptime literal: []const u8) usize {
    var n: usize = 0;
    for (literal) |c| if (c != ' ') {
        n += 1;
    };
    return n / 2;
}

const mic = hex("DE AD BE EF");
const join_eui: u64 = 0x0102030405060708;
const dev_eui: u64 = 0x8899aabbccddeeff;
const dev_addr: u32 = 0x89abcdef;

const up: P.UplinkFlags = .{ .adr = true, .adr_ack_req = true, .ack = false, .class_b = true };
const down: P.DownlinkFlags = .{ .adr = false, .ack = true, .f_pending = true };

fn buildData(comptime Flags: type, flags: Flags, fopts: []const u8, fport: ?i64, frm_payload: []const u8) @import("../../../result.zig").Result(P.Data(Flags), P.Error) {
    return P.data(Flags, flags, dev_addr, 0xabcd, fopts, fport, frm_payload);
}

const join: P.Payload = .{ .join_request = .{ .join_eui = join_eui, .dev_eui = dev_eui, .dev_nonce = 0x1234 } };
const rejoin_net: P.RejoinNet = .{ .net_id = 0x123456, .dev_eui = dev_eui, .rj_count0 = 0xfedc };
const rejoin_join: P.RejoinJoin = .{ .join_eui = join_eui, .dev_eui = dev_eui, .rj_count1 = 0x1234 };

const Vector = struct { label: []const u8, mtype: i64, built: @import("../../../result.zig").Result(P.PhyPayload, P.Error), raw: []const u8 };

const ciphertext = "abcdefghijklmnop";

fn vectors() [11]Vector {
    const up_data = buildData(P.UplinkFlags, up, hex("02 03"), 1, hex("AB CD")).ok;
    const down_data = buildData(P.DownlinkFlags, down, hex("06"), null, "").ok;
    const empty = buildData(P.UplinkFlags, up, "", null, "").ok;
    const port_zero = buildData(P.DownlinkFlags, down, "", 0, hex("AB")).ok;
    // Golden wire bytes assembled from LoRa Alliance TS001-1.0.4 section 2,
    // tables 3–8 and 53–54. Ciphertext and MIC octets are arbitrary fixtures.
    return .{
        .{ .label = "JoinRequest", .mtype = 0, .built = P.make(mic, join), .raw = hex("00 0807060504030201 FFEEDDCCBBAA9988 3412 DEADBEEF") },
        .{ .label = "short JoinAccept", .mtype = 1, .built = P.make(null, .{ .join_accept = ciphertext }), .raw = "\x20" ++ ciphertext },
        .{ .label = "long JoinAccept", .mtype = 1, .built = P.make(null, .{ .join_accept = ciphertext ++ ciphertext }), .raw = "\x20" ++ ciphertext ++ ciphertext },
        .{ .label = "unconfirmed uplink", .mtype = 2, .built = P.make(mic, .{ .unconfirmed_data_up = up_data }), .raw = hex("40 EFCDAB89 D2 CDAB 0203 01 ABCD DEADBEEF") },
        .{ .label = "unconfirmed downlink", .mtype = 3, .built = P.make(mic, .{ .unconfirmed_data_down = down_data }), .raw = hex("60 EFCDAB89 31 CDAB 06 DEADBEEF") },
        .{ .label = "confirmed uplink", .mtype = 4, .built = P.make(mic, .{ .confirmed_data_up = empty }), .raw = hex("80 EFCDAB89 D0 CDAB DEADBEEF") },
        .{ .label = "confirmed downlink", .mtype = 5, .built = P.make(mic, .{ .confirmed_data_down = port_zero }), .raw = hex("A0 EFCDAB89 30 CDAB 00 AB DEADBEEF") },
        // LoRa Alliance LoRaWAN 1.1 section 4.2.1 and figures 46–47.
        .{ .label = "RejoinRequest type 0", .mtype = 6, .built = P.make(mic, .{ .rejoin_request = .{ .type0 = rejoin_net } }), .raw = hex("C0 00 563412 FFEEDDCCBBAA9988 DCFE DEADBEEF") },
        .{ .label = "RejoinRequest type 1", .mtype = 6, .built = P.make(mic, .{ .rejoin_request = .{ .type1 = rejoin_join } }), .raw = hex("C0 01 0807060504030201 FFEEDDCCBBAA9988 3412 DEADBEEF") },
        .{ .label = "RejoinRequest type 2", .mtype = 6, .built = P.make(mic, .{ .rejoin_request = .{ .type2 = rejoin_net } }), .raw = hex("C0 02 563412 FFEEDDCCBBAA9988 DCFE DEADBEEF") },
        // Proprietary envelope follows TS001-1.0.4 section 4, table 1 and
        // section 4.2.1. The body is uninterpreted fixture data.
        .{ .label = "Proprietary", .mtype = 7, .built = P.make(mic, .{ .proprietary = hex("11 22") }), .raw = hex("E0 1122 DEADBEEF") },
    };
}

fn checkPrefix(label: []const u8, kind: P.MType, raw: []const u8, length: usize) !void {
    const prefix = raw[0..length];
    // A prefix can still have a valid wire shape when the frame carries no
    // outer length that distinguishes it.
    const valid_prefix =
        if (std.mem.eql(u8, label, "long JoinAccept")) length == 17 else if (std.mem.eql(u8, label, "unconfirmed uplink")) length >= 14 else if (std.mem.eql(u8, label, "confirmed downlink")) length >= 12 else if (std.mem.eql(u8, label, "Proprietary")) length >= 5 else false;
    switch (P.decode(null, prefix)) {
        .ok => |packet| {
            try std.testing.expect(valid_prefix);
            try std.testing.expectEqual(kind, packet.mhdr.mtype);
            var out: [P.max_phy_payload_bytes]u8 = undefined;
            try std.testing.expectEqualSlices(u8, prefix, P.encode(packet, &out));
        },
        .err => |e| switch (e) {
            .truncated => |t| try std.testing.expect(!valid_prefix and t.available == length and t.needed > t.available),
            .invalid_length => |available| {
                try std.testing.expectEqualStrings("long JoinAccept", label);
                try std.testing.expect(available == length and length > 17);
            },
            else => return error.UnexpectedPrefixError,
        },
    }
}

test "test_vectors" {
    for (vectors()) |v| {
        errdefer std.debug.print("vector: {s}\n", .{v.label});
        const expected = v.built.ok;
        const actual = P.decode(null, v.raw).ok;
        const kind = P.mtypeOfInt(v.mtype).ok;
        try std.testing.expect(equal(actual.mhdr, P.Mhdr{ .mtype = kind, .major = .r1 }));
        try std.testing.expect(equal(actual, expected));
        var out: [P.max_phy_payload_bytes]u8 = undefined;
        try std.testing.expectEqualSlices(u8, v.raw, P.encode(expected, &out));
        for (0..v.raw.len) |length| {
            errdefer std.debug.print("prefix length {d}\n", .{length});
            try checkPrefix(v.label, kind, v.raw, length);
        }
    }
    const joined = P.decode(null, hex("00 0807060504030201 FFEEDDCCBBAA9988 3412 DEADBEEF")).ok;
    var text: [16]u8 = undefined;
    try std.testing.expectEqualStrings("0102030405060708", try std.fmt.bufPrint(&text, "{x:0>16}", .{joined.payload.join_request.join_eui}));
    try std.testing.expectEqualStrings("8899aabbccddeeff", try std.fmt.bufPrint(&text, "{x:0>16}", .{joined.payload.join_request.dev_eui}));
    const packet = P.decode(null, hex("80 EFCDAB89 D0 CDAB DEADBEEF")).ok;
    try std.testing.expectEqualStrings("89abcdef", try std.fmt.bufPrint(&text, "{x:0>8}", .{packet.payload.confirmed_data_up.fhdr.dev_addr}));
}

fn isMalformed(result: anytype) bool {
    return result == .err and result.err == .malformed;
}

fn expectErr(expected: P.Error, result: @import("../../../result.zig").Result(P.PhyPayload, P.Error)) !void {
    try std.testing.expect(result == .err);
    try std.testing.expect(equal(expected, result.err));
}

test "test_validation" {
    var join_buf: [P.max_phy_payload_bytes]u8 = undefined;
    const join_wire = P.encode(P.make(mic, join).ok, &join_buf);
    var scratch: [64]u8 = undefined;
    @memcpy(scratch[0..23], join_wire);
    scratch[23] = 'x';
    try expectErr(.{ .invalid_length = 24 }, P.decode(null, scratch[0..24]));
    try expectErr(.{ .invalid_length = 18 }, P.decode(null, "\x20" ++ rep(17)));
    try expectErr(.{ .invalid_length = 20 }, P.decode(null, hex("C0 02 563412 FFEEDDCCBBAA9988 DCFE DEADBEEF 00")));
    try std.testing.expect(isMalformed(P.decode(null, hex("C0 03"))));
    try expectErr(.{ .truncated = .{ .needed = 27, .available = 12 } }, P.decode(null, hex("40 EFCDAB89 DF CDAB DEADBEEF")));
    try std.testing.expect(isMalformed(P.decode(null, hex("40 EFCDAB89 D1 CDAB 02 00 11 DEADBEEF"))));
    for (1..4) |version| {
        const raw = [1]u8{@intCast(version)};
        try expectErr(.{ .unsupported_major = @intCast(version) }, P.decode(null, &raw));
    }
    const bad_mtype = P.mtypeOfInt(8);
    try std.testing.expectEqual(@as(i64, 8), bad_mtype.err.invalid_mtype);
    const zeros: [256]u8 = @splat(0);
    try expectErr(.{ .too_large = .{ .length = 256, .max = 255 } }, P.decode(null, &zeros));
    try expectErr(.{ .too_large = .{ .length = 23, .max = 22 } }, P.decode(22, join_wire));
    try std.testing.expect(equal(P.decode(23, join_wire), P.make(mic, join)));
    try std.testing.expect(isMalformed(buildData(P.UplinkFlags, up, "", null, "x")));
    try std.testing.expect(isMalformed(buildData(P.UplinkFlags, up, rep(16), null, "")));
    try std.testing.expect(isMalformed(buildData(P.UplinkFlags, up, "x", 0, "")));
    try std.testing.expect(isMalformed(buildData(P.UplinkFlags, up, "", 256, "")));
    try std.testing.expect(isMalformed(P.data(P.DownlinkFlags, down, dev_addr, 65536, "", null, "")));
    try std.testing.expect(isMalformed(P.make("abc", join)));
    try std.testing.expect(isMalformed(P.make(null, join)));
    try std.testing.expect(isMalformed(P.make(mic, .{ .join_accept = rep(16) })));
    const max_data = buildData(P.UplinkFlags, up, rep(15), 255, rep(227)).ok;
    try std.testing.expectEqual(@as(u4, 15), max_data.fhdr.fctrl.fopts_len);
    const max_packet = P.make(mic, .{ .confirmed_data_up = max_data }).ok;
    var wire_buf: [P.max_phy_payload_bytes]u8 = undefined;
    const wire = P.encode(max_packet, &wire_buf);
    try std.testing.expectEqual(@as(usize, 255), wire.len);
    try std.testing.expect(equal(P.decode(null, wire).ok, max_packet));
    const with_rfu = hex("7C EFCDAB89 71 CDAB 06 DEADBEEF");
    const canonical = hex("60 EFCDAB89 31 CDAB 06 DEADBEEF");
    try std.testing.expect(equal(P.decode(null, with_rfu), P.decode(null, canonical)));
    var rfu_buf: [P.max_phy_payload_bytes]u8 = undefined;
    try std.testing.expectEqualSlices(u8, canonical, P.encode(P.decode(null, with_rfu).ok, &rfu_buf));
}

test "test_random" {
    // Property kept, generator differs from OCaml's Random (semantic-gotchas.md).
    const seed = 0x10410;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var raw: [300]u8 = undefined;
    var out: [P.max_phy_payload_bytes]u8 = undefined;
    for (0..25_000) |trial| {
        const length = rng.uintLessThan(usize, 300);
        rng.bytes(raw[0..length]);
        switch (P.decode(null, raw[0..length])) {
            .err => {},
            .ok => |packet| {
                errdefer std.debug.print("seed {x}, trial {d}, length {d}\n", .{ seed, trial, length });
                const wire = P.encode(packet, &out);
                try std.testing.expect(equal(P.decode(null, wire), .{ .ok = packet }));
            },
        }
    }
}

fn rep(comptime n: usize) *const [n]u8 {
    const bytes: [n]u8 = comptime @splat('x');
    return &bytes;
}
