const std = @import("std");

/// A formatted message in a fixed buffer, for failures reported without an
/// allocator. Text over `capacity` bytes is cut.
pub fn Message(comptime capacity: usize) type {
    return struct {
        const Self = @This();

        buf: [capacity]u8 = undefined,
        len: usize = 0,

        pub fn text(self: *const Self) []const u8 {
            return self.buf[0..self.len];
        }

        pub fn set(self: *Self, comptime fmt: []const u8, args: anytype) void {
            self.len = if (std.fmt.bufPrint(&self.buf, fmt, args)) |t| t.len else |_| self.buf.len;
        }
    };
}

test "a message keeps what fits" {
    var message: Message(4) = .{};
    message.set("{d}", .{12});
    try std.testing.expectEqualStrings("12", message.text());
    message.set("{s}", .{"abcdef"});
    try std.testing.expectEqualStrings("abcd", message.text());
}
