//! Byte-exact OCaml number formatting (glibc printf semantics).
//!
//! Zig's `{e:.N}` pads its shortest round-trip digits with zeros, so it is
//! not `%.Ng` (e.g. 0.1 → "0.10000000000000001" needs the exact binary
//! value). `formatG` computes the exact decimal expansion with big integers
//! on a stack buffer and rounds half-to-even, as glibc does.

const std = @import("std");
const big = std.math.big.int.Managed;

/// Exact significant digits: `digits` holds `precision` decimal digits of
/// |x| rounded half-to-even, and |x| ≈ 0.d₁d₂… × 10^(exponent+1).
const Digits = struct {
    buf: [40]u8 = undefined,
    len: usize = 0,
    exponent: i32 = 0,

    fn slice(self: *const Digits) []const u8 {
        return self.buf[0..self.len];
    }
};

fn exactDigits(x: f64, precision: usize) Digits {
    std.debug.assert(x > 0 and std.math.isFinite(x) and precision >= 1 and precision <= 40);
    var stack: [16 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&stack);
    const gpa = fba.allocator();

    const bits: u64 = @bitCast(x);
    const raw_exp: i32 = @intCast((bits >> 52) & 0x7ff);
    const frac: u64 = bits & ((@as(u64, 1) << 52) - 1);
    const mantissa: u64 = if (raw_exp == 0) frac else frac | (@as(u64, 1) << 52);
    const e2: i32 = (if (raw_exp == 0) @as(i32, 1) else raw_exp) - 1075;

    var k: i32 = @intFromFloat(@floor(std.math.log10(x)));
    const p: i32 = @intCast(precision);
    var out: Digits = .{};
    var attempts: usize = 0;
    while (true) : (attempts += 1) {
        std.debug.assert(attempts < 4);
        const s = p - 1 - k; // scale: q = round(x * 10^s)
        var num = big.initSet(gpa, mantissa) catch unreachable;
        var den = big.initSet(gpa, 1) catch unreachable;
        var ten = big.initSet(gpa, 10) catch unreachable;
        var pow = big.init(gpa) catch unreachable;
        if (e2 > 0) num.shiftLeft(&num, @intCast(e2)) catch unreachable;
        if (e2 < 0) den.shiftLeft(&den, @intCast(-e2)) catch unreachable;
        if (s != 0) {
            pow.pow(&ten, @intCast(@abs(s))) catch unreachable;
            if (s > 0) num.mul(&num, &pow) catch unreachable else den.mul(&den, &pow) catch unreachable;
        }
        var q = big.init(gpa) catch unreachable;
        var r = big.init(gpa) catch unreachable;
        q.divFloor(&r, &num, &den) catch unreachable;
        // Bounds: 10^(p-1) <= q < 10^p, else k was off by one.
        var lower = big.init(gpa) catch unreachable;
        lower.pow(&ten, @intCast(p - 1)) catch unreachable;
        var upper = big.init(gpa) catch unreachable;
        upper.mul(&lower, &ten) catch unreachable;
        if (q.order(lower) == .lt) {
            k -= 1;
            fba.reset();
            continue;
        }
        if (q.order(upper) != .lt) {
            k += 1;
            fba.reset();
            continue;
        }
        // Round half to even on the exact remainder.
        r.shiftLeft(&r, 1) catch unreachable;
        const cmp = r.order(den);
        const odd = q.isOdd();
        if (cmp == .gt or (cmp == .eq and odd)) {
            q.addScalar(&q, 1) catch unreachable;
            if (q.order(upper) == .eq) {
                q.copy(lower.toConst()) catch unreachable;
                k += 1;
            }
        }
        const text = q.toString(gpa, 10, .lower) catch unreachable;
        std.debug.assert(text.len == precision);
        @memcpy(out.buf[0..text.len], text);
        out.len = text.len;
        out.exponent = k;
        return out;
    }
}

/// `Printf.sprintf "%.<precision>g" x`. Writes into `buf` (64 bytes suffice).
pub fn formatG(buf: []u8, x: f64, precision: usize) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    writeG(&w, x, precision) catch unreachable;
    return w.buffered();
}

