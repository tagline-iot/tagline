//! The `tagline` command line: `serve` (the platform server, which bare
//! `tagline` runs), and the LNS applications `lns` and `lorawan`
//! (`lns/lns_cli.zig`). Options read their environment variables through
//! the `Env` the caller passes. `prepare` reads a command line and `execute`
//! runs it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const argv = @import("argv");
const config = @import("config.zig");
const lns_cli = @import("lns/lns_cli.zig");
const app_mod = @import("../app.zig");
const server = @import("server.zig");
const logger = @import("../lib/logger.zig");

pub fn root(prog: []const u8) argv.Command {
    return .{
        .name = prog,
        .doc = "The tagline platform server and its LoRaWAN network server",
        .man = &.{"Without a command, $(mname) runs $(b,serve)."},
        // Sorted by name.
        .children = &.{ &lns_cli.lns_cmd, lns_cli.lorawan_cmd, &config.serve_cmd },
    };
}

pub const Prepared = union(enum) {
    /// Help or a usage error was written: exit with this status.
    exit: u8,
    /// `serve`, with a configuration the caller owns (`deinit`).
    serve: config.Config,
    lns: lns_cli.Prepared,
};

/// Reads `args` (without the program name); none runs `serve`. Help goes
/// to `out` and usage errors to `err`. The configuration of `serve` is
/// allocated with `gpa`; everything else lives in `arena`. An error other
/// than `OutOfMemory` or a write failure is an invalid `serve`
/// configuration (`Config.validate`).
pub fn prepare(gpa: Allocator, arena: Allocator, prog: []const u8, args: []const []const u8, env: argv.Env, out: *std.Io.Writer, err: *std.Io.Writer) !Prepared {
    const effective: []const []const u8 = if (args.len == 0) &.{config.serve_cmd.name} else args;
    const top = try arena.create(argv.Command);
    top.* = root(prog);
    switch (try argv.parseEnv(arena, top, effective, env)) {
        .help => |path| {
            try argv.writeHelp(arena, out, prog, path);
            return .{ .exit = argv.exit_ok };
        },
        .usage => |u| {
            try argv.writeUsageError(err, prog, u.path, u.message);
            return .{ .exit = argv.exit_usage };
        },
        .run => |r| {
            if (r.path.len < 2 or r.path.items[1] != &config.serve_cmd) {
                return switch (try lns_cli.prepareRun(prog, r.path, r.matches, err)) {
                    .exit => |code| .{ .exit = code },
                    else => |prepared| .{ .lns = prepared },
                };
            }
            var matches = r.matches;
            const cfg = config.Config.fromServeMatches(gpa, &matches) catch |e| switch (e) {
                error.Usage => {
                    try argv.writeUsageError(err, prog, r.path, matches.message);
                    return .{ .exit = argv.exit_usage };
                },
                else => return e,
            };
            return .{ .serve = cfg };
        },
    }
}

/// Runs what `prepare` returned and gives the exit status. Takes over the
/// configuration of `serve`.
pub fn execute(gpa: Allocator, prog: []const u8, prepared: Prepared) !u8 {
    return switch (prepared) {
        .exit => |code| code,
        .lns => |p| lns_cli.execute(gpa, prog, p),
        .serve => |cfg| serve(gpa, cfg),
    };
}

/// `tagline serve`, which takes over `cfg`. Returns the exit status: 1
/// when the server could not start, with the reason already logged.
fn serve(allocator: Allocator, cfg: config.Config) !u8 {
    var runtime_config = cfg;
    defer runtime_config.deinit();

    logger.setLevel(runtime_config.log_level);
    try logger.configureFileLogging(allocator, runtime_config.log_dir);
    defer logger.deinit();
    runtime_config.logSummary();

    var app = try app_mod.App.init(allocator, runtime_config.db_path);
    defer app.deinit();
    server.run(&app, &runtime_config) catch |err| switch (err) {
        error.ServerStartupFailed => return 1,
        else => {
            logger.err("server", "server_failed", "server terminated with an unrecoverable error", .{
                .error_name = @errorName(err),
            });
            return err;
        },
    };
    return 0;
}

// The `tagline` command line: bare `tagline` runs `serve`, `serve` options
// fall back to their TAGLINE_* variables, secrets come from the
// environment only, and the LNS commands pass through.
const testing = std.testing;
const Env = std.process.Environ.Map;

const Run = struct {
    prepared: Prepared,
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
    const prepared = try prepare(testing.allocator, arena, "tagline", args, .fromMap(env), &out.writer, &err.writer);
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

    const serve_help = try run(arena, &.{ "serve", "--help" }, &env);
    try testing.expectEqual(@as(?u8, argv.exit_ok), serve_help.exitCode());
    for ([_][]const u8{
        "--http-port=PORT (absent=8080 or TAGLINE_HTTP_PORT env)",
        "--trusted-reverse-proxy (absent TAGLINE_TRUSTED_REVERSE_PROXY env)",
        "ENVIRONMENT",
        "       TAGLINE_ADMIN_PASS\n           The admin password.",
    }) |expected| {
        if (std.mem.indexOf(u8, serve_help.out, expected) == null) {
            std.debug.print("serve help lacks {s}:\n{s}\n", .{ expected, serve_help.out });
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
