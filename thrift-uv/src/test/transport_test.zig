//! Tests of the transport over real Unix sockets.
//! The loop is a private `uv.Loop`; timeouts run on a `MockClock`, advanced
//! by hand. Raw peers are plain
//! non-blocking libc sockets, independent of the transport under test.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const uv = @import("uv");
const core = @import("async");
const uv_runtime = @import("uv").runtime;
const wire = @import("thrift").wire;
const transport = @import("../root.zig");
const fs = @import("os").fs;
const Fixture = @import("thrift_transport_fixture").Define(wire, .{});
const Echo = Fixture.Echo;
const Other = Fixture.Other;

const lim = wire.default_limits;
const gpa = testing.allocator;
const empty = "\x00"; // a struct holding only STOP

// ------------------------------------------------------------ messages

fn message(a: Allocator, message_type: wire.MessageType, name: []const u8, seqid: i32, body: []const u8) ![]u8 {
    var b = wire.Buffer.init(a);
    errdefer b.deinit();
    try wire.writeMessageHeader(&b, .{ .name = name, .seqid = seqid, .message_type = message_type });
    try b.addSlice(body);
    return b.toOwnedSlice();
}

fn echo(a: Allocator, seqid: i32, value: i32) ![]u8 {
    var b = wire.Buffer.init(a);
    defer b.deinit();
    try Echo.encode_ping_args(&b, .{ .value = value });
    return message(a, .call, "Echo:ping", seqid, b.contents());
}

fn checkError(reply: []const u8, name: []const u8, seqid: i32, code: wire.ApplicationException.Code) !void {
    var env = switch (wire.Rpc.envelope(lim, reply)) {
        .ok => |env| env,
        .err => return error.TestUnexpectedResult,
    };
    try testing.expectEqualStrings(name, env.header.name);
    try testing.expectEqual(seqid, env.header.seqid);
    try testing.expectEqual(wire.MessageType.exception, env.header.message_type);
    const e = try wire.ApplicationException.read(&env.reader);
    try testing.expectEqual(code, e.code);
    try testing.expect(e.message == null);
    try testing.expectEqual(@as(usize, 0), env.reader.remaining());
}

fn checkSuccess(reply: []const u8, seqid: i32, value: i32) !void {
    var env = switch (wire.Rpc.envelope(lim, reply)) {
        .ok => |env| env,
        .err => return error.TestUnexpectedResult,
    };
    try testing.expectEqualStrings("ping", env.header.name);
    try testing.expectEqual(seqid, env.header.seqid);
    try testing.expectEqual(wire.MessageType.reply, env.header.message_type);
    // Read the field directly to check the RPC layout independently of the
    // generated result decoder. Apache thrift-rpc.md reserves field zero.
    try testing.expectEqualDeep(wire.FieldHeader{ .field = .{ .id = 0, .ty = .i32 } }, try env.reader.readFieldHeader());
    try testing.expectEqual(value, try env.reader.readI32());
    try testing.expectEqualDeep(wire.FieldHeader.stop, try env.reader.readFieldHeader());
    try testing.expectEqual(@as(usize, 0), env.reader.remaining());
}

// ------------------------------------------------------------ handlers

const EchoHandler = struct {
    pub fn ping(_: *EchoHandler, _: Allocator, args: Echo.ping_args) !wire.Result(i32, Echo.ping_exception) {
        return switch (args.value) {
            -1 => .{ .err = .{ .rejected = .{ .reason = "rejected" } } },
            -2 => error.PrivateExceptionDetails,
            -3 => error.Canceled,
            -5 => .{ .err = .{ .busy = .{ .retries = 5 } } },
            else => {
                var sum = args.value;
                if (args.add) |xs| for (xs) |x| {
                    sum +%= x;
                };
                return .{ .ok = sum };
            },
        };
    }
};

const OtherHandler = struct {
    pub fn ping(_: *OtherHandler, _: Allocator, _: Other.ping_args) !wire.Result([]const u8, Other.ping_exception) {
        return .{ .ok = "other" };
    }
};