pub fn writeG(w: *std.Io.Writer, x: f64, precision_in: usize) std.Io.Writer.Error!void {
    const precision = @max(precision_in, 1);
    if (std.math.isNan(x)) return w.writeAll(if (std.math.signbit(x)) "-nan" else "nan");
    if (std.math.isInf(x)) return w.writeAll(if (x < 0) "-inf" else "inf");
    if (std.math.signbit(x)) try w.writeByte('-');
    const a = @abs(x);
    if (a == 0) return w.writeByte('0');
    const d = exactDigits(a, precision);
    var digits = d.slice();
    const k = d.exponent;
    if (k < -4 or k >= @as(i32, @intCast(precision))) {
        // Exponential: strip trailing zeros of the fraction.
        var end = digits.len;
        while (end > 1 and digits[end - 1] == '0') end -= 1;
        try w.writeByte(digits[0]);
        if (end > 1) {
            try w.writeByte('.');
            try w.writeAll(digits[1..end]);
        }
        try w.writeByte('e');
        try w.writeByte(if (k < 0) '-' else '+');
        const mag: u32 = @intCast(@abs(k));
        if (mag < 10) try w.writeByte('0');
        try w.print("{d}", .{mag});
        return;
    }
    // Fixed notation with precision - 1 - k fraction digits, zeros stripped.
    var end = digits.len;
    if (k >= 0) {
        const int_len: usize = @intCast(k + 1);
        while (end > int_len and digits[end - 1] == '0') end -= 1;
        try w.writeAll(digits[0..int_len]);
        if (end > int_len) {
            try w.writeByte('.');
            try w.writeAll(digits[int_len..end]);
        }
    } else {
        while (end > 0 and digits[end - 1] == '0') end -= 1;
        digits = digits[0..end];
        try w.writeAll("0.");
        for (0..@intCast(-k - 1)) |_| try w.writeByte('0');
        try w.writeAll(digits);
    }
}

/// `Printf.sprintf "%.<decimals>f" x`, into `buf`; like `snprintf`, the
/// text is cut at `buf.len` (64 bytes suffice below 1e40).
pub fn formatF(buf: []u8, x: f64, decimals: usize) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    // A fixed writer fails only when `buf` is full: the text is cut there.
    writeF(&w, x, decimals) catch |err| switch (err) {
        error.WriteFailed => {},
    };
    return w.buffered();
}

/// `%.<decimals>f`: the exact binary value rounded half-to-even to
/// `decimals` fraction digits, as glibc does.
pub fn writeF(w: *std.Io.Writer, x: f64, decimals: usize) std.Io.Writer.Error!void {
    if (std.math.isNan(x)) return w.writeAll(if (std.math.signbit(x)) "-nan" else "nan");
    if (std.math.isInf(x)) return w.writeAll(if (x < 0) "-inf" else "inf");
    if (std.math.signbit(x)) try w.writeByte('-');
    var stack: [16 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&stack);
    const gpa = fba.allocator();

    // |x| = mantissa × 2^e2; q = round(|x| × 10^decimals).
    const bits: u64 = @bitCast(@abs(x));
    const raw_exp: i32 = @intCast((bits >> 52) & 0x7ff);
    const frac: u64 = bits & ((@as(u64, 1) << 52) - 1);
    const mantissa: u64 = if (raw_exp == 0) frac else frac | (@as(u64, 1) << 52);
    const e2: i32 = (if (raw_exp == 0) @as(i32, 1) else raw_exp) - 1075;
    var num = big.initSet(gpa, mantissa) catch unreachable;
    var den = big.initSet(gpa, 1) catch unreachable;
    if (e2 > 0) num.shiftLeft(&num, @intCast(e2)) catch unreachable;
    if (e2 < 0) den.shiftLeft(&den, @intCast(-e2)) catch unreachable;
    if (decimals > 0) {
        var ten = big.initSet(gpa, 10) catch unreachable;
        var pow = big.init(gpa) catch unreachable;
        pow.pow(&ten, @intCast(decimals)) catch unreachable;
        num.mul(&num, &pow) catch unreachable;
    }
    var q = big.init(gpa) catch unreachable;
    var r = big.init(gpa) catch unreachable;
    q.divFloor(&r, &num, &den) catch unreachable;
    r.shiftLeft(&r, 1) catch unreachable;
    const cmp = r.order(den);
    if (cmp == .gt or (cmp == .eq and q.isOdd())) q.addScalar(&q, 1) catch unreachable;

    const text = q.toString(gpa, 10, .lower) catch unreachable;
    if (decimals == 0) return w.writeAll(text);
    if (text.len <= decimals) {
        try w.writeAll("0.");
        for (0..decimals - text.len) |_| try w.writeByte('0');
        return w.writeAll(text);
    }
    try w.writeAll(text[0 .. text.len - decimals]);
    try w.writeByte('.');
    try w.writeAll(text[text.len - decimals ..]);
}

/// `Stdlib.string_of_float`: `%.12g`, plus "." when the text has no '.',
/// 'e' or letters (nan/inf).
pub fn writeStringOfFloat(w: *std.Io.Writer, x: f64) std.Io.Writer.Error!void {
    var buf: [64]u8 = undefined;
    const s = formatG(&buf, x, 12);
    try w.writeAll(s);
    for (s) |c| if (c == '.' or c == 'e' or c == 'n' or c == 'i') return;
    try w.writeByte('.');
}

