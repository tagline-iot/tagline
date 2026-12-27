//! Port of lib/thrift_eio: sequential framed Apache Thrift connections over
//! Unix-domain, TCP and TLS sockets on the libuv loop (the `uv` package).
//!
//! Eio → libuv mapping (PORTING.md §10):
//! - The blocking `read_frame`/`write_frame` over flows become per-connection
//!   state machines driven by libuv callbacks. Each connection keeps its own
//!   inbox: the 4-byte prefix is validated before payload bytes are kept, and
//!   reading pauses while a request is in flight (pipelined frames wait).
//! - A handler fiber becomes an asynchronous `Dispatch`: the transport hands
//!   out a `Call` and the handler completes it now or later. Eio cancellation
//!   is `Call.cancel` (an `async_core.Cancel`): the request timeout and server
//!   shutdown fire it, and a handler that completes later must register a
//!   hook and stop when it fires. `Dispatch` is `wire.Rpc.AsyncDispatch(Call)`:
//!   generated `AsyncDispatcher`s and `wire.Rpc.AsyncRouter` plug in directly,
//!   and `Dispatch.fromSync` adapts a synchronous `wire.Rpc.Dispatch`.
//! - Timeouts run on an `async_core.Clock`, so tests use `MockClock`.
//! - The blocking `Client.call` becomes `Client.call(*Call)` with a callback;
//!   calls are serialized FIFO, as by OCaml's mutex.
//!
//! Lifetime: `Listener`, `Server`, `Client` and their connections embed
//! libuv handles. They are heap-allocated and freed only after libuv's close
//! callbacks ran, so keep the loop running until their `on_closed`/`on_done`
//! callbacks fire.

const std = @import("std");
const Allocator = std.mem.Allocator;
const uv = @import("uv");
const core = @import("../async/async_core.zig");
const wire = @import("wire.zig");
const Result = @import("../result.zig").Result;

const List = std.DoublyLinkedList;

/// OCaml `Thrift_eio.error`. `io` carries the libuv status.
pub const Error = union(enum) {
    frame: wire.Error,
    end_of_stream,
    io: c_int,
    timeout,
    closed,
};

/// Frame one outbound payload (`write_frame` before the write). An outbound
/// size error leaves the stream untouched. The caller owns the bytes.
pub fn encodeFrame(gpa: Allocator, lim: wire.Limits, payload: []const u8) Allocator.Error!Result([]u8, Error) {
    return switch (try wire.Frame.encode(gpa, lim, payload)) {
        .ok => |bytes| .{ .ok = bytes },
        .err => |e| .{ .err = .{ .frame = e } },
    };
}

/// Buffered inbound bytes of one stream: complete frames are taken one at a
/// time; the prefix is checked before the payload is kept (`read_frame`).
const Inbox = struct {
    bytes: std.ArrayList(u8) = .empty,
    /// Length of the frame handed out by the last `take`, removed by `drop`.
    taken: usize = 0,

    const Next = union(enum) { need_more, frame: []const u8, invalid: wire.Error };

    fn deinit(self: *Inbox, gpa: Allocator) void {
        self.bytes.deinit(gpa);
    }

    fn append(self: *Inbox, gpa: Allocator, data: []const u8) Allocator.Error!void {
        try self.bytes.appendSlice(gpa, data);
    }

    /// The next complete frame's payload, valid until `drop`.
    fn take(self: *Inbox, lim: wire.Limits) Next {
        std.debug.assert(self.taken == 0);
        if (self.bytes.items.len < 4) return .need_more;
        const raw = std.mem.readInt(i32, self.bytes.items[0..4], .big);
        const size = switch (wire.Frame.checkLength(lim, raw)) {
            .ok => |n| n,
            .err => |e| return .{ .invalid = e },
        };
        if (self.bytes.items.len - 4 < size) return .need_more;
        self.taken = 4 + size;
        return .{ .frame = self.bytes.items[4..][0..size] };
    }

    fn drop(self: *Inbox) void {
        const n = self.taken;
        self.taken = 0;
        const rest = self.bytes.items.len - n;
        std.mem.copyForwards(u8, self.bytes.items[0..rest], self.bytes.items[n..]);
        self.bytes.shrinkRetainingCapacity(rest);
    }

    /// Whether more bytes than one frame's worth are already buffered, so
    /// reading should pause (backpressure).
    fn full(self: *const Inbox, lim: wire.Limits) bool {
        return self.bytes.items.len >= lim.max_frame + 4;
    }
};

const read_chunk = 64 * 1024;

// ------------------------------------------------------------- dispatch

