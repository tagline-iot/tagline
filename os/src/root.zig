//! The operating-system calls of the code base: processes, sockets on bare
//! descriptors, files and random bytes. It needs no event loop; code with
//! one uses the `uv` package for its handles.

const std = @import("std");
const linux = std.os.linux;

/// Starting and confining processes, descriptors, the environment.
pub const process = @import("process.zig");
/// Sockets kept as bare descriptors.
pub const socket = @import("socket.zig");
/// File-system calls `std.Io.Dir` does not cover.
pub const fs = @import("fs.zig");

/// Fills `buffer` from the kernel's random generator (`getrandom`), on the
/// calling thread. A system without one cannot keep secrets: it panics.
pub fn randomBytes(buffer: []u8) void {
    var filled: usize = 0;
    while (filled < buffer.len) {
        const rc = linux.getrandom(buffer[filled..].ptr, buffer.len - filled, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => filled += rc,
            .INTR => {},
            else => @panic("the system random generator failed"),
        }
    }
}

test {
    _ = process;
    _ = socket;
    _ = fs;
}

test "randomBytes fills the buffer" {
    var a: [32]u8 = @splat(0);
    var b: [32]u8 = @splat(0);
    randomBytes(&a);
    randomBytes(&b);
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
    randomBytes(&.{});
}
