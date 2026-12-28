//! The multi-application command line (`bin/cli.ml`): `tagline lns …` and
//! `tagline lorawan …` (PORTING D2).
//!
//! `root` is the OCaml `cli` tree, which the Cmdliner tests compare byte for
//! byte. The `tagline` executable parses a larger tree (`src/app/cli.zig`,
//! which adds `serve`) and hands the LNS commands to `prepareRun` and
//! `execute`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const argv = @import("argv");
const lorawan = @import("lorawan_cli.zig").Command;
const lns = @import("cli/command.zig");
const lns_serve = @import("cli/serve.zig");
const lns_init = @import("cli/init.zig");

/// The `lns` application with its validated serve command.
pub const lns_cmd: argv.Command = lns.cmd;
/// The `lorawan` application.
pub const lorawan_cmd: *const argv.Command = &lorawan.cmd;

pub fn root(prog: []const u8) argv.Command {
    return .{
        .name = prog,
        .doc = "Multi-application command line",
        .children = &.{ &lns_cmd, &lorawan.cmd },
    };
}

fn writeAll(fd: c_int, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const n = std.c.write(fd, bytes[off..].ptr, bytes.len - off);
        if (n <= 0) return;
        off += @intCast(n);
    }
}

/// What to do after the command line was read.
pub const Prepared = union(enum) {
    /// Help or a usage error was written: exit with this status.
    exit: u8,
    lorawan_serve: lorawan.ServeArgs,
    lns_serve: @import("cli/config.zig").Config,
    lns_init: lns.InitArgs,
    lns,
};

/// Reads the command line; help goes to `out` and usage errors to `err`.
/// Results borrow from `arena` and `args`.
pub fn prepare(arena: Allocator, prog: []const u8, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) (Allocator.Error || std.Io.Writer.Error)!Prepared {
    const top = try arena.create(argv.Command);
    top.* = root(prog);
    switch (try argv.parse(arena, top, args)) {
        .help => |path| {
            try argv.writeHelp(arena, out, prog, path);
            return .{ .exit = argv.exit_ok };
        },
        .usage => |u| {
            try argv.writeUsageError(err, prog, u.path, u.message);
            return .{ .exit = argv.exit_usage };
        },
        .run => |r| return prepareRun(prog, r.path, r.matches, err),
    }
}

/// The `lns` or `lorawan` command that `path` resolved to: its arguments,
/// or the exit status after a usage error written to `err`.
pub fn prepareRun(prog: []const u8, path: argv.Path, run_matches: argv.Matches, err: *std.Io.Writer) (Allocator.Error || std.Io.Writer.Error)!Prepared {
    if (path.len >= 2 and std.mem.eql(u8, path.items[1].name, lns.cmd.name)) {
        var matches = run_matches;
        if (path.len >= 3 and std.mem.eql(u8, path.items[2].name, lns.init_cmd.name)) {
            const args_init = lns.initArgs(&matches) catch |e| switch (e) {
                error.Usage => {
                    try argv.writeUsageError(err, prog, path, matches.message);
                    return .{ .exit = argv.exit_usage };
                },
                error.OutOfMemory => return error.OutOfMemory,
            };
            return .{ .lns_init = args_init };
        }
        if (path.len < 3 or !std.mem.eql(u8, path.items[2].name, lns.serve_cmd.name)) return .lns;
        const config = lns.serveArgs(&matches) catch |e| switch (e) {
            error.Usage => {
                try argv.writeUsageError(err, prog, path, matches.message);
                return .{ .exit = argv.exit_usage };
            },
            error.OutOfMemory => return error.OutOfMemory,
        };
        return .{ .lns_serve = config };
    }
    if (path.len < 2 or path.items[1] != &lorawan.cmd) return .lns;
    var matches = run_matches;
    const serve = lorawan.serveArgs(&matches) catch |e| switch (e) {
        error.Usage => {
            try argv.writeUsageError(err, prog, path, matches.message);
            return .{ .exit = argv.exit_usage };
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    return .{ .lorawan_serve = serve };
}

/// `Cmd.eval'`: the exit status.
pub fn main(gpa: Allocator, prog: []const u8, args: []const []const u8) u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    const prepared = prepare(arena, prog, args, &out.writer, &err.writer) catch return argv.exit_internal;
    writeAll(1, out.written());
    writeAll(2, err.written());
    return execute(gpa, prog, prepared);
}

/// Runs what `prepare` or `prepareRun` returned: the exit status.
pub fn execute(gpa: Allocator, prog: []const u8, prepared: Prepared) u8 {
    return switch (prepared) {
        .exit => |code| code,
        .lorawan_serve => |a| lorawan.runServe(gpa, a),
        .lns_serve => |config| lns_serve.run(gpa, config),
        .lns_init => |a| blk: {
            lns_init.run(gpa, a.db, a.key_file) catch |e| {
                var message: [256]u8 = undefined;
                const rendered = std.fmt.bufPrint(&message, "lns init: {s}\n", .{lns_init.message(e)}) catch "lns init failed\n";
                writeAll(2, rendered);
                break :blk 1;
            };
            break :blk 0;
        },
        .lns => blk: {
            var message: [256]u8 = undefined;
            writeAll(2, std.fmt.bufPrint(&message, "{s}: the lns application is not available in this build\n", .{prog}) catch "the lns application is not available in this build\n");
            break :blk 1;
        },
    };
}

// PORT STATUS
// source: bin/cli.ml
// status: partial: `lorawan` and `lns init` are dispatched; `lns serve`
//   lifecycle remains in progress
// divergences: the program name is the executable's (`tagline`), not `cli`
