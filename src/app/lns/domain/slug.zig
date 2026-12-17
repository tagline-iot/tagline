//! Identifier following the slug grammar in ADR-0006 §10.2.
//!
//! Port of lib/lns_domain/slug.ml (private to the library). `Slug(name)`
//! makes one distinct type per OCaml module that `include`s it
//! (`Tenant_id`, `Resource_id`). The text is stored inline (at most 63
//! bytes), so an identifier is a value that never borrows its input.

const std = @import("std");
const text = @import("identifier_text.zig");

pub const max_length = 63;

pub fn Slug(comptime name: []const u8) type {
    return struct {
        len: u8,
        bytes: [max_length]u8,

        const Self = @This();
        pub const type_name = name;
        pub const Error = error{InvalidSlug};

        fn isAlphanumeric(c: u8) bool {
            return (c >= 'a' and c <= 'z') or text.isDigit(c);
        }

        /// Accepts ASCII [a-z0-9] followed by up to 62 ASCII [a-z0-9-]
        /// characters.
        pub fn ofString(input: []const u8) Error!Self {
            if (input.len < 1 or input.len > max_length or !isAlphanumeric(input[0])) return error.InvalidSlug;
            for (input) |c| if (!isAlphanumeric(c) and c != '-') return error.InvalidSlug;
            var self: Self = .{ .len = @intCast(input.len), .bytes = undefined };
            @memcpy(self.bytes[0..input.len], input);
            return self;
        }

        pub fn toString(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }

        pub fn eql(a: Self, b: Self) bool {
            return std.mem.eql(u8, a.toString(), b.toString());
        }

        /// Lexicographic order.
        pub fn compare(a: Self, b: Self) std.math.Order {
            return std.mem.order(u8, a.toString(), b.toString());
        }

        /// `pp`.
        pub fn format(self: Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeAll(self.toString());
        }
    };
}

// PORT STATUS
// source: lib/lns_domain/slug.ml (+ .mli)
// status: complete
// divergences: `include Slug` → the `Slug(name)` type function; the text is
//   an inline `[63]u8` instead of a string.
