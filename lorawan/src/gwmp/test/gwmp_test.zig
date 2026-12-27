//! Port of test/lorawan/gwmp_test.ml.

const std = @import("std");
const testing = std.testing;
const G = @import("../gwmp.zig");
const Packet = G.Packet;
const GatewayEui = G.GatewayEui;

const eui_raw = "\xaa\x55\x5a\x00\x00\x00\x01\x01";
const eui = GatewayEui{ .bytes = eui_raw.* };
const rxpk = "{\"rxpk\":[{\"tmst\":1,\"data\":\"QAE=\"}]}";
const txpk = "{\"txpk\":{\"imme\":true,\"data\":\"YA==\"}}";

const all_packets = [_]Packet{
    .{ .push_data = .{ .token = 0xBEEF, .gateway = eui, .json = rxpk } },
    .{ .push_ack = .{ .token = 0xBEEF } },
    .{ .pull_data = .{ .token = 0xBEEF, .gateway = eui } },
    .{ .pull_ack = .{ .token = 0xBEEF } },
    .{ .pull_resp = .{ .token = 0xBEEF, .json = txpk } },
    .{ .tx_ack = .{ .token = 0xBEEF, .gateway = eui, .json = "{\"txpk_ack\":{}}" } },
    .{ .tx_ack = .{ .token = 0, .gateway = eui, .json = "" } },
};

fn roundTrip(p: Packet) !Packet {
    const bytes = try G.encode(testing.allocator, p);
    defer testing.allocator.free(bytes);
    const q = G.decode(bytes).ok;
    try testing.expect(q.eql(p));
    return q;
}

test "gwmp limits" {
    try testing.expectEqual(65535, G.max_datagram_bytes);
    try testing.expect(G.max_json_bytes > 0 and G.max_json_bytes + 12 <= G.max_datagram_bytes);
}

test "gwmp round trip" {
    for (all_packets) |p| {
        const q = try roundTrip(p);
        try testing.expect(q.token() == 0xBEEF or q.token() == 0);
    }
    // Token boundaries survive the big-endian encoding.
    for ([_]u16{ 0, 1, 0xFF, 0x100, 0xFFFF }) |n| try testing.expectEqual(n, (try roundTrip(.{ .pull_ack = .{ .token = n } })).token());
    // A payload exactly at the limit is accepted.
    const big: [G.max_json_bytes]u8 = @splat('x');
    _ = try roundTrip(.{ .pull_resp = .{ .token = 1, .json = &big } });
}

fn expectEncode(expected: []const u8, p: Packet) !void {
    const bytes = try G.encode(testing.allocator, p);
    defer testing.allocator.free(bytes);
    try testing.expectEqualSlices(u8, expected, bytes);
}

fn expectDecode(expected: Packet, raw: []const u8) !void {
    try testing.expect(G.decode(raw).ok.eql(expected));
}

test "gwmp vectors" {
    const push_data = "\x02\x12\x34\x00" ++ eui_raw ++ rxpk;
    const pd: Packet = .{ .push_data = .{ .token = 0x1234, .gateway = eui, .json = rxpk } };
    try expectEncode(push_data, pd);
    try expectDecode(pd, push_data);
    try expectEncode("\x02\x12\x34\x01", .{ .push_ack = .{ .token = 0x1234 } });
    try expectDecode(.{ .push_ack = .{ .token = 0x1234 } }, "\x02\x12\x34\x01");
    const pull_data = "\x02\x12\x34\x02" ++ eui_raw;
    try expectEncode(pull_data, .{ .pull_data = .{ .token = 0x1234, .gateway = eui } });
    try expectDecode(.{ .pull_data = .{ .token = 0x1234, .gateway = eui } }, pull_data);
    try expectEncode("\x02\x12\x34\x04", .{ .pull_ack = .{ .token = 0x1234 } });
    try expectDecode(.{ .pull_ack = .{ .token = 0x1234 } }, "\x02\x12\x34\x04");
    try expectEncode("\x02\x12\x34\x03" ++ txpk, .{ .pull_resp = .{ .token = 0x1234, .json = txpk } });
    try expectDecode(.{ .tx_ack = .{ .token = 0x1234, .gateway = eui, .json = "" } }, "\x02\x12\x34\x05" ++ eui_raw);
}

fn rejects(input: []const u8, expected: G.Error) !void {
    const e = G.decode(input).err;
    if (!e.eql(expected)) {
        std.debug.print("unexpected error {f}, expected {f}\n", .{ e, expected });
        return error.TestUnexpectedResult;
    }
    var buf: [128]u8 = undefined;
    try testing.expect((try std.fmt.bufPrint(&buf, "{f}", .{e})).len > 0);
}

