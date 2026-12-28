const std = @import("std");
const argv = @import("argv");
const functions = @import("functions");
const uv = @import("uv");

const cli = @import("app/cli.zig");
const config_mod = @import("app/config.zig");
const logger_mod = @import("lib/logger.zig");

var gpa = std.heap.DebugAllocator(.{}){};
pub fn main(init: std.process.Init.Minimal) !u8 {
    // A function sandbox process (ADR-0007) is this binary re-executed:
    // it must not load configuration, open databases, or start threads.
    if (functions.sandbox.main(init.args.vector)) |status| return status;
    // libuv writes with plain `write`: a closed connection must fail the
    // write, not end the process.
    uv.ignoreBrokenPipe();
    defer _ = gpa.detectLeaks();
    const allocator = gpa.allocator();

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const vector = init.args.vector;
    const prog = std.fs.path.basename(std.mem.span(vector[0]));
    const args = try arena.alloc([]const u8, vector.len - 1);
    for (vector[1..], args) |a, *arg| arg.* = std.mem.span(a);

    var env_map = try config_mod.currentEnvMap(allocator);
    defer env_map.deinit();
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    const prepared = cli.prepare(allocator, arena, prog, args, .fromMap(&env_map), &out.writer, &err.writer) catch |e| switch (e) {
        error.OutOfMemory, error.WriteFailed => return argv.exit_internal,
        else => {
            logger_mod.err("config", "invalid_configuration", "the server configuration is invalid", .{ .error_name = @errorName(e) });
            return 1;
        },
    };
    writeAll(std.posix.STDOUT_FILENO, out.written());
    writeAll(std.posix.STDERR_FILENO, err.written());
    return cli.execute(allocator, prog, prepared);
}

fn writeAll(fd: c_int, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = std.c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return;
        rest = rest[@intCast(n)..];
    }
}
