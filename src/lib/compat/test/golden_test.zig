//! Goldens captured from the OCaml libraries (tagline-lns opam switch):
//! `ipaddr_golden.tsv` from `Ipaddr.with_port_of_string ~default:1700` and
//! `to_string`; `ocaml_parse_golden.tsv` from `int_of_string_opt` and
//! `float_of_string_opt` (printed with `%h`). Inputs are `%S`-quoted.

const std = @import("std");
const ipaddr = @import("../ipaddr.zig");
const ocaml_parse = @import("../ocaml_parse.zig");

/// Reads an OCaml `%S` literal.
fn unquote(buf: []u8, s: []const u8) []const u8 {
    std.debug.assert(s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"');
    var n: usize = 0;
    var i: usize = 1;
    while (i < s.len - 1) : (i += 1) {
        var c = s[i];
        if (c == '\\') {
            i += 1;
            c = switch (s[i]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                'b' => 8,
                '0'...'9' => blk: {
                    const v = std.fmt.parseInt(u8, s[i .. i + 3], 10) catch unreachable;
                    i += 2;
                    break :blk v;
                },
                else => s[i],
            };
        }
        buf[n] = c;
        n += 1;
    }
    return buf[0..n];
}

test "Ipaddr.with_port_of_string and to_string match the OCaml library" {
    var lines = std.mem.splitScalar(u8, @embedFile("ipaddr_golden.tsv"), '\n');
    var checked: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var cols = std.mem.splitScalar(u8, line, '\t');
        var in_buf: [128]u8 = undefined;
        const input = unquote(&in_buf, cols.next().?);
        const kind = cols.next().?;
        const got = ipaddr.withPortOfString(1700, input);
        errdefer std.debug.print("input {s}\n", .{line});
        if (std.mem.eql(u8, kind, "ok")) {
            const ok = switch (got) {
                .ok => |v| v,
                .err => |m| {
                    std.debug.print("unexpected error: {s}\n", .{m.text()});
                    return error.TestUnexpectedResult;
                },
            };
            var shown: [64]u8 = undefined;
            try std.testing.expectEqualStrings(cols.next().?, try std.fmt.bufPrint(&shown, "{f}", .{ok.ip}));
            try std.testing.expectEqual(try std.fmt.parseInt(i64, cols.next().?, 10), ok.port);
        } else {
            var msg_buf: [256]u8 = undefined;
            const want = unquote(&msg_buf, cols.next().?);
            switch (got) {
                .ok => return error.TestUnexpectedResult,
                .err => |m| try std.testing.expectEqualStrings(want, m.text()),
            }
        }
        checked += 1;
    }
    try std.testing.expect(checked >= 50);
}

/// `%h` output: `0x1.4p+2`, `-0x0p+0`, `infinity`, `nan`.
fn parseHexFloat(s: []const u8) !f64 {
    if (std.mem.eql(u8, s, "infinity")) return std.math.inf(f64);
    if (std.mem.eql(u8, s, "-infinity")) return -std.math.inf(f64);
    if (std.mem.eql(u8, s, "nan")) return std.math.nan(f64);
    return std.fmt.parseFloat(f64, s);
}

test "int_of_string_opt and float_of_string_opt match OCaml" {
    var lines = std.mem.splitScalar(u8, @embedFile("ocaml_parse_golden.tsv"), '\n');
    var checked: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        errdefer std.debug.print("input {s}\n", .{line});
        var cols = std.mem.splitScalar(u8, line, '\t');
        var in_buf: [128]u8 = undefined;
        const input = unquote(&in_buf, cols.next().?);
        const want_int = cols.next().?;
        const want_float = cols.next().?;
        const got_int = ocaml_parse.intOfString(input);
        if (std.mem.eql(u8, want_int, "none")) {
            try std.testing.expectEqual(@as(?i64, null), got_int);
        } else {
            try std.testing.expectEqual(@as(?i64, try std.fmt.parseInt(i64, want_int, 10)), got_int);
        }
        const got_float = ocaml_parse.floatOfString(input);
        if (std.mem.eql(u8, want_float, "none")) {
            try std.testing.expectEqual(@as(?f64, null), got_float);
        } else {
            const want = try parseHexFloat(want_float);
            const got = got_float orelse return error.TestUnexpectedResult;
            if (std.math.isNan(want)) {
                try std.testing.expect(std.math.isNan(got));
            } else {
                try std.testing.expectEqual(want, got);
            }
        }
        checked += 1;
    }
    try std.testing.expect(checked >= 45);
}

test "%S quoting" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\n\\001\\255\"", try std.fmt.bufPrint(&buf, "{f}", .{ocaml_parse.quoted("a\"b\\c\n\x01\xff")}));
}
