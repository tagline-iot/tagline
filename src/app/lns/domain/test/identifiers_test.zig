//! Port of test/lns_domain/identifiers_test.ml.

const std = @import("std");
const testing = std.testing;
const domain = @import("../../domain.zig");
const Eui64 = domain.Eui64;
const DevAddr = domain.DevAddr;

/// `Id.to_string`, for each identifier shape.
fn toText(comptime T: type, value: *const T, buf: *[64]u8) []const u8 {
    if (T == Eui64 or T == DevAddr) {
        const text = value.toString();
        @memcpy(buf[0..text.len], &text);
        return buf[0..text.len];
    } else if (@hasField(T, "value")) {
        return value.toString(buf[0..19]);
    } else {
        return value.toString();
    }
}

const a63: [63]u8 = @splat('a');
const a64: [64]u8 = @splat('a');

const Valid = struct { []const u8, []const u8 };

fn checkText(comptime T: type, valid: []const Valid, invalid: []const []const u8) !void {
    for (valid) |case| {
        const input, const expected = case;
        const value = try T.ofString(input);
        var buf: [64]u8 = undefined;
        try testing.expectEqualStrings(expected, toText(T, &value, &buf));
        var pp: [64]u8 = undefined;
        try testing.expectEqualStrings(expected, try std.fmt.bufPrint(&pp, "{f}", .{value}));
        const round_trip = try T.ofString(expected);
        try testing.expect(value.eql(round_trip));
        try testing.expectEqual(std.math.Order.eq, value.compare(round_trip));
    }
    for (invalid) |input| {
        if (T.ofString(input)) |_| {
            std.debug.print("{s} accepted \"{f}\"\n", .{ @typeName(T), std.zig.fmtString(input) });
            return error.TestUnexpectedResult;
        } else |_| {}
    }
}

fn checkOrder(comptime T: type, lower_text: []const u8, upper_text: []const u8) !void {
    const lower = try T.ofString(lower_text);
    const upper = try T.ofString(upper_text);
    try testing.expectEqual(std.math.Order.lt, lower.compare(upper));
    try testing.expectEqual(std.math.Order.gt, upper.compare(lower));
    try testing.expect(!lower.eql(upper));
}

fn checkSlug(comptime T: type) !void {
    const longest: []const u8 = &a63;
    try checkText(T, &.{ .{ "a", "a" }, .{ "0", "0" }, .{ "a--9-", "a--9-" }, .{ longest, longest } }, &.{ "", "-a", "A", "a_b", "a/b", "a b", "a\x00", "a\u{e9}", &a64 });
    try checkOrder(T, "9", "a");
}

fn checkPositive(comptime T: type) !void {
    try checkText(
        T,
        &.{ .{ "1", "1" }, .{ "0002", "2" }, .{ "9223372036854775807", "9223372036854775807" } },
        &.{ "", "0", "000", "-1", "+1", " 1", "1\n", "1_0", "0x1", "1e2", "9223372036854775808" },
    );
    try checkOrder(T, "2", "10");
    for ([_]i64{ 1, std.math.maxInt(i64) }) |bits| {
        const value = try T.ofInt64(bits);
        try testing.expectEqual(bits, value.toInt64());
        var buf: [32]u8 = undefined;
        const parsed = try T.ofString(try std.fmt.bufPrint(&buf, "{d}", .{bits}));
        try testing.expect(value.eql(parsed));
    }
    for ([_]i64{ std.math.minInt(i64), -1, 0 }) |bits| {
        try testing.expectError(error.OutOfRange, T.ofInt64(bits));
    }
}

test "identifiers eui64" {
    try checkText(
        Eui64,
        &.{ .{ "0000000000000000", "0000000000000000" }, .{ "FEDcba9876543210", "fedcba9876543210" }, .{ "FFFFFFFFFFFFFFFF", "ffffffffffffffff" } },
        &.{ "", "000000000000000", "00000000000000000", "0x00000000000000", "000000000000000g", "000000000000000_", " 000000000000000" },
    );
    try checkOrder(Eui64, "7fffffffffffffff", "8000000000000000");
}

test "identifiers slugs" {
    try checkSlug(domain.TenantId);
    try checkSlug(domain.ResourceId);
}

test "identifiers dev addr" {
    try checkText(
        DevAddr,
        &.{ .{ "00000000", "00000000" }, .{ "0123aBcD", "0123abcd" }, .{ "FFFFFFFF", "ffffffff" } },
        &.{ "", "0000000", "100000000", "0x123456", "0123_abc", "0123abcg" },
    );
    try checkOrder(DevAddr, "7fffffff", "80000000");
    const Case = struct { i64, ?i64, ?i64 };
    for ([_]Case{
        .{ 0, 0, 0 },
        .{ 0x01ff_ffff, 0, 0x01ff_ffff },
        .{ 0x0200_0000, 1, 0 },
        .{ 0x7fff_ffff, 63, 0x01ff_ffff },
        .{ 0x8000_0000, null, null },
        .{ 0xffff_ffff, null, null },
    }) |case| {
        const bits, const nwk_id, const nwk_addr = case;
        const value = try DevAddr.ofInt64(bits);
        try testing.expectEqual(bits, value.toInt64());
        try testing.expectEqual(nwk_id, value.nwkId());
        try testing.expectEqual(nwk_addr, value.nwkAddr());
    }
    for ([_]i64{ -1, 0x1_0000_0000 }) |bits| try testing.expectError(error.OutOfRange, DevAddr.ofInt64(bits));
}

test "identifiers positive ids" {
    try checkPositive(domain.ActivationId);
    try checkPositive(domain.CorrelationId);
    try checkPositive(domain.Revision);
}

test "identifiers codec round trips" {
    // Same seed as the OCaml test, but std.Random, not OCaml's generator.
    var prng: std.Random.DefaultPrng = .init(0x1d5);
    const random = prng.random();
    for (0..1000) |_| {
        const eui_bits: i64 = @bitCast(random.int(u64));
        const eui = Eui64.ofInt64(eui_bits);
        const parsed_eui = try Eui64.ofString(&eui.toString());
        try testing.expectEqual(eui_bits, parsed_eui.toInt64());
        const addr_bits: i32 = @bitCast(random.int(u32));
        const addr = try DevAddr.ofString(&DevAddr.ofInt32(addr_bits).toString());
        try testing.expectEqual(addr_bits, addr.toInt32());
        const from_unsigned = try DevAddr.ofInt64(addr.toInt64());
        try testing.expect(addr.eql(from_unsigned));
    }
}
