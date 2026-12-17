//! Port of test/lorawan/listen_test.ml: the `--udp-listen ADDR[:PORT]`
//! parser; nothing is bound.

const std = @import("std");
const command = @import("../command.zig");
const ipaddr = @import("../../../../lib/compat/ipaddr.zig");

fn expect(s: []const u8, ip: []const u8, port: u16) !void {
    errdefer std.debug.print("{s} -> {s}:{d}\n", .{ s, ip, port });
    const got = switch (command.parseListen(s)) {
        .ok => |l| l,
        .err => |m| {
            std.debug.print("{s} does not parse: {s}\n", .{ s, m.text() });
            return error.TestUnexpectedResult;
        },
    };
    const want = switch (ipaddr.withPortOfString(0, ip)) {
        .ok => |v| v.ip,
        .err => return error.TestUnexpectedResult,
    };
    var a: [16]u8 = undefined;
    var b: [16]u8 = undefined;
    try std.testing.expectEqualSlices(u8, want.octets(&b), got.ip.octets(&a));
    try std.testing.expectEqual(port, got.port);
}

fn reject(s: []const u8) !void {
    errdefer std.debug.print("{s} is accepted\n", .{s});
    try std.testing.expect(command.parseListen(s) == .err);
}

fn show(buf: []u8, s: []const u8) []const u8 {
    return switch (command.parseListen(s)) {
        .ok => |l| command.listenToString(buf, l),
        .err => "error",
    };
}

test "listen addresses" {
    try expect("127.0.0.1:1701", "127.0.0.1", 1701);
    try expect("0.0.0.0", "0.0.0.0", 1700);
    // Full-form IPv6: the last group is the port.
    try expect("0:0:0:0:0:0:0:1:1701", "::1", 1701);
    try expect("fe80:0:0:0:0:0:0:2:5000", "fe80::2", 5000);
    // Short-form IPv6 takes the default port; ::1:1700 is an address.
    try expect("::1", "::1", 1700);
    try expect("::", "::", 1700);
    try expect("::1:1701", "::1:1701", 1700);
    try reject("");
    try reject("nope");
    try reject("127.0.0.1:");
    try reject("127.0.0.1:0");
    try reject("127.0.0.1:65536");
    try reject("256.0.0.1");
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("10.0.0.1:1702", show(&buf, "10.0.0.1:1702"));
    try std.testing.expectEqualStrings("[::1]:1700", show(&buf, "::1"));
}
