//! Internal integer and bit-container operations.
//!
//! Port of lib/wiretype/cursor_bits.ml.

const Schema = @import("schema.zig");

pub fn byteWidth(bits: u64) bool {
    return switch (bits) {
        8, 16, 24, 32, 40, 48 => true,
        else => false,
    };
}

pub fn containerWidth(bits: u64) bool {
    return switch (bits) {
        8, 16, 24, 32 => true,
        else => false,
    };
}

/// Low `bits` ones, for 1 ≤ bits ≤ 63.
pub fn mask(bits: u6) i64 {
    return (@as(i64, 1) << bits) - 1;
}

pub fn fits(bits: u6, signed: bool, value: i64) bool {
    const limit = @as(i64, 1) << (if (signed) bits - 1 else bits);
    const minimum: i64 = if (signed) -limit else 0;
    return value >= minimum and value < limit;
}

pub fn extend(bits: u6, signed: bool, value: i64) i64 {
    const sign = @as(i64, 1) << (bits - 1);
    return if (signed and value >= sign) value - (@as(i64, 1) << bits) else value;
}

pub fn byteShift(endian: Schema.ByteOrder, bytes: usize, index: usize) u6 {
    return @intCast(8 * switch (endian) {
        .big => bytes - 1 - index,
        .little => index,
    });
}

pub fn memberShift(order: Schema.BitOrder, width: usize, used: usize, bits: usize) u6 {
    return @intCast(switch (order) {
        .msb_first => width - used - bits,
        .lsb_first => used,
    });
}

// PORT STATUS
// source: lib/wiretype/cursor_bits.ml (+ .mli)
// status: complete
// divergences: widths typed u6 (≤ 48 by validation).
