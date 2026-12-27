//! OCaml `Stdlib.Buffer.t`: a growable byte buffer that owns its storage.
//!
//! Every append can fail with `error.OutOfMemory` (OCaml raised
//! `Out_of_memory`). `truncate` and `contents` mirror the OCaml functions the
//! port uses.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Buffer = @This();

gpa: Allocator,
list: std.ArrayList(u8) = .empty,

pub fn init(gpa: Allocator) Buffer {
    return .{ .gpa = gpa };
}

pub fn deinit(self: *Buffer) void {
    self.list.deinit(self.gpa);
    self.* = undefined;
}

pub fn length(self: *const Buffer) usize {
    return self.list.items.len;
}

/// Borrowed view, valid until the next append, reset or deinit.
pub fn contents(self: *const Buffer) []const u8 {
    return self.list.items;
}

/// Hands the bytes to the caller (who frees them with `gpa`) and empties the buffer.
pub fn toOwnedSlice(self: *Buffer) Allocator.Error![]u8 {
    return self.list.toOwnedSlice(self.gpa);
}

pub fn truncate(self: *Buffer, len: usize) void {
    std.debug.assert(len <= self.list.items.len);
    self.list.shrinkRetainingCapacity(len);
}

/// `Buffer.clear` / `Buffer.reset` (capacity is kept either way).
pub fn clear(self: *Buffer) void {
    self.list.clearRetainingCapacity();
}

pub fn addByte(self: *Buffer, byte: u8) Allocator.Error!void {
    try self.list.append(self.gpa, byte);
}

pub fn addSlice(self: *Buffer, bytes: []const u8) Allocator.Error!void {
    try self.list.appendSlice(self.gpa, bytes);
}

/// `add_int*_be` / `add_int*_le` for any integer width that is a whole number of bytes.
pub fn addInt(self: *Buffer, comptime T: type, value: T, endian: std.builtin.Endian) Allocator.Error!void {
    const n = @divExact(@bitSizeOf(T), 8);
    var bytes: [n]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, endian);
    try self.list.appendSlice(self.gpa, &bytes);
}

test "Buffer appends, truncates and hands over its bytes" {
    var b = Buffer.init(std.testing.allocator);
    defer b.deinit();
    try b.addSlice("ab");
    try b.addInt(u16, 0x0102, .big);
    try b.addInt(u24, 0x030405, .little);
    try std.testing.expectEqualSlices(u8, "ab\x01\x02\x05\x04\x03", b.contents());
    b.truncate(2);
    try b.addByte('c');
    const owned = try b.toOwnedSlice();
    defer std.testing.allocator.free(owned);
    try std.testing.expectEqualStrings("abc", owned);
    try std.testing.expectEqual(@as(usize, 0), b.length());
}
