//! System-call failures as OCaml's `Unix.Unix_error (e, function, arg)`,
//! and the few libc functions `std.c` does not declare. Used only by the
//! `lorawan_cli` modules (PORTING §5: `unix` → `std.posix`/libc here only).

const std = @import("std");
const fs = @import("../../../lib/fs.zig");

pub extern "c" fn strerror(errnum: c_int) [*:0]const u8;
pub extern "c" fn lockf(fd: c_int, cmd: c_int, len: std.c.off_t) c_int;
pub extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
pub extern "c" fn unsetenv(name: [*:0]const u8) c_int;

pub const F_ULOCK = 0;
pub const F_TLOCK = 2;

pub fn errno() c_int {
    return std.c._errno().*;
}

/// `Unix_error (code, function, arg)`; `arg` is borrowed.
pub const Error = struct {
    code: c_int,
    function: []const u8,
    arg: []const u8 = "",

    pub fn last(function: []const u8, arg: []const u8) Error {
        return .{ .code = errno(), .function = function, .arg = arg };
    }

    /// The failure of an `fs` call.
    pub fn of(err: fs.Error, function: []const u8, arg: []const u8) Error {
        return .{ .code = @backingInt(fs.errnoOf(err)), .function = function, .arg = arg };
    }

    /// `Unix.error_message`.
    pub fn message(self: Error) []const u8 {
        return std.mem.span(strerror(self.code));
    }

    /// "function arg: message" (the handover form; the arg is left out
    /// when empty).
    pub fn format(self: Error, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(self.function);
        if (self.arg.len > 0) try w.print(" {s}", .{self.arg});
        try w.print(": {s}", .{self.message()});
    }
};

/// `Unix.getenv`, borrowing the environment.
pub fn getenv(name: [*:0]const u8) ?[]const u8 {
    return if (std.c.getenv(name)) |v| std.mem.span(v) else null;
}

/// `Unix.unsetenv`, ignoring failures.
pub fn unset(name: [*:0]const u8) void {
    _ = unsetenv(name);
}

pub fn joinZ(buf: []u8, dir: []const u8, name: []const u8) error{NameTooLong}![:0]const u8 {
    // `Filename.concat`: a separator unless `dir` already ends with one.
    const sep: []const u8 = if (dir.len > 0 and dir[dir.len - 1] == '/') "" else "/";
    return std.fmt.bufPrintSentinel(buf, "{s}{s}{s}", .{ dir, sep, name }, 0) catch error.NameTooLong;
}