/// One in-flight request (OCaml: the fiber running `dispatch name request`).
/// Complete it exactly once with `reply` or `fail`, unless `cancel` fired.
pub const Call = struct {
    /// Freed once the reply is written: allocate the reply here, or keep it
    /// alive until then.
    arena: Allocator,
    name: []const u8,
    request: []const u8,
    /// Optional per-connection context such as an authentication limiter.
    connection_context: ?*anyopaque = null,
    /// Monotonic identity for this use of the connection's reusable Call
    /// storage. Async responders capture it so a completion retained past
    /// cancellation cannot answer a later request on the same connection.
    generation: u64,
    /// Fired when the transport abandons the request (request timeout,
    /// server cancellation). After its hook fired a handler must not complete
    /// the call.
    cancel: core.Cancel = .{},
    conn: *Connection,
    done: bool = false,

    /// Keep this memory, `arena` and `connection_context` valid until a
    /// matching `release`, even after the peer has gone. A handler that
    /// looks at the call from a later callback needs this. The connection
    /// counts as open until then, so the server does not finish first.
    pub fn retain(call: *Call) void {
        call.conn.retained += 1;
    }

    /// The call may be gone when this returns.
    pub fn release(call: *Call) void {
        const conn = call.conn;
        conn.retained -= 1;
        if (conn.closed and conn.retained == 0) conn.finish();
    }

    /// Answer with an unframed reply.
    pub fn reply(call: *Call, bytes: []const u8) void {
        if (call.done) return;
        call.done = true;
        call.conn.completed(.{ .reply = bytes });
    }

    /// Complete only if this is still the same in-flight request.
    pub fn replyFor(call: *Call, generation: u64, bytes: []const u8) void {
        if (call.generation != generation) return;
        call.reply(bytes);
    }

    /// A handler failure (OCaml: an exception). `error.Canceled` propagates
    /// and cancels the server; anything else answers `INTERNAL_ERROR`.
    pub fn fail(call: *Call, err: anyerror) void {
        if (call.done) return;
        call.done = true;
        call.conn.completed(.{ .failed = err });
    }

    /// Fail only if this is still the same in-flight request.
    pub fn failFor(call: *Call, generation: u64, err: anyerror) void {
        if (call.generation != generation) return;
        call.fail(err);
    }
};

/// An asynchronous dispatcher: `start` receives each request and completes
/// its `Call` now or later. Generated `AsyncDispatcher(H, Call)`s and
/// `wire.Rpc.AsyncRouter(Call)` produce it; `Dispatch.fromSync` adapts a
/// synchronous `wire.Rpc.Dispatch`.
pub const Dispatch = wire.Rpc.AsyncDispatch(Call);

// ------------------------------------------------------------- listener

pub const ListenError = error{
    /// Empty path or one containing NUL (OCaml `Invalid_argument`).
    InvalidPath,
    /// The parent is not a directory owned by the current user with mode
    /// 0700 (OCaml `Invalid_argument`).
    UnsafeDirectory,
    PathTooLong,
    SystemError,
    OutOfMemory,
    Uv,
};

/// A listening Unix socket (`listen_unix`). Serve it with `Server.start`.
pub const Listener = struct {
    gpa: Allocator,
    socket: Socket = undefined,
    storage: uv.Stream.Storage = undefined,
    tls_pending: ?uv.Tcp = null,
    path: ?[:0]u8 = null,
    server: ?*Server = null,
    /// libuv announced a connection that is not accepted yet; libuv stops
    /// polling the socket until it is.
    pending: bool = false,
    on_closed: ?*const fn (*Listener) void = null,

    const Socket = union(enum) {
        plain: struct { stream: uv.Stream, kind: uv.Stream.Kind },
        tls: uv.TcpListener,
    };

    fn onConnection(stream: *uv.Stream, status: c_int) void {
        const self = stream.getData(Listener).?;
        if (status != 0) return;
        self.pending = true;
        if (self.server) |s| s.acceptPending();
    }

    fn onTlsAccept(tcp: *uv.Tcp, status: c_int) void {
        if (status < 0) return;
        const self = tcp.getData(Listener).?;
        const server = self.server orelse return tcp.close(null);
        if (server.state != .serving or server.open >= server.options.max_connections or self.tls_pending != null)
            return tcp.close(null);
        self.tls_pending = tcp.*;
        server.acceptPending();
    }

    fn discardTlsPending(self: *Listener) void {
        if (self.tls_pending) |tls| {
            self.tls_pending = null;
            tls.close(null);
        }
    }

    /// Close the socket and remove its path; `on_closed` runs, then the
    /// listener is freed. Stop or cancel its server first.
    pub fn close(self: *Listener, on_closed: ?*const fn (*Listener) void) void {
        std.debug.assert(self.server == null);
        self.on_closed = on_closed;
        self.discardTlsPending();
        if (self.path) |path| _ = std.c.unlink(path.ptr);
        switch (self.socket) {
            .plain => |plain| plain.stream.close(onPlainClosed),
            .tls => |tls| tls.close(onTlsClosed),
        }
    }

    fn onPlainClosed(stream: uv.Stream) void {
        stream.getData(Listener).?.finishClose();
    }

    fn onTlsClosed(tls: uv.TcpListener) void {
        tls.getData(Listener).?.finishClose();
    }

    /// Opens the plaintext socket; `close` releases it from then on.
    fn open(self: *Listener, loop: uv.Loop, kind: uv.Stream.Kind) !void {
        const stream = try uv.Stream.init(&self.storage, loop, kind);
        stream.setData(self);
        self.socket = .{ .plain = .{ .stream = stream, .kind = kind } };
    }

    fn finishClose(self: *Listener) void {
        if (self.on_closed) |cb| cb(self);
        if (self.path) |path| self.gpa.free(path);
        self.gpa.destroy(self);
    }
};

