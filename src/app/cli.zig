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
        error.TlsUnavailable => {
            logger.err("server", "tls_unavailable", "TLS was requested but OpenSSL is unavailable in this build", .{});
            return 1;
        },
        else => {
            logger.err("server", "server_failed", "server terminated with an unrecoverable error", .{
                .error_name = @errorName(err),
            });
            return err;
        },
    };
    return 0;
}
