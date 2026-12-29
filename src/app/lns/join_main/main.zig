//! `tagline-lns-join`: serve the private LoRaWAN join service on a Unix
//! socket (OCaml `bin/lns_join/main.ml`).
//!
//!   tagline-lns-join --socket PATH --db PATH [-v|-vv] [--stop-on-stdin-eof]
//!
//! The socket directory is validated before the database opens. SIGTERM
//! (or stdin EOF with `--stop-on-stdin-eof`) stops accepting, drains open
//! connections for at most two seconds, then removes the socket. Handoffs
//! are expired at startup and every second.

const std = @import("std");
const os = @import("os").process;
const argv = @import("argv");
const StdinWatcher = @import("uv").stdin.Watcher;
const Allocator = std.mem.Allocator;
const uv = @import("uv");
const wire = @import("../../../lib/thrift/wire.zig");
const transport = @import("../../../lib/thrift/transport.zig");
const fs = @import("os").fs;
const uv_runtime = @import("uv").runtime;
const O = @import("../../../lib/observability.zig");
const logs = @import("../../../lib/observability/logs.zig");
const logger = @import("../../../lib/logger.zig");
const Db = @import("../../../lib/db/lns_storage.zig").Db;
const join = @import("../join.zig");
const C = join.Commissioning;

/// Cmdliner's exit code for an `Error` from the term.
const exit_failure: u8 = 123;

pub const Options = struct {
    socket: []const u8,
    db: []const u8,
    verbosity: usize = 0,
    stop_on_stdin_eof: bool = false,
};

const opt = struct {
    const socket = 0;
    const db = 1;
    const verbose = 2;
    const stop_on_stdin_eof = 3;
};

pub const prog = "tagline-lns-join";

pub const cmd: argv.Command = .{
    .name = prog,
    .doc = "Serve the private LoRaWAN join service on a Unix socket",
    .man = &.{
        "The socket directory must be private (mode 0700). SIGTERM, or standard input reaching EOF with $(b,--stop-on-stdin-eof), stops accepting, drains open connections for at most two seconds and removes the socket.",
    },
    .options = &.{
        .{ .long = "socket", .kind = .opt, .docv = "PATH", .doc = "The Unix socket to serve on." },
        .{ .long = "db", .kind = .opt, .docv = "PATH", .doc = "The join database." },
        .{ .long = "verbose", .short = 'v', .kind = .flag_all, .doc = "Log more: once for info, twice for debug." },
        .{ .long = "stop-on-stdin-eof", .kind = .flag_all, .doc = "Drain and stop when standard input reaches EOF." },
    },
};

fn pathConv(_: void, _: Allocator, s: []const u8) Allocator.Error!argv.Matches.Converted([]const u8) {
    return .{ .ok = s };
}

fn required(m: *argv.Matches, index: usize, comptime name: []const u8) argv.Matches.Error![]const u8 {
    return try m.single(index, {}, pathConv) orelse {
        m.message = "required option --" ++ name ++ " is missing";
        return error.Usage;
    };
}

/// The options of a resolved command line; `error.Usage` leaves the
/// message in `m.message`.
fn readOptions(m: *argv.Matches) argv.Matches.Error!Options {
    return .{
        .socket = try required(m, opt.socket, "socket"),
        .db = try required(m, opt.db, "db"),
        .verbosity = try m.flagCount(opt.verbose),
        .stop_on_stdin_eof = try m.flagCount(opt.stop_on_stdin_eof) > 0,
    };
}

pub const Prepared = union(enum) {
    /// Help or a usage error was written: exit with this status.
    exit: u8,
    run: Options,
};

/// Reads the arguments after the program name; help goes to `out` and
/// usage errors to `err`. The options borrow from `arena` and `args`.
pub fn prepare(arena: Allocator, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) (Allocator.Error || std.Io.Writer.Error)!Prepared {
    switch (try argv.parse(arena, &cmd, args)) {
        .help => |path| {
            try argv.writeHelp(arena, out, prog, path);
            return .{ .exit = argv.exit_ok };
        },
        .usage => |u| {
            try argv.writeUsageError(err, prog, u.path, u.message);
            return .{ .exit = argv.exit_usage };
        },
        .run => |r| {
            var matches = r.matches;
            const parsed = readOptions(&matches) catch |e| switch (e) {
                error.Usage => {
                    try argv.writeUsageError(err, prog, r.path, matches.message);
                    return .{ .exit = argv.exit_usage };
                },
                error.OutOfMemory => return error.OutOfMemory,
            };
            return .{ .run = parsed };
        },
    }
}