/// `Printf "%S"`: the string quoted, with `String.escaped` escapes.
pub fn writeEscapedString(w: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        '\r' => try w.writeAll("\\r"),
        0x08 => try w.writeAll("\\b"),
        ' '...'!', '#'...'[', ']'...'~' => try w.writeByte(c),
        else => try w.print("\\{d:0>3}", .{c}),
    };
    try w.writeByte('"');
}

test "writeEscapedString matches %S" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeEscapedString(&w, "a\"\\\n\t\r\x08\x01\xff~");
    try std.testing.expectEqualStrings("\"a\\\"\\\\\\n\\t\\r\\b\\001\\255~\"", w.buffered());
}

test "formatG matches glibc %.16g and %.17g (captured from OCaml)" {
    const cases = [_]struct { f64, []const u8, []const u8 }{
        .{ 0.0, "0", "0" },
        .{ -0.0, "-0", "-0" },
        .{ 1.0, "1", "1" },
        .{ -2.5, "-2.5", "-2.5" },
        .{ 0.1, "0.1", "0.10000000000000001" },
        .{ 1e21, "1e+21", "1e+21" },
        .{ 1e22, "1e+22", "1e+22" },
        .{ 1.5e-7, "1.5e-07", "1.4999999999999999e-07" },
        .{ 123456789012345678.0, "1.234567890123457e+17", "1.2345678901234568e+17" },
        .{ 3.14159265358979, "3.14159265358979", "3.14159265358979" },
        .{ 1e-5, "1e-05", "1.0000000000000001e-05" },
        .{ 0.0001, "0.0001", "0.0001" },
        .{ 100.0, "100", "100" },
        .{ 1e16, "1e+16", "10000000000000000" },
        .{ 1e15, "1000000000000000", "1000000000000000" },
        .{ 1152921504606846976.0, "1.152921504606847e+18", "1.152921504606847e+18" },
        .{ 5e-324, "4.940656458412465e-324", "4.9406564584124654e-324" },
        .{ 1.7976931348623157e308, "1.797693134862316e+308", "1.7976931348623157e+308" },
        .{ 0.30000000000000004, "0.3", "0.30000000000000004" },
        .{ 9007199254740992.0, "9007199254740992", "9007199254740992" },
        .{ 12.5, "12.5", "12.5" },
        .{ -1e-10, "-1e-10", "-1e-10" },
    };
    var buf: [64]u8 = undefined;
    for (cases) |c| {
        try std.testing.expectEqualStrings(c[1], formatG(&buf, c[0], 16));
        try std.testing.expectEqualStrings(c[2], formatG(&buf, c[0], 17));
    }
    // Ties round half to even on the exact binary value.
    try std.testing.expectEqualStrings("2", formatG(&buf, 2.5, 1));
    try std.testing.expectEqualStrings("4", formatG(&buf, 3.5, 1));
    try std.testing.expectEqualStrings("0.1", formatG(&buf, 0.125, 1));
}

test "formatF matches glibc %.Nf" {
    const cases = [_]struct { f64, usize, []const u8 }{
        .{ 0.15, 1, "0.1" },
        .{ 0.25, 1, "0.2" },
        .{ 0.35, 1, "0.3" },
        .{ -0.04, 1, "-0.0" },
        .{ 2.5, 0, "2" },
        .{ 3.5, 0, "4" },
        .{ 7.25, 1, "7.2" },
        .{ -12.75, 1, "-12.8" },
        .{ 1e21, 1, "1000000000000000000000.0" },
        .{ 0.0, 1, "0.0" },
        .{ -0.0, 1, "-0.0" },
        .{ -9.5, 1, "-9.5" },
        .{ 123.456, 2, "123.46" },
        .{ 0.005, 2, "0.01" },
        .{ 1e-7, 3, "0.000" },
        .{ std.math.nan(f64), 1, "nan" },
        .{ -std.math.inf(f64), 1, "-inf" },
    };
    var buf: [64]u8 = undefined;
    for (cases) |c| try std.testing.expectEqualStrings(c[2], formatF(&buf, c[0], c[1]));
    var small: [4]u8 = undefined;
    try std.testing.expectEqualStrings("123.", formatF(&small, 123.456, 2));
}

test "string_of_float" {
    var buf: [64]u8 = undefined;
    const cases = [_]struct { f64, []const u8 }{ .{ 1.0, "1." }, .{ 0.1, "0.1" }, .{ 1e100, "1e+100" }, .{ -3.0, "-3." } };
    for (cases) |c| {
        var w: std.Io.Writer = .fixed(&buf);
        try writeStringOfFloat(&w, c[0]);
        try std.testing.expectEqualStrings(c[1], w.buffered());
    }
}
