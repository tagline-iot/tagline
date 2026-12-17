//! Positive 64-bit identifier or revision as specified by Slice 1.
//!
//! Port of lib/lns_domain/positive_int64.ml (private to the library).
//! `PositiveInt64(name)` makes one distinct type per OCaml module that
//! `include`s it (`Activation_id`, `Correlation_id`, `Revision`).

const std = @import("std");
const text = @import("identifier_text.zig");

/// Long enough for `Int64.max_int` in decimal.
pub const max_text_length = 19;

pub fn PositiveInt64(comptime name: []const u8) type {
    return struct {
        value: i64,

        const Self = @This();
        pub const type_name = name;
        pub const Error = error{ InvalidDecimal, OutOfRange };

        /// Accepts values from 1 through `Int64.max_int`.
        pub fn ofInt64(value: i64) Error!Self {
            return if (value > 0) .{ .value = value } else error.OutOfRange;
        }

        pub fn toInt64(self: Self) i64 {
            return self.value;
        }

        /// Accepts ASCII decimal digits, including leading zeroes.
        pub fn ofString(input: []const u8) Error!Self {
            if (input.len == 0) return error.InvalidDecimal;
            for (input) |c| if (!text.isDigit(c)) return error.InvalidDecimal;
            // Digits only, so the one possible failure is overflow.
            const value = std.fmt.parseInt(i64, input, 10) catch return error.OutOfRange;
            return ofInt64(value);
        }

        /// Canonical decimal representation, written into `buf`.
        pub fn toString(self: Self, buf: *[max_text_length]u8) []const u8 {
            return std.fmt.bufPrint(buf, "{d}", .{self.value}) catch unreachable;
        }

        pub fn eql(a: Self, b: Self) bool {
            return a.value == b.value;
        }

        pub fn compare(a: Self, b: Self) std.math.Order {
            return std.math.order(a.value, b.value);
        }

        /// `pp`.
        pub fn format(self: Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.print("{d}", .{self.value});
        }
    };
}

// PORT STATUS
// source: lib/lns_domain/positive_int64.ml (+ .mli)
// status: complete
// divergences: `include Positive_int64` → the `PositiveInt64(name)` type
//   function; `to_string` writes into a caller buffer.