/// Linux `lstat` fields the checks read.
const Info = struct { mode: u32, uid: u32 };

fn lstatInfo(path: [*:0]const u8) ?Info {
    const linux = std.os.linux;
    var buf: linux.Statx = undefined;
    if (std.c.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true, .UID = true }, &buf) != 0) return null;
    return .{ .mode = buf.mode, .uid = buf.uid };
}

/// Bind a Unix socket at `path` (`listen_unix`). Create its immediate
/// parent with mode 0700 if missing; an existing parent must be owned by
/// the current user with mode 0700. The socket gets mode 0600. The caller
/// supplies a trusted ancestor path.
pub fn listenUnix(gpa: Allocator, loop: uv.Loop, path: []const u8, backlog: c_int) ListenError!*Listener {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidPath;
    const path_z = try gpa.dupeSentinel(u8, path, 0);
    var path_owned = true;
    errdefer if (path_owned) gpa.free(path_z);
    const dir = try gpa.dupeSentinel(u8, std.fs.path.dirname(path) orelse ".", 0);
    defer gpa.free(dir);
    if (std.c.mkdir(dir.ptr, 0o700) == 0) {
        if (std.c.chmod(dir.ptr, 0o700) != 0) return error.SystemError;
    } else if (std.c._errno().* != @backingInt(std.c.E.EXIST)) return error.SystemError;
    const info = lstatInfo(dir.ptr) orelse return error.SystemError;
    if (info.mode & 0o170000 != 0o040000 or info.uid != std.c.geteuid() or info.mode & 0o7777 != 0o700)
        return error.UnsafeDirectory;

    const self = try gpa.create(Listener);
    self.* = .{ .gpa = gpa, .path = path_z };
    self.open(loop, .pipe) catch {
        gpa.destroy(self);
        return error.Uv;
    };
    path_owned = false;
    const stream = self.socket.plain.stream;
    const failed: ListenError = blk: {
        stream.bindPath(path_z) catch break :blk error.Uv;
        stream.listen(backlog, Listener.onConnection) catch break :blk error.Uv;
        if (std.c.chmod(path_z.ptr, 0o600) != 0) break :blk error.SystemError;
        return self;
    };
    // Closing frees `self` and its path.
    self.close(null);
    return failed;
}

/// Bind a TCP listener to an IPv4 or IPv6 literal address.
pub fn listenTcp(gpa: Allocator, loop: uv.Loop, host: []const u8, port: u16, backlog: c_int) ListenError!*Listener {
    if (std.mem.indexOfScalar(u8, host, 0) != null or host.len == 0) return error.InvalidPath;
    const host_z = try gpa.dupeSentinel(u8, host, 0);
    defer gpa.free(host_z);
    const self = try gpa.create(Listener);
    self.* = .{ .gpa = gpa };
    self.open(loop, .tcp) catch {
        gpa.destroy(self);
        return error.Uv;
    };
    // Closing frees `self`.
    errdefer self.close(null);
    const stream = self.socket.plain.stream;
    stream.bindIp(host_z, port) catch return error.Uv;
    stream.listen(backlog, Listener.onConnection) catch return error.Uv;
    return self;
}

/// Bind a TLS TCP listener.
pub fn listenTlsTcp(gpa: Allocator, loop: uv.Loop, host: []const u8, port: u16, backlog: c_int, tls: uv.TlsServer) ListenError!*Listener {
    const host_z = try gpa.dupeSentinel(u8, host, 0);
    defer gpa.free(host_z);
    const self = try gpa.create(Listener);
    errdefer gpa.destroy(self);
    const listener = uv.listenTcp(loop, host_z, port, backlog, tls, Listener.onTlsAccept) catch return error.Uv;
    listener.setData(self);
    self.* = .{ .gpa = gpa, .socket = .{ .tls = listener } };
    return self;
}

// ------------------------------------------------------------- server

