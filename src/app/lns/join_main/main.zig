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
const Allocator = std.mem.Allocator;
const c = @import("uv_c");
const wire = @import("../../../lib/thrift/wire.zig");
const transport = @import("../../../lib/thrift/transport.zig");
const uv_runtime = @import("../../../lib/async/uv_runtime.zig");
const O = @import("../../../lib/observability.zig");
const logs = @import("../../../lib/observability/logs.zig");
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

fn fail(comptime fmt: []const u8, args: anytype) void {
    var buf: [512]u8 = undefined;
    writeStderr(std.fmt.bufPrint(&buf, "lns-join: " ++ fmt ++ "\n", args) catch "lns-join: error\n");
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
    return @intCast(c.uv_hrtime() / std.time.ns_per_ms);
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
        return @intCast(c.uv_hrtime());
    }
    fn randomBytes(_: *anyopaque, out: []u8) void {
        std.c.arc4random_buf(out.ptr, out.len);
    }
    const vtable: O.Observer.VTable = .{ .enabled = enabled, .emit = emit, .now_ns = nowNs, .random_bytes = randomBytes };
    const observer: O.Observer = .{ .ctx = &dummy, .vtable = &vtable };
};

const App = struct {
    gpa: Allocator,
    loop: c.uv_loop_t = undefined,
    rt: uv_runtime.Runtime = undefined,
    listener: *transport.Listener = undefined,
    server: ?*transport.Server = null,
    db: Db = undefined,
    boot_id: [36]u8 = undefined,
    handler: join.Service.Handler = undefined,
    sync: wire.Rpc.Dispatch = undefined,
    dispatcher: join.Service.Dispatcher = undefined,
    expiry: c.uv_timer_t = undefined,
    drain: c.uv_timer_t = undefined,
    sigterm: c.uv_signal_t = undefined,
    stdin_pipe: c.uv_pipe_t = undefined,
    stdin_tty: c.uv_tty_t = undefined,
    stdin_stream: ?*c.uv_stream_t = null,
    stopping: bool = false,

    fn from(h: anytype) *App {
        return @ptrCast(@alignCast(h.*.data));
    }

    fn expire(self: *App) void {
        // Failures are retried on the next tick (OCaml ignores the result).
        _ = C.expireHandoffs(&self.db, &self.boot_id, monotonicMs(null));
    }

    fn onExpiry(t: [*c]c.uv_timer_t) callconv(.c) void {
        from(t).expire();
    }

    fn onSigterm(s: [*c]c.uv_signal_t, _: c_int) callconv(.c) void {
        from(s).requestStop();
    }

    fn onAlloc(_: [*c]c.uv_handle_t, _: usize, buf: [*c]c.uv_buf_t) callconv(.c) void {
        const Scratch = struct {
            var bytes: [4096]u8 = undefined;
        };
        buf.*.base = &Scratch.bytes;
        buf.*.len = Scratch.bytes.len;
    }

    fn onStdin(s: [*c]c.uv_stream_t, nread: isize, _: [*c]const c.uv_buf_t) callconv(.c) void {
        if (nread < 0) from(s).requestStop();
    }

    /// Watch stdin for EOF. A regular file or /dev/null reaches EOF at
    /// once, like the OCaml read loop.
    fn watchStdin(self: *App) void {
        const stream: *c.uv_stream_t = switch (c.uv_guess_handle(0)) {
            c.UV_TTY => blk: {
                if (c.uv_tty_init(&self.loop, &self.stdin_tty, 0, 1) != 0) return self.requestStop();
                break :blk @ptrCast(&self.stdin_tty);
            },
            c.UV_NAMED_PIPE => blk: {
                if (c.uv_pipe_init(&self.loop, &self.stdin_pipe, 0) != 0) return self.requestStop();
                if (c.uv_pipe_open(&self.stdin_pipe, 0) != 0) {
                    c.uv_close(@ptrCast(&self.stdin_pipe), null);
                    return self.requestStop();
                }
                break :blk @ptrCast(&self.stdin_pipe);
            },
            else => return self.requestStop(),
        };
        stream.data = self;
        self.stdin_stream = stream;
        if (c.uv_read_start(stream, onAlloc, onStdin) != 0) self.requestStop();
    }

    fn requestStop(self: *App) void {
        if (self.stopping) return;
        self.stopping = true;
        _ = c.uv_signal_stop(&self.sigterm);
        if (self.stdin_stream) |s| _ = c.uv_read_stop(s);
        const server = self.server orelse return self.finish();
        // Bound the drain even if a peer holds a connection open.
        _ = c.uv_timer_start(&self.drain, onDrainTimeout, 2_000, 0);
        server.stop(onServerDone);
    }

    fn onDrainTimeout(t: [*c]c.uv_timer_t) callconv(.c) void {
        const self = from(t);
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
        _ = c.uv_timer_stop(&self.expiry);
        _ = c.uv_timer_stop(&self.drain);
        c.uv_close(@ptrCast(&self.expiry), null);
        c.uv_close(@ptrCast(&self.drain), null);
        c.uv_close(@ptrCast(&self.sigterm), null);
        if (self.stdin_stream) |s| c.uv_close(@ptrCast(s), null);
        self.listener.close(null);
        self.rt.close(null);
    }
};

