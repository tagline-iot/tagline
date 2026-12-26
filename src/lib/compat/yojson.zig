//! `Yojson.Safe` 3.0: the JSON tree, the compact writer (`to_string`) and
//! the reader (`from_string`), reproducing Yojson's accepted language:
//! comments, `NaN`/`Infinity`/`-Infinity`, unquoted identifier keys,
//! duplicate keys, raw control bytes in strings, ints beyond OCaml's 63-bit
//! range kept as `intlit`, and `\u` escapes decoded to UTF-8 (a lone low
//! surrogate is encoded as is; a high one needs a low partner).
//!
//! Divergences (PORTING.md §10): error messages are not Yojson's text, and
//! nesting deeper than `max_depth` is an error (OCaml recursed until
//! `Stack_overflow`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const ocaml_fmt = @import("ocaml_fmt.zig");

/// OCaml `int` bounds (63-bit).
pub const max_int: i64 = (1 << 62) - 1;
pub const min_int: i64 = -(1 << 62);

pub const Value = union(enum) {
    null,
    bool: bool,
    /// Always within [min_int, max_int].
    int: i64,
    intlit: []const u8,
    float: f64,
    string: []const u8,
    assoc: []const Member,
    list: []const Value,

    pub const Member = struct { key: []const u8, value: Value };

    /// Field lookup in an `assoc` (first match, as `Yojson.Safe.Util.member`).
    pub fn member(self: Value, key: []const u8) ?Value {
        if (self != .assoc) return null;
        for (self.assoc) |m| if (std.mem.eql(u8, m.key, key)) return m.value;
        return null;
    }
};

// ---------------------------------------------------------------- writer

fn hexDigit(n: u8) u8 {
    return if (n < 10) n + 48 else n + 87;
}

pub fn writeString(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeByte('"');
    var start: usize = 0;
    for (s, 0..) |c, i| {
        const special: ?[]const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            0x08 => "\\b",
            0x0c => "\\f",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            else => null,
        };
        if (special) |text| {
            try w.writeAll(s[start..i]);
            try w.writeAll(text);
            start = i + 1;
        } else if (c <= 0x1f or c == 0x7f) {
            try w.writeAll(s[start..i]);
            try w.writeAll("\\u00");
            try w.writeByte(hexDigit(c >> 4));
            try w.writeByte(hexDigit(c & 0xf));
            start = i + 1;
        }
    }
    try w.writeAll(s[start..]);
    try w.writeByte('"');
}

pub const WriteError = Writer.Error || error{NonStandardFloat};

/// Standard-JSON float: `%.16g`, or `%.17g` when that does not round-trip,
/// plus ".0" when the text looks like an int. NaN and infinities fail (Yojson
/// raises `Json_error`).
pub fn writeFloat(w: *Writer, x: f64) WriteError!void {
    if (!std.math.isFinite(x)) return error.NonStandardFloat;
    var buf: [64]u8 = undefined;
    var s = ocaml_fmt.formatG(&buf, x, 16);
    const back = std.fmt.parseFloat(f64, s) catch unreachable;
    if (back != x) s = ocaml_fmt.formatG(&buf, x, 17);
    try w.writeAll(s);
    for (s) |c| if (!((c >= '0' and c <= '9') or c == '-')) return;
    try w.writeAll(".0");
}

