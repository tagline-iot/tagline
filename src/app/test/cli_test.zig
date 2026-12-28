//! The `tagline` command line: bare `tagline` runs `serve`, `serve` options
//! fall back to their TAGLINE_* variables, secrets come from the
//! environment only, and the LNS commands pass through.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const argv = @import("argv");
const cli = @import("../cli.zig");
const config = @import("../config.zig");

const Env = std.process.Environ.Map;

const Run = struct {
    prepared: cli.Prepared,
    out: []const u8,
    err: []const u8,

    fn deinit(self: *Run) void {
        switch (self.prepared) {
            .serve => |*cfg| cfg.deinit(),
            else => {},
        }
    }

    fn serve(self: *Run) !*config.Config {
        return switch (self.prepared) {
            .serve => |*cfg| cfg,
            else => error.ExpectedServe,
        };
    }

    fn exitCode(self: Run) ?u8 {
        return switch (self.prepared) {
            .exit => |code| code,
            else => null,
        };
    }
};

fn run(arena: Allocator, args: []const []const u8, env: *const Env) !Run {
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    const prepared = try cli.prepare(testing.allocator, arena, "tagline", args, .fromMap(env), &out.writer, &err.writer);
    return .{ .prepared = prepared, .out = out.written(), .err = err.written() };
}

/// An environment with the required admin credentials.
fn adminEnv() !Env {
    var env = Env.init(testing.allocator);
    errdefer env.deinit();
    try env.put(config.env_admin_user, "admin");
    try env.put(config.env_admin_pass, "password");
    try env.put(config.env_db_path, "/tmp/tagline-cli-test/tagline.db");
    return env;
}

test "cli: bare tagline runs serve with the environment" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var env = try adminEnv();
    defer env.deinit();
    try env.put(config.env_http_port, "9090");
    try env.put(config.env_trusted_reverse_proxy, "true");

    var r = try run(arena_state.allocator(), &.{}, &env);
    defer r.deinit();
    const cfg = try r.serve();
    try testing.expectEqual(@as(u16, 9090), cfg.http_port);
    try testing.expect(cfg.trusted_reverse_proxy);
    try testing.expectEqualStrings("admin", cfg.admin.user.?);
    try testing.expectEqualStrings("password", cfg.admin.pass.?);
    try testing.expectEqualStrings("/tmp/tagline-cli-test/tagline.db", cfg.db_path);
}

test "cli: serve options win over the environment" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var env = try adminEnv();
    defer env.deinit();
    try env.put(config.env_http_port, "9090");
    try env.put(config.env_function_isolation, "thread");

    var r = try run(arena_state.allocator(), &.{
        "serve",                   "--http-port=9191",  "--function-isolation", "process",
        "--admin-user",            "operator",          "--db",                 "/tmp/tagline-cli-test/other.db",
        "--trusted-reverse-proxy", "--lns-rpc-timeout", "20s",
    }, &env);
    defer r.deinit();
    const cfg = try r.serve();
    try testing.expectEqual(@as(u16, 9191), cfg.http_port);
    try testing.expectEqual(config.FunctionIsolation.process, cfg.function_isolation);
    try testing.expectEqualStrings("operator", cfg.admin.user.?);
    try testing.expectEqualStrings("/tmp/tagline-cli-test/other.db", cfg.db_path);
    try testing.expect(cfg.trusted_reverse_proxy);
    try testing.expectEqual(@as(i64, 20_000), cfg.lns_rpc_timeout_ms);
}

test "cli: secrets have no option" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try adminEnv();
    defer env.deinit();

    for ([_][]const u8{ "--admin-pass", "--lns-rpc-api-key", "--orchestrator-rpc-api-key", "--stream-secret" }) |secret| {
        var r = try run(arena, &.{ "serve", secret, "x" }, &env);
        defer r.deinit();
        try testing.expectEqual(@as(?u8, argv.exit_usage), r.exitCode());
        try testing.expect(std.mem.indexOf(u8, r.err, "unknown option") != null);
    }

    // They are read from the environment.
    try env.put(config.env_lns_rpc_unix, "/run/tagline/lns.sock");
    try env.put(config.env_lns_rpc_api_key, "lns-key");
    try env.put(config.env_stream_secret, "stream-key");
    var r = try run(arena, &.{"serve"}, &env);
    defer r.deinit();
    const cfg = try r.serve();
    try testing.expectEqualStrings("lns-key", cfg.lns_rpc_api_key.?);
    try testing.expectEqualStrings("stream-key", cfg.stream_secret.?);
}

