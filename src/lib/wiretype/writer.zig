//! Checked append cursor over a buffer. An error leaves the buffer
//! unchanged.
//!
//! Port of lib/wiretype/writer.ml.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Schema = @import("schema.zig");
const Reader = @import("reader.zig");
const bits_ = @import("cursor_bits.zig");
const Buffer = @import("../compat/buffer.zig");
const Result = @import("../result.zig").Result;

const Writer = @This();

buffer: *Buffer,

pub const Error = union(enum) {
    invalid_width: Reader.Position,
    invalid_layout: Reader.Position,
    out_of_range: Reader.Position,
    too_long: Reader.Position,
};

/// OCaml's `Sys.max_string_length` on 64-bit.
const max_string_length: usize = (1 << 57) - 9;

/// Appends to the supplied buffer, starting at its current length.
pub fn init(buffer: *Buffer) Writer {
    return .{ .buffer = buffer };
}

/// Current byte-aligned position, from the beginning of the buffer.
pub fn position(self: *const Writer) Reader.Position {
    return .{ .byte_offset = self.buffer.length() };
}

fn fitsBuffer(self: *const Writer, length: usize) bool {
    return length <= max_string_length - self.buffer.length();
}

/// Appends all bytes, subject to the maximum buffer length.
pub fn writeBytes(self: *Writer, value: []const u8) Allocator.Error!Result(void, Error) {
    if (!self.fitsBuffer(value.len)) return .{ .err = .{ .too_long = self.position() } };
    try self.buffer.addSlice(value);
    return .{ .ok = {} };
}

/// Appends an 8, 16, 24, 32, 40 or 48-bit integer.
pub fn writeInt(self: *Writer, endian: Schema.ByteOrder, bits: usize, signed: bool, value: i64) Allocator.Error!Result(void, Error) {
    if (!bits_.byteWidth(bits)) return .{ .err = .{ .invalid_width = self.position() } };
    if (!bits_.fits(@intCast(bits), signed, value)) return .{ .err = .{ .out_of_range = self.position() } };
    const bytes = bits / 8;
    if (!self.fitsBuffer(bytes)) return .{ .err = .{ .too_long = self.position() } };
    var encoded: [6]u8 = undefined;
    for (0..bytes) |index| {
        const shift = bits_.byteShift(endian, bytes, index);
        encoded[index] = @truncate(@as(u64, @bitCast(value)) >> shift);
    }
    return self.writeBytes(encoded[0..bytes]);
}

pub const Member = struct { field: Reader.BitField, value: i64 };

/// Appends an 8, 16, 24 or 32-bit container. Widths must fill the
/// container. An out-of-range member reports its location in the container.
pub fn writeGroup(self: *Writer, endian: Schema.ByteOrder, order: Schema.BitOrder, bits: usize, members: []const Member) Allocator.Error!Result(void, Error) {
    const start = self.position();
    if (!bits_.containerWidth(bits)) return .{ .err = .{ .invalid_width = start } };
    var used: usize = 0;
    var container: i64 = 0;
    for (members) |m| {
        const width = m.field.bits;
        if (width < @as(usize, if (m.field.signed) 2 else 1) or width > bits - used) return .{ .err = .{ .invalid_layout = start } };
        const shift = bits_.memberShift(order, bits, used, width);
        if (!bits_.fits(@intCast(width), m.field.signed, m.value)) {
            return .{ .err = .{ .out_of_range = .{ .byte_offset = start.byte_offset, .bit_offset = bits - shift - width } } };
        }
        container |= (m.value & bits_.mask(@intCast(width))) << shift;
        used += width;
    }
    if (used != bits) return .{ .err = .{ .invalid_layout = start } };
    return self.writeInt(endian, bits, false, container);
}

// PORT STATUS
// source: lib/wiretype/writer.ml (+ .mli)
// status: complete
// divergences: OCaml's Buffer.t → compat Buffer; appends may fail with
//   Allocator.Error.