/// The generated dispatchers behind `Rpc.Router`, plus
/// the `wait` handler (-4) that parks the request until it is cancelled.
const Routes = struct {
    echo_handler: EchoHandler = .{},
    other_handler: OtherHandler = .{},
    echo: Echo.Dispatcher(EchoHandler) = undefined,
    other: Other.Dispatcher(OtherHandler) = undefined,
    services: [2]wire.Rpc.Service = undefined,
    router: wire.Rpc.Router = undefined,
    sync: wire.Rpc.Dispatch = undefined,
    started: bool = false,
    hook_fired: bool = false,
    hook: core.Cancel.Hook = .{ .fire = fired },

    fn init(self: *Routes) void {
        self.* = .{};
        self.echo = .{ .limits = lim, .handler = &self.echo_handler };
        self.other = .{ .limits = lim, .handler = &self.other_handler };
        self.services = .{ .{ .name = "Echo", .dispatch = self.echo.dispatch() }, .{ .name = "Other", .dispatch = self.other.dispatch() } };
        self.router = .{ .limits = lim, .default = self.services[0].dispatch, .services = &self.services };
        self.sync = self.router.asDispatch();
    }

    fn dispatch(self: *Routes) transport.Dispatch {
        return .{ .ctx = self, .start = start };
    }

    fn waits(call: *transport.Call) bool {
        var env = switch (wire.Rpc.envelope(lim, call.request)) {
            .ok => |env| env,
            .err => return false,
        };
        if (!std.mem.eql(u8, wire.Rpc.nameParts(env.header.name).method, "ping")) return false;
        const args = Echo.decode_ping_args(&env.reader, call.arena) catch return false;
        return args.value == -4;
    }

    fn start(ctx: *const anyopaque, call: *transport.Call) void {
        const self: *Routes = @ptrCast(@alignCast(@constCast(ctx)));
        if (waits(call)) {
            self.started = true;
            // A call is not cancelled before its handler starts.
            call.cancel.register(&self.hook) catch unreachable;
            return;
        }
        const sync = transport.Dispatch.fromSync(&self.sync);
        sync.start(sync.ctx, call);
    }

    fn fired(hook: *core.Cancel.Hook) void {
        const self: *Routes = @fieldParentPtr("hook", hook);
        self.hook_fired = true;
    }
};

// ------------------------------------------------------------ event loop

const Env = struct {
    loop_storage: uv.Loop.Storage = undefined,
    loop: uv.Loop = undefined,
    rt: uv_runtime.Runtime = undefined,
    mock: core.MockClock = undefined,

    fn init(self: *Env) !void {
        self.loop = try uv.Loop.init(&self.loop_storage);
        try self.rt.init(self.loop);
        self.mock = .init(&self.rt.queue);
    }

    fn clock(self: *Env) core.Clock {
        return self.mock.clock();
    }

    fn turn(self: *Env) void {
        self.loop.run(.nowait);
        _ = self.rt.queue.drain();
    }

    /// Runs the loop until `done(ctx)` (about two seconds at most).
    fn spin(self: *Env, ctx: anytype, comptime done: fn (@TypeOf(ctx)) bool) !void {
        var i: usize = 0;
        while (!done(ctx)) : (i += 1) {
            if (i > 20_000) return error.TestTimeout;
            self.turn();
            try std.Io.sleep(testing.io, .fromMicroseconds(100), .awake);
        }
    }

    /// A few loop turns, for "nothing happens" checks.
    fn settle(self: *Env) !void {
        for (0..50) |_| {
            self.turn();
            try std.Io.sleep(testing.io, .fromMicroseconds(100), .awake);
        }
    }

    fn deinit(self: *Env) !void {
        self.rt.close(null);
        self.loop.run(.default);
        try self.loop.close();
    }
};

fn isTrue(flag: *const bool) bool {
    return flag.*;
}

