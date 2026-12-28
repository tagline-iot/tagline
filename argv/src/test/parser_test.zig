//! The parser on a small command tree: command resolution, option forms,
//! conversions, usage errors and help. The byte-for-byte comparison with
//! Cmdliner's output is in the app (`src/app/lns/lns_cli/test`), on the LNS
//! command lines.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const argv = @import("../root.zig");

const opt = struct {
    const port = 0;
    const tag = 1;
    const verbose = 2;
};

const serve: argv.Command = .{
    .name = "serve",
    .doc = "Serve in the foreground.",
    .options = &.{
        .{ .long = "port", .kind = .opt, .docv = "PORT", .doc = "Listening port.", .absent = "1700" },
        .{ .long = "tag", .kind = .opt_all, .docv = "TAG", .doc = "A tag; repeatable." },
        .{ .long = "verbose", .short = 'v', .kind = .flag_all, .doc = "Log more." },
    },
};

const status: argv.Command = .{ .name = "status", .doc = "Show the status." };

const root: argv.Command = .{
    .name = "app",
    .doc = "A sample application",
    .children = &.{ &serve, &status },
};

fn portConv(_: void, _: Allocator, s: []const u8) Allocator.Error!argv.Matches.Converted(u16) {
    const port = std.fmt.parseInt(u16, s, 10) catch return .{ .err = "must be a port number" };
    return .{ .ok = port };
}

fn textConv(_: void, _: Allocator, s: []const u8) Allocator.Error!argv.Matches.Converted([]const u8) {
    return .{ .ok = s };
}

fn parse(arena: Allocator, args: []const []const u8) !argv.Outcome {
    return argv.parse(arena, &root, args);
}

fn usage(arena: Allocator, args: []const []const u8) ![]const u8 {
    return switch (try parse(arena, args)) {
        .usage => |u| u.message,
        else => error.ExpectedUsageError,
    };
}

fn matches(arena: Allocator, args: []const []const u8) !argv.Matches {
    return switch (try parse(arena, args)) {
        .run => |r| r.matches,
        else => error.ExpectedRun,
    };
}

test "argv: resolves a command and converts its options" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const outcome = try parse(arena, &.{ "serve", "--port=1800", "--tag", "a", "-vv", "--tag", "b", "--verbose" });
    try testing.expect(outcome == .run);
    try testing.expectEqual(@as(usize, 2), outcome.run.path.len);
    try testing.expectEqual(&serve, outcome.run.path.leaf());

    var m = outcome.run.matches;
    try testing.expectEqual(@as(?u16, 1800), try m.single(opt.port, {}, portConv));
    const tags = try m.all(opt.tag, {}, textConv);
    try testing.expectEqual(@as(usize, 2), tags.len);
    try testing.expectEqualStrings("a", tags[0]);
    try testing.expectEqualStrings("b", tags[1]);
    try testing.expectEqual(@as(usize, 3), try m.flagCount(opt.verbose));
}

test "argv: an absent option is null and a value can be the next argument" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var absent = try matches(arena, &.{"serve"});
    try testing.expectEqual(@as(?u16, null), try absent.single(opt.port, {}, portConv));
    try testing.expectEqual(@as(usize, 0), try absent.flagCount(opt.verbose));

    var next = try matches(arena, &.{ "serve", "--port", "9" });
    try testing.expectEqual(@as(?u16, 9), try next.single(opt.port, {}, portConv));
}

test "argv: conversion failures are usage errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var bad = try matches(arena, &.{ "serve", "--port", "x" });
    try testing.expectError(error.Usage, bad.single(opt.port, {}, portConv));
    try testing.expectEqualStrings("option '--port': must be a port number", bad.message);

    var repeated = try matches(arena, &.{ "serve", "--port", "1", "--port", "2" });
    try testing.expectError(error.Usage, repeated.single(opt.port, {}, portConv));
    try testing.expectEqualStrings("option '--port' cannot be repeated", repeated.message);

    var missing = try matches(arena, &.{ "serve", "--port" });
    try testing.expectError(error.Usage, missing.single(opt.port, {}, portConv));
    try testing.expectEqualStrings("option '--port' needs an argument", missing.message);

    var flag = try matches(arena, &.{ "serve", "--verbose=yes" });
    try testing.expectError(error.Usage, flag.flagCount(opt.verbose));
    try testing.expectEqualStrings("option '--verbose' is a flag, it cannot take the argument 'yes'", flag.message);
}

test "argv: command-line errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("required COMMAND name is missing, must be either 'serve' or 'status'", try usage(arena, &.{}));
    try testing.expectEqualStrings("unknown option '--bogus'", try usage(arena, &.{ "serve", "--bogus" }));
    try testing.expectEqualStrings("too many arguments, don't know what to do with 'extra'", try usage(arena, &.{ "status", "extra" }));
    // Close names get a hint.
    try testing.expect(std.mem.indexOf(u8, try usage(arena, &.{"serv"}), "'serve'") != null);
    try testing.expect(std.mem.indexOf(u8, try usage(arena, &.{ "serve", "--prot", "1" }), "'--port'") != null);
}

test "argv: help wins over other errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const outcome = try parse(arena, &.{ "serve", "--bogus", "--help" });
    try testing.expect(outcome == .help);
    try testing.expectEqual(&serve, outcome.help.leaf());
}