/// The one running service (transport callbacks carry no user data).
var current: ?*App = null;

fn serve(gpa: Allocator, options: Options, reporter: *const logs.Reporter) u8 {
    const app = gpa.create(App) catch {
        fail("out of memory", .{});
        return exit_failure;
    };
    defer gpa.destroy(app);
    app.* = .{ .gpa = gpa };
    if (c.uv_loop_init(&app.loop) != 0) {
        fail("cannot start the event loop", .{});
        return exit_failure;
    }
    defer _ = c.uv_loop_close(&app.loop);
    app.rt.init(&app.loop) catch {
        fail("cannot start the event loop", .{});
        return exit_failure;
    };
    var started = false;
    defer if (!started) {
        app.rt.close(null);
        _ = c.uv_run(&app.loop, c.UV_RUN_DEFAULT);
    };

    // Validate the socket directory before opening the database, which may
    // tighten the mode of its own parent.
    app.listener = transport.listenUnix(gpa, &app.loop, options.socket, 64) catch |e| {
        fail("cannot listen on {s}: {s}", .{ options.socket, @errorName(e) });
        return exit_failure;
    };
    var listening = true;
    defer if (listening) app.listener.close(null);
    if (!hostBootId(&app.boot_id)) {
        fail("cannot read host boot ID", .{});
        return exit_failure;
    }
    app.db = switch (C.openDb(gpa, options.db)) {
        .ok => |db| db,
        .err => {
            fail("cannot open join database", .{});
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

    for ([_]*c.uv_timer_t{ &app.expiry, &app.drain }) |t| {
        _ = c.uv_timer_init(&app.loop, t);
        t.data = app;
    }
    _ = c.uv_signal_init(&app.loop, &app.sigterm);
    app.sigterm.data = app;
    // From here on `finish` closes the listener and the runtime.
    started = true;
    listening = false;

    app.expire();
    _ = c.uv_timer_start(&app.expiry, App.onExpiry, 1_000, 1_000);
    if (c.uv_signal_start(&app.sigterm, App.onSigterm, @backingInt(std.posix.SIG.TERM)) != 0) {
        fail("cannot install the SIGTERM handler", .{});
        app.finish();
        _ = c.uv_run(&app.loop, c.UV_RUN_DEFAULT);
        return exit_failure;
    }
    const server = transport.Server.start(gpa, &app.loop, app.rt.clock(), .{ .limits = limits }, app.listener, .fromSync(&app.sync)) catch {
        fail("cannot start the join service", .{});
        app.requestStop();
        _ = c.uv_run(&app.loop, c.UV_RUN_DEFAULT);
        return exit_failure;
    };
    server.on_ended = App.onServerEnded;
    app.server = server;
    if (options.stop_on_stdin_eof) app.watchStdin();
    _ = c.uv_run(&app.loop, c.UV_RUN_DEFAULT);
    return 0;
}

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = switch (parse(args[1..])) {
        .ok => |o| o,
        .err => |e| {
            switch (e) {
                .missing => |name| fail("required option {s} is missing", .{name}),
                .unknown => |arg| fail("unknown option {s}", .{arg}),
                .needs_value => |name| fail("option {s} needs an argument", .{name}),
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
//       Cmdliner → `parse` with Cmdliner's exit codes (123 error, 124 usage)