/// The generated clients' transport over `transport.Client`: runs the loop
/// until the exchange completes (the fiber's blocking `call`).
const Sync = struct {
    env: *Env,
    client: *transport.Client,

    const Waiter = struct {
        exchange: transport.Client.Exchange,
        gpa: Allocator,
        result: ?(Allocator.Error!wire.Result([]const u8, transport.Error)) = null,

        fn done(exchange: *transport.Client.Exchange, r: wire.Result([]const u8, transport.Error)) void {
            const w: *Waiter = @fieldParentPtr("exchange", exchange);
            w.result = switch (r) {
                .ok => |bytes| if (w.gpa.dupe(u8, bytes)) |copy| .{ .ok = copy } else |e| e,
                .err => |e| .{ .err = e },
            };
        }

        fn finished(w: *const Waiter) bool {
            return w.result != null;
        }
    };

    pub fn call(self: Sync, a: Allocator, request: []const u8) Allocator.Error!wire.Result([]const u8, transport.Error) {
        var w: Waiter = .{ .exchange = .{ .request = request, .on_done = Waiter.done }, .gpa = a };
        self.client.call(&w.exchange);
        self.env.spin(&w, Waiter.finished) catch return .{ .err = .timeout };
        return w.result.?;
    }
};

/// A raw peer: a socket this thread reads and writes without waiting.
const Raw = struct {
    socket: *uv.Socket,
    env: *Env,
    inbox: std.ArrayList(u8) = .empty,

    fn connect(env: *Env, path: [:0]const u8) !Raw {
        return .{ .socket = try uv.Socket.connectPath(gpa, path), .env = env };
    }

    fn close(self: *Raw) void {
        self.inbox.deinit(gpa);
        self.socket.close();
    }

    fn send(self: *Raw, bytes: []const u8) !void {
        var rest = bytes;
        var tries: usize = 0;
        while (rest.len != 0) {
            const n = try self.socket.write(rest);
            if (n > 0) {
                rest = rest[n..];
                continue;
            }
            tries += 1;
            if (tries > 20_000) return error.TestTimeout;
            self.env.turn();
        }
    }

    fn sendFrame(self: *Raw, payload: []const u8) !void {
        var prefix: [4]u8 = undefined;
        std.mem.writeInt(u32, &prefix, @intCast(payload.len), .big);
        try self.send(&prefix);
        try self.send(payload);
    }

    /// Reads until `need` bytes are buffered; false at end of stream or
    /// when the server reset the connection.
    fn fill(self: *Raw, need: usize) !bool {
        var buf: [4096]u8 = undefined;
        var tries: usize = 0;
        while (self.inbox.items.len < need) {
            const read = self.socket.read(&buf) catch |err| switch (err) {
                error.ConnectionClosed => return false,
                else => return err,
            };
            if (read) |n| {
                if (n == 0) return false;
                try self.inbox.appendSlice(gpa, buf[0..n]);
                continue;
            }
            tries += 1;
            if (tries > 20_000) return error.TestTimeout;
            self.env.turn();
            try std.Io.sleep(testing.io, .fromMicroseconds(100), .awake);
        }
        return true;
    }

    /// One frame's payload; the caller frees it.
    fn readFrame(self: *Raw) ![]u8 {
        if (!try self.fill(4)) return error.EndOfStream;
        const size = std.mem.readInt(u32, self.inbox.items[0..4], .big);
        if (!try self.fill(4 + size)) return error.EndOfStream;
        const payload = try gpa.dupe(u8, self.inbox.items[4..][0..size]);
        const rest = self.inbox.items.len - 4 - size;
        std.mem.copyForwards(u8, self.inbox.items[0..rest], self.inbox.items[4 + size ..]);
        self.inbox.shrinkRetainingCapacity(rest);
        return payload;
    }

    fn expectEof(self: *Raw) !void {
        if (try self.fill(1)) return error.ExpectedConnectionClose;
    }
};

// ------------------------------------------------------------ tests

const Disconnected = enum { disconnected };