test "argv: usage error and help text" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const outcome = try parse(arena, &.{ "serve", "--bogus" });
    var err: std.Io.Writer.Allocating = .init(arena);
    try argv.writeUsageError(&err.writer, "app", outcome.usage.path, outcome.usage.message);
    try testing.expectEqualStrings("Usage: app serve [--help] [OPTION]…\napp: unknown option '--bogus'\n", err.written());

    const help = try parse(arena, &.{ "serve", "--help" });
    var out: std.Io.Writer.Allocating = .init(arena);
    try argv.writeHelp(arena, &out.writer, "app", help.help);
    const page = out.written();
    for ([_][]const u8{ "NAME", "app-serve - Serve in the foreground.", "--port=PORT", "(absent=1700)", "-v, --verbose", "EXIT STATUS" }) |expected| {
        if (std.mem.indexOf(u8, page, expected) == null) {
            std.debug.print("help page lacks {s}:\n{s}\n", .{ expected, page });
            return error.TestUnexpectedResult;
        }
    }
}

// ------------------------------------------------------------ environment

const env_opt = struct {
    const port = 0;
    const tag = 1;
    const public = 2;
    const plain = 3;
};

const run_cmd: argv.Command = .{
    .name = "run",
    .doc = "Run with settings from the environment.",
    .options = &.{
        .{ .long = "port", .kind = .opt, .docv = "PORT", .doc = "Listening port.", .absent = "8080", .env = "APP_PORT" },
        .{ .long = "tag", .kind = .opt_all, .docv = "TAG", .doc = "A tag.", .env = "APP_TAG" },
        .{ .long = "public", .kind = .flag_all, .doc = "Listen on every address.", .env = "APP_PUBLIC" },
        .{ .long = "plain", .kind = .opt, .docv = "X", .doc = "No variable." },
    },
    .envs = &.{.{ .name = "APP_SECRET", .doc = "The signing key." }},
};

fn runMatches(arena: Allocator, args: []const []const u8, map: *const std.process.Environ.Map) !argv.Matches {
    return switch (try argv.parseEnv(arena, &run_cmd, args, .fromMap(map))) {
        .run => |r| r.matches,
        else => error.ExpectedRun,
    };
}

test "argv: absent options fall back to their environment variables" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var map = std.process.Environ.Map.init(testing.allocator);
    defer map.deinit();
    try map.put("APP_PORT", " 9000\n");
    try map.put("APP_TAG", "blue");
    try map.put("APP_PUBLIC", "Yes");
    try map.put("APP_SECRET", "s3cret");

    var m = try runMatches(arena, &.{}, &map);
    try testing.expectEqual(@as(?u16, 9000), try m.single(env_opt.port, {}, portConv));
    const tags = try m.all(env_opt.tag, {}, textConv);
    try testing.expectEqual(@as(usize, 1), tags.len);
    try testing.expectEqualStrings("blue", tags[0]);
    try testing.expectEqual(@as(usize, 1), try m.flagCount(env_opt.public));
    try testing.expectEqualStrings("s3cret", m.envValue("APP_SECRET").?);
    try testing.expectEqual(@as(?[]const u8, null), m.envValue("APP_MISSING"));

    // The command line wins over the environment.
    var given = try runMatches(arena, &.{ "--port", "1", "--tag", "red", "--tag", "green" }, &map);
    try testing.expectEqual(@as(?u16, 1), try given.single(env_opt.port, {}, portConv));
    try testing.expectEqual(@as(usize, 2), (try given.all(env_opt.tag, {}, textConv)).len);
}

test "argv: empty variables are unset and false flags do not count" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var map = std.process.Environ.Map.init(testing.allocator);
    defer map.deinit();
    try map.put("APP_PORT", "  ");
    try map.put("APP_PUBLIC", "false");

    var m = try runMatches(arena, &.{}, &map);
    try testing.expectEqual(@as(?u16, null), try m.single(env_opt.port, {}, portConv));
    try testing.expectEqual(@as(usize, 0), try m.flagCount(env_opt.public));
    // Without parseEnv nothing is read.
    var none = try matches(arena, &.{"serve"});
    try testing.expectEqual(@as(?u16, null), try none.single(opt.port, {}, portConv));
}

test "argv: bad environment values are usage errors that name the variable" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var map = std.process.Environ.Map.init(testing.allocator);
    defer map.deinit();
    try map.put("APP_PORT", "x");
    try map.put("APP_PUBLIC", "maybe");

    var m = try runMatches(arena, &.{}, &map);
    try testing.expectError(error.Usage, m.single(env_opt.port, {}, portConv));
    try testing.expectEqualStrings("environment variable 'APP_PORT': must be a port number", m.message);
    try testing.expectError(error.Usage, m.flagCount(env_opt.public));
    try testing.expectEqualStrings("environment variable 'APP_PUBLIC': invalid value 'maybe', must be a boolean (true, false, yes, no, 1 or 0)", m.message);
}

test "argv: help lists the environment" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var path: argv.Path = .{};
    path.items[0] = &run_cmd;
    path.len = 1;
    var out: std.Io.Writer.Allocating = .init(arena);
    try argv.writeHelp(arena, &out.writer, "run", path);
    const page = out.written();
    for ([_][]const u8{
        "--port=PORT (absent=8080 or APP_PORT env)",
        "--tag=TAG (absent APP_TAG env)",
        "--public (absent APP_PUBLIC env)",
        "       --plain=X\n",
        "ENVIRONMENT\n       These environment variables affect the execution of run:",
        "       APP_PORT\n           See option --port.",
        "       APP_SECRET\n           The signing key.",
    }) |expected| {
        if (std.mem.indexOf(u8, page, expected) == null) {
            std.debug.print("help page lacks {s}:\n{s}\n", .{ expected, page });
            return error.TestUnexpectedResult;
        }
    }
    // Variables are listed by name.
    try testing.expect(std.mem.indexOf(u8, page, "APP_PORT\n").? < std.mem.indexOf(u8, page, "APP_PUBLIC\n").?);
}
