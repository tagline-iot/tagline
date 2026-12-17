//! OCaml's `int_of_string_opt`, `float_of_string_opt` and `%S` quoting,
//! for ports whose accepted inputs and messages must not change.
//!
//! - `intOfString`: an optional sign, a `0x`/`0o`/`0b`/`0u` prefix (any
//!   case), then digits with `_` allowed after the first one. Decimal
//!   values must fit OCaml's 63-bit `int`; prefixed ones may use all 63
//!   bits and wrap (`0x7fffffffffffffff` is -1).
//! - `floatOfString`: underscores are removed, then the whole rest must be
//!   a C `strtod` number (leading whitespace, hex floats, `inf`, `nan`).
//! - `writeQuoted`: `Printf "%S"` (`String.escaped` in double quotes).

const std = @import("std");

const max_int: u64 = std.math.maxInt(i63);

/// `int_of_string_opt`, as an OCaml 63-bit int.
pub fn intOfString(s: []const u8) ?i64 {
    var i: usize = 0;
    var negative = false;
    if (i < s.len and (s[i] == '-' or s[i] == '+')) {
        negative = s[i] == '-';
        i += 1;
    }
    var base: u64 = 10;
    var signed_decimal = true;
    if (i + 1 < s.len and s[i] == '0') {
        switch (s[i + 1]) {
            'x', 'X' => base = 16,
            'o', 'O' => base = 8,
            'b', 'B' => base = 2,
            'u', 'U' => base = 10,
            else => {},
        }
        if (base != 10 or s[i + 1] == 'u' or s[i + 1] == 'U') {
            signed_decimal = false;
            i += 2;
        }
    }
    if (i >= s.len) return null;
    var res: u64 = 0;
    var first = true;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '_' and !first) continue;
        const d: u64 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return null,
        };
        if (d >= base) return null;
        first = false;
        // OCaml refuses values above 2*max_int+1 (prefixed) or max_int
        // (+1 when negative) for signed decimals.
        const limit: u64 = if (signed_decimal) (if (negative) max_int + 1 else max_int) else 2 * max_int + 1;
        const mul = std.math.mul(u64, res, base) catch return null;
        res = std.math.add(u64, mul, d) catch return null;
        if (res > limit) return null;
    }
    if (first) return null;
    // Interpret as a 63-bit two's complement value.
    const as63: i64 = @as(i64, @bitCast(res << 1)) >> 1;
    // Negation wraps in 63 bits too (-min_int = min_int).
    return if (negative) @as(i64, @as(i63, @truncate(-%as63))) else as63;
}

/// `Int64.of_string_opt`: the `int_of_string` syntax over 64 bits. Signed
/// decimals must fit `int64`; prefixed (and `0u`) values may use all 64
/// bits and wrap (`0xffffffffffffffff` is -1).
pub fn int64OfString(s: []const u8) ?i64 {
    var i: usize = 0;
    var negative = false;
    if (i < s.len and (s[i] == '-' or s[i] == '+')) {
        negative = s[i] == '-';
        i += 1;
    }
    var base: u64 = 10;
    var signed_decimal = true;
    if (i + 1 < s.len and s[i] == '0') {
        switch (s[i + 1]) {
            'x', 'X' => base = 16,
            'o', 'O' => base = 8,
            'b', 'B' => base = 2,
            'u', 'U' => base = 10,
            else => {},
        }
        if (base != 10 or s[i + 1] == 'u' or s[i + 1] == 'U') {
            signed_decimal = false;
            i += 2;
        }
    }
    if (i >= s.len) return null;
    var res: u64 = 0;
    var first = true;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '_' and !first) continue;
        const d: u64 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'f' => c - 'a' + 10,
            'A'...'F' => c - 'A' + 10,
            else => return null,
        };
        if (d >= base) return null;
        first = false;
        const mul = std.math.mul(u64, res, base) catch return null;
        res = std.math.add(u64, mul, d) catch return null;
    }
    if (first) return null;
    if (signed_decimal) {
        const limit: u64 = if (negative) 1 << 63 else std.math.maxInt(i64);
        if (res > limit) return null;
    }
    const value: i64 = @bitCast(res);
    return if (negative) -%value else value;
}

extern fn strtod(nptr: [*:0]const u8, endptr: ?*[*:0]const u8) f64;

/// `float_of_string_opt`.
pub fn floatOfString(s: []const u8) ?f64 {
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    for (s) |c| {
        if (c == '_') continue;
        if (c == 0 or n + 1 >= buf.len) return null;
        buf[n] = c;
        n += 1;
    }
    if (n == 0) return null;
    buf[n] = 0;
    const text: [*:0]const u8 = @ptrCast(&buf);
    var end: [*:0]const u8 = text;
    const value = strtod(text, &end);
    if (@intFromPtr(end) != @intFromPtr(text) + n) return null;
    return value;
}

/// `Printf "%S"`: OCaml string literal syntax.
pub fn writeQuoted(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        '\r' => try w.writeAll("\\r"),
        8 => try w.writeAll("\\b"),
        ' '...'!', '#'...'[', ']'...'~' => try w.writeByte(c),
        else => try w.print("\\{d:0>3}", .{c}),
    };
    try w.writeByte('"');
}

/// A `{f}`-formattable `%S` of `s`.
pub fn quoted(s: []const u8) Quoted {
    return .{ .s = s };
}

pub const Quoted = struct {
    s: []const u8,

    pub fn format(self: Quoted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        return writeQuoted(w, self.s);
    }
};

// PORT STATUS
// source: OCaml stdlib `int_of_string_opt` (runtime/ints.c parse_intnat),
//   `float_of_string_opt` (runtime/floats.c), `String.escaped`
// status: complete
// divergences: `floatOfString` refuses inputs over 255 bytes

test "ocaml Int64.of_string_opt" {
    // Captured from OCaml 5 `Int64.of_string_opt`.
    const cases = [_]struct { []const u8, ?i64 }{
        .{ "0", 0 },                                       .{ "42", 42 },
        .{ "-42", -42 },                                   .{ "+7", 7 },
        .{ "9223372036854775807", std.math.maxInt(i64) },  .{ "9223372036854775808", null },
        .{ "-9223372036854775808", std.math.minInt(i64) }, .{ "-9223372036854775809", null },
        .{ "0x10", 16 },                                   .{ "0xffffffffffffffff", -1 },
        .{ "0x1ffffffffffffffff", null },                  .{ "-0x1", -1 },
        .{ "0u18446744073709551615", -1 },                 .{ "0u18446744073709551616", null },
        .{ "1_000", 1000 },                                .{ "_1", null },
        .{ "1__2", 12 },                                   .{ "", null },
        .{ "-", null },                                    .{ "0x", null },
        .{ "12a", null },                                  .{ "0b101", 5 },
        .{ "0o17", 15 },                                   .{ " 1", null },
        .{ "1 ", null },
    };
    for (cases) |c| try std.testing.expectEqual(c[1], int64OfString(c[0]));
}
