//! Canonical wiretype/1 decimal descriptor literals.
//!
//! Port of lib/wiretype/decimal.ml. A `Decimal` is its canonical spelling.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("../result.zig").Result;

pub const Decimal = []const u8;

pub const Error = enum { invalid_decimal, too_many_digits };

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

/// Validates the canonical spelling and the 18 significant digit limit.
/// The result borrows `value`.
pub fn ofString(value: []const u8) Result(Decimal, Error) {
    const length = value.len;
    const start: usize = if (length > 0 and value[0] == '-') 1 else 0;
    if (start == length or !isDigit(value[start])) return .{ .err = .invalid_decimal };
    var fraction = false;
    var significant: usize = 0;
    var index = start;
    while (index < length) : (index += 1) {
        const c = value[index];
        if (isDigit(c)) {
            if (!fraction and index > start and value[start] == '0') return .{ .err = .invalid_decimal };
            if (!(significant == 0 and c == '0')) significant += 1;
        } else if (c == '.' and !fraction and index + 1 < length) {
            fraction = true;
        } else return .{ .err = .invalid_decimal };
    }
    if ((fraction and value[length - 1] == '0') or (start == 1 and significant == 0)) return .{ .err = .invalid_decimal };
    if (significant > 18) return .{ .err = .too_many_digits };
    return .{ .ok = value };
}

/// Tests for the unique zero literal.
pub fn isZero(value: Decimal) bool {
    return std.mem.eql(u8, value, "0");
}

pub const zero: Decimal = "0";
pub const one: Decimal = "1";

pub const NormalizeError = enum { raw_out_of_range, result_too_long };

const Magnitude = struct { digits: []const u8, places: usize };
const Signed = struct { negative: bool, magnitude: Magnitude };

fn split(buf: []u8, literal: []const u8) Signed {
    const negative = literal[0] == '-';
    var n: usize = 0;
    var places: usize = 0;
    var fraction = false;
    for (literal[@intFromBool(negative)..]) |c| {
        if (c == '.') {
            fraction = true;
        } else {
            if (fraction) places += 1;
            if (n > 0 or c != '0') {
                buf[n] = c;
                n += 1;
            }
        }
    }
    return .{ .negative = negative, .magnitude = .{ .digits = buf[0..n], .places = places } };
}

/// A single digit times a wire integer, plus the carry, fits in i64.
fn multiply(buf: []u8, raw: i64, s: Signed) Signed {
    const digits = s.magnitude.digits;
    if (raw == 0 or digits.len == 0) return .{ .negative = false, .magnitude = .{ .digits = "", .places = 0 } };
    const factor: i64 = @intCast(@abs(raw));
    const product = buf[0 .. digits.len + 15];
    var output: usize = product.len;
    var input: usize = digits.len;
    var carry: i64 = 0;
    while (input > 0 or carry != 0) {
        const total = if (input == 0) carry else carry + factor * @as(i64, digits[input - 1] - '0');
        output -= 1;
        product[output] = @intCast('0' + @rem(total, 10));
        carry = @divTrunc(total, 10);
        if (input > 0) input -= 1;
    }
    return .{
        .negative = s.negative == (raw >= 0),
        .magnitude = .{ .digits = product[output..], .places = s.magnitude.places },
    };
}

/// Digit `index` (0 = least significant) of `m` aligned to `places`.
fn alignedDigit(m: Magnitude, places: usize, index: usize) u8 {
    const padding = places - m.places;
    if (index < padding) return 0;
    const i = index - padding;
    if (i >= m.digits.len) return 0;
    return m.digits[m.digits.len - i - 1] - '0';
}

fn alignedLength(m: Magnitude, places: usize) usize {
    return if (m.digits.len == 0) 0 else m.digits.len + places - m.places;
}

fn render(arena: Allocator, negative: bool, places: usize, digits: []const u8) Allocator.Error![]const u8 {
    const length = digits.len;
    var first: usize = 0;
    while (first < length and digits[first] == '0') first += 1;
    if (first == length) return "0";
    // `point` may be negative in OCaml (places > length); index by i64.
    const point: i64 = @as(i64, @intCast(length)) - @as(i64, @intCast(places));
    var last: i64 = @as(i64, @intCast(length)) - 1;
    while (last >= point and digits[@intCast(last)] == '0') last -= 1;
    var out: std.ArrayList(u8) = .empty;
    if (negative) try out.append(arena, '-');
    const start = @min(@as(i64, @intCast(first)), point - 1);
    var index = start;
    while (index <= last) : (index += 1) {
        if (index == point) try out.append(arena, '.');
        try out.append(arena, if (index < 0) '0' else digits[@intCast(index)]);
    }
    return out.items;
}

fn add(arena: Allocator, left: Signed, right: Signed) Allocator.Error!Result([]const u8, NormalizeError) {
    const places = @max(left.magnitude.places, right.magnitude.places);
    const left_length = alignedLength(left.magnitude, places);
    const right_length = alignedLength(right.magnitude, places);
    const subtract = left.negative != right.negative;
    const length = @max(left_length, right_length);
    var order: std.math.Order = .eq;
    var i = length;
    while (i > 0) : (i -= 1) {
        order = std.math.order(alignedDigit(left.magnitude, places, i - 1), alignedDigit(right.magnitude, places, i - 1));
        if (order != .eq) break;
    }
    const swap = subtract and (left_length < right_length or (left_length == right_length and order == .lt));
    const negative = if (swap) right.negative else left.negative;
    const first = if (swap) right.magnitude else left.magnitude;
    const second = if (swap) left.magnitude else right.magnitude;
    const digits = try arena.alloc(u8, length + 1);
    var carry: i32 = 0;
    for (0..length + 1) |index| {
        const other: i32 = alignedDigit(second, places, index);
        const total: i32 = @as(i32, alignedDigit(first, places, index)) + (if (subtract) -other else other) + carry;
        const digit = @mod(total + 10, 10);
        carry = @divExact(total - digit, 10);
        digits[length - index] = @intCast('0' + digit);
    }
    return .{ .ok = try render(arena, negative, places, digits) };
}

pub const Normalized = struct { decimal: []const u8, double: f64 };

/// Computes raw × scale + offset exactly for a signed or unsigned wire
/// integer of up to 48 bits. Returns the canonical decimal (in `arena`) and
/// its binary64 conversion, rounded to nearest, ties to even.
pub fn normalize(arena: Allocator, raw: i64, scale: Decimal, offset: Decimal) Allocator.Error!Result(Normalized, NormalizeError) {
    if (raw < -0x8000_0000_0000 or raw > 0xffff_ffff_ffff) return .{ .err = .raw_out_of_range };
    // Descriptor literals are short (≤ 18 significant digits plus zeros), but
    // leading fraction zeros are unbounded: size by the literal.
    const scale_buf = try arena.alloc(u8, scale.len);
    const offset_buf = try arena.alloc(u8, offset.len);
    const product_buf = try arena.alloc(u8, scale.len + 15);
    const product = multiply(product_buf, raw, split(scale_buf, scale));
    const exact = switch (try add(arena, product, split(offset_buf, offset))) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    return .{ .ok = .{ .decimal = exact, .double = std.fmt.parseFloat(f64, exact) catch unreachable } };
}

// PORT STATUS
// source: lib/wiretype/decimal.ml (+ .mli)
// status: complete
// divergences: t = borrowed canonical slice; normalize allocates in a
//   caller arena; the `Sys.max_string_length` guard of `add` (unreachable
//   for ≤ 1 KiB descriptors) is dropped.
