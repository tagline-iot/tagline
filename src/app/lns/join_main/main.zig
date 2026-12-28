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
const StdinWatcher = @import("uv").stdin.Watcher;
const Allocator = std.mem.Allocator;
const uv = @import("uv");
const wire = @import("../../../lib/thrift/wire.zig");
const transport = @import("../../../lib/thrift/transport.zig");
const uv_runtime = @import("uv").runtime;
const O = @import("../../../lib/observability.zig");
const logs = @import("../../../lib/observability/logs.zig");
const logger = @import("../../../lib/logger.zig");
const Db = @import("../../../lib/db/lns_storage.zig").Db;
const join = @import("../join.zig");
const C = join.Commissioning;

/// Cmdliner's exit codes: `Error` from the term, and a command-line error.
const exit_failure: u8 = 123;
const exit_usage: u8 = 124;

pub const Options = struct {
    socket: []const u8,
    db: []const u8,
    verbosity: usize = 0,
    stop_on_stdin_eof: bool = false,
};

pub const ParseError = union(enum) {
    missing: []const u8,
    unknown: []const u8,
    needs_value: []const u8,
};

/// Parse the arguments after the program name (Cmdliner: `--opt VALUE`,
/// `--opt=VALUE`, repeatable `-v`/`--verbose`, and `-vv`).
pub fn parse(args: []const []const u8) union(enum) { ok: Options, err: ParseError } {
    var socket: ?[]const u8 = null;
    var db: ?[]const u8 = null;
    var options: Options = .{ .socket = "", .db = "" };
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const eq = std.mem.indexOfScalar(u8, arg, '=');
        const name = if (std.mem.startsWith(u8, arg, "--") and eq != null) arg[0..eq.?] else arg;
        if (std.mem.eql(u8, name, "--socket") or std.mem.eql(u8, name, "--db")) {
            const value = if (eq != null and name.len != arg.len) arg[eq.? + 1 ..] else blk: {
                i += 1;
                if (i == args.len) return .{ .err = .{ .needs_value = name } };
                break :blk args[i];
            };
            if (std.mem.eql(u8, name, "--socket")) socket = value else db = value;
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            options.verbosity += 1;
        } else if (arg.len >= 2 and arg[0] == '-' and arg[1] != '-' and std.mem.allEqual(u8, arg[1..], 'v')) {
            options.verbosity += arg.len - 1;
        } else if (std.mem.eql(u8, arg, "--stop-on-stdin-eof")) {
            options.stop_on_stdin_eof = true;
        } else {
            return .{ .err = .{ .unknown = arg } };
        }
    }
    options.socket = socket orelse return .{ .err = .{ .missing = "--socket" } };
    options.db = db orelse return .{ .err = .{ .missing = "--db" } };
    return .{ .ok = options };
}

fn writeStderr(text: []const u8) void {
    var rest = text;
    while (rest.len > 0) {
        const n = std.c.write(std.posix.STDERR_FILENO, rest.ptr, rest.len);
        if (n <= 0) return;
        rest = rest[@intCast(n)..];
    }
}

const log_source = "lns.join";

/// A command-line error, before logging is set up.
fn usageError(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    writeStderr(std.fmt.bufPrint(&buf, "lns-join: " ++ fmt ++ "\n", args) catch "lns-join: error\n");
}

fn startupFailed(message: []const u8, error_name: []const u8) void {
    logger.err(log_source, "startup_failed", message, .{ .error_name = error_name });
}

/// `/proc/sys/kernel/random/boot_id`: 36 characters, newline dropped.
fn hostBootId(out: *[36]u8) bool {
    const fd = std.c.open("/proc/sys/kernel/random/boot_id", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return false;
    defer _ = std.c.close(fd);
    var buf: [64]u8 = undefined;
    const n = std.c.read(fd, &buf, buf.len);
    if (n <= 0) return false;
    const text: []const u8 = buf[0..@intCast(n)];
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
        std.c.arc4random_buf(out.ptr, out.len);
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
        // Bound the drain even if a peer holds a connection open.
        self.drain.start(onDrainTimeout, 2_000, 0) catch {};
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
    defer app.loop.close() catch {};
    app.rt.init(app.loop) catch |err| {
        startupFailed("cannot start the event loop", @errorName(err));
        return exit_failure;
    };
    var started = false;
    defer if (!started) {
        app.rt.close(null);
        app.loop.run(.default) catch {};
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
    app.expiry.start(App.onExpiry, 1_000, 1_000) catch {};
    app.sigterm.start(App.onSigterm, @backingInt(std.posix.SIG.TERM)) catch |err| {
        startupFailed("cannot install the SIGTERM handler", @errorName(err));
        app.finish();
        app.loop.run(.default) catch {};
        return exit_failure;
    };
    const server = transport.Server.start(gpa, app.loop, app.rt.clock(), .{ .limits = limits }, app.listener, .fromSync(&app.sync)) catch |err| {
        logger.err(log_source, "listener_failed", "could not start serving the join listener", .{
            .socket = options.socket,
            .error_name = @errorName(err),
        });
        app.requestStop();
        app.loop.run(.default) catch {};
        return exit_failure;
    };
    server.on_ended = App.onServerEnded;
    app.server = server;
    logger.info(log_source, "listener_started", "join listener started", .{ .socket = options.socket });
    if (options.stop_on_stdin_eof) app.watchStdin();
    app.loop.run(.default) catch {};
    return 0;
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = switch (parse(args[1..])) {
        .ok => |o| o,
        .err => |e| {
            switch (e) {
                .missing => |name| usageError("required option {s} is missing", .{name}),
                .unknown => |arg| usageError("unknown option {s}", .{arg}),
                .needs_value => |name| usageError("option {s} needs an argument", .{name}),
            }
            writeStderr("Usage: tagline-lns-join --socket PATH --db PATH [-v|-vv] [--stop-on-stdin-eof]\n");
            return exit_usage;
        },
    };
    var reporter: logs.Reporter = .{ .service = "lns-join" };
    reporter.setLevel(switch (options.verbosity) {
        0 => .warning,
        1 => .info,
        else => .debug,
    });
    return serve(init.gpa, options, &reporter);
}

// PORT STATUS
// source: bin/lns_join/main.ml
// todos: 0    confidence: medium
// note: Eio fibers → one libuv loop (uv_signal for SIGTERM, uv_timer for
//       the expiry sweep and the 2 s drain bound, uv stream for stdin EOF);
//       Cmdliner → `parse` with Cmdliner's exit codes (123 error, 124 usage);
//       startup failures and the listener are `lib/logger` events
//       (`startup_failed`, `listener_failed`, `listener_started`) instead of
//       OCaml's `lns-join: …` stderr lines
