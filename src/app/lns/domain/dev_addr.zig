//! Unsigned 32-bit LoRaWAN device address.
//!
//! Port of lib/lns_domain/dev_addr.ml. The value is the unsigned bit
//! pattern; `ofInt32`/`toInt32` keep the OCaml signed view of the same bits.

const std = @import("std");
const text = @import("identifier_text.zig");

const DevAddr = @This();

bits: u32,

pub const Error = error{ InvalidHex, OutOfRange };

/// Accepts exactly eight ASCII hex digits in either case.
pub fn ofString(input: []const u8) Error!DevAddr {
    if (!text.hasHexWidth(8, input)) return error.InvalidHex;
    return .{ .bits = std.fmt.parseInt(u32, input, 16) catch return error.InvalidHex };
}

/// Eight lowercase hexadecimal digits in conventional order.
pub fn toString(self: DevAddr) [8]u8 {
    var out: [8]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "{x:0>8}", .{self.bits}) catch unreachable;
    return out;
}

pub fn ofInt32(value: i32) DevAddr {
    return .{ .bits = @bitCast(value) };
}

/// The unsigned bit pattern used by the PHYPayload codec, as an `int32`.
pub fn toInt32(self: DevAddr) i32 {
    return @bitCast(self.bits);
}

/// Accepts values from 0 through `0xffff_ffff`.
pub fn ofInt64(value: i64) Error!DevAddr {
    if (value < 0 or value > 0xffff_ffff) return error.OutOfRange;
    return .{ .bits = @intCast(value) };
}

pub fn toInt64(self: DevAddr) i64 {
    return self.bits;
}

// LID-005 uses NetID type 0: a zero prefix, 6 NwkID bits and 25 NwkAddr bits.
fn hasType0Prefix(self: DevAddr) bool {
    return self.bits & 0x8000_0000 == 0;
}

/// The six-bit NwkID for a NetID type 0 address, or null for other types.
pub fn nwkId(self: DevAddr) ?i64 {
    return if (self.hasType0Prefix()) self.bits >> 25 else null;
}

/// The 25-bit NwkAddr for a NetID type 0 address, or null for other types.
pub fn nwkAddr(self: DevAddr) ?i64 {
    return if (self.hasType0Prefix()) self.bits & 0x01ff_ffff else null;
}

pub fn eql(a: DevAddr, b: DevAddr) bool {
    return a.bits == b.bits;
}

/// Unsigned numeric order.
pub fn compare(a: DevAddr, b: DevAddr) std.math.Order {
    return std.math.order(a.bits, b.bits);
}

/// `pp`.
pub fn format(self: DevAddr, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll(&self.toString());
}

// PORT STATUS
// source: lib/lns_domain/dev_addr.ml (+ .mli)
// status: complete
// divergences: stored as `u32`; `to_string` returns a `[8]u8`.
