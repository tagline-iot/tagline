//! A wiretype/1 encode failure, carrying its canonical path. The root path
//! is the empty string. Invalid input paths are reported as supplied.
//!
//! Port of lib/wiretype/encode_error.ml.

const std = @import("std");
const ocaml_fmt = @import("../compat/ocaml_fmt.zig");

pub const Kind = enum {
    unknown_path,
    duplicate_path,
    unexpected_value,
    missing_value,
    type_mismatch,
    out_of_range,
    inconsistent_length,
    too_long,
};

const EncodeError = @This();

kind: Kind,
path: []const u8,

/// The stable wiretype/1 error code.
pub fn code(self: EncodeError) []const u8 {
    return @tagName(self.kind);
}

/// Prints the code and path.
pub fn format(self: EncodeError, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{s} at ", .{self.code()});
    try ocaml_fmt.writeEscapedString(w, self.path);
}

// PORT STATUS
// source: lib/wiretype/encode_error.ml (+ .mli)
// status: complete
// divergences: variant-per-code → {kind, path}; pp → format.
