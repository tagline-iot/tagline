//! The command line against Cmdliner's output, captured from the OCaml
//! `cli.exe` with NO_COLOR=1 TERM=dumb (program name `cli`):
//! - `errors.txt`, `errors2.txt`: "== ARGS", then stdout and stderr, then
//!   "rc=N". ARGS are separated by single spaces; an empty field joins the
//!   next one with a leading space (`--udp-queue  5` is `--udp-queue`, ` 5`).
//! - `help_*.txt`: `--help=plain` of the root, `lorawan` and
//!   `lorawan serve`.

const std = @import("std");
const cli_main = @import("../../cli_main.zig");
const argv = @import("../argv.zig");

const Run = struct { out: []const u8, err: []const u8, code: u8, ran: bool };

fn run(arena: std.mem.Allocator, args: []const []const u8) !Run {
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    const prepared = try cli_main.prepare(arena, "cli", args, &out.writer, &err.writer);
    return .{
        .out = out.written(),
        .err = err.written(),
        .code = if (prepared == .exit) prepared.exit else 0,
        .ran = prepared != .exit,
    };
}

fn splitArgs(arena: std.mem.Allocator, header: []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    if (header.len == 0) return list.items;
    var it = std.mem.splitScalar(u8, header, ' ');
    var pending_space = false;
    while (it.next()) |field| {
        if (field.len == 0) {
            pending_space = true;
            continue;
        }
        try list.append(arena, if (pending_space) try std.mem.concat(arena, u8, &.{ " ", field }) else field);
        pending_space = false;
    }
    return list.items;
}

fn checkFile(comptime name: []const u8) !usize {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const data = @embedFile(name);
    var cases: usize = 0;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, data, pos, "== ")) |start| {
        const header_end = std.mem.indexOfScalarPos(u8, data, start, '\n').?;
        const header = data[start + 3 .. header_end];
        const rc_at = std.mem.indexOfPos(u8, data, header_end, "\nrc=").?;
        const body = data[header_end + 1 .. rc_at + 1];
        const rc_end = std.mem.indexOfScalarPos(u8, data, rc_at + 1, '\n') orelse data.len;
        const rc = try std.fmt.parseInt(u8, data[rc_at + 4 .. rc_end], 10);
        pos = rc_end;
        const args = try splitArgs(arena, header);
        const got = try run(arena, args);
        errdefer std.debug.print("case: [{s}]\n", .{header});
        try std.testing.expect(!got.ran);
        try std.testing.expectEqual(rc, got.code);
        const printed = try std.mem.concat(arena, u8, &.{ got.out, got.err });
        try std.testing.expectEqualStrings(body, printed);
        cases += 1;
    }
    return cases;
}

test "usage errors and help match Cmdliner (errors.txt)" {
    try std.testing.expectEqual(@as(usize, 21), try checkFile("errors.txt"));
}

test "usage errors and help match Cmdliner (errors2.txt)" {
    try std.testing.expectEqual(@as(usize, 18), try checkFile("errors2.txt"));
}

fn checkHelp(args: []const []const u8, comptime golden: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const got = try run(arena_state.allocator(), args);
    try std.testing.expectEqual(@as(u8, 0), got.code);
    try std.testing.expectEqualStrings(@embedFile(golden), got.out);
}

test "help pages match Cmdliner --help=plain" {
    try checkHelp(&.{"--help=plain"}, "help_cli.txt");
    try checkHelp(&.{ "lorawan", "--help=plain" }, "help_lorawan.txt");
    try checkHelp(&.{ "lorawan", "serve", "--help=plain" }, "help_serve.txt");
}

test "a valid serve command line is read in full" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    const prepared = try cli_main.prepare(arena, "cli", &.{
        "lorawan",        "serve",             "--udp-listen=0:0:0:0:0:0:0:1:1701", "--udp-queue",       "0x10",
        "--gateway",      "0102030405060708",  "--gateway=A1A2A3A4A5A6A7A8",        "-vv",               "--drain-timeout",
        "0.5",            "--gateway-timeout", "1_0",                               "--udp-recv-buffer", "2048",
        "--handover-dir", "/run/x",
    }, &out.writer, &err.writer);
    try std.testing.expectEqualStrings("", err.written());
    const a = prepared.lorawan_serve;
    try std.testing.expectEqual(@as(u16, 1701), a.listen.address.port);
    try std.testing.expectEqual(@as(u32, 16), a.config.queue_capacity);
    try std.testing.expectEqual(@as(u32, 2048), a.config.recv_buffer_bytes);
    try std.testing.expectEqual(@as(f64, 10), a.config.gateway_timeout_s);
    try std.testing.expectEqual(@as(f64, 0.5), a.drain_timeout_s);
    try std.testing.expectEqual(@as(usize, 2), a.verbosity);
    try std.testing.expectEqual(@as(usize, 2), a.config.allowlist.?.len);
    try std.testing.expectEqualStrings("/run/x", a.handover_dir.?);
}

test "suggestions follow Cmdliner's edit distance" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { args: []const []const u8, want: []const u8 }{
        .{ .args = &.{ "lorawan", "serve", "--gatewy", "x" }, .want = "cli: unknown option '--gatewy'. Did you mean '--gateway'?\n" },
        .{ .args = &.{ "lorawan", "serve", "--aaa", "--bbb" }, .want = "cli: unknown option '--aaa' unknown option '--bbb'\n" },
        .{ .args = &.{ "lorawan", "serve", "--udp-listen", "1.2.3.4", "-v=1" }, .want = "cli: unknown option '-='. Did you mean '-v'?\n" },
        .{ .args = &.{ "lorawan", "serve", "--udp-listen", "1.2.3.4", "a", "b" }, .want = "cli: too many arguments, don't know what to do with 'a', 'b'\n" },
    };
    for (cases) |case| {
        const got = try run(arena, case.args);
        try std.testing.expectEqual(argv.exit_usage, got.code);
        try std.testing.expect(std.mem.endsWith(u8, got.err, case.want));
    }
}