const log_source = "lns.join";

fn startupFailed(message: []const u8, error_name: []const u8) void {
    logger.err(log_source, "startup_failed", message, .{ .error_name = error_name });
}

/// `/proc/sys/kernel/random/boot_id`: 36 characters, newline dropped.
fn hostBootId(out: *[36]u8) bool {
    var buf: [64]u8 = undefined;
    const text = fs.readFile("/proc/sys/kernel/random/boot_id", &buf, .{}) catch return false;
    const line = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
    if (line.len != 36) return false;
    @memcpy(out, line);
    return true;
}

fn monotonicMs(_: ?*const anyopaque) i64 {
    return @intCast(uv.hrtime() / std.time.ns_per_ms);
}

/// The adapter's clock and randomness (OCaml: `Eio.Time.Mono` and
/// `secure_random`); it emits nothing itself.
const SystemSource = struct {
    var dummy: u8 = 0;
    fn enabled(_: *anyopaque, _: O.Level, _: O.Event) bool {
        return false;
    }
    fn emit(_: *anyopaque, _: *const O.Entry) void {}
    fn nowNs(_: *anyopaque) i64 {
        return @intCast(uv.hrtime());
    }
    fn randomBytes(_: *anyopaque, out: []u8) void {
        @import("os").randomBytes(out);
    }
    const vtable: O.Observer.VTable = .{ .enabled = enabled, .emit = emit, .now_ns = nowNs, .random_bytes = randomBytes };
    const observer: O.Observer = .{ .ctx = &dummy, .vtable = &vtable };
};

const App = struct {
    gpa: Allocator,
    loop_storage: uv.Loop.Storage = undefined,
    loop: uv.Loop = undefined,
    rt: uv_runtime.Runtime = undefined,
    listener: *transport.Listener = undefined,
    server: ?*transport.Server = null,
    db: Db = undefined,
    boot_id: [36]u8 = undefined,
    handler: join.Service.Handler = undefined,
    sync: wire.Rpc.Dispatch = undefined,
    dispatcher: join.Service.Dispatcher = undefined,
    expiry_storage: uv.Timer.Storage = undefined,
    expiry: uv.Timer = undefined,
    drain_storage: uv.Timer.Storage = undefined,
    drain: uv.Timer = undefined,
    sigterm_storage: uv.Signal.Storage = undefined,
    sigterm: uv.Signal = undefined,
    stdin: StdinWatcher = .{},
    stopping: bool = false,

    fn expire(self: *App) void {
        // Failures are retried on the next tick (OCaml ignores the result).
        _ = C.expireHandoffs(&self.db, &self.boot_id, monotonicMs(null));
    }

    fn onExpiry(timer: *uv.Timer) void {
        timer.getData(App).?.expire();
    }

    fn onSigterm(signal: *uv.Signal, _: c_int) void {
        signal.getData(App).?.requestStop();
    }

    /// Watch stdin for EOF. A regular file or /dev/null reaches EOF at
    /// once, like the OCaml read loop.
    fn watchStdin(self: *App) void {
        self.stdin.start(self.loop, App, self, requestStop) catch self.requestStop();
    }

    fn requestStop(self: *App) void {
        if (self.stopping) return;
        self.stopping = true;
        self.sigterm.stop();
        self.stdin.stop();
        const server = self.server orelse return self.finish();
        // Bound the drain even if a peer holds a connection open. Without
        // the timer there is no bound: cancel the requests at once.
        self.drain.start(onDrainTimeout, 2_000, 0) catch |err| {
            logger.warn(log_source, "drain_unbounded", "cannot start the drain timer; cancelling open requests", .{ .error_name = @errorName(err) });
            return server.cancel(onServerDone);
        };
        server.stop(onServerDone);
    }

    fn onDrainTimeout(timer: *uv.Timer) void {
        const self = timer.getData(App).?;
        if (self.server) |server| server.cancel(onServerDone);
    }

    fn onServerDone(_: *transport.Server) void {
        const self = current.?;
        self.server = null;
        self.finish();
    }

    fn onServerEnded(_: *transport.Server) void {
        current.?.requestStop();
    }

    /// Close every handle; the loop then runs dry.
    fn finish(self: *App) void {
        self.expiry.close(null);
        self.drain.close(null);
        self.sigterm.close(null);
        self.stdin.close();
        self.listener.close(null);
        self.rt.close(null);
    }
};

