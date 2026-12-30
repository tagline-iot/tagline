//! System-call failures as OCaml's `Unix.Unix_error (e, function, arg)`,
//! and OCaml's environment functions, for the `lorawan_cli` modules. The
//! calls themselves are in the `uv` package.

const std = @import("std");
const os = @import("os").process;
const fs = @import("os").fs;

/// `Unix_error (code, function, arg)`; `arg` is borrowed.
pub const Error = struct {
    code: c_int,
    function: []const u8,
    arg: []const u8 = "",

    /// The failure of an `fs` call.
    pub fn of(err: fs.Error, function: []const u8, arg: []const u8) Error {
        return .{ .code = @backingInt(fs.errnoOf(err)), .function = function, .arg = arg };
    }

    /// `Unix.error_message`.
    pub fn message(self: Error) []const u8 {
        return os.errorMessage(self.code);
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
    return os.getenv(std.mem.span(name));
}

/// `Unix.unsetenv`. `name` is a valid variable name (not empty, no `=`):
/// those are the only names `unsetenv` refuses.
pub fn unset(name: [*:0]const u8) void {
    os.unsetenv(std.mem.span(name)) catch unreachable;
}

pub fn joinZ(buf: []u8, dir: []const u8, name: []const u8) error{NameTooLong}![:0]const u8 {
    // `Filename.concat`: a separator unless `dir` already ends with one.
    const sep: []const u8 = if (dir.len > 0 and dir[dir.len - 1] == '/') "" else "/";
    return std.fmt.bufPrintSentinel(buf, "{s}{s}{s}", .{ dir, sep, name }, 0) catch error.NameTooLong;
}
