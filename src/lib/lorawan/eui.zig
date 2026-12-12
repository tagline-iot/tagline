const std = @import("std");

pub const Error = error{ InvalidLength, InvalidHex, InvalidValue };

pub fn isValid(value: []const u8) bool {
    return value.len == 8 or value.len == 16;
}
pub fn isValidEui(value: []const u8) bool {
    return value.len == 8;
}
pub fn isValidDevAddr(value: []const u8) bool {
    return value.len == 4;
}

pub fn reverse(out: []u8, input: []const u8) Error!void {
    if (out.len < input.len) return error.InvalidLength;
    var i: usize = 0;
    while (i < input.len) : (i += 1) out[i] = input[input.len - 1 - i];
}

pub fn wireToHex(out: []u8, wire: []const u8) Error!void {
    if (out.len < wire.len * 2) return error.InvalidLength;
    const hex = "0123456789abcdef";
    var i: usize = 0;
    while (i < wire.len) : (i += 1) {
        const b = wire[wire.len - 1 - i];
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 15];
    }
}

fn nibble(c: u8) Error!u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => error.InvalidHex,
    };
}

pub fn hexToWire(out: []u8, hex: []const u8) Error!void {
    if (hex.len != out.len * 2 or (out.len != 8 and out.len != 4)) return error.InvalidLength;
    var i: usize = 0;
    while (i < out.len) : (i += 1) out[out.len - 1 - i] = (try nibble(hex[i * 2]) << 4) | try nibble(hex[i * 2 + 1]);
}

test "EUI wire order and hex validation" {
    var wire: [8]u8 = undefined;
    try hexToWire(&wire, "0123456789abcdef");
    try std.testing.expectEqual(@as(u8, 0xef), wire[0]);
    var text: [16]u8 = undefined;
    try wireToHex(&text, &wire);
    try std.testing.expectEqualStrings("0123456789abcdef", &text);
    try std.testing.expectError(error.InvalidHex, hexToWire(&wire, "0123456789abcdeg"));
}
