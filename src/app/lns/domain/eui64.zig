//! EUI-64 in conventional hexadecimal order (ADR-0006 §10.2).
//!
//! Port of lib/lns_domain/eui64.ml. The value is the unsigned bit pattern
//! (`u64`, as `gateway_core` carries EUIs); `ofInt64`/`toInt64` keep the
//! OCaml signed view of the same bits.

const std = @import("std");
const text = @import("identifier_text.zig");

const Eui64 = @This();

bits: u64,

pub const Error = error{InvalidHex};

/// Accepts exactly 16 ASCII hex digits in either case.
pub fn ofString(input: []const u8) Error!Eui64 {
    if (!text.hasHexWidth(16, input)) return error.InvalidHex;
    return .{ .bits = std.fmt.parseInt(u64, input, 16) catch return error.InvalidHex };
}

/// Exactly 16 lowercase hexadecimal digits.
pub fn toString(self: Eui64) [16]u8 {
    var out: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{x:0>16}", .{self.bits}) catch unreachable;
    return out;
}

pub fn ofInt64(value: i64) Eui64 {
    return .{ .bits = @bitCast(value) };
}

/// The unsigned bit pattern used by the PHYPayload codec, as an `int64`.
pub fn toInt64(self: Eui64) i64 {
    return @bitCast(self.bits);
}

pub fn eql(a: Eui64, b: Eui64) bool {
    return a.bits == b.bits;
}

/// Unsigned numeric order.
pub fn compare(a: Eui64, b: Eui64) std.math.Order {
    return std.math.order(a.bits, b.bits);
}

/// `pp`.
pub fn format(self: Eui64, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll(&self.toString());
}

// PORT STATUS
// source: lib/lns_domain/eui64.ml (+ .mli)
// status: complete
// divergences: stored as `u64`; `to_string` returns a `[16]u8`.
