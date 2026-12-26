//! Port of test/lorawan/gateway_snapshot_test.ml.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const G = @import("../gateway_snapshot.zig");
const Gwmp = @import("../gwmp.zig");
const A = @import("../udp_session.zig").Address;

fn eui(hex: []const u8) Gwmp.GatewayEui {
    return Gwmp.GatewayEui.ofHex(hex).?;
}
const v4 = A.v("\x7f\x00\x00\x01", 40000).?;
const v6 = A.v(&(@as([15]u8, @splat(0)) ++ [_]u8{1}), 1700).?;
const boot = "0d6a1a3c-4bd3-4a5e-9f0e-1c2d3e4f5a6b";

fn entry(hex: []const u8, a: A, t: i64) G.Entry {
    return .{ .gateway = eui(hex), .address = a, .last_pull = t };
}

const entries = [_]G.Entry{
    entry("aa555a0000000101", v4, 1234567890123),
    entry("aa555a0000000202", v6, 0),
    entry("ffffffffffffffff", v4, std.math.maxInt(i64)),
};

fn decodesTo(s: []const u8, expected: []const G.Entry) !void {
    const snap = (try G.decode(testing.allocator, s)).ok;
    defer snap.deinit(testing.allocator);
    try testing.expectEqualStrings(boot, snap.boot_id);
    try testing.expectEqual(expected.len, snap.entries.len);
    for (expected, snap.entries) |e, g| try testing.expect(e.gateway.eql(g.gateway) and e.address.eql(g.address) and e.last_pull == g.last_pull);
}

fn decodeErr(s: []const u8) !G.Error {
    return switch (try G.decode(testing.allocator, s)) {
        .ok => |snap| {
            snap.deinit(testing.allocator);
            return error.TestUnexpectedResult;
        },
        .err => |e| e,
    };
}

fn expectErr(expected: G.Error, s: []const u8) !void {
    const e = try decodeErr(s);
    if (!e.eql(expected)) {
        std.debug.print("got {f}, expected {f}\n", .{ e, expected });
        return error.TestUnexpectedResult;
    }
}

test "gateway snapshot round trip" {
    const gpa = testing.allocator;
    const s = try G.encode(gpa, boot, &entries);
    defer gpa.free(s);
    try decodesTo(s, &entries);
    const empty = try G.encode(gpa, boot, &.{});
    defer gpa.free(empty);
    try decodesTo(empty, &.{});
    const one = try G.encode(gpa, boot, &.{entry("aa555a0000000101", v4, 42)});
    defer gpa.free(one);
    try testing.expectEqualStrings("lorawan-gateway-snapshot 1\nboot_id " ++ boot ++ "\ngateway aa555a0000000101 7f000001 40000 42\nend 1\n", one);
    try testing.expect(std.mem.indexOf(u8, s, "00000000000000000000000000000001 1700 0\n") != null);
    // Upper-case hex is accepted on input.
    try decodesTo("lorawan-gateway-snapshot 1\nboot_id " ++ boot ++ "\ngateway AA555A0000000101 7F000001 40000 42\nend 1\n", &.{entry("aa555a0000000101", v4, 42)});
    // A full table of max_entries fits under max_snapshot_bytes.
    const many = try gpa.alloc(G.Entry, G.max_entries);
    defer gpa.free(many);
    const ff = A.v(&@as([16]u8, @splat(0xff)), 65535).?;
    for (many, 0..) |*e, i| {
        var g: Gwmp.GatewayEui = undefined;
        std.mem.writeInt(u64, &g.bytes, i, .big);
        e.* = .{ .gateway = g, .address = ff, .last_pull = std.math.maxInt(i64) };
    }
    const big = try G.encode(gpa, &@as([64]u8, @splat('f')), many);
    defer gpa.free(big);
    try testing.expect(big.len <= G.max_snapshot_bytes);
    const snap = (try G.decode(gpa, big)).ok;
    defer snap.deinit(gpa);
    try testing.expectEqual(G.max_entries, snap.entries.len);
}

const header = "lorawan-gateway-snapshot 1\nboot_id " ++ boot ++ "\n";
const gw_line = "gateway aa555a0000000101 7f000001 40000 42\n";

fn line3(comptime tag: std.meta.Tag(G.Error)) G.Error {
    return @unionInit(G.Error, @tagName(tag), .{ .line = 3 });
}