/// A shared cap for servers on the same event loop. Waiting listeners keep
/// their pending accept and are resumed in registration order when a slot is
/// released. This is intentionally single-loop, like `Server` itself.
pub const ConnectionSemaphore = struct {
    limit: usize,
    used: usize = 0,
    servers: ?*Server = null,
    tail: ?*Server = null,

    pub fn init(limit: usize) error{InvalidArgument}!ConnectionSemaphore {
        if (limit == 0) return error.InvalidArgument;
        return .{ .limit = limit };
    }

    fn register(self: *ConnectionSemaphore, server: *Server) void {
        server.semaphore_next = null;
        server.semaphore_registered = true;
        if (self.tail) |tail| {
            tail.semaphore_next = server;
        } else {
            self.servers = server;
        }
        self.tail = server;
    }

    fn unregister(self: *ConnectionSemaphore, server: *Server) void {
        if (!server.semaphore_registered) return;
        var link = &self.servers;
        var previous: ?*Server = null;
        while (link.*) |current| {
            if (current == server) {
                link.* = current.semaphore_next;
                if (self.tail == current) self.tail = previous;
                break;
            }
            previous = current;
            link = &current.semaphore_next;
        }
        server.semaphore_next = null;
        server.semaphore_registered = false;
    }

    fn acquire(self: *ConnectionSemaphore) bool {
        if (self.used >= self.limit) return false;
        self.used += 1;
        return true;
    }

    fn release(self: *ConnectionSemaphore) void {
        std.debug.assert(self.used > 0);
        self.used -= 1;
        var current = self.servers;
        while (current) |server| {
            const next = server.semaphore_next;
            if (server.state == .serving) server.acceptPending();
            if (self.used == self.limit) break;
            current = next;
        }
    }
};

pub const Options = struct {
    limits: wire.Limits = wire.default_limits,
    max_connections: usize = 64,
    request_timeout_ns: u64 = 10 * std.time.ns_per_s,
    /// Bounds each wait for a request and each reply write.
    idle_timeout_ns: u64 = 60 * std.time.ns_per_s,
    connection_context: ?ConnectionContextFactory = null,
    connection_semaphore: ?*ConnectionSemaphore = null,
};

/// Factory for one opaque value per accepted connection. Payload bytes are
/// copied into the server options, so its creator need not outlive `start`.
pub const ConnectionContextFactory = struct {
    payload: [32]u8 = @splat(0),
    payload_len: u8 = 0,
    create: *const fn (Allocator, []const u8) anyerror!*anyopaque,
    destroy: *const fn (Allocator, *anyopaque) void,
};

/// `serve`: at most `max_connections` open accepted connections, each
/// reading one frame at a time under the idle timeout and running each
/// dispatch under the request timeout. A request timeout answers
/// `INTERNAL_ERROR`; a protocol error reply closes its connection.
/// Dispatchers should use the same wire limits as the server.
pub const Server = struct {
    gpa: Allocator,
    loop: uv.Loop,
    clock: core.Clock,
    options: Options,
    listener: *Listener,
    dispatch: Dispatch,
    connections: List = .{},
    open: usize = 0,
    /// Connections accepted so far (tests observe the bound with it).
    accepted: usize = 0,
    state: enum { serving, stopping, done } = .serving,
    /// Why the server ended: `error.Canceled` when a handler propagated
    /// cancellation, otherwise null.
    failure: ?anyerror = null,
    on_done: ?*const fn (*Server) void = null,
    /// Runs when the server ends on its own (a handler propagated
    /// cancellation, see `failure`); the owner then calls `stop` to free it.
    on_ended: ?*const fn (*Server) void = null,
    semaphore_next: ?*Server = null,
    semaphore_registered: bool = false,

    pub const StartError = error{ InvalidArgument, OutOfMemory };

    /// Start serving `listener`. Zero timeouts or connection bound are
    /// rejected (OCaml `Invalid_argument`). One server per listener.
    pub fn start(gpa: Allocator, loop: uv.Loop, clock: core.Clock, options: Options, listener: *Listener, dispatch: Dispatch) StartError!*Server {
        if (options.max_connections == 0 or options.request_timeout_ns == 0 or options.idle_timeout_ns == 0)
            return error.InvalidArgument;
        std.debug.assert(listener.server == null);
        const self = try gpa.create(Server);
        self.* = .{ .gpa = gpa, .loop = loop, .clock = clock, .options = options, .listener = listener, .dispatch = dispatch };
        if (options.connection_semaphore) |semaphore| semaphore.register(self);
        listener.server = self;
        self.acceptPending();
        return self;
    }

    /// Resolve `stop`: accept nothing more and finish once the open
    /// connections ended. `on_done` runs, then the server is freed (at once
    /// if it already ended).
    pub fn stop(self: *Server, on_done: ?*const fn (*Server) void) void {
        self.on_done = on_done;
        if (self.options.connection_semaphore) |semaphore| semaphore.unregister(self);
        self.listener.server = null;
        self.listener.discardTlsPending();
        switch (self.state) {
            .serving => self.state = .stopping,
            .stopping => {},
            .done => {
                if (on_done) |cb| cb(self);
                self.gpa.destroy(self);
                return;
            },
        }
        self.finishIfIdle();
    }

    /// Cancel the server: close every connection, cancelling in-flight
    /// requests, then `stop`.
    pub fn cancel(self: *Server, on_done: ?*const fn (*Server) void) void {
        if (self.state != .done) {
            if (self.state == .serving) self.state = .stopping;
            self.closeAll();
        }
        self.stop(on_done);
    }

    fn closeAll(self: *Server) void {
        var it = self.connections.first;
        while (it) |node| {
            it = node.next;
            const conn: *Connection = @fieldParentPtr("node", node);
            conn.close();
        }
    }

    fn acceptPending(self: *Server) void {
        if (self.state != .serving or self.open >= self.options.max_connections) return;
        const tls_stream = self.listener.tls_pending;
        if (tls_stream == null and !self.listener.pending) return;
        if (self.options.connection_semaphore) |semaphore| if (!semaphore.acquire()) return;
        if (tls_stream == null) self.listener.pending = false;
        self.listener.tls_pending = null;
        const conn = Connection.create(self, tls_stream) catch {
            if (self.options.connection_semaphore) |semaphore| semaphore.release();
            if (tls_stream) |tls| tls.close(null);
            return;
        };
        switch (conn.socket) {
            .plain => |stream| self.listener.socket.plain.stream.accept(stream) catch return conn.close(),
            .tls => {},
        }
        self.accepted += 1;
        conn.readNext();
    }

    /// A handler propagated cancellation: the whole server ends with it.
    fn propagate(self: *Server, err: anyerror) void {
        if (self.failure == null) self.failure = err;
        if (self.state == .serving) self.state = .stopping;
        self.closeAll();
    }

    fn connectionClosed(self: *Server) void {
        self.open -= 1;
        if (self.options.connection_semaphore) |semaphore| semaphore.release();
        self.acceptPending();
        self.finishIfIdle();
    }

    fn finishIfIdle(self: *Server) void {
        if (self.state != .stopping or self.open != 0) return;
        self.state = .done;
        // A server that ended on its own (`failure`) stays allocated until
        // its owner calls `stop` or `cancel`.
        if (self.listener.server != null) {
            if (self.on_ended) |cb| cb(self);
            return;
        }
        if (self.on_done) |cb| cb(self);
        self.gpa.destroy(self);
    }
};