test "gwmp rejections" {
    try rejects("", .{ .short_header = .{ .length = 0 } });
    try rejects("\x02\x12\x34", .{ .short_header = .{ .length = 3 } });
    try rejects("\x01\x12\x34\x01", .{ .unsupported_version = 1 });
    try rejects("\x03\x12\x34\x00" ++ eui_raw ++ rxpk, .{ .unsupported_version = 3 });
    try rejects("\x02\x12\x34\x06", .{ .unknown_identifier = 6 });
    try rejects("\x02\x12\x34\xff", .{ .unknown_identifier = 0xff });
    for ([_]u8{ 0x00, 0x02, 0x05 }) |id| {
        for (0..8) |n| {
            var input: [12]u8 = ("\x02\x12\x34" ++ [_]u8{0} ++ eui_raw).*;
            input[3] = id;
            try rejects(input[0 .. 4 + n], .{ .truncated_gateway_eui = .{ .length = 4 + n } });
        }
    }
    try rejects("\x02\x12\x34\x01\x00", .{ .trailing_bytes = .{ .identifier = 1, .count = 1 } });
    try rejects("\x02\x12\x34\x04abc", .{ .trailing_bytes = .{ .identifier = 4, .count = 3 } });
    try rejects("\x02\x12\x34\x02" ++ eui_raw ++ "{}", .{ .trailing_bytes = .{ .identifier = 2, .count = 2 } });
    try rejects("\x02\x12\x34\x00" ++ eui_raw, .{ .missing_payload = .{ .identifier = 0 } });
    try rejects("\x02\x12\x34\x03", .{ .missing_payload = .{ .identifier = 3 } });
    const over: [G.max_json_bytes + 1]u8 = @splat('x');
    const too_large: G.Error = .{ .payload_too_large = .{ .length = G.max_json_bytes + 1 } };
    try rejects("\x02\x12\x34\x00" ++ eui_raw ++ over, too_large);
    try rejects("\x02\x12\x34\x03" ++ over, too_large);
    try rejects("\x02\x12\x34\x05" ++ eui_raw ++ over, too_large);
    const huge = try testing.allocator.alloc(u8, 4 + G.max_datagram_bytes);
    defer testing.allocator.free(huge);
    @memset(huge, 'x');
    @memcpy(huge[0..4], "\x02\x12\x34\x03");
    try rejects(huge, .{ .datagram_too_large = .{ .length = G.max_datagram_bytes + 4 } });
}

// The codec must never fail unexpectedly: decode every short prefix and a
// deterministic pseudo-random corpus; decoded packets re-encode exactly.
test "gwmp never raises" {
    for (all_packets) |p| {
        const s = try G.encode(testing.allocator, p);
        defer testing.allocator.free(s);
        for (0..s.len + 1) |n| _ = G.decode(s[0..n]);
    }
    var prng: std.Random.DefaultPrng = .init(42);
    const r = prng.random();
    var buf: [41]u8 = undefined;
    for (0..5000) |_| {
        const n = r.uintLessThan(usize, 40);
        r.bytes(buf[0..n]);
        var s: []const u8 = buf[0..n];
        if (n > 0 and r.boolean()) {
            std.mem.copyBackwards(u8, buf[1 .. n + 1], buf[0..n]);
            buf[0] = 0x02;
            s = buf[0 .. n + 1];
        }
        switch (G.decode(s)) {
            .ok => |p| {
                const e = try G.encode(testing.allocator, p);
                defer testing.allocator.free(e);
                try testing.expectEqualSlices(u8, s, e);
            },
            .err => {},
        }
    }
}

test "gwmp eui" {
    for ([_][]const u8{ "aa555a0000000101", "AA555A0000000101", "aA555a0000000101" }) |h|
        try testing.expectEqualSlices(u8, eui_raw, &GatewayEui.ofHex(h).?.bytes);
    try testing.expectEqualStrings("aa555a0000000101", &eui.toHex());
    try testing.expectEqualStrings("0000000000000000", &GatewayEui.ofString(&@as([8]u8, @splat(0))).?.toHex());
    try testing.expectEqualStrings("ffffffffffffffff", &GatewayEui.ofString(&@as([8]u8, @splat(0xff))).?.toHex());
    try testing.expectEqualStrings("0123456789abcdef", &GatewayEui.ofHex("0123456789ABCDEF").?.toHex());
    for ([_][]const u8{ "", "aa555a000000010", "aa555a00000001011", "aa555a000000010g", "aa:55:5a:00:00:00:01:01", "0xaa555a00000001", " aa555a000000010" }) |s|
        try testing.expect(GatewayEui.ofHex(s) == null);
    try testing.expect(GatewayEui.ofString("1234567") == null);
    try testing.expect(GatewayEui.ofString("123456789") == null);
    try testing.expect(eui.eql(GatewayEui.ofHex("AA555A0000000101").?));
    try testing.expect(eui.order(GatewayEui.ofHex("ab00000000000000").?) == .lt);
    try testing.expect(G.tokenOfInt(-1) == null and G.tokenOfInt(0x10000) == null and G.tokenOfInt(0xFFFF).? == 0xFFFF);
}

// PORT STATUS
// source: test/lorawan/gwmp_test.ml
// status: complete
// divergences: the random corpus uses `std.Random.DefaultPrng` seeded 42
//   (not OCaml's `Random.State`), so the corpus differs; the property is
//   the same.