test "gateway snapshot errors" {
    const gpa = testing.allocator;
    const too_large = try gpa.alloc(u8, G.max_snapshot_bytes + 1);
    defer gpa.free(too_large);
    @memset(too_large, 'x');
    try expectErr(.{ .too_large = .{ .length = G.max_snapshot_bytes + 1 } }, too_large);
    try expectErr(.not_a_snapshot, "");
    try expectErr(.not_a_snapshot, "something else\n");
    try expectErr(.{ .unknown_version = "2" }, "lorawan-gateway-snapshot 2\nboot_id x\nend 0\n");
    try expectErr(.{ .unknown_version = "one" }, "lorawan-gateway-snapshot one\n");
    try expectErr(.missing_boot_id, "lorawan-gateway-snapshot 1");
    try expectErr(.missing_boot_id, "lorawan-gateway-snapshot 1\nboot_id \nend 0\n");
    try expectErr(.missing_boot_id, "lorawan-gateway-snapshot 1\nboot_id a/b\nend 0\n");
    try expectErr(.missing_boot_id, "lorawan-gateway-snapshot 1\nend 0\n");
    // encode writes an invalid boot ID as empty: never restorable.
    for ([_][]const u8{ "", "a\nend 0" }) |id| {
        const s = try G.encode(gpa, id, &entries);
        defer gpa.free(s);
        try expectErr(.missing_boot_id, s);
    }
    try expectErr(line3(.bad_eui), header ++ "gateway aa555a00000001 7f000001 40000 42\nend 1\n");
    try expectErr(line3(.bad_ip), header ++ "gateway aa555a0000000101 7f0000 40000 42\nend 1\n");
    try expectErr(line3(.bad_ip), header ++ "gateway aa555a0000000101 7f00000g 40000 42\nend 1\n");
    inline for ([_][]const u8{ "0", "65536", "-1", "+1", "x", "0x10", "999999999999" }) |p|
        try expectErr(line3(.bad_port), header ++ "gateway aa555a0000000101 7f000001 " ++ p ++ " 42\nend 1\n");
    try expectErr(line3(.negative_time), header ++ "gateway aa555a0000000101 7f000001 40000 -5\nend 1\n");
    const neg = try G.encode(gpa, boot, &.{entry("aa555a0000000101", v4, -1)});
    defer gpa.free(neg);
    try expectErr(line3(.negative_time), neg);
    inline for ([_][]const u8{ "x", "1.5", "9223372036854775808", "99999999999999999999", "-", "-x" }) |t|
        try expectErr(line3(.bad_time), header ++ "gateway aa555a0000000101 7f000001 40000 " ++ t ++ "\nend 1\n");
    try expectErr(.{ .duplicate_eui = .{ .line = 4, .eui = "aa555a0000000101".* } }, header ++ gw_line ++ gw_line ++ "end 2\n");
    try expectErr(line3(.malformed_line), header ++ "gateway aa555a0000000101 7f000001 40000 42 x\nend 1\n");
    try expectErr(line3(.malformed_line), header ++ "other 1\nend 0\n");
    try expectErr(line3(.malformed_line), header ++ "gateway  aa555a0000000101 7f000001 40000 42\nend 1\n");
    _ = try decodeErr("a\r\nb");
    try expectErr(.truncated, header ++ gw_line);
    try expectErr(.truncated, header ++ gw_line ++ "end 2\n");
    try expectErr(.truncated, header ++ gw_line ++ "end 1");
    try expectErr(.truncated, header ++ "end 0\n" ++ gw_line);
    try expectErr(.truncated, header ++ "end 0\n\n");
    var many: std.Io.Writer.Allocating = .init(gpa);
    defer many.deinit();
    try many.writer.writeAll(header);
    for (0..G.max_entries + 1) |i| try many.writer.print("gateway {x:0>16} 7f000001 1 1\n", .{i});
    try many.writer.print("end {d}\n", .{G.max_entries + 1});
    try expectErr(.{ .too_many_entries = .{ .max = G.max_entries } }, many.written());
    for ([_]G.Error{
        .{ .too_large = .{ .length = 1 } },   .not_a_snapshot,                                          .{ .unknown_version = "2" },
        .missing_boot_id,                     .{ .malformed_line = .{ .line = 1 } },                    .{ .bad_eui = .{ .line = 1 } },
        .{ .bad_ip = .{ .line = 1 } },        .{ .bad_port = .{ .line = 1 } },                          .{ .bad_time = .{ .line = 1 } },
        .{ .negative_time = .{ .line = 1 } }, .{ .duplicate_eui = .{ .line = 1, .eui = @splat('x') } }, .{ .too_many_entries = .{ .max = 1 } },
        .truncated,
    }) |e| {
        var b: [128]u8 = undefined;
        try testing.expect((try std.fmt.bufPrint(&b, "{f}", .{e})).len > 0);
    }
}

/// Truncations, byte flips and random input must return, not fail.
fn neverRaises(s: []const u8) !void {
    switch (try G.decode(testing.allocator, s)) {
        .ok => |snap| snap.deinit(testing.allocator),
        .err => {},
    }
}

test "gateway snapshot never raises" {
    const gpa = testing.allocator;
    const s = try G.encode(gpa, boot, &entries);
    defer gpa.free(s);
    // Every proper prefix is rejected.
    for (0..s.len) |i| _ = try decodeErr(s[0..i]);
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const r = prng.random();
    const b = try gpa.dupe(u8, s);
    defer gpa.free(b);
    for (0..5000) |_| {
        @memcpy(b, s);
        for (0..1 + r.uintLessThan(usize, 4)) |_| b[r.uintLessThan(usize, b.len)] = r.int(u8);
        try neverRaises(b);
    }
    var buf: [300]u8 = undefined;
    for (0..2000) |_| {
        const n = r.uintLessThan(usize, 300);
        r.bytes(buf[0..n]);
        try neverRaises(buf[0..n]);
    }
}

// PORT STATUS
// source: test/lorawan/gateway_snapshot_test.ml
// status: complete
// divergences: random corpora use `std.Random.DefaultPrng` seeded 0x5eed.