test "cli: bad values are usage errors that name the option or variable" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = try adminEnv();
    defer env.deinit();

    var option = try run(arena, &.{ "serve", "--function-workers", "0" }, &env);
    defer option.deinit();
    try testing.expectEqual(@as(?u8, argv.exit_usage), option.exitCode());
    try testing.expectEqualStrings(
        "Usage: tagline serve [--help] [OPTION]…\ntagline: option '--function-workers': must be a number from 1 to 64\n",
        option.err,
    );

    try env.put(config.env_log_level, "loud");
    var variable = try run(arena, &.{}, &env);
    defer variable.deinit();
    try testing.expectEqual(@as(?u8, argv.exit_usage), variable.exitCode());
    try testing.expect(std.mem.indexOf(u8, variable.err, "tagline: environment variable 'TAGLINE_LOG_LEVEL': must be one of debug,") != null);
}

test "cli: validation errors are returned" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var env = try adminEnv();
    defer env.deinit();

    try testing.expectError(error.LnsRpcSocketAndApiKeyRequiredTogether, run(arena_state.allocator(), &.{ "serve", "--lns-rpc-unix", "/run/tagline/lns.sock" }, &env));
    var no_admin = Env.init(testing.allocator);
    defer no_admin.deinit();
    try testing.expectError(error.AdminAuthenticationRequired, run(arena_state.allocator(), &.{}, &no_admin));
}

test "cli: the LNS commands pass through" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = Env.init(testing.allocator);
    defer env.deinit();

    var lorawan = try run(arena, &.{ "lorawan", "serve" }, &env);
    try testing.expectEqual(@as(?u8, argv.exit_usage), lorawan.exitCode());
    try testing.expectEqualStrings(
        "Usage: tagline lorawan serve [--help] [OPTION]…\ntagline: required option --udp-listen or --udp-listen-fd is missing\n",
        lorawan.err,
    );

    const init = try run(arena, &.{ "lns", "init", "--db", "/tmp/lns.db", "--operator-key-file", "/tmp/op.key" }, &env);
    try testing.expect(init.prepared == .lns and init.prepared.lns == .lns_init);

    var unknown = try run(arena, &.{"serv"}, &env);
    try testing.expectEqual(@as(?u8, argv.exit_usage), unknown.exitCode());
    try testing.expect(std.mem.indexOf(u8, unknown.err, "Did you mean 'serve'?") != null);
}

test "cli: help pages" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env = Env.init(testing.allocator);
    defer env.deinit();

    const top = try run(arena, &.{"--help"}, &env);
    try testing.expectEqual(@as(?u8, argv.exit_ok), top.exitCode());
    try testing.expect(std.mem.indexOf(u8, top.out, "Without a command, tagline runs serve.") != null);
    try testing.expect(std.mem.indexOf(u8, top.out, "       serve [OPTION]…") != null);

    const serve = try run(arena, &.{ "serve", "--help" }, &env);
    try testing.expectEqual(@as(?u8, argv.exit_ok), serve.exitCode());
    for ([_][]const u8{
        "--http-port=PORT (absent=8080 or TAGLINE_HTTP_PORT env)",
        "--trusted-reverse-proxy (absent TAGLINE_TRUSTED_REVERSE_PROXY env)",
        "ENVIRONMENT",
        "       TAGLINE_ADMIN_PASS\n           The admin password.",
    }) |expected| {
        if (std.mem.indexOf(u8, serve.out, expected) == null) {
            std.debug.print("serve help lacks {s}:\n{s}\n", .{ expected, serve.out });
            return error.TestUnexpectedResult;
        }
    }
}

test "cli: every serve option has an environment variable" {
    for (config.serve_cmd.options) |o| {
        if (o.env == null) {
            std.debug.print("--{s} has no environment variable\n", .{o.long});
            return error.TestUnexpectedResult;
        }
    }
}