/// One accepted connection: read → dispatch → write, sequentially.
const Connection = struct {
    server: *Server,
    node: List.Node = .{},
    socket: Socket = undefined,
    storage: uv.Stream.Storage = undefined,
    connection_context: ?*anyopaque = null,
    /// Calls kept by handlers; see `Call.retain`.
    retained: usize = 0,
    /// The socket is closed; only retained calls keep the connection.
    closed: bool = false,
    inbox: Inbox = .{},
    read_buf: [read_chunk]u8 = undefined,
    reading: bool = false,
    arena: std.heap.ArenaAllocator,
    call: Call = undefined,
    call_generation: u64 = 0,
    write_req: uv.Stream.WriteRequest = undefined,
    out: []u8 = &.{},
    closes_after: bool = false,
    timer: core.Clock.Timer = .{ .task = .{ .run = onTimer } },
    state: enum { reading, dispatching, writing, closing } = .reading,

    const Socket = union(enum) { plain: uv.Stream, tls: uv.Tcp };

    fn create(server: *Server, tls_stream: ?uv.Tcp) Allocator.Error!*Connection {
        const context_factory = server.options.connection_context;
        const connection_context = if (context_factory) |factory|
            factory.create(server.gpa, factory.payload[0..factory.payload_len]) catch return error.OutOfMemory
        else
            null;
        errdefer if (connection_context) |context| if (context_factory) |factory| factory.destroy(server.gpa, context);
        const self = try server.gpa.create(Connection);
        errdefer server.gpa.destroy(self);
        self.* = .{ .server = server, .arena = .init(server.gpa), .connection_context = connection_context };
        if (tls_stream) |tls| {
            self.socket = .{ .tls = tls };
            tls.setData(self);
            tls.onDrain(onTlsDrain);
        } else {
            const stream = uv.Stream.init(&self.storage, server.loop, server.listener.socket.plain.kind) catch return error.OutOfMemory;
            self.socket = .{ .plain = stream };
            stream.setData(self);
        }
        server.connections.append(&self.node);
        server.open += 1;
        return self;
    }

    fn limits(self: *const Connection) wire.Limits {
        return self.server.options.limits;
    }

    fn arm(self: *Connection, duration_ns: u64) void {
        self.server.clock.cancel(&self.timer);
        self.server.clock.sleep(&self.timer, duration_ns);
    }

    /// Wait for the next request, from the inbox or the socket.
    fn readNext(self: *Connection) void {
        self.state = .reading;
        switch (self.inbox.take(self.limits())) {
            .frame => |payload| return self.dispatchFrame(payload),
            // A framing error makes the stream unusable.
            .invalid => return self.close(),
            .need_more => {},
        }
        self.arm(self.server.options.idle_timeout_ns);
        if (!self.reading) {
            switch (self.socket) {
                .tls => |tls| {
                    tls.readStart(onTlsRead) catch return self.close();
                    self.reading = true;
                },
                .plain => |stream| {
                    if (stream.readStart(onAlloc, onRead) != 0) return self.close();
                    self.reading = true;
                },
            }
        }
    }

    fn onAlloc(stream: *uv.Stream) []u8 {
        return &stream.getData(Connection).?.read_buf;
    }

    fn onRead(stream: *uv.Stream, status: isize, data: []const u8) void {
        stream.getData(Connection).?.readDone(status, data);
    }

    fn onTlsRead(tls: *uv.Tcp, status: i64, data: []const u8) void {
        tls.getData(Connection).?.readDone(status, data);
    }

    fn readDone(self: *Connection, status: i64, data: []const u8) void {
        if (status < 0) return self.close(); // EOF or I/O error ends the loop
        if (data.len > 0) self.received(data);
    }

    fn received(self: *Connection, data: []const u8) void {
        self.inbox.append(self.server.gpa, data) catch return self.close();
        if (self.state != .reading) {
            if (self.inbox.full(self.limits())) self.pauseReading();
            return;
        }
        switch (self.inbox.take(self.limits())) {
            .need_more => {},
            .invalid => self.close(),
            .frame => |payload| self.dispatchFrame(payload),
        }
    }

    fn pauseReading(self: *Connection) void {
        if (!self.reading) return;
        switch (self.socket) {
            inline else => |stream| stream.readStop(),
        }
        self.reading = false;
    }

    /// `respond`: answer a CALL through the dispatcher, anything else with
    /// `PROTOCOL_ERROR`.
    fn dispatchFrame(self: *Connection, payload: []const u8) void {
        self.server.clock.cancel(&self.timer);
        if (self.inbox.full(self.limits())) self.pauseReading();
        const a = self.arena.allocator();
        const request = a.dupe(u8, payload) catch return self.close();
        self.inbox.drop();
        const env = wire.Rpc.envelope(self.limits(), request);
        if (env != .ok or env.ok.header.message_type != .call) return self.answerCode(request, .protocol_error);
        self.state = .dispatching;
        self.call_generation +%= 1;
        if (self.call_generation == 0) self.call_generation = 1;
        self.call = .{ .arena = a, .name = env.ok.header.name, .request = request, .connection_context = self.connection_context, .generation = self.call_generation, .conn = self };
        self.arm(self.server.options.request_timeout_ns);
        self.server.dispatch.start(self.server.dispatch.ctx, &self.call);
    }

    const Completion = union(enum) { reply: []const u8, failed: anyerror };

    fn completed(self: *Connection, outcome: Completion) void {
        std.debug.assert(self.state == .dispatching);
        self.server.clock.cancel(&self.timer);
        switch (outcome) {
            .reply => |bytes| self.write(bytes),
            .failed => |err| {
                if (err == error.Canceled) return self.server.propagate(err);
                self.answerCode(self.call.request, .internal_error);
            },
        }
    }

    fn answerCode(self: *Connection, request: []const u8, code: wire.ApplicationException.Code) void {
        const reply = wire.Rpc.errorReply(self.arena.allocator(), self.limits(), request, code) catch return self.close();
        self.write(reply);
    }

    fn write(self: *Connection, reply: []const u8) void {
        self.state = .writing;
        self.closes_after = wire.Rpc.closesConnection(self.limits(), reply);
        // An outbound framing error ends the connection.
        self.out = switch (encodeFrame(self.server.gpa, self.limits(), reply) catch return self.close()) {
            .ok => |bytes| bytes,
            .err => return self.close(),
        };
        self.arm(self.server.options.idle_timeout_ns);
        switch (self.socket) {
            .tls => |tls| tls.write(self.out) catch {
                self.freeOut();
                self.close();
            },
            .plain => |stream| {
                if (stream.write(&self.write_req, self.out, onWrite) != 0) {
                    self.freeOut();
                    self.close();
                }
            },
        }
    }

    fn freeOut(self: *Connection) void {
        self.server.gpa.free(self.out);
        self.out = &.{};
    }

    fn onWrite(stream: *uv.Stream, status: c_int) void {
        stream.getData(Connection).?.writeDone(status);
    }

    fn onTlsDrain(tls: uv.Tcp) void {
        tls.getData(Connection).?.writeDone(0);
    }

    fn writeDone(self: *Connection, status: c_int) void {
        self.freeOut();
        if (self.state == .closing) return;
        if (status != 0 or self.closes_after) return self.close();
        self.server.clock.cancel(&self.timer);
        _ = self.arena.reset(.retain_capacity);
        self.readNext();
    }

    fn onTimer(task: *core.Task) void {
        const timer: *core.Clock.Timer = @fieldParentPtr("task", task);
        const self: *Connection = @fieldParentPtr("timer", timer);
        switch (self.state) {
            .dispatching => {
                // `bounded request_timeout`: abandon the handler.
                self.call.done = true;
                self.call.cancel.cancel();
                self.answerCode(self.call.request, .internal_error);
            },
            // Idle read or stalled write.
            .reading, .writing => self.close(),
            .closing => {},
        }
    }

    fn close(self: *Connection) void {
        if (self.state == .closing) return;
        const was = self.state;
        self.state = .closing;
        self.server.clock.cancel(&self.timer);
        if (was == .dispatching) {
            self.call.done = true;
            self.call.cancel.cancel();
        }
        switch (self.socket) {
            .plain => |stream| stream.close(onPlainClosed),
            .tls => |tls| tls.close(onTlsClosed),
        }
    }

    fn onPlainClosed(stream: uv.Stream) void {
        stream.getData(Connection).?.finishClose();
    }

    fn onTlsClosed(tls: uv.Tcp) void {
        tls.getData(Connection).?.finishClose();
    }

    fn finishClose(self: *Connection) void {
        self.closed = true;
        if (self.retained == 0) self.finish();
    }

    fn finish(self: *Connection) void {
        const server = self.server;
        self.inbox.deinit(server.gpa);
        self.arena.deinit();
        if (self.connection_context) |context| if (server.options.connection_context) |factory| factory.destroy(server.gpa, context);
        if (self.out.len != 0) self.freeOut();
        server.connections.remove(&self.node);
        server.gpa.destroy(self);
        // May finish and free the server.
        server.connectionClosed();
    }
};

