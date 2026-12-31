//! Startup of `lorawan serve`, `lns serve` and `tagline-lns-join`: each
//! listener logs `listener_started` with where it listens, or
//! `listener_failed` with why it could not, and the process exit code
//! matches. These replace the startup checks of the OCaml CLI oracles
//! (`serve_cli.py`, `udp_cli.py`, `green_blue_cli.py`), which matched the
//! OCaml stdout and stderr lines.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");
const H = @import("startup_support.zig");
const fs = @import("os").fs;

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    dir: H.TempDir = .{},

    fn init(self: *Fixture) !void {
        self.* = .{ .arena_state = .init(testing.allocator) };
        errdefer self.arena_state.deinit();
        try self.dir.init();
    }

    fn deinit(self: *Fixture) void {
        self.dir.deinit();
        self.arena_state.deinit();
    }

    fn arena(self: *Fixture) Allocator {
        return self.arena_state.allocator();
    }

    fn path(self: *Fixture, name: []const u8) ![:0]const u8 {
        return self.dir.file(self.arena(), name);
    }

    fn spawn(self: *Fixture, argv: []const []const u8, log_name: []const u8) !H.Process {
        return H.Process.spawn(self.arena(), argv, try self.path(log_name));
    }

    fn loopback(self: *Fixture, port: u16) ![]const u8 {
        return std.fmt.allocPrint(self.arena(), "127.0.0.1:{d}", .{port});
    }

    /// `lns init` with a fresh database and operator key.
    fn initLnsDb(self: *Fixture) !void {
        var lns_init = try self.spawn(&.{ H.tagline_exe, "lns", "init", "--db", try self.path("lns.db"), "--operator-key-file", try self.path("operator.key") }, "init.log");
        defer lns_init.kill();
        try testing.expectEqual(@as(?u8, 0), try lns_init.wait());
    }
};

fn expectString(record: H.Record, name: []const u8, expected: []const u8) !void {
    try testing.expectEqualStrings(expected, record.string(name) orelse return error.MissingField);
}

fn expectPort(record: H.Record, expected: u16) !void {
    try testing.expectEqual(@as(?i64, expected), record.integer("port"));
}

// ---------------------------------------------------------- lorawan serve

test "lns startup: lorawan serve logs listener_started" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const port = try H.freePort(.udp);

    // -v: at the default verbosity `lorawan serve` logs warnings only.
    var server = try f.spawn(&.{ H.tagline_exe, "lorawan", "serve", "--udp-listen", try f.loopback(port), "-v" }, "lorawan.log");
    defer server.kill();
    const started = try server.awaitEvent(f.arena(), "lorawan.serve", "listener_started");
    try testing.expectEqualStrings("info", started.level);
    try expectString(started, "bind_address", "127.0.0.1");
    try expectPort(started, port);
    try testing.expectEqual(@as(?u8, 0), try server.stop());
}

test "lns startup: lorawan serve logs listener_failed when the port is taken" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const taken = try H.Bound.loopback(.udp);
    defer taken.close();

    var server = try f.spawn(&.{ H.tagline_exe, "lorawan", "serve", "--udp-listen", try f.loopback(taken.port) }, "lorawan.log");
    defer server.kill();
    try testing.expectEqual(@as(?u8, 1), try server.wait());
    const failed = try server.expectEvent(f.arena(), "lorawan.serve", "listener_failed");
    try testing.expectEqualStrings("err", failed.level);
    try expectString(failed, "bind_address", "127.0.0.1");
    try expectPort(failed, taken.port);
    try testing.expect(failed.string("reason") != null);
    try testing.expect(!try server.hasEvent(f.arena(), "lorawan.serve", "listener_started"));
}

// ------------------------------------------------------------- lns serve