/// A scripted transport for the generated client.
const Scripted = struct {
    reply: ?[]const u8,

    pub fn call(self: Scripted, _: Allocator, _: []const u8) Allocator.Error!wire.Result([]const u8, Disconnected) {
        return if (self.reply) |r| .{ .ok = r } else .{ .err = .disconnected };
    }
};

fn scriptedPing(a: Allocator, reply: ?[]const u8) !wire.Result(i32, wire.Rpc.ClientError(Echo.ping_exception, Disconnected)) {
    return Echo.Client.ping(Disconnected, a, lim, Scripted{ .reply = reply }, true, 1, .{ .value = 42 });
}

test "thrift transport rpc layout" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var routes: Routes = undefined;
    routes.init();

    for ([_]struct { i32, i16 }{ .{ -1, 3 }, .{ -5, 7 } }) |case| {
        const reply = try routes.sync.run(a, "Echo:ping", try echo(a, 1, case[0]));
        var env = wire.Rpc.envelope(lim, reply).ok;
        // Declared exceptions use REPLY and keep their IDL field ID.
        try testing.expectEqual(wire.MessageType.reply, env.header.message_type);
        try testing.expectEqualDeep(wire.FieldHeader{ .field = .{ .id = case[1], .ty = .@"struct" } }, try env.reader.readFieldHeader());
        try env.reader.skip(.@"struct");
        try testing.expectEqualDeep(wire.FieldHeader.stop, try env.reader.readFieldHeader());
        try testing.expectEqual(@as(usize, 0), env.reader.remaining());
    }

    // Transport errors stay typed.
    try testing.expectEqual(Disconnected.disconnected, (try scriptedPing(a, null)).err.transport);
    try testing.expect((try scriptedPing(a, try message(a, .reply, "ping", 2, empty))).err == .invalid_reply);
    try testing.expect((try scriptedPing(a, try message(a, .reply, "Echo:ping", 1, empty))).err == .invalid_reply);
    const missing = (try scriptedPing(a, try message(a, .reply, "ping", 1, empty))).err.application;
    try testing.expectEqual(wire.ApplicationException.Code.missing_result, missing.code);
    try testing.expect(missing.message == null);
    var conflicting = wire.Buffer.init(a);
    try Echo.encode_ping_result(&conflicting, .{ .success = 42, .rejected = &.{ .reason = "rejected" } });
    try testing.expect((try scriptedPing(a, try message(a, .reply, "ping", 1, conflicting.contents()))).err == .invalid_reply);
}

var servers_done: usize = 0;
var server_ended: bool = false;
var listener_closed: bool = false;

fn onServerDone(_: *transport.Server) void {
    servers_done += 1;
}

fn onServerEnded(_: *transport.Server) void {
    server_ended = true;
}

fn onListenerClosed(_: *transport.Listener) void {
    listener_closed = true;
}

fn serversDone(n: usize) bool {
    return servers_done >= n;
}

fn statMode(path: []const u8) !u32 {
    return (try fs.stat(path, .{})).permissions();
}

/// A fresh directory from `std.testing.tmpDir`; `listenUnix` creates
/// `private` in it. The paths are relative, so the socket path stays short.
const Paths = struct {
    tmp: testing.TmpDir,
    dir: [:0]u8,
    socket: [:0]u8,

    fn init(a: Allocator) !Paths {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try std.fmt.allocPrintSentinel(a, ".zig-cache/tmp/{s}/private", .{tmp.sub_path}, 0);
        const socket = try std.fmt.allocPrintSentinel(a, "{s}/fixture.sock", .{dir}, 0);
        return .{ .tmp = tmp, .dir = dir, .socket = socket };
    }

    fn remove(self: *Paths) void {
        self.tmp.cleanup();
    }
};

test "a failed bind leaves the socket already at the path" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var paths = try Paths.init(arena.allocator());
    defer paths.remove();
    var env: Env = .{};
    try env.init();

    const first = try transport.listenUnix(gpa, env.loop, paths.socket, 8);
    try testing.expectError(error.Uv, transport.listenUnix(gpa, env.loop, paths.socket, 8));
    try env.settle();
    try testing.expectEqual(@as(u32, 0o600), try statMode(paths.socket));

    first.close(null);
    try env.deinit();
    try testing.expectError(error.FileNotFound, statMode(paths.socket));
}

