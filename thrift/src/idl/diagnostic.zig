//! Located errors from parsing or semantic validation.

const std = @import("std");
const Location = @import("ast.zig").Location;

const Diagnostic = @This();

at: Location,
kind: Kind,

pub const Kind = union(enum) {
    unsupported,
    syntax: []const u8,
    semantic: []const u8,
    limit: []const u8,
};

pub fn message(self: Diagnostic) []const u8 {
    return switch (self.kind) {
        .unsupported => "unsupported in the Tagline IDL subset (ADR-0006 §9.2)",
        .syntax, .semantic, .limit => |text| text,
    };
}

/// Formats the diagnostic as `file:line:column: message` (OCaml `to_string`).
pub fn format(self: Diagnostic, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.print("{s}:{d}:{d}: {s}", .{ self.at.file, self.at.line, self.at.column, self.message() });
}

pub fn toString(self: Diagnostic, gpa: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(gpa, "{f}", .{self});
}

// PORT STATUS
// source: lib/thrift_idl/diagnostic.ml (+ .mli)
// todos: 0    confidence: high