test "lns startup: lns serve logs each listener" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.initLnsDb();
    const udp_port = try H.freePort(.udp);
    const metrics_port = try H.freePort(.tcp);
    const rpc_socket = try f.path("rpc.sock");

    var server = try f.spawn(&.{
        H.tagline_exe,            "lns",                "serve",                      "--dev",
        "--db",                   try f.path("lns.db"), "--join=in-process",          "--join-db",
        try f.path("join.db"),    "--rpc-unix",         rpc_socket,                   "--udp-listen",
        try f.loopback(udp_port), "--metrics-listen",   try f.loopback(metrics_port),
    }, "serve.log");
    defer server.kill();

    // The UDP listener starts after storage, join, RPC and metrics.
    const udp = try server.awaitEvent(f.arena(), "lns.udp", "listener_started");
    try expectString(udp, "bind_address", "127.0.0.1");
    try expectPort(udp, udp_port);

    _ = try server.expectEvent(f.arena(), "lns.store", "started");
    try expectString(try server.expectEvent(f.arena(), "lns.join", "ready"), "mode", "in_process");
    const rpc = try server.expectEvent(f.arena(), "lns.rpc", "listener_started");
    try expectString(rpc, "transport", "unix");
    try expectString(rpc, "socket", rpc_socket);
    const metrics = try server.expectEvent(f.arena(), "lns.metrics", "listener_started");
    try expectString(metrics, "bind_address", "127.0.0.1");
    try expectPort(metrics, metrics_port);

    try testing.expectEqual(@as(?u8, 0), try server.stop());
    _ = try server.expectEvent(f.arena(), "lns", "stopping");

    // Clients keep their cursors, so the next start must sign with this key.
    var db = switch (Store.openDb(testing.allocator, try f.path("lns.db"))) {
        .ok => |opened| opened,
        .err => return error.OpenFailed,
    };
    defer db.close();
    const NoKey = struct {
        pub fn bytes(_: @This(), _: Allocator, _: usize) Allocator.Error![]const u8 {
            return "";
        }
    };
    try testing.expectEqual(@as(usize, 32), (try Store.cursorKey(&db, f.arena(), NoKey{})).len);
}

test "lns startup: lns serve logs listener_failed when the udp port is taken" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.initLnsDb();
    const taken = try H.Bound.loopback(.udp);
    defer taken.close();

    var server = try f.spawn(&.{
        H.tagline_exe,              "lns",                "serve",                "--dev",
        "--db",                     try f.path("lns.db"), "--join=in-process",    "--join-db",
        try f.path("join.db"),      "--rpc-unix",         try f.path("rpc.sock"), "--udp-listen",
        try f.loopback(taken.port),
    }, "serve.log");
    defer server.kill();
    try testing.expectEqual(@as(?u8, 1), try server.wait());
    const failed = try server.expectEvent(f.arena(), "lns.udp", "listener_failed");
    try testing.expectEqualStrings("err", failed.level);
    try expectString(failed, "bind_address", "127.0.0.1");
    try expectPort(failed, taken.port);
    try expectString(failed, "error_name", "AddressInUse");
    try testing.expect(!try server.hasEvent(f.arena(), "lns.udp", "listener_started"));
}

test "lns startup: lns serve logs when the join service is not reachable" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.initLnsDb();
    const join_socket = try f.path("join.sock");

    // `lns serve` needs a gateway listener; the join check runs before it
    // would open.
    var server = try f.spawn(&.{
        H.tagline_exe, "lns",                  "serve",         "--dev",
        "--db",        try f.path("lns.db"),   "--join-socket", join_socket,
        "--rpc-unix",  try f.path("rpc.sock"), "--udp-listen",  try f.loopback(try H.freePort(.udp)),
    }, "serve.log");
    defer server.kill();
    try testing.expectEqual(@as(?u8, 1), try server.wait());
    const unavailable = try server.expectEvent(f.arena(), "lns.join", "unavailable");
    try testing.expectEqualStrings("err", unavailable.level);
    try expectString(unavailable, "socket", join_socket);
    try testing.expect(!try server.hasEvent(f.arena(), "lns.udp", "listener_started"));
}

// ------------------------------------------------------ tagline-lns-join

test "lns startup: tagline-lns-join logs listener_started" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const socket = try f.path("join.sock");

    var server = try f.spawn(&.{ H.lns_join_exe, "--socket", socket, "--db", try f.path("join.db") }, "join.log");
    defer server.kill();
    const started = try server.awaitEvent(f.arena(), "lns.join", "listener_started");
    try testing.expectEqualStrings("info", started.level);
    try expectString(started, "socket", socket);
    try testing.expectEqual(@as(?u8, 0), try server.stop());
}

test "lns startup: tagline-lns-join logs listener_failed for an unusable socket path" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    // A regular file where the socket directory should be.
    const blocker = try f.path("blocker");
    (try fs.open(blocker, .{ .access = .write_only, .create = true })).close();
    const socket = try f.path("blocker/join.sock");

    var server = try f.spawn(&.{ H.lns_join_exe, "--socket", socket, "--db", try f.path("join.db") }, "join.log");
    defer server.kill();
    // Cmdliner's exit code for a failed term.
    try testing.expectEqual(@as(?u8, 123), try server.wait());
    const failed = try server.expectEvent(f.arena(), "lns.join", "listener_failed");
    try testing.expectEqualStrings("err", failed.level);
    try expectString(failed, "socket", socket);
    try testing.expect(failed.string("error_name") != null);
    try testing.expect(!try server.hasEvent(f.arena(), "lns.join", "listener_started"));
}