test "thrift transport unix" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var paths = try Paths.init(a);
    defer paths.remove();
    var env: Env = .{};
    try env.init();
    servers_done = 0;
    server_ended = false;
    listener_closed = false;
    var routes: Routes = undefined;
    routes.init();

    const listener = try transport.listenUnix(gpa, env.loop, paths.socket, 8);
    try testing.expectEqual(@as(u32, 0o700), try statMode(paths.dir));
    try testing.expectEqual(@as(u32, 0o600), try statMode(paths.socket));
    const server = try transport.Server.start(gpa, env.loop, env.clock(), .{ .limits = lim }, listener, routes.dispatch());

    const client = try transport.Client.connect(gpa, env.loop, env.clock(), paths.socket, .{ .limits = lim });
    const sync: Sync = .{ .env = &env, .client = client };
    const T = transport.Error;
    try testing.expectEqual(@as(i32, 47), (try Echo.Client.ping(T, a, lim, sync, true, 1, .{ .value = 42, .add = &.{ 2, 3 } })).ok);
    try testing.expectEqualStrings("other", (try Other.Client.ping(T, a, lim, sync, true, 2, .{})).ok);
    // Unqualified names reach the default service.
    try testing.expectEqual(@as(i32, 42), (try Echo.Client.ping(T, a, lim, sync, false, 3, .{ .value = 42 })).ok);
    try testing.expectEqualStrings("rejected", (try Echo.Client.ping(T, a, lim, sync, true, 4, .{ .value = -1 })).err.declared.rejected.reason);
    try testing.expectEqual(@as(i32, 5), (try Echo.Client.ping(T, a, lim, sync, true, 5, .{ .value = -5 })).err.declared.busy.retries);

    for ([_]struct { []const u8, []const u8 }{ .{ "Echo:missing", "missing" }, .{ "Missing:ping", "ping" } }) |case| {
        const reply = (try sync.call(a, try message(a, .call, case[0], 6, empty))).ok;
        try checkError(reply, case[1], 6, .unknown_method);
    }
    try checkError((try sync.call(a, try echo(a, 7, -2))).ok, "ping", 7, .internal_error);
    // The connection survives unknown methods and handler failures.
    try testing.expectEqual(@as(i32, 42), (try Echo.Client.ping(T, a, lim, sync, true, 8, .{ .value = 42 })).ok);

    const malformed = [_]struct { []const u8, []const u8, i32 }{
        .{ try message(a, .call, "Echo:ping", 9, empty), "ping", 9 },
        .{ "\x80\x01\x00", "", 0 },
        .{ try std.mem.concat(a, u8, &.{ try echo(a, 10, 1), "\x00" }), "ping", 10 },
        .{ try message(a, .reply, "Echo:ping", 11, empty), "ping", 11 },
    };
    for (malformed) |case| {
        var raw = try Raw.connect(&env, paths.socket);
        defer raw.close();
        try raw.sendFrame(case[0]);
        const reply = try raw.readFrame();
        defer gpa.free(reply);
        try checkError(reply, case[1], case[2], .protocol_error);
        try raw.expectEof();
    }

    {
        // 1 MiB + 1: the peer sends only the frame prefix.
        var oversized = try Raw.connect(&env, paths.socket);
        defer oversized.close();
        try oversized.send("\x00\x10\x00\x01");
        try oversized.expectEof();
    }
    // Another connection survives invalid frames.
    try testing.expectEqual(@as(i32, 42), (try Echo.Client.ping(T, a, lim, sync, true, 13, .{ .value = 42 })).ok);

    {
        var pipeline = try Raw.connect(&env, paths.socket);
        defer pipeline.close();
        try pipeline.sendFrame(try echo(a, 14, 97));
        try pipeline.sendFrame(try echo(a, 15, 98));
        for ([_]struct { i32, i32 }{ .{ 14, 97 }, .{ 15, 98 } }) |case| {
            const reply = try pipeline.readFrame();
            defer gpa.free(reply);
            try checkSuccess(reply, case[0], case[1]);
        }
    }

    {
        var slow = try Raw.connect(&env, paths.socket);
        defer slow.close();
        try slow.sendFrame(try echo(a, 16, -4));
        try env.spin(&routes.started, isTrue);
        // Every connection also has an idle timer (60 s); the handler's
        // ten-second deadline comes first.
        env.mock.advance(10 * std.time.ns_per_s);
        const reply = try slow.readFrame();
        defer gpa.free(reply);
        try checkError(reply, "ping", 16, .internal_error);
        try testing.expect(routes.hook_fired);
    }

    client.close();
    try testing.expect((try sync.call(a, "")).err == .closed);

    const malformed_client = try transport.Client.connect(gpa, env.loop, env.clock(), paths.socket, .{ .limits = lim });
    const bad: Sync = .{ .env = &env, .client = malformed_client };
    // The client receives the protocol error, then is closed.
    try checkError((try bad.call(a, try message(a, .call, "Echo:ping", 17, empty))).ok, "ping", 17, .protocol_error);
    try testing.expect((try bad.call(a, "")).err == .closed);
    client.destroy();
    malformed_client.destroy();

    server.cancel(onServerDone);
    try env.spin(@as(usize, 1), serversDone);

    // A handler that propagates cancellation ends the server.
    const cancelling = try transport.Server.start(gpa, env.loop, env.clock(), .{ .limits = lim }, listener, routes.dispatch());
    cancelling.on_ended = onServerEnded;
    {
        var raw = try Raw.connect(&env, paths.socket);
        defer raw.close();
        try raw.sendFrame(try echo(a, 18, -3));
        try raw.expectEof();
    }
    try env.spin(&server_ended, isTrue);
    try testing.expectEqual(@as(?anyerror, error.Canceled), cancelling.failure);
    cancelling.stop(onServerDone);
    try testing.expectEqual(@as(usize, 2), servers_done);

    listener.close(onListenerClosed);
    try env.spin(&listener_closed, isTrue);
    try env.deinit();
}