/// The one running service (transport callbacks carry no user data).
var current: ?*App = null;

fn openHandles(app: *App) !void {
    app.expiry = try uv.Timer.init(&app.expiry_storage, app.loop);
    errdefer app.expiry.close(null);
    app.expiry.setData(app);
    app.drain = try uv.Timer.init(&app.drain_storage, app.loop);
    errdefer app.drain.close(null);
    app.drain.setData(app);
    app.sigterm = try uv.Signal.init(&app.sigterm_storage, app.loop);
    app.sigterm.setData(app);
}

fn serve(gpa: Allocator, options: Options, reporter: *const logs.Reporter) u8 {
    const app = gpa.create(App) catch |err| {
        startupFailed("out of memory", @errorName(err));
        return exit_failure;
    };
    defer gpa.destroy(app);
    app.* = .{ .gpa = gpa };
    app.loop = uv.Loop.init(&app.loop_storage) catch |err| {
        startupFailed("cannot start the event loop", @errorName(err));
        return exit_failure;
    };
    // The loop closes only once every handle is closed: a failure here is
    // a handle left open, worth a line in the log.
    defer app.loop.close() catch |err| logger.warn(log_source, "loop_close_failed", "event loop still has open handles at exit", .{ .error_name = @errorName(err) });
    app.rt.init(app.loop) catch |err| {
        startupFailed("cannot start the event loop", @errorName(err));
        return exit_failure;
    };
    var started = false;
    defer if (!started) {
        app.rt.close(null);
        app.loop.run(.default);
    };

    // Validate the socket directory before opening the database, which may
    // tighten the mode of its own parent.
    app.listener = transport.listenUnix(gpa, app.loop, options.socket, 64) catch |err| {
        logger.err(log_source, "listener_failed", "could not start the join listener; is the socket directory private and the path free?", .{
            .socket = options.socket,
            .error_name = @errorName(err),
        });
        return exit_failure;
    };
    var listening = true;
    defer if (listening) app.listener.close(null);
    if (!hostBootId(&app.boot_id)) {
        logger.err(log_source, "startup_failed", "cannot read the host boot ID", .{ .path = "/proc/sys/kernel/random/boot_id" });
        return exit_failure;
    }
    app.db = switch (C.openDb(gpa, options.db)) {
        .ok => |db| db,
        .err => {
            logger.err(log_source, "startup_failed", "cannot open the join database", .{ .db_path = options.db });
            return exit_failure;
        },
    };
    defer C.close(&app.db);

    // Debug spans reach the JSON log with -vv. They hold only IDs, outcome
    // and duration, never request fields.
    var adapter: logs.Adapter = .{ .reporter = reporter, .clock = SystemSource.observer };
    app.handler = .{
        .observer = adapter.observer(),
        .boot_id = &app.boot_id,
        .clock = .{ .now_ms = monotonicMs },
        .db = &app.db,
    };
    const limits = wire.default_limits;
    app.dispatcher = join.Service.dispatcher(limits, &app.handler);
    app.sync = app.dispatcher.dispatch();
    current = app;
    defer current = null;

    openHandles(app) catch |err| {
        startupFailed("cannot start the event loop", @errorName(err));
        return exit_failure;
    };
    // From here on `finish` closes the listener and the runtime.
    started = true;
    listening = false;

    app.expire();
    // Without the expiry timer, handoffs would never expire.
    app.expiry.start(App.onExpiry, 1_000, 1_000) catch |err| {
        startupFailed("cannot start the expiry timer", @errorName(err));
        app.finish();
        app.loop.run(.default);
        return exit_failure;
    };
    app.sigterm.start(App.onSigterm, .TERM) catch |err| {
        startupFailed("cannot install the SIGTERM handler", @errorName(err));
        app.finish();
        app.loop.run(.default);
        return exit_failure;
    };
    const server = transport.Server.start(gpa, app.loop, app.rt.clock(), .{ .limits = limits }, app.listener, .fromSync(&app.sync)) catch |err| {
        logger.err(log_source, "listener_failed", "could not start serving the join listener", .{
            .socket = options.socket,
            .error_name = @errorName(err),
        });
        app.requestStop();
        app.loop.run(.default);
        return exit_failure;
    };
    server.on_ended = App.onServerEnded;
    app.server = server;
    logger.info(log_source, "listener_started", "join listener started", .{ .socket = options.socket });
    if (options.stop_on_stdin_eof) app.watchStdin();
    app.loop.run(.default);
    return 0;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    const prepared = prepare(arena, args[1..], &out.writer, &err.writer) catch return argv.exit_internal;
    // Help and usage text is best effort: a closed stdout (`| head`) must
    // not turn `--help` into a failure.
    os.writeAll(os.stdout, out.written()) catch {};
    os.writeAll(os.stderr, err.written()) catch {};
    const parsed = switch (prepared) {
        .exit => |code| return code,
        .run => |o| o,
    };
    var reporter: logs.Reporter = .{ .service = "lns-join" };
    reporter.setLevel(switch (parsed.verbosity) {
        0 => .warning,
        1 => .info,
        else => .debug,
    });
    return serve(init.gpa, parsed, &reporter);
}

