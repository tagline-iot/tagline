//! Checked forward cursor over immutable wire bytes. Errors leave the cursor
//! at the start of the attempted operation.
//!
//! Port of lib/wiretype/reader.ml.

const std = @import("std");
const Schema = @import("schema.zig");
const bits_ = @import("cursor_bits.zig");
const Result = @import("../result.zig").Result;

const Reader = @This();

input: []const u8,
offset: usize = 0,

/// A byte-aligned location has no bit offset. A member's bit offset is
/// relative to the most significant bit of the endian-adjusted container.
pub const Position = struct { byte_offset: usize, bit_offset: ?usize = null };

/// Member widths start at one for unsigned and two for signed fields.
pub const BitField = struct { bits: usize, signed: bool };

pub const Error = union(enum) {
    invalid_width: Position,
    invalid_layout: Position,
    invalid_length: Position,
    truncated: Position,
};

/// Starts at byte zero.
pub fn init(input: []const u8) Reader {
    return .{ .input = input };
}

/// Current byte-aligned position.
pub fn position(self: *const Reader) Position {
    return .{ .byte_offset = self.offset };
}

/// Number of unread bytes.
pub fn remaining(self: *const Reader) usize {
    return self.input.len - self.offset;
}

/// Reads exactly `length` bytes (borrowed from the input).
pub fn readBytes(self: *Reader, length: i64) Result([]const u8, Error) {
    if (length < 0) return .{ .err = .{ .invalid_length = self.position() } };
    if (length > self.remaining()) return .{ .err = .{ .truncated = self.position() } };
    const n: usize = @intCast(length);
    const value = self.input[self.offset..][0..n];
    self.offset += n;
    return .{ .ok = value };
}

/// Reads an 8, 16, 24, 32, 40 or 48-bit integer.
pub fn readInt(self: *Reader, endian: Schema.ByteOrder, bits: usize, signed: bool) Result(i64, Error) {
    if (!bits_.byteWidth(bits)) return .{ .err = .{ .invalid_width = self.position() } };
    const bytes = bits / 8;
    if (bytes > self.remaining()) return .{ .err = .{ .truncated = self.position() } };
    var value: i64 = 0;
    for (0..bytes) |index| {
        const byte: i64 = self.input[self.offset + index];
        value |= byte << bits_.byteShift(endian, bytes, index);
    }
    self.offset += bytes;
    return .{ .ok = bits_.extend(@intCast(bits), signed, value) };
}

pub const Member = struct { value: i64, position: Position };

/// Reads an 8, 16, 24 or 32-bit container into `out` (one per field, in
/// declaration order). Widths must fill the container.
pub fn readGroup(self: *Reader, endian: Schema.ByteOrder, order: Schema.BitOrder, bits: usize, fields: []const BitField, out: []Member) Result([]Member, Error) {
    const start = self.position();
    if (!bits_.containerWidth(bits)) return .{ .err = .{ .invalid_width = start } };
    var shifts: [32]u6 = undefined;
    var used: usize = 0;
    for (fields, 0..) |field, i| {
        if (field.bits < @as(usize, if (field.signed) 2 else 1) or field.bits > bits - used) return .{ .err = .{ .invalid_layout = start } };
        shifts[i] = bits_.memberShift(order, bits, used, field.bits);
        used += field.bits;
    }
    if (used != bits) return .{ .err = .{ .invalid_layout = start } };
    const container = switch (self.readInt(endian, bits, false)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    for (fields, 0..) |field, i| {
        const shift = shifts[i];
        const value = @as(i64, @bitCast(@as(u64, @bitCast(container)) >> shift)) & bits_.mask(@intCast(field.bits));
        out[i] = .{
            .value = bits_.extend(@intCast(field.bits), field.signed, value),
            .position = .{ .byte_offset = start.byte_offset, .bit_offset = bits - shift - field.bits },
        };
    }
    return .{ .ok = out[0..fields.len] };
}

// PORT STATUS
// source: lib/wiretype/reader.ml (+ .mli)
// status: complete
// divergences: bytes borrow the input; read_group writes into a caller
//   slice (≤ 32 members by layout).