fn acceptedAtLeast(n: usize) fn (*const transport.Server) bool {
    return struct {
        fn f(s: *const transport.Server) bool {
            return s.accepted >= n;
        }
    }.f;
}

test "thrift transport connection bound" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var paths = try Paths.init(arena.allocator());
    defer paths.remove();
    var env: Env = .{};
    try env.init();
    servers_done = 0;
    listener_closed = false;
    var routes: Routes = undefined;
    routes.init();

    const listener = try transport.listenUnix(gpa, env.loop, paths.socket, 8);
    const server = try transport.Server.start(gpa, env.loop, env.clock(), .{ .limits = lim, .max_connections = 1 }, listener, routes.dispatch());
    var first = try Raw.connect(&env, paths.socket);
    defer first.close();
    try env.spin(@as(*const transport.Server, server), acceptedAtLeast(1));
    var second = try Raw.connect(&env, paths.socket);
    defer second.close();
    try env.settle();
    // The second connection is not accepted while the first is idle.
    try testing.expectEqual(@as(usize, 1), server.accepted);
    env.mock.advance(60 * std.time.ns_per_s);
    try env.spin(@as(*const transport.Server, server), acceptedAtLeast(2));
    try first.expectEof();

    server.cancel(onServerDone);
    try env.spin(@as(usize, 1), serversDone);
    listener.close(onListenerClosed);
    try env.spin(&listener_closed, isTrue);
    try env.deinit();
}

// ------------------------------------------------------------ async dispatch