/// `Yojson.Safe.to_buffer` / `to_string` (compact, no trailing newline).
pub fn write(w: *Writer, value: Value) WriteError!void {
    switch (value) {
        .null => try w.writeAll("null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .int => |i| try w.print("{d}", .{i}),
        .intlit => |s| try w.writeAll(s),
        .float => |f| try writeFloat(w, f),
        .string => |s| try writeString(w, s),
        .assoc => |members| {
            try w.writeByte('{');
            for (members, 0..) |m, i| {
                if (i != 0) try w.writeByte(',');
                try writeString(w, m.key);
                try w.writeByte(':');
                try write(w, m.value);
            }
            try w.writeByte('}');
        },
        .list => |items| {
            try w.writeByte('[');
            for (items, 0..) |item, i| {
                if (i != 0) try w.writeByte(',');
                try write(w, item);
            }
            try w.writeByte(']');
        },
    }
}

/// `Yojson.Safe.to_string`, owned by the caller.
pub fn toString(gpa: Allocator, value: Value) (Allocator.Error || error{NonStandardFloat})![]u8 {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    write(&out.writer, value) catch |e| switch (e) {
        error.WriteFailed => return error.OutOfMemory,
        error.NonStandardFloat => return error.NonStandardFloat,
    };
    return out.toOwnedSlice();
}

// ---------------------------------------------------------------- reader

pub const max_depth = 4096;

pub const ParseError = error{ SyntaxError, OutOfMemory };

const Parser = struct {
    arena: Allocator,
    input: []const u8,
    pos: usize = 0,
    depth: usize = 0,

    fn peek(p: *const Parser) ?u8 {
        return if (p.pos < p.input.len) p.input[p.pos] else null;
    }

    fn startsWith(p: *const Parser, text: []const u8) bool {
        return std.mem.startsWith(u8, p.input[p.pos..], text);
    }

    /// Whitespace (space, tab, CR, LF) and `//` / `/* */` comments.
    fn space(p: *Parser) ParseError!void {
        while (p.peek()) |c| {
            switch (c) {
                ' ', '\t', '\r', '\n' => p.pos += 1,
                '/' => if (p.startsWith("//")) {
                    while (p.peek()) |d| : (p.pos += 1) if (d == '\n') break;
                } else if (p.startsWith("/*")) {
                    const end = std.mem.indexOfPos(u8, p.input, p.pos + 2, "*/") orelse return error.SyntaxError;
                    p.pos = end + 2;
                } else return,
                else => return,
            }
        }
    }

    fn isDigit(c: u8) bool {
        return c >= '0' and c <= '9';
    }

    fn isIdentStart(c: u8) bool {
        return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
    }

    fn isIdent(c: u8) bool {
        return isIdentStart(c) or isDigit(c);
    }

    /// `positive_int = digit | nonzero digits`, then an optional fraction
    /// and exponent (longest match, as ocamllex).
    fn number(p: *Parser) ParseError!Value {
        const start = p.pos;
        if (p.peek() == '-') p.pos += 1;
        const first = p.peek() orelse return error.SyntaxError;
        if (!isDigit(first)) return error.SyntaxError;
        p.pos += 1;
        if (first != '0') while (p.peek()) |c| : (p.pos += 1) if (!isDigit(c)) break;
        const int_end = p.pos;
        var is_float = false;
        if (p.peek() == '.' and p.pos + 1 < p.input.len and isDigit(p.input[p.pos + 1])) {
            p.pos += 1;
            while (p.peek()) |c| : (p.pos += 1) if (!isDigit(c)) break;
            is_float = true;
        }
        if (p.peek()) |c| if (c == 'e' or c == 'E') {
            var q = p.pos + 1;
            if (q < p.input.len and (p.input[q] == '+' or p.input[q] == '-')) q += 1;
            if (q < p.input.len and isDigit(p.input[q])) {
                p.pos = q;
                while (p.peek()) |d| : (p.pos += 1) if (!isDigit(d)) break;
                is_float = true;
            }
        };
        if (is_float) {
            return .{ .float = std.fmt.parseFloat(f64, p.input[start..p.pos]) catch return error.SyntaxError };
        }
        const text = p.input[start..int_end];
        const n = std.fmt.parseInt(i64, text, 10) catch return .{ .intlit = try p.arena.dupe(u8, text) };
        if (n > max_int or n < min_int) return .{ .intlit = try p.arena.dupe(u8, text) };
        return .{ .int = n };
    }

    fn hex4(p: *Parser) ParseError!u21 {
        if (p.pos + 4 > p.input.len) return error.SyntaxError;
        const v = std.fmt.parseInt(u16, p.input[p.pos..][0..4], 16) catch return error.SyntaxError;
        p.pos += 4;
        return v;
    }

    fn utf8OfCode(out: *std.ArrayList(u8), arena: Allocator, x: u21) Allocator.Error!void {
        var buf: [4]u8 = undefined;
        const bytes: []const u8 = if (x < 0x80) blk: {
            buf[0] = @intCast(x);
            break :blk buf[0..1];
        } else if (x < 0x800) blk: {
            buf[0] = @intCast(0xc0 | (x >> 6));
            buf[1] = @intCast(0x80 | (x & 0x3f));
            break :blk buf[0..2];
        } else if (x < 0x10000) blk: {
            buf[0] = @intCast(0xe0 | (x >> 12));
            buf[1] = @intCast(0x80 | ((x >> 6) & 0x3f));
            buf[2] = @intCast(0x80 | (x & 0x3f));
            break :blk buf[0..3];
        } else blk: {
            buf[0] = @intCast(0xf0 | (x >> 18));
            buf[1] = @intCast(0x80 | ((x >> 12) & 0x3f));
            buf[2] = @intCast(0x80 | ((x >> 6) & 0x3f));
            buf[3] = @intCast(0x80 | (x & 0x3f));
            break :blk buf[0..4];
        };
        try out.appendSlice(arena, bytes);
    }

    /// After the opening quote.
    fn string(p: *Parser) ParseError![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        while (true) {
            const c = p.peek() orelse return error.SyntaxError;
            p.pos += 1;
            switch (c) {
                '"' => return out.items,
                '\\' => {
                    const e = p.peek() orelse return error.SyntaxError;
                    p.pos += 1;
                    switch (e) {
                        '"', '\\', '/' => try out.append(p.arena, e),
                        'b' => try out.append(p.arena, 0x08),
                        'f' => try out.append(p.arena, 0x0c),
                        'n' => try out.append(p.arena, '\n'),
                        'r' => try out.append(p.arena, '\r'),
                        't' => try out.append(p.arena, '\t'),
                        'u' => {
                            const x = try p.hex4();
                            if (x >= 0xd800 and x <= 0xdbff) {
                                if (!p.startsWith("\\u")) return error.SyntaxError;
                                p.pos += 2;
                                const y = try p.hex4();
                                if (y < 0xdc00 or y > 0xdfff) return error.SyntaxError;
                                try utf8OfCode(&out, p.arena, 0x10000 + ((x - 0xd800) << 10) + (y - 0xdc00));
                            } else try utf8OfCode(&out, p.arena, x);
                        },
                        else => return error.SyntaxError,
                    }
                },
                else => try out.append(p.arena, c),
            }
        }
    }

    fn key(p: *Parser) ParseError![]const u8 {
        const c = p.peek() orelse return error.SyntaxError;
        if (c == '"') {
            p.pos += 1;
            return p.string();
        }
        if (!isIdentStart(c)) return error.SyntaxError;
        const start = p.pos;
        while (p.peek()) |d| : (p.pos += 1) if (!isIdent(d)) break;
        return p.input[start..p.pos];
    }

    fn value(p: *Parser) ParseError!Value {
        try p.space();
        const c = p.peek() orelse return error.SyntaxError;
        const keywords = .{
            .{ "true", Value{ .bool = true } },
            .{ "false", Value{ .bool = false } },
            .{ "null", Value.null },
            .{ "NaN", Value{ .float = std.math.nan(f64) } },
            .{ "Infinity", Value{ .float = std.math.inf(f64) } },
            .{ "-Infinity", Value{ .float = -std.math.inf(f64) } },
        };
        inline for (keywords) |kw| if (p.startsWith(kw[0])) {
            p.pos += kw[0].len;
            return kw[1];
        };
        switch (c) {
            '"' => {
                p.pos += 1;
                return .{ .string = try p.string() };
            },
            '{', '[' => {
                p.depth += 1;
                defer p.depth -= 1;
                if (p.depth > max_depth) return error.SyntaxError;
                p.pos += 1;
                return if (c == '{') p.object() else p.array();
            },
            '-', '0'...'9' => return p.number(),
            else => return error.SyntaxError,
        }
    }

    fn object(p: *Parser) ParseError!Value {
        var members: std.ArrayList(Value.Member) = .empty;
        try p.space();
        if (p.peek() == '}') {
            p.pos += 1;
            return .{ .assoc = members.items };
        }
        while (true) {
            try p.space();
            const k = try p.key();
            try p.space();
            if (p.peek() != ':') return error.SyntaxError;
            p.pos += 1;
            const v = try p.value();
            try members.append(p.arena, .{ .key = k, .value = v });
            try p.space();
            const sep = p.peek() orelse return error.SyntaxError;
            p.pos += 1;
            if (sep == '}') return .{ .assoc = members.items };
            if (sep != ',') return error.SyntaxError;
        }
    }

    fn array(p: *Parser) ParseError!Value {
        var items: std.ArrayList(Value) = .empty;
        try p.space();
        if (p.peek() == ']') {
            p.pos += 1;
            return .{ .list = items.items };
        }
        while (true) {
            try items.append(p.arena, try p.value());
            try p.space();
            const sep = p.peek() orelse return error.SyntaxError;
            p.pos += 1;
            if (sep == ']') return .{ .list = items.items };
            if (sep != ',') return error.SyntaxError;
        }
    }
};

/// `Yojson.Safe.from_string`: exactly one value, then only whitespace or
/// comments. The tree and decoded strings live in `arena`; identifier keys
/// borrow `input`.
pub fn fromString(arena: Allocator, input: []const u8) ParseError!Value {
    var p: Parser = .{ .arena = arena, .input = input };
    try p.space();
    if (p.pos == input.len) return error.SyntaxError; // "Blank input data"
    const v = try p.value();
    try p.space();
    if (p.pos != input.len) return error.SyntaxError; // "Junk after end of JSON value"
    return v;
}

test "writer matches Yojson.Safe.to_string (captured from OCaml)" {
    const gpa = std.testing.allocator;
    const v: Value = .{ .assoc = &.{.{
        .key = "k\"\\\x08\x0c\n\r\t\x01\x1f\x7f\xc3\xa9/",
        .value = .{ .list = &.{ .{ .int = max_int }, .{ .int = min_int }, .{ .intlit = "99999999999999999999" }, .null, .{ .bool = true } } },
    }} };
    const s = try toString(gpa, v);
    defer gpa.free(s);
    try std.testing.expectEqualStrings("{\"k\\\"\\\\\\b\\f\\n\\r\\t\\u0001\\u001f\\u007f\xc3\xa9/\":[4611686018427387903,-4611686018427387904,99999999999999999999,null,true]}", s);
    const floats = [_]struct { f64, []const u8 }{
        .{ 0.0, "0.0" },                                     .{ -0.0, "-0.0" },                             .{ 1.0, "1.0" },
        .{ 0.1, "0.1" },                                     .{ 1e21, "1e+21" },                            .{ 1.5e-7, "1.5e-07" },
        .{ 123456789012345678.0, "1.2345678901234568e+17" }, .{ 100.0, "100.0" },                           .{ 1e16, "1e+16" },
        .{ 1e15, "1000000000000000.0" },                     .{ 5e-324, "4.940656458412465e-324" },         .{ 1.7976931348623157e308, "1.7976931348623157e+308" },
        .{ 0.30000000000000004, "0.30000000000000004" },     .{ 9007199254740992.0, "9007199254740992.0" },
    };
    for (floats) |f| {
        const t = try toString(gpa, .{ .float = f[0] });
        defer gpa.free(t);
        try std.testing.expectEqualStrings(f[1], t);
    }
    try std.testing.expectError(error.NonStandardFloat, toString(gpa, .{ .float = std.math.nan(f64) }));
}

test "reader matches Yojson.Safe.from_string (captured from OCaml)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const equal = @import("equal.zig").eql;
    const ok = [_]struct { []const u8, Value }{
        .{ "4611686018427387903", .{ .int = max_int } },
        .{ "4611686018427387904", .{ .intlit = "4611686018427387904" } },
        .{ "-4611686018427387904", .{ .int = min_int } },
        .{ "-4611686018427387905", .{ .intlit = "-4611686018427387905" } },
        .{ "-0", .{ .int = 0 } },
        .{ "1.0", .{ .float = 1.0 } },
        .{ "1e2", .{ .float = 100.0 } },
        .{ "1.5E+3", .{ .float = 1500.0 } },
        .{ "2e-1", .{ .float = 0.2 } },
        .{ "\"\\ud83d\\ude00\"", .{ .string = "\xf0\x9f\x98\x80" } },
        .{ "\"\\udc00\"", .{ .string = "\xed\xb0\x80" } },
        .{ "\"\\u00e9\"", .{ .string = "\xc3\xa9" } },
        .{ "\"\\/\"", .{ .string = "/" } },
        .{ "{a:1}", .{ .assoc = &.{.{ .key = "a", .value = .{ .int = 1 } }} } },
        .{ "\"a\x01b\"", .{ .string = "a\x01b" } },
        .{ "/*c*/ 1 //x", .{ .int = 1 } },
        .{ "[]", .{ .list = &.{} } },
        .{ "{}", .{ .assoc = &.{} } },
        .{ "{\"a\":1,\"a\":2}", .{ .assoc = &.{ .{ .key = "a", .value = .{ .int = 1 } }, .{ .key = "a", .value = .{ .int = 2 } } } } },
        .{ "[1,\n2]", .{ .list = &.{ .{ .int = 1 }, .{ .int = 2 } } } },
        .{ "{\"a\" : [ ] }", .{ .assoc = &.{.{ .key = "a", .value = .{ .list = &.{} } }} } },
        .{ "-Infinity", .{ .float = -std.math.inf(f64) } },
    };
    for (ok) |c| {
        const v = try fromString(arena, c[0]);
        if (!equal(v, c[1])) {
            std.debug.print("input {s}: got {any}\n", .{ c[0], v });
            return error.TestUnexpectedResult;
        }
    }
    try std.testing.expect(std.math.isNan((try fromString(arena, "NaN")).float));
    const bad = [_][]const u8{ "01", "\"\\ud800x\"", "\"\\ud800\\u0041\"", "[1,]", "{\"a\":1,}", "[1 2]", "\"\\x\"", "tru", "true false", " ", ".5", "1.", "-", "\"abc", "/* x" };
    for (bad) |input| {
        if (fromString(arena, input)) |v| {
            std.debug.print("accepted {s}: {any}\n", .{ input, v });
            return error.TestUnexpectedResult;
        } else |e| try std.testing.expectEqual(error.SyntaxError, e);
    }
}
