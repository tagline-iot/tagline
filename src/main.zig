const std = @import("std");
const functions = @import("functions");

const app_mod = @import("app.zig");
const logger_mod = @import("lib/logger.zig");
const server_mod = @import("app/server.zig");
const lns_cli = @import("app/lns/lns_cli.zig");

var gpa = std.heap.DebugAllocator(.{}){};
pub fn main(init: std.process.Init.Minimal) !u8 {
    // A function sandbox process (ADR-0007) is this binary re-executed:
    // it must not load configuration, open databases, or start threads.
    if (functions.sandbox.main(init.args.vector)) |status| return status;
    // `tagline lns …` / `tagline lorawan …` (PORTING D2).
    if (try lnsCommandLine(init.args.vector)) |status| return status;
    return serve_http();
}

fn lnsCommandLine(vector: []const [*:0]const u8) !?u8 {
    if (vector.len < 2) return null;
    var args: [256][]const u8 = undefined;
    if (vector.len - 1 > args.len) return null;
    for (vector[1..], 0..) |a, i| args[i] = std.mem.span(a);
    if (!lns_cli.isCommandLine(args[0 .. vector.len - 1])) return null;
    defer _ = gpa.detectLeaks();
    const prog = std.fs.path.basename(std.mem.span(vector[0]));
    return lns_cli.main(gpa.allocator(), prog, args[0 .. vector.len - 1]);
}

/// Returns the exit status: 1 when the server could not start, with the
/// reason already logged.
fn serve_http() !u8 {
    defer _ = gpa.detectLeaks();
    const allocator = gpa.allocator();

    var runtime_config = try app_mod.Config.load(allocator);
    defer runtime_config.deinit();

    logger_mod.setLevel(runtime_config.log_level);
    try logger_mod.configureFileLogging(allocator, runtime_config.log_dir);
    defer logger_mod.deinit();
    runtime_config.logSummary();

    var app = try app_mod.App.init(allocator, runtime_config.db_path);
    defer app.deinit();
    server_mod.run(&app, &runtime_config, runtime_config.udp_port) catch |err| switch (err) {
        error.ServerStartupFailed => return 1,
        error.TlsUnavailable => {
            logger_mod.err("server", "tls_unavailable", "TLS was requested but OpenSSL is unavailable in this build", .{});
            return 1;
        },
        else => {
            logger_mod.err("server", "server_failed", "server terminated with an unrecoverable error", .{
                .error_name = @errorName(err),
            });
            return err;
        },
    };
    return 0;
}
