//! Descriptor validation errors. Each carries an RFC 6901 JSON Pointer.
//!
//! Port of lib/wiretype/descriptor_error.ml.

const std = @import("std");
const ocaml_fmt = @import("../compat/ocaml_fmt.zig");

pub const Kind = enum {
    invalid_json,
    unsupported_format,
    unknown_attribute,
    missing_attribute,
    invalid_value,
    invalid_name,
    duplicate_name,
    duplicate_value,
    unknown_type,
    recursive_type,
    unresolved_reference,
    forward_reference,
    reference_type_mismatch,
    invalid_width,
    bit_group_mismatch,
    invalid_decimal,
    misplaced_rest,
    zero_width_element,
    limit_exceeded,
};

const DescriptorError = @This();

kind: Kind,
/// The empty string denotes the document root.
pointer: []const u8,

/// Stable wiretype/1 error code.
pub fn code(self: DescriptorError) []const u8 {
    return @tagName(self.kind);
}

/// Formats the code and pointer for diagnostics.
pub fn format(self: DescriptorError, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("{s} at ", .{self.code()});
    try ocaml_fmt.writeEscapedString(w, self.pointer);
}

// PORT STATUS
// source: lib/wiretype/descriptor_error.ml (+ .mli)
// status: complete
// divergences: variant-per-code → {kind, pointer}; pp → format.