// ------------------------------------------------------------- client

/// A serialized client over one connection (`Client`). Every call
/// exchanges one unframed request and reply. A framing or I/O failure,
/// protocol error reply or timeout closes the connection; later calls
/// return `closed`.
pub const Client = struct {
    gpa: Allocator,
    clock: core.Clock,
    limits: wire.Limits,
    timeout_ns: ?u64,
    storage: uv.Stream.Storage = undefined,
    stream: uv.Stream = undefined,
    connect_req: uv.Stream.ConnectRequest = undefined,
    write_req: uv.Stream.WriteRequest = undefined,
    read_buf: [read_chunk]u8 = undefined,
    inbox: Inbox = .{},
    out: []u8 = &.{},
    queue: List = .{},
    current: ?*Exchange = null,
    timer: core.Clock.Timer = .{ .task = .{ .run = onTimer } },
    state: enum { connecting, ready, closed } = .connecting,
    /// Free the client once its handle closed.
    release: bool = false,
    handle_closed: bool = false,

    pub const ClientOptions = struct {
        limits: wire.Limits = wire.default_limits,
        /// Bounds each exchange after it acquired the connection.
        timeout_ns: ?u64 = null,
    };

    /// One exchange. `request` must stay valid until `on_done` runs; the
    /// reply slice is valid only during `on_done`.
    pub const Exchange = struct {
        request: []const u8,
        on_done: *const fn (*Client.Exchange, Result([]const u8, Error)) void,
        node: List.Node = .{},
    };

    /// Connect to the Unix socket at `path`; calls made before the
    /// connection completes wait for it.
    pub fn connect(gpa: Allocator, loop: uv.Loop, clock: core.Clock, path: []const u8, options: ClientOptions) error{ OutOfMemory, Uv }!*Client {
        const path_z = try gpa.dupeSentinel(u8, path, 0);
        defer gpa.free(path_z);
        const self = try gpa.create(Client);
        self.* = .{ .gpa = gpa, .clock = clock, .limits = options.limits, .timeout_ns = options.timeout_ns };
        self.stream = uv.Stream.init(&self.storage, loop, .pipe) catch {
            gpa.destroy(self);
            return error.Uv;
        };
        self.stream.setData(self);
        self.stream.connectPath(&self.connect_req, path_z, onConnect);
        return self;
    }

    fn onConnect(stream: *uv.Stream, status: c_int) void {
        const self = stream.getData(Client).?;
        if (self.state == .closed) return;
        if (status != 0) return self.shutdown(.{ .io = status });
        self.state = .ready;
        self.next();
    }

    /// Queue one exchange. On a closed client `on_done` runs at once with
    /// `closed`.
    pub fn call(self: *Client, exchange: *Client.Exchange) void {
        if (self.state == .closed) return exchange.on_done(exchange, .{ .err = .closed });
        self.queue.append(&exchange.node);
        if (self.state == .ready and self.current == null) self.next();
    }

    fn next(self: *Client) void {
        if (self.state != .ready or self.current != null) return;
        const node = self.queue.popFirst() orelse return;
        const current: *Client.Exchange = @fieldParentPtr("node", node);
        self.current = current;
        if (self.timeout_ns) |t| self.clock.sleep(&self.timer, t);
        self.out = switch (encodeFrame(self.gpa, self.limits, current.request) catch return self.finish(.{ .err = .{ .io = uv.enomem } }, true)) {
            .ok => |bytes| bytes,
            .err => |e| return self.finish(.{ .err = e }, true),
        };
        const rc = self.stream.write(&self.write_req, self.out, onWrite);
        if (rc != 0) {
            self.freeOut();
            self.finish(.{ .err = .{ .io = rc } }, true);
        }
    }

    fn freeOut(self: *Client) void {
        // Thrift requests can carry bearer credentials and device AppKeys.
        // Clear the framed copy before returning its allocation.
        std.crypto.secureZero(u8, self.out);
        self.gpa.free(self.out);
        self.out = &.{};
    }

    fn onWrite(stream: *uv.Stream, status: c_int) void {
        const self = stream.getData(Client).?;
        self.freeOut();
        if (self.current == null) return; // timed out or closed meanwhile
        if (status != 0) return self.finish(.{ .err = .{ .io = status } }, true);
        if (self.takeReply()) return;
        const rc = self.stream.readStart(onAlloc, onRead);
        if (rc != 0) self.finish(.{ .err = .{ .io = rc } }, true);
    }

    fn onAlloc(stream: *uv.Stream) []u8 {
        return &stream.getData(Client).?.read_buf;
    }

    fn onRead(stream: *uv.Stream, status: isize, data: []const u8) void {
        const self = stream.getData(Client).?;
        if (self.current == null) return;
        if (status == uv.eof) return self.finish(.{ .err = .end_of_stream }, true);
        if (status < 0) return self.finish(.{ .err = .{ .io = @intCast(status) } }, true);
        self.inbox.append(self.gpa, data) catch return self.finish(.{ .err = .{ .io = uv.enomem } }, true);
        _ = self.takeReply();
    }

    /// Completes the current call if a whole reply frame is buffered.
    fn takeReply(self: *Client) bool {
        switch (self.inbox.take(self.limits)) {
            .need_more => return false,
            .invalid => |e| self.finish(.{ .err = .{ .frame = e } }, true),
            .frame => |payload| {
                self.stream.readStop();
                self.finish(.{ .ok = payload }, wire.Rpc.closesConnection(self.limits, payload));
            },
        }
        return true;
    }

    fn onTimer(task: *core.Task) void {
        const timer: *core.Clock.Timer = @fieldParentPtr("task", task);
        const self: *Client = @fieldParentPtr("timer", timer);
        if (self.current != null) self.finish(.{ .err = .timeout }, true);
    }

    fn finish(self: *Client, outcome: Result([]const u8, Error), close_after: bool) void {
        const current = self.current.?;
        self.current = null;
        self.clock.cancel(&self.timer);
        if (close_after) self.shutdown(null);
        current.on_done(current, outcome);
        if (self.inbox.taken != 0) self.inbox.drop();
        self.next();
    }

    /// Close the connection, failing queued calls with `closed` (or
    /// `failure` for a failed connect).
    fn shutdown(self: *Client, failure: ?Error) void {
        if (self.state == .closed) return;
        self.state = .closed;
        self.clock.cancel(&self.timer);
        self.stream.close(onClosed);
        while (self.queue.popFirst()) |node| {
            const queued: *Client.Exchange = @fieldParentPtr("node", node);
            queued.on_done(queued, .{ .err = failure orelse .closed });
        }
    }

    /// Close the flow. Repeated closes have no effect.
    pub fn close(self: *Client) void {
        if (self.current) |current| {
            self.current = null;
            self.clock.cancel(&self.timer);
            self.shutdown(null);
            current.on_done(current, .{ .err = .closed });
        } else self.shutdown(null);
    }

    /// Close and free the client once libuv released its handle.
    pub fn destroy(self: *Client) void {
        self.close();
        self.release = true;
        if (self.handle_closed) self.free();
    }

    fn onClosed(stream: uv.Stream) void {
        const self = stream.getData(Client).?;
        self.handle_closed = true;
        if (self.release) self.free();
    }

    fn free(self: *Client) void {
        self.inbox.deinit(self.gpa);
        if (self.out.len != 0) self.freeOut();
        self.gpa.destroy(self);
    }
};

// PORT STATUS
// source: lib/thrift_eio/thrift_eio.ml (+ .mli)
// todos: 0    confidence: medium
// note: Eio flows/fibers → `uv.Stream`/`uv.Tcp` state machines; dispatch is
//       asynchronous (`Call` + `Cancel`); `Client.call` takes a callback;
//       `serve` takes explicit `stop`/`cancel`; the listener unlinks its path
//       on close; TCP/TLS listeners belong to lns_rpc
