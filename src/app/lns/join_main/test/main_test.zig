//! The command line of `tagline-lns-join` (Cmdliner's behaviour in
//! `bin/lns_join/main.ml`), read with the shared `argv` package.

const std = @import("std");
const testing = std.testing;
const main = @import("../main.zig");

const Run = struct { prepared: main.Prepared, out: []const u8, err: []const u8 };

fn run(arena: std.mem.Allocator, args: []const []const u8) !Run {
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    const prepared = try main.prepare(arena, args, &out.writer, &err.writer);
    return .{ .prepared = prepared, .out = out.written(), .err = err.written() };
}

fn parsed(arena: std.mem.Allocator, args: []const []const u8) !main.Options {
    return switch ((try run(arena, args)).prepared) {
        .run => |o| o,
        .exit => error.ParseFailed,
    };
}

/// The usage error printed for `args`, after checking the exit code.
fn usageError(arena: std.mem.Allocator, args: []const []const u8) ![]const u8 {
    const r = try run(arena, args);
    try testing.expectEqual(main.Prepared{ .exit = 124 }, r.prepared);
    try testing.expectEqualStrings("", r.out);
    return r.err;
}

test "lns_join main: options" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const o = try parsed(arena, &.{ "--socket", "/run/j/s", "--db=/var/j.db", "-vv", "--verbose", "--stop-on-stdin-eof" });
    try testing.expectEqualStrings("/run/j/s", o.socket);
    try testing.expectEqualStrings("/var/j.db", o.db);
    try testing.expectEqual(@as(usize, 3), o.verbosity);
    try testing.expect(o.stop_on_stdin_eof);
    const defaults = try parsed(arena, &.{ "--db", "d", "--socket=s" });
    try testing.expectEqual(@as(usize, 0), defaults.verbosity);
    try testing.expect(!defaults.stop_on_stdin_eof);
}

test "lns_join main: command-line errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings(
        "Usage: tagline-lns-join [--help] [OPTION]…\ntagline-lns-join: required option --db is missing\n",
        try usageError(arena, &.{ "--socket", "s" }),
    );
    try testing.expectEqualStrings(
        "Usage: tagline-lns-join [--help] [OPTION]…\ntagline-lns-join: required option --socket is missing\n",
        try usageError(arena, &.{}),
    );
    try testing.expectEqualStrings(
        "Usage: tagline-lns-join [--help] [OPTION]…\ntagline-lns-join: option '--db' needs an argument\n",
        try usageError(arena, &.{ "--socket", "s", "--db" }),
    );
    try testing.expectEqualStrings(
        "Usage: tagline-lns-join [--help] [OPTION]…\ntagline-lns-join: option '--socket' cannot be repeated\n",
        try usageError(arena, &.{ "--socket", "a", "--socket", "b", "--db", "d" }),
    );
    // Unknown options are reported with a hint when a name is close.
    try testing.expect(std.mem.indexOf(u8, try usageError(arena, &.{ "--socket", "s", "--db", "d", "--port" }), "unknown option '--port'") != null);
    try testing.expect(std.mem.indexOf(u8, try usageError(arena, &.{ "--sockt", "s", "--db", "d" }), "'--socket'") != null);
    try testing.expect(std.mem.indexOf(u8, try usageError(arena, &.{ "--socket", "s", "--db", "d", "-x" }), "unknown option '-x'") != null);
}

test "lns_join main: help" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r = try run(arena, &.{ "--socket", "s", "--help" });
    try testing.expectEqual(main.Prepared{ .exit = 0 }, r.prepared);
    try testing.expectEqualStrings("", r.err);
    for ([_][]const u8{ "tagline-lns-join - Serve the private LoRaWAN join service", "--socket=PATH", "--db=PATH", "-v, --verbose", "--stop-on-stdin-eof", "EXIT STATUS" }) |expected| {
        if (std.mem.indexOf(u8, r.out, expected) == null) {
            std.debug.print("help page lacks {s}:\n{s}\n", .{ expected, r.out });
            return error.TestUnexpectedResult;
        }
    }
}

// PORT STATUS
// source: bin/lns_join/main.ml (Cmdliner term)
// todos: 0    confidence: high