/// The generated `AsyncDispatcher` over the real transport. `ping`:
/// - value -6: parks and completes one second later (a handler
///   suspended on a long-poll), unregistering its cancellation hook;
/// - value -4: parks until the request timeout cancels it;
/// - otherwise as `EchoHandler`, completed at once.
const AsyncEcho = struct {
    const D = Echo.AsyncDispatcher(AsyncEcho, transport.Call);
    clock: core.Clock,
    sync: EchoHandler = .{},
    parked: ?*D.ping_reply = null,
    later: core.Clock.Timer = .{ .task = .{ .run = wake } },
    hook: core.Cancel.Hook = .{ .fire = cancelled },
    hook_fired: bool = false,
    completed_late: bool = false,

    pub fn ping(self: *AsyncEcho, reply: *D.ping_reply, args: Echo.ping_args) void {
        if (args.value == -6 or args.value == -4) {
            reply.call().cancel.register(&self.hook) catch return;
            self.parked = reply;
            if (args.value == -6) self.clock.sleep(&self.later, std.time.ns_per_s);
            return;
        }
        switch (self.sync.ping(reply.arena(), args) catch |e| return reply.fail(e)) {
            .ok => |v| reply.ok(v),
            .err => |failure| reply.declared(failure),
        }
    }

    fn wake(task: *core.Task) void {
        const timer: *core.Clock.Timer = @fieldParentPtr("task", task);
        const self: *AsyncEcho = @fieldParentPtr("later", timer);
        const reply = self.parked orelse return;
        self.parked = null;
        reply.call().cancel.unregister(&self.hook);
        self.completed_late = true;
        reply.ok(-6);
    }

    fn cancelled(hook: *core.Cancel.Hook) void {
        const self: *AsyncEcho = @fieldParentPtr("hook", hook);
        self.hook_fired = true;
        // The call is abandoned: never complete it.
        self.parked = null;
        self.clock.cancel(&self.later);
    }
};

fn isParked(h: *const AsyncEcho) bool {
    return h.parked != null;
}

/// Keeps every call past its handler, as a handler waiting for another
/// thread does.
const Keeper = struct {
    call: ?*transport.Call = null,

    var live: usize = 0;

    fn start(ctx: *const anyopaque, call: *transport.Call) void {
        const self: *Keeper = @ptrCast(@alignCast(@constCast(ctx)));
        call.retain();
        self.call = call;
    }

    fn create(allocator: std.mem.Allocator, _: []const u8) anyerror!*anyopaque {
        const context = try allocator.create(u64);
        context.* = 7;
        live += 1;
        return context;
    }

    fn destroy(allocator: std.mem.Allocator, context: *anyopaque) void {
        allocator.destroy(@as(*u64, @ptrCast(@alignCast(context))));
        live -= 1;
    }

    fn hasCall(self: *const Keeper) bool {
        return self.call != null;
    }

    fn abandoned(self: *const Keeper) bool {
        return self.call.?.done;
    }
};

test "thrift transport a retained call outlives its peer and holds the server" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var paths = try Paths.init(a);
    defer paths.remove();
    var env: Env = .{};
    try env.init();
    servers_done = 0;
    listener_closed = false;
    Keeper.live = 0;

    var keeper: Keeper = .{};
    const listener = try transport.listenUnix(gpa, env.loop, paths.socket, 8);
    const server = try transport.Server.start(gpa, env.loop, env.clock(), .{
        .limits = lim,
        .connection_context = .{ .create = Keeper.create, .destroy = Keeper.destroy },
    }, listener, .{ .ctx = &keeper, .start = Keeper.start });

    var peer = try Raw.connect(&env, paths.socket);
    try peer.sendFrame(try echo(a, 1, 1));
    try env.spin(&keeper, Keeper.hasCall);
    peer.close();
    try env.spin(&keeper, Keeper.abandoned);
    server.cancel(onServerDone);
    for (0..20) |_| env.turn();
    try testing.expectEqual(0, servers_done);

    const call = keeper.call.?;
    try testing.expect(call.done and call.cancel.canceled);
    try testing.expectEqual(7, @as(*u64, @ptrCast(@alignCast(call.connection_context.?))).*);
    try testing.expectEqualStrings("Echo:ping", call.name);
    call.reply("too late");
    try testing.expectEqual(1, Keeper.live);
    call.release();
    try testing.expectEqual(0, Keeper.live);
    try env.spin(@as(usize, 1), serversDone);

    listener.close(onListenerClosed);
    try env.spin(&listener_closed, isTrue);
    try env.deinit();
}

