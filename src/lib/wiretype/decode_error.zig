//! The first error in wiretype/1 decode order.
//!
//! Port of lib/wiretype/decode_error.ml.

const std = @import("std");
const ocaml_fmt = @import("../compat/ocaml_fmt.zig");

/// Offsets identify the operation's start. The empty path is the root. A
/// bit offset counts from the container's most significant bit after
/// applying its byte order.
pub const Location = struct { path: []const u8, byte_offset: usize, bit_offset: ?usize = null };

pub const Kind = enum {
    too_long,
    truncated,
    invalid_bool,
    invalid_constant,
    out_of_range,
    unknown_case,
    length_exceeds_max,
    count_exceeds_max,
    limit_exceeded,
    trailing_bytes,
};

const DecodeError = @This();

kind: Kind,
location: Location,

/// Stable wiretype/1 error code.
pub fn code(self: DecodeError) []const u8 {
    return @tagName(self.kind);
}

/// Formats the code, path and offsets.
pub fn format(self: DecodeError, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{s} at ", .{self.code()});
    try ocaml_fmt.writeEscapedString(w, self.location.path);
    try w.print(" (byte {d}", .{self.location.byte_offset});
    if (self.location.bit_offset) |bit| try w.print(", bit {d}", .{bit});
    try w.writeByte(')');
}

// PORT STATUS
// source: lib/wiretype/decode_error.ml (+ .mli)
// status: complete
// divergences: variant-per-code → {kind, location}; pp → format.