// PORT STATUS
// source: bin/lns_join/main.ml
// todos: 0    confidence: medium
// note: Eio fibers → one libuv loop (uv_signal for SIGTERM, uv_timer for
//       the expiry sweep and the 2 s drain bound, uv stream for stdin EOF);
//       Cmdliner → the shared `argv` package (help, usage errors and exit
//       codes 123 error, 124 usage, 125 internal);
//       startup failures and the listener are `lib/logger` events
//       (`startup_failed`, `listener_failed`, `listener_started`) instead of
//       OCaml's `lns-join: …` stderr lines

// The command line of `tagline-lns-join` (Cmdliner's behaviour in
// `bin/lns_join/main.ml`), read with the shared `argv` package.
const testing = std.testing;
const Run = struct { prepared: Prepared, out: []const u8, err: []const u8 };

fn parseRun(arena: std.mem.Allocator, args: []const []const u8) !Run {
    var out: std.Io.Writer.Allocating = .init(arena);
    var err: std.Io.Writer.Allocating = .init(arena);
    const prepared = try prepare(arena, args, &out.writer, &err.writer);
    return .{ .prepared = prepared, .out = out.written(), .err = err.written() };
}

fn parseOptions(arena: std.mem.Allocator, args: []const []const u8) !Options {
    return switch ((try parseRun(arena, args)).prepared) {
        .run => |o| o,
        .exit => error.ParseFailed,
    };
}

/// The usage error printed for `args`, after checking the exit code.
fn usageError(arena: std.mem.Allocator, args: []const []const u8) ![]const u8 {
    const r = try parseRun(arena, args);
    try testing.expectEqual(Prepared{ .exit = 124 }, r.prepared);
    try testing.expectEqualStrings("", r.out);
    return r.err;
}

test "lns_join main: options" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const o = try parseOptions(arena, &.{ "--socket", "/run/j/s", "--db=/var/j.db", "-vv", "--verbose", "--stop-on-stdin-eof" });
    try testing.expectEqualStrings("/run/j/s", o.socket);
    try testing.expectEqualStrings("/var/j.db", o.db);
    try testing.expectEqual(@as(usize, 3), o.verbosity);
    try testing.expect(o.stop_on_stdin_eof);
    const defaults = try parseOptions(arena, &.{ "--db", "d", "--socket=s" });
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

    const r = try parseRun(arena, &.{ "--socket", "s", "--help" });
    try testing.expectEqual(Prepared{ .exit = 0 }, r.prepared);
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