test "thrift transport async dispatcher" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var paths = try Paths.init(a);
    defer paths.remove();
    var env: Env = .{};
    try env.init();
    servers_done = 0;
    listener_closed = false;

    var handler: AsyncEcho = .{ .clock = env.clock() };
    const d: AsyncEcho.D = .{ .limits = lim, .handler = &handler };
    const R = wire.Rpc.AsyncRouter(transport.Call);
    const routes = [_]R.Route{.{ .name = "Echo", .dispatch = d.dispatch() }};
    const router: R = .{ .limits = lim, .default = d.dispatch(), .services = &routes };

    const listener = try transport.listenUnix(gpa, env.loop, paths.socket, 8);
    const server = try transport.Server.start(gpa, env.loop, env.clock(), .{ .limits = lim }, listener, router.asDispatch());
    const client = try transport.Client.connect(gpa, env.loop, env.clock(), paths.socket, .{ .limits = lim });
    const sync: Sync = .{ .env = &env, .client = client };
    const T = transport.Error;

    try testing.expectEqual(@as(i32, 47), (try Echo.Client.ping(T, a, lim, sync, true, 1, .{ .value = 42, .add = &.{ 2, 3 } })).ok);
    try testing.expectEqual(@as(i32, 42), (try Echo.Client.ping(T, a, lim, sync, false, 2, .{ .value = 42 })).ok);
    try testing.expectEqualStrings("rejected", (try Echo.Client.ping(T, a, lim, sync, true, 3, .{ .value = -1 })).err.declared.rejected.reason);
    try testing.expectEqual(@as(i32, 5), (try Echo.Client.ping(T, a, lim, sync, true, 4, .{ .value = -5 })).err.declared.busy.retries);
    try checkError((try sync.call(a, try echo(a, 5, -2))).ok, "ping", 5, .internal_error);
    try checkError((try sync.call(a, try message(a, .call, "Missing:ping", 6, empty))).ok, "ping", 6, .unknown_method);
    try checkError((try sync.call(a, try message(a, .call, "Echo:missing", 7, empty))).ok, "missing", 7, .unknown_method);

    {
        // Completed later, while other connections are served.
        var slow = try Raw.connect(&env, paths.socket);
        defer slow.close();
        try slow.sendFrame(try echo(a, 8, -6));
        try env.spin(&handler, isParked);
        var other = try Raw.connect(&env, paths.socket);
        defer other.close();
        try other.sendFrame(try echo(a, 9, 11));
        const quick = try other.readFrame();
        defer gpa.free(quick);
        try checkSuccess(quick, 9, 11);
        env.mock.advance(std.time.ns_per_s);
        const reply = try slow.readFrame();
        defer gpa.free(reply);
        try checkSuccess(reply, 8, -6);
        try testing.expect(handler.completed_late and !handler.hook_fired);
    }
    {
        // Abandoned by the request timeout: the hook fires and the
        // transport answers.
        var stuck = try Raw.connect(&env, paths.socket);
        defer stuck.close();
        try stuck.sendFrame(try echo(a, 10, -4));
        try env.spin(&handler, isParked);
        env.mock.advance(10 * std.time.ns_per_s);
        const reply = try stuck.readFrame();
        defer gpa.free(reply);
        try checkError(reply, "ping", 10, .internal_error);
        try testing.expect(handler.hook_fired and handler.parked == null);
    }

    client.close();
    client.destroy();
    server.cancel(onServerDone);
    try env.spin(@as(usize, 1), serversDone);
    listener.close(onListenerClosed);
    try env.spin(&listener_closed, isTrue);
    try env.deinit();
}
