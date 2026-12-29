//! The libuv wrapper. This is the only module that imports libuv (`uv_c`) and
//! the TCP/TLS shim (`lw_uv_c`, cshim/lw_uv.h): callers use these types and
//! never see a raw handle, a C callback or a libuv constant.
//!
//! A handle that lives in its owner takes `Storage` from it (`X.init(&storage,
//! loop)`); that storage must not move or be freed before the close callback
//! ran. `Timer` and `Async` can also own their storage: `create`/`destroy`.
//! `close(null)` closes without a notification. Closing twice does nothing.

const std = @import("std");
const c = @import("uv_c");
const lw = @import("lw_uv_c");

/// Task queue, promises, streams, semaphores and clocks for callback code on
/// one thread. Independent of libuv; `runtime` drives them from a loop.
pub const async_core = @import("async_core.zig");
/// Runs an `async_core` task queue and clock on a `Loop`.
pub const runtime = @import("runtime.zig");
/// Tells a process when its parent closes its stdin.
pub const stdin = @import("stdin.zig");
/// A TCP client for a thread that waits for each call.
pub const BlockingTcp = @import("blocking_tcp.zig").BlockingTcp;

pub const Socket = @import("socket.zig").Socket;

pub const os_socket = @import("os_socket.zig");

pub const os_process = @import("os_process.zig");

pub const fs = @import("fs.zig");

pub const Error = error{
    AddressInUse,
    ConnectionClosed,
    WouldBlock,
    Unexpected,
    TlsUnavailable,
};

pub fn tlsAvailable() bool {
    return lw.lw_tls_available() != 0;
}

pub const RunMode = enum(c.uv_run_mode) {
    default = c.UV_RUN_DEFAULT,
    once = c.UV_RUN_ONCE,
    nowait = c.UV_RUN_NOWAIT,
};

/// Read statuses that callers tell apart from other failures.
pub const eof: c_int = c.UV_EOF;
pub const eproto: c_int = c.UV_EPROTO;
pub const enomem: c_int = c.UV_ENOMEM;
/// Connect statuses.
pub const econnrefused: c_int = c.UV_ECONNREFUSED;
pub const etimedout: c_int = c.UV_ETIMEDOUT;

/// Ignores SIGPIPE in this process, so that writing to a connection the
/// peer closed fails with `EPIPE` instead of ending the process: libuv
/// writes with plain `write` on Linux. Call it once at startup. Ignored
/// signals stay ignored across `execve`: a child that wants the default
/// resets it (`restoreBrokenPipe`) between `fork` and `execve`.
pub fn ignoreBrokenPipe() void {
    setBrokenPipe(std.posix.SIG.IGN);
}

/// SIGPIPE's default action again; async-signal-safe.
pub fn restoreBrokenPipe() void {
    setBrokenPipe(std.posix.SIG.DFL);
}

fn setBrokenPipe(handler: ?std.posix.Sigaction.handler_fn) void {
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = handler }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.PIPE, &action, null);
}

/// An IPv4 or IPv6 socket address, as `resolveTcp` returns it.
pub const Address = struct {
    storage: c.sockaddr_storage,
};

/// The addresses of `host` for a TCP connection to `port`, at most
/// `out.len`. It resolves on the calling thread (blocking `getaddrinfo`),
/// so only a thread that may wait calls it.
pub fn resolveTcp(loop: Loop, host: [:0]const u8, port: u16, out: []Address) error{UnknownHostName}![]Address {
    var service_buffer: [6]u8 = undefined;
    const service = std.fmt.bufPrintSentinel(&service_buffer, "{d}", .{port}, 0) catch unreachable;
    var hints: c.struct_addrinfo = .{ .ai_family = c.AF_UNSPEC, .ai_socktype = c.SOCK_STREAM };
    var request: c.uv_getaddrinfo_t = undefined;
    // Without a callback, uv_getaddrinfo answers before it returns.
    if (c.uv_getaddrinfo(loop.handle, &request, null, host.ptr, service.ptr, &hints) != 0) return error.UnknownHostName;
    defer c.uv_freeaddrinfo(request.addrinfo);
    var count: usize = 0;
    var item = request.addrinfo;
    while (item != null and count < out.len) : (item = item.*.ai_next) {
        const address = item.*.ai_addr;
        const len: usize = @intCast(item.*.ai_addrlen);
        if (address == null or len > @sizeOf(c.sockaddr_storage)) continue;
        out[count] = .{ .storage = std.mem.zeroes(c.sockaddr_storage) };
        @memcpy(std.mem.asBytes(&out[count].storage)[0..len], @as([*]const u8, @ptrCast(address))[0..len]);
        count += 1;
    }
    if (count == 0) return error.UnknownHostName;
    return out[0..count];
}

/// The IPv4 address `address`:`port`, from a dotted literal.
pub fn ip4(address: [:0]const u8, port: u16) !Address {
    var result: Address = .{ .storage = std.mem.zeroes(c.sockaddr_storage) };
    try check(c.uv_ip4_addr(address.ptr, port, @ptrCast(&result.storage)));
    return result;
}

pub const SocketAddress = c.sockaddr;

/// Fills `buffer` from the system's random generator (`getrandom`, else
/// /dev/urandom), on the calling thread. A system without one cannot keep
/// secrets: it panics.
pub fn randomBytes(buffer: []u8) void {
    if (buffer.len == 0) return;
    if (c.uv_random(null, null, buffer.ptr, buffer.len, 0, null) != 0) @panic("the system random generator failed");
}

/// Sets the environment variable `name` to `value`, replacing it.
pub fn setenv(name: [:0]const u8, value: [:0]const u8) !void {
    try check(c.uv_os_setenv(name.ptr, value.ptr));
}

/// Removes the environment variable `name`; nothing when it is not set.
pub fn unsetenv(name: [:0]const u8) !void {
    try check(c.uv_os_unsetenv(name.ptr));
}

/// The current working directory, written into `buffer` (which also holds
/// a terminating NUL).
pub fn cwd(buffer: []u8) ![]u8 {
    var size: usize = buffer.len;
    try check(c.uv_cwd(buffer.ptr, &size));
    return buffer[0..size];
}

/// A connected pair of Unix stream sockets, both close-on-exec, for a
/// process and the child it starts. `nonblocking[i]` makes end `i`
/// non-blocking; the flag belongs to that end only.
pub fn socketPair(nonblocking: [2]bool) ![2]std.posix.fd_t {
    var fds: [2]c.uv_os_sock_t = undefined;
    const flags = [2]c_int{
        if (nonblocking[0]) c.UV_NONBLOCK_PIPE else 0,
        if (nonblocking[1]) c.UV_NONBLOCK_PIPE else 0,
    };
    try check(c.uv_socketpair(c.SOCK_STREAM, 0, &fds, flags[0], flags[1]));
    return .{ @intCast(fds[0]), @intCast(fds[1]) };
}

/// The port of a socket's local address, from libuv's getsockname.
fn localPortOf(comptime getsockname: anytype, handle: anytype) !u16 {
    var storage: c.sockaddr_storage = undefined;
    var len: c_int = @sizeOf(c.sockaddr_storage);
    try check(getsockname(handle, @ptrCast(&storage), &len));
    const raw: *const c.sockaddr = @ptrCast(&storage);
    return switch (raw.sa_family) {
        c.AF_INET => std.mem.bigToNative(u16, @as(*const c.sockaddr_in, @ptrCast(&storage)).sin_port),
        c.AF_INET6 => std.mem.bigToNative(u16, @as(*const c.sockaddr_in6, @ptrCast(&storage)).sin6_port),
        else => error.Unexpected,
    };
}

/// Monotonic nanoseconds.
pub fn hrtime() u64 {
    return c.uv_hrtime();
}

pub const Loop = struct {
    handle: *c.uv_loop_t,

    pub const Storage = c.uv_loop_t;
    pub const WorkRequest = c.uv_work_t;

    /// A private loop, released with `close`.
    pub fn init(storage: *Storage) !Loop {
        try check(c.uv_loop_init(storage));
        return .{ .handle = storage };
    }

    /// Fails while handles are open: close them and run the loop first.
    pub fn close(self: Loop) !void {
        try check(c.uv_loop_close(self.handle));
    }

    /// Whether active handles, requests or closing handles remain.
    pub fn alive(self: Loop) bool {
        return c.uv_loop_alive(self.handle) != 0;
    }

    /// Runs `work` on libuv's thread pool, then `after` on the loop thread.
    /// `request` must stay valid until `after` runs.
    pub fn queueWork(
        self: Loop,
        request: *WorkRequest,
        comptime work: fn (*WorkRequest) void,
        comptime after: fn (*WorkRequest) void,
    ) !void {
        const Wrapper = struct {
            fn onWork(raw: ?*c.uv_work_t) callconv(.c) void {
                work(raw.?);
            }
            fn onAfter(raw: ?*c.uv_work_t, _: c_int) callconv(.c) void {
                after(raw.?);
            }
        };
        try check(c.uv_queue_work(self.handle, request, Wrapper.onWork, Wrapper.onAfter));
    }

    pub fn default() !Loop {
        return .{ .handle = c.uv_default_loop() orelse return error.LoopUnavailable };
    }

    pub fn run(self: Loop, mode: RunMode) !void {
        try check(c.uv_run(self.handle, @backingInt(mode)));
    }
};

/// A TLS 1.2-1.3 server context (no renegotiation, no early data).
pub const TlsServer = struct {
    handle: *lw.lw_tls_server,

    pub const Error = error{ InvalidTlsMaterial, Unsupported, OutOfMemory };

    pub const Options = struct {
        cert_pem: []const u8,
        key_pem: []const u8,
        /// Anchors for required client certificates.
        client_ca_pem: ?[]const u8 = null,
        /// Unix seconds replacing the current time for certificate
        /// validation (tests only); 0 is the current time.
        verify_time: i64 = 0,
    };

    pub fn init(options: Options) TlsServer.Error!TlsServer {
        var out: ?*lw.lw_tls_server = null;
        const ca = options.client_ca_pem;
        const status = lw.lw_tls_server_new(
            options.cert_pem.ptr,
            options.cert_pem.len,
            options.key_pem.ptr,
            options.key_pem.len,
            if (ca) |pem| pem.ptr else null,
            if (ca) |pem| pem.len else 0,
            options.verify_time,
            &out,
        );
        return switch (status) {
            0 => .{ .handle = out.? },
            c.UV_ENOTSUP => error.Unsupported,
            c.UV_ENOMEM => error.OutOfMemory,
            else => error.InvalidTlsMaterial,
        };
    }

    pub fn certificateCount(pem: []const u8) TlsServer.Error!usize {
        const count = lw.lw_tls_pem_certificate_count(pem.ptr, pem.len);
        return switch (count) {
            c.UV_ENOTSUP => error.Unsupported,
            c.UV_ENOMEM => error.OutOfMemory,
            else => if (count < 0) error.InvalidTlsMaterial else @intCast(count),
        };
    }

    pub fn matchesHost(self: TlsServer, host: [:0]const u8) bool {
        return lw.lw_tls_server_matches_host(self.handle, host.ptr) == 1;
    }

    /// Listeners keep their own reference.
    pub fn deinit(self: TlsServer) void {
        lw.lw_tls_server_free(self.handle);
    }
};

/// An accepted TCP connection, plaintext or TLS. Until `setData`, its data is
/// the listener's.
pub const Tcp = struct {
    handle: *lw.lw_tcp,

    pub fn setData(self: Tcp, data: ?*anyopaque) void {
        lw.lw_tcp_set_data(self.handle, data);
    }

    pub fn getData(self: Tcp, comptime T: type) ?*T {
        return if (lw.lw_tcp_get_data(self.handle)) |ptr| @ptrCast(@alignCast(ptr)) else null;
    }

    /// `read_cb(tcp, status, data)`: status > 0 is the byte count, < 0 a
    /// failure the owner answers by closing. `eof` ends the stream (including
    /// a TLS close_notify) and `eproto` is a TLS failure. The callback may run
    /// before `readStart` returns when it resumes a TLS stream that has
    /// buffered plaintext.
    pub fn readStart(
        self: Tcp,
        comptime read_cb: fn (*Tcp, i64, []const u8) void,
    ) !void {
        const Wrapper = struct {
            fn callback(_: ?*anyopaque, raw_tcp: ?*lw.lw_tcp, data: [*c]const u8, len: usize, status: i64) callconv(.c) void {
                var tcp = Tcp{ .handle = raw_tcp.? };
                read_cb(&tcp, status, if (data == null) "" else data[0..len]);
            }
        };

        try check(lw.lw_tcp_read_start(self.handle, null, Wrapper.callback));
    }

    pub fn readStop(self: Tcp) void {
        _ = lw.lw_tcp_read_stop(self.handle);
    }

    /// Copies `data` into the write queue (TLS: encrypts it now).
    pub fn write(self: Tcp, data: []const u8) !void {
        try check(lw.lw_tcp_write_copy(self.handle, data.ptr, data.len, null, null));
    }

    /// Bytes not yet handed to the kernel.
    pub fn unflushed(self: Tcp) usize {
        return lw.lw_tcp_unflushed(self.handle);
    }

    /// `on_drain` runs each time all written bytes reached the kernel.
    pub fn onDrain(self: Tcp, comptime on_drain: fn (Tcp) void) void {
        const Wrapper = struct {
            fn callback(_: ?*anyopaque, raw_tcp: ?*lw.lw_tcp) callconv(.c) void {
                on_drain(.{ .handle = raw_tcp.? });
            }
        };
        lw.lw_tcp_on_drain(self.handle, null, Wrapper.callback);
    }

    /// TLS close_notify, then a write-side TCP shutdown after the queued
    /// output; `on_done(tcp, status)` runs once.
    pub fn shutdown(self: Tcp, comptime on_done: fn (Tcp, c_int) void) !void {
        const Wrapper = struct {
            fn callback(_: ?*anyopaque, raw_tcp: ?*lw.lw_tcp, status: c_int) callconv(.c) void {
                on_done(.{ .handle = raw_tcp.? }, status);
            }
        };
        try check(lw.lw_tcp_shutdown(self.handle, null, Wrapper.callback));
    }

    /// The verified peer certificate's DER, copied into `buffer`; null
    /// without one. `error.NoSpaceLeft` when it does not fit.
    pub fn peerCertificateDer(self: Tcp, buffer: []u8) !?[]const u8 {
        const len = lw.lw_tcp_peer_certificate_der(self.handle, buffer.ptr, buffer.len);
        if (len < 0) return error.Unexpected;
        if (len == 0) return null;
        if (len > buffer.len) return error.NoSpaceLeft;
        return buffer[0..@intCast(len)];
    }

    /// The peer's IP address as text, in `buffer` (46 bytes fit IPv6).
    pub fn peerIp(self: Tcp, buffer: []u8) ![]const u8 {
        try check(lw.lw_tcp_peer_ip(self.handle, buffer.ptr, buffer.len));
        return std.mem.sliceTo(buffer, 0);
    }

    pub fn sendCopy(self: Tcp, data: []const u8, comptime on_done: fn (Tcp, c_int, usize) void) !void {
        const Wrapper = struct {
            fn callback(_: ?*anyopaque, raw_tcp: ?*lw.lw_tcp, status: c_int, len: usize) callconv(.c) void {
                on_done(.{ .handle = raw_tcp.? }, status, len);
            }
        };
        try check(lw.lw_tcp_write_copy(self.handle, data.ptr, data.len, null, Wrapper.callback));
    }

    pub fn close(self: Tcp, comptime on_closed: ?fn (Tcp) void) void {
        const Callback = struct {
            fn callback(_: ?*anyopaque, raw_tcp: ?*lw.lw_tcp, _: c_int) callconv(.c) void {
                on_closed.?(.{ .handle = raw_tcp.? });
            }
        };
        lw.lw_tcp_close(self.handle, null, if (on_closed == null) null else Callback.callback);
    }
};

/// One-shot timer bound to a connection's event loop. Used for idle timeouts:
/// (re)start it on activity, and it fires once if the connection goes quiet.
pub const ConnTimer = struct {
    handle: *lw.lw_timer,

    pub fn createForTcp(tcp: Tcp) !ConnTimer {
        const handle = lw.lw_timer_new_for_tcp(tcp.handle) orelse return error.TimerInitFailed;
        return .{ .handle = handle };
    }

    pub fn setData(self: ConnTimer, data: ?*anyopaque) void {
        lw.lw_timer_set_data(self.handle, data);
    }

    pub fn getData(self: ConnTimer, comptime T: type) ?*T {
        return if (lw.lw_timer_get_data(self.handle)) |ptr| @ptrCast(@alignCast(ptr)) else null;
    }

    /// (Re)arms the timer to fire once after `timeout_ms`. Calling it again
    /// while armed restarts the countdown.
    pub fn start(self: ConnTimer, comptime on_fire: fn (ConnTimer) void, timeout_ms: u64) !void {
        const Callback = struct {
            fn callback(_: ?*anyopaque, raw_timer: ?*lw.lw_timer) callconv(.c) void {
                on_fire(.{ .handle = raw_timer.? });
            }
        };
        try check(lw.lw_timer_start(self.handle, null, Callback.callback, timeout_ms));
    }

    pub fn close(self: ConnTimer, comptime on_closed: fn (ConnTimer) void) void {
        const Callback = struct {
            fn callback(_: ?*anyopaque, raw_timer: ?*lw.lw_timer, _: c_int) callconv(.c) void {
                on_closed(.{ .handle = raw_timer.? });
            }
        };
        lw.lw_timer_close(self.handle, null, Callback.callback);
    }
};

pub const TcpListener = struct {
    handle: *lw.lw_tcp_listener,

    pub fn setData(self: TcpListener, data: ?*anyopaque) void {
        lw.lw_tcp_listener_set_data(self.handle, data);
    }

    pub fn getData(self: TcpListener, comptime T: type) ?*T {
        return if (lw.lw_tcp_listener_get_data(self.handle)) |ptr| @ptrCast(@alignCast(ptr)) else null;
    }

    /// The bound local port (for a listener on port 0).
    pub fn port(self: TcpListener) !u16 {
        const value = lw.lw_tcp_listener_port(self.handle);
        try check(value);
        return @intCast(value);
    }

    pub fn close(self: TcpListener, comptime on_closed: ?fn (TcpListener) void) void {
        const Callback = struct {
            fn callback(_: ?*anyopaque, raw_listener: ?*lw.lw_tcp_listener, _: c_int) callconv(.c) void {
                on_closed.?(.{ .handle = raw_listener.? });
            }
        };
        lw.lw_tcp_listener_close(self.handle, null, if (on_closed == null) null else Callback.callback);
    }
};

pub fn listenIp4(loop: Loop, address: [:0]const u8, port: u16, backlog: c_int, comptime on_accept: fn (*Tcp, c_int) void) !TcpListener {
    return listenIp4Tls(loop, address, port, backlog, null, null, on_accept);
}

pub fn listenIp4Tls(
    loop: Loop,
    address: [:0]const u8,
    port: u16,
    backlog: c_int,
    tls_cert_path: ?[:0]const u8,
    tls_key_path: ?[:0]const u8,
    comptime on_accept: fn (*Tcp, c_int) void,
) !TcpListener {
    var listener: ?*lw.lw_tcp_listener = null;
    try check(lw.lw_tcp_listen_ipv4(
        @ptrCast(loop.handle),
        address.ptr,
        port,
        backlog,
        if (tls_cert_path) |path| path.ptr else null,
        if (tls_key_path) |path| path.ptr else null,
        null,
        acceptCallback(on_accept),
        &listener,
    ));
    return .{ .handle = listener.? };
}

/// Listens on an IPv4 or IPv6 literal, with TLS when `tls` is given.
pub fn listenTcp(
    loop: Loop,
    address: [:0]const u8,
    port: u16,
    backlog: c_int,
    tls: ?TlsServer,
    comptime on_accept: fn (*Tcp, c_int) void,
) !TcpListener {
    var listener: ?*lw.lw_tcp_listener = null;
    try check(lw.lw_tcp_listen(
        @ptrCast(loop.handle),
        address.ptr,
        port,
        backlog,
        if (tls) |t| t.handle else null,
        null,
        acceptCallback(on_accept),
        &listener,
    ));
    return .{ .handle = listener.? };
}

fn acceptCallback(comptime on_accept: fn (*Tcp, c_int) void) fn (?*anyopaque, ?*lw.lw_tcp, c_int) callconv(.c) void {
    return struct {
        fn callback(_: ?*anyopaque, raw_tcp: ?*lw.lw_tcp, status: c_int) callconv(.c) void {
            // A failed accept has no TCP object, and callers ignore it.
            var tcp = Tcp{ .handle = raw_tcp orelse return };
            on_accept(&tcp, status);
        }
    }.callback;
}

/// A byte stream in caller storage: a Unix socket, a plaintext TCP socket
/// whose owner decides when to accept, or stdin. `Tcp` is the TLS-capable
/// connection that a `TcpListener` accepts by itself.
pub const Stream = struct {
    handle: *c.uv_stream_t,

    pub const Storage = extern union {
        pipe: c.uv_pipe_t,
        tcp: c.uv_tcp_t,
        tty: c.uv_tty_t,
    };
    pub const Kind = enum { pipe, tcp };
    pub const WriteRequest = c.uv_write_t;
    pub const ConnectRequest = c.uv_connect_t;

    pub fn init(storage: *Storage, loop: Loop, kind: Kind) !Stream {
        try check(switch (kind) {
            .pipe => c.uv_pipe_init(loop.handle, &storage.pipe, 0),
            .tcp => c.uv_tcp_init(loop.handle, &storage.tcp),
        });
        return .{ .handle = @ptrCast(storage) };
    }

    /// Opens stdin when it is a terminal or a pipe. A regular file or
    /// /dev/null cannot be watched and fails.
    pub fn openStdin(storage: *Storage, loop: Loop) !Stream {
        switch (c.uv_guess_handle(0)) {
            c.UV_TTY => {
                try check(c.uv_tty_init(loop.handle, &storage.tty, 0, 1));
                return .{ .handle = @ptrCast(storage) };
            },
            c.UV_NAMED_PIPE => {
                const self = try init(storage, loop, .pipe);
                errdefer self.close(null);
                try check(c.uv_pipe_open(&storage.pipe, 0));
                return self;
            },
            else => return error.Unexpected,
        }
    }

    pub fn setData(self: Stream, data: ?*anyopaque) void {
        self.handle.data = data;
    }

    pub fn getData(self: Stream, comptime T: type) ?*T {
        return dataOf(T, self.handle.data);
    }

    /// Binds a `.pipe` stream to a filesystem path.
    pub fn bindPath(self: Stream, path: [:0]const u8) !void {
        try check(c.uv_pipe_bind(@ptrCast(self.handle), path.ptr));
    }

    /// Binds a `.tcp` stream to an IPv4 or IPv6 literal.
    pub fn bindIp(self: Stream, address: [:0]const u8, port: u16) !void {
        var addr4: c.sockaddr_in = undefined;
        if (c.uv_ip4_addr(address.ptr, port, &addr4) == 0)
            return check(c.uv_tcp_bind(@ptrCast(self.handle), @ptrCast(&addr4), 0));
        var addr6: c.sockaddr_in6 = undefined;
        try check(c.uv_ip6_addr(address.ptr, port, &addr6));
        try check(c.uv_tcp_bind(@ptrCast(self.handle), @ptrCast(&addr6), 0));
    }

    /// `on_connection(listener, status)` announces a client. libuv stops
    /// polling the listener until the client is taken with `accept`.
    pub fn listen(self: Stream, backlog: c_int, comptime on_connection: fn (*Stream, c_int) void) !void {
        const Wrapper = struct {
            fn callback(raw: ?*c.uv_stream_t, status: c_int) callconv(.c) void {
                var stream = Stream{ .handle = raw.? };
                on_connection(&stream, status);
            }
        };
        try check(c.uv_listen(self.handle, backlog, Wrapper.callback));
    }

    /// Takes the announced client into `client`, of the listener's kind.
    pub fn accept(self: Stream, client: Stream) !void {
        try check(c.uv_accept(self.handle, client.handle));
    }

    /// Connects a `.pipe` stream; a failure reaches `on_connected`.
    pub fn connectPath(self: Stream, request: *ConnectRequest, path: [:0]const u8, comptime on_connected: fn (*Stream, c_int) void) void {
        const Wrapper = struct {
            fn callback(raw: ?*c.uv_connect_t, status: c_int) callconv(.c) void {
                var stream = Stream{ .handle = @ptrCast(raw.?.handle) };
                on_connected(&stream, status);
            }
        };
        c.uv_pipe_connect(request, @ptrCast(self.handle), path.ptr, Wrapper.callback);
    }

    /// Connects a `.tcp` stream to `address`; the outcome reaches
    /// `on_connected(stream, status)`: 0, `econnrefused`, `etimedout`, or
    /// another failure (also when the stream is closed first).
    pub fn connectTcp(self: Stream, request: *ConnectRequest, address: *const Address, comptime on_connected: fn (*Stream, c_int) void) !void {
        const Wrapper = struct {
            fn callback(raw: ?*c.uv_connect_t, status: c_int) callconv(.c) void {
                var stream = Stream{ .handle = @ptrCast(raw.?.handle) };
                on_connected(&stream, status);
            }
        };
        try check(c.uv_tcp_connect(request, @ptrCast(self.handle), @ptrCast(&address.storage), Wrapper.callback));
    }

    /// Reads into the buffer `alloc_cb` returns. `read_cb(stream, status,
    /// data)`: status > 0 is the byte count, < 0 a failure or `eof`. Returns
    /// the libuv status.
    pub fn readStart(
        self: Stream,
        comptime alloc_cb: fn (*Stream) []u8,
        comptime read_cb: fn (*Stream, isize, []const u8) void,
    ) c_int {
        const Wrapper = struct {
            fn alloc(raw: ?*c.uv_handle_t, _: usize, buf: ?*c.uv_buf_t) callconv(.c) void {
                var stream = Stream{ .handle = @ptrCast(raw.?) };
                const mem = alloc_cb(&stream);
                buf.?.* = c.uv_buf_init(mem.ptr, @intCast(mem.len));
            }
            fn read(raw: ?*c.uv_stream_t, nread: isize, buf: ?*const c.uv_buf_t) callconv(.c) void {
                var stream = Stream{ .handle = raw.? };
                read_cb(&stream, nread, if (nread > 0) buf.?.base[0..@intCast(nread)] else "");
            }
        };
        return c.uv_read_start(self.handle, Wrapper.alloc, Wrapper.read);
    }

    pub fn readStop(self: Stream) void {
        _ = c.uv_read_stop(self.handle);
    }

    /// Writes what the socket takes now, without waiting: the byte count,
    /// 0 when it would block, or a negative libuv status.
    pub fn tryWrite(self: Stream, data: []const u8) isize {
        const buf = c.uv_buf_init(@constCast(data.ptr), @intCast(data.len));
        const written = c.uv_try_write(self.handle, &buf, 1);
        return if (written == c.UV_EAGAIN) 0 else written;
    }

    pub fn fileno(self: Stream) !std.posix.fd_t {
        var fd: c.uv_os_fd_t = undefined;
        try check(c.uv_fileno(@ptrCast(self.handle), &fd));
        return @intCast(fd);
    }

    /// The local port of a bound or connected `.tcp` stream.
    pub fn localPort(self: Stream) !u16 {
        return localPortOf(c.uv_tcp_getsockname, @as(*const c.uv_tcp_t, @ptrCast(self.handle)));
    }

    /// Writes `data`, which must stay valid with `request` until
    /// `on_written(stream, status)` runs. Returns the libuv status; on a
    /// failure the callback does not run.
    pub fn write(self: Stream, request: *WriteRequest, data: []const u8, comptime on_written: fn (*Stream, c_int) void) c_int {
        const Wrapper = struct {
            fn callback(raw: ?*c.uv_write_t, status: c_int) callconv(.c) void {
                var stream = Stream{ .handle = @ptrCast(raw.?.handle) };
                on_written(&stream, status);
            }
        };
        const buf = c.uv_buf_init(@constCast(data.ptr), @intCast(data.len));
        return c.uv_write(request, self.handle, &buf, 1, Wrapper.callback);
    }

    pub fn close(self: Stream, comptime on_closed: ?fn (Stream) void) void {
        closeHandle(Stream, self, on_closed);
    }
};

pub const Udp = struct {
    handle: *c.uv_udp_t,

    pub const SendRequest = c.uv_udp_send_t;

    pub fn init(allocator: std.mem.Allocator, loop: Loop) !Udp {
        const handle = try allocator.create(c.uv_udp_t);
        errdefer allocator.destroy(handle);

        try check(c.uv_udp_init(loop.handle, handle));
        return .{ .handle = handle };
    }

    pub fn destroy(self: Udp, allocator: std.mem.Allocator) void {
        allocator.destroy(self.handle);
    }

    pub fn close(self: Udp, comptime on_closed: ?fn (Udp) void) void {
        closeHandle(Udp, self, on_closed);
    }

    pub fn setData(self: Udp, data: ?*anyopaque) void {
        self.handle.data = data;
    }

    pub fn getData(self: Udp, comptime T: type) ?*T {
        return dataOf(T, self.handle.data);
    }

    pub fn bindIp4(self: Udp, address: [:0]const u8, port: u16) !void {
        var addr: c.sockaddr_in = undefined;
        try check(c.uv_ip4_addr(address.ptr, port, &addr));
        try check(c.uv_udp_bind(self.handle, @ptrCast(&addr), c.UV_UDP_REUSEADDR));
    }

    /// Binds to an IPv4 or IPv6 `sockaddr` (no `SO_REUSEADDR`).
    pub fn bind(self: Udp, addr: *const SocketAddress) !void {
        try check(c.uv_udp_bind(self.handle, addr, 0));
    }

    /// Adopts an existing, already bound datagram socket (`uv_udp_open`).
    /// Closing the handle closes `fd`.
    pub fn open(self: Udp, fd: std.posix.socket_t) !void {
        try check(c.uv_udp_open(self.handle, @intCast(fd)));
    }

    pub fn fileno(self: Udp) !std.posix.socket_t {
        var fd: c.uv_os_fd_t = undefined;
        try check(c.uv_fileno(@ptrCast(self.handle), &fd));
        return @intCast(fd);
    }

    pub fn localPort(self: Udp) !u16 {
        return localPortOf(c.uv_udp_getsockname, self.handle);
    }

    pub fn recvStart(
        self: Udp,
        comptime alloc_cb: fn (*Udp, usize) ?[]u8,
        comptime recv_cb: fn (*Udp, isize, []u8, ?*const SocketAddress, c_uint) void,
    ) !void {
        const Wrapper = struct {
            fn alloc(handle: ?*c.uv_handle_t, suggested_size: usize, buf: ?*c.uv_buf_t) callconv(.c) void {
                var udp = Udp{ .handle = @ptrCast(@alignCast(handle.?)) };
                const mem = alloc_cb(&udp, suggested_size) orelse {
                    buf.?.* = c.uv_buf_init(undefined, 0);
                    return;
                };
                buf.?.* = c.uv_buf_init(mem.ptr, @intCast(mem.len));
            }

            fn recv(
                handle: ?*c.uv_udp_t,
                nread: isize,
                buf: ?*const c.uv_buf_t,
                addr: ?*const SocketAddress,
                flags: c_uint,
            ) callconv(.c) void {
                var udp = Udp{ .handle = handle.? };
                const raw = buf.?;
                recv_cb(&udp, nread, raw.base[0..raw.len], addr, flags);
            }
        };

        try check(c.uv_udp_recv_start(self.handle, Wrapper.alloc, Wrapper.recv));
    }

    pub fn recvStop(self: Udp) void {
        _ = c.uv_udp_recv_stop(self.handle);
    }

    pub fn trySend(self: Udp, addr: *const SocketAddress, data: []const u8) !void {
        var buf = c.uv_buf_init(@constCast(data.ptr), @intCast(data.len));
        const written = c.uv_udp_try_send(self.handle, &buf, 1, addr);
        if (written < 0) return writeError(written);
        if (@as(usize, @intCast(written)) != data.len) return error.WouldBlock;
    }

    /// Queues a datagram. `data` and `request` must stay valid until
    /// `on_sent(request, status)` runs; on an error it does not run.
    pub fn send(self: Udp, request: *SendRequest, addr: *const SocketAddress, data: []const u8, comptime on_sent: fn (*SendRequest, c_int) void) !void {
        const Wrapper = struct {
            fn callback(raw: ?*c.uv_udp_send_t, status: c_int) callconv(.c) void {
                on_sent(raw.?, status);
            }
        };
        const buf = c.uv_buf_init(@constCast(data.ptr), @intCast(data.len));
        try check(c.uv_udp_send(request, self.handle, &buf, 1, addr, Wrapper.callback));
    }
};

/// Storage that a handle's `create` allocates and its `destroy` frees once
/// libuv released the handle.
fn Owned(comptime Handle: type) type {
    return struct {
        storage: Handle.Storage,
        allocator: std.mem.Allocator,

        fn create(allocator: std.mem.Allocator) !*@This() {
            const self = try allocator.create(@This());
            self.* = .{ .storage = undefined, .allocator = allocator };
            return self;
        }

        fn free(handle: Handle) void {
            const self: *@This() = @alignCast(@fieldParentPtr("storage", handle.handle));
            self.allocator.destroy(self);
        }
    };
}

pub const Timer = struct {
    handle: *c.uv_timer_t,

    pub const Storage = c.uv_timer_t;

    pub fn init(storage: *Storage, loop: Loop) !Timer {
        try check(c.uv_timer_init(loop.handle, storage));
        return .{ .handle = storage };
    }

    /// A timer that owns its storage; release it with `destroy`, never
    /// `close`.
    pub fn create(allocator: std.mem.Allocator, loop: Loop) !Timer {
        const owned = try Owned(Timer).create(allocator);
        errdefer allocator.destroy(owned);
        return init(&owned.storage, loop);
    }

    /// Closes the timer. The loop frees it on a later turn with the allocator
    /// given to `create`, so the owner may be gone by then.
    pub fn destroy(self: Timer) void {
        closeHandle(Timer, self, Owned(Timer).free);
    }

    pub fn close(self: Timer, comptime on_closed: ?fn (Timer) void) void {
        closeHandle(Timer, self, on_closed);
    }

    pub fn stop(self: Timer) void {
        _ = c.uv_timer_stop(self.handle);
    }

    /// Whether the active timer keeps the loop running (the default).
    pub fn keepAlive(self: Timer, keep: bool) void {
        if (keep) c.uv_ref(@ptrCast(self.handle)) else c.uv_unref(@ptrCast(self.handle));
    }

    pub fn setData(self: Timer, data: ?*anyopaque) void {
        self.handle.data = data;
    }

    pub fn getData(self: Timer, comptime T: type) ?*T {
        return dataOf(T, self.handle.data);
    }

    pub fn start(self: Timer, comptime cb: fn (*Timer) void, timeout_ms: u64, repeat_ms: u64) !void {
        const Wrapper = struct {
            fn callback(handle: ?*c.uv_timer_t) callconv(.c) void {
                var timer = Timer{ .handle = handle.? };
                cb(&timer);
            }
        };

        try check(c.uv_timer_start(self.handle, Wrapper.callback, timeout_ms, repeat_ms));
    }
};

/// Runs its callback on every loop turn while started; the loop then does not
/// block for I/O.
pub const Idle = struct {
    handle: *c.uv_idle_t,

    pub const Storage = c.uv_idle_t;

    pub fn init(storage: *Storage, loop: Loop) !Idle {
        try check(c.uv_idle_init(loop.handle, storage));
        return .{ .handle = storage };
    }

    pub fn setData(self: Idle, data: ?*anyopaque) void {
        self.handle.data = data;
    }

    pub fn getData(self: Idle, comptime T: type) ?*T {
        return dataOf(T, self.handle.data);
    }

    pub fn start(self: Idle, comptime cb: fn (*Idle) void) !void {
        const Wrapper = struct {
            fn callback(raw: ?*c.uv_idle_t) callconv(.c) void {
                var idle = Idle{ .handle = raw.? };
                cb(&idle);
            }
        };
        try check(c.uv_idle_start(self.handle, Wrapper.callback));
    }

    pub fn stop(self: Idle) void {
        _ = c.uv_idle_stop(self.handle);
    }

    pub fn close(self: Idle, comptime on_closed: ?fn (Idle) void) void {
        closeHandle(Idle, self, on_closed);
    }
};

/// Thread-safe wakeup handle. The callback always runs on the owning loop;
/// callers may invoke send from another thread.
pub const Async = struct {
    handle: *c.uv_async_t,

    pub const Storage = c.uv_async_t;

    /// See `Timer.create`.
    pub fn create(allocator: std.mem.Allocator, loop: Loop, comptime cb: fn (*Async) void) !Async {
        const owned = try Owned(Async).create(allocator);
        errdefer allocator.destroy(owned);
        return init(&owned.storage, loop, cb);
    }

    /// See `Timer.destroy`.
    pub fn destroy(self: Async) void {
        closeHandle(Async, self, Owned(Async).free);
    }

    pub fn init(handle: *Storage, loop: Loop, comptime cb: fn (*Async) void) !Async {
        const Wrapper = struct {
            fn callback(raw_handle: ?*c.uv_async_t) callconv(.c) void {
                var async_handle = Async{ .handle = raw_handle.? };
                cb(&async_handle);
            }
        };

        try check(c.uv_async_init(loop.handle, handle, Wrapper.callback));
        return .{ .handle = handle };
    }

    pub fn send(self: Async) !void {
        try check(c.uv_async_send(self.handle));
    }

    pub fn close(self: Async, comptime on_closed: ?fn (Async) void) void {
        closeHandle(Async, self, on_closed);
    }

    pub fn setData(self: Async, data: ?*anyopaque) void {
        self.handle.*.data = data;
    }

    pub fn getData(self: Async, comptime T: type) ?*T {
        return dataOf(T, self.handle.*.data);
    }
};

/// `uv_signal_t`: the callback runs on the loop thread, so it may touch
/// loop state (unlike a raw signal handler). A started handle keeps the
/// loop alive.
pub const Signal = struct {
    handle: *c.uv_signal_t,

    pub const Storage = c.uv_signal_t;

    pub fn init(handle: *Storage, loop: Loop) !Signal {
        try check(c.uv_signal_init(loop.handle, handle));
        return .{ .handle = handle };
    }

    /// Watches for `signal`; `cb` gets the signal's number.
    pub fn start(self: Signal, comptime cb: fn (*Signal, c_int) void, signal_name: std.posix.SIG) !void {
        const Wrapper = struct {
            fn callback(raw_handle: ?*c.uv_signal_t, received: c_int) callconv(.c) void {
                var signal = Signal{ .handle = raw_handle.? };
                cb(&signal, received);
            }
        };
        try check(c.uv_signal_start(self.handle, Wrapper.callback, @intCast(@backingInt(signal_name))));
    }

    pub fn stop(self: Signal) void {
        _ = c.uv_signal_stop(self.handle);
    }

    pub fn close(self: Signal, comptime on_closed: ?fn (Signal) void) void {
        closeHandle(Signal, self, on_closed);
    }

    pub fn setData(self: Signal, data: ?*anyopaque) void {
        self.handle.*.data = data;
    }

    pub fn getData(self: Signal, comptime T: type) ?*T {
        return dataOf(T, self.handle.*.data);
    }
};

pub const PollEvent = enum(c_int) {
    readable = c.UV_READABLE,
    writable = c.UV_WRITABLE,
};

pub const Poll = struct {
    handle: *c.uv_poll_t,

    pub const Storage = c.uv_poll_t;

    pub fn init(handle: *Storage, loop: Loop, fd: c_int) !Poll {
        try check(c.uv_poll_init(loop.handle, handle, fd));
        return .{ .handle = handle };
    }

    pub fn close(self: Poll, comptime on_closed: ?fn (Poll) void) void {
        closeHandle(Poll, self, on_closed);
    }

    pub fn setData(self: Poll, data: ?*anyopaque) void {
        self.handle.data = data;
    }

    pub fn getData(self: Poll, comptime T: type) ?*T {
        return dataOf(T, self.handle.data);
    }

    pub fn start(self: Poll, event: PollEvent, comptime cb: fn (*Poll, c_int, c_int) void) !void {
        const Wrapper = struct {
            fn callback(handle: ?*c.uv_poll_t, status: c_int, events: c_int) callconv(.c) void {
                var poll = Poll{ .handle = handle.? };
                cb(&poll, status, events);
            }
        };

        try check(c.uv_poll_start(self.handle, @backingInt(event), Wrapper.callback));
    }
};

pub fn isReadable(events: c_int) bool {
    return (events & c.UV_READABLE) != 0;
}

pub fn errorName(code: c_int) []const u8 {
    return std.mem.span(c.uv_err_name(code));
}

fn check(code: c_int) !void {
    if (code >= 0) return;
    return switch (code) {
        c.UV_EADDRINUSE => error.AddressInUse,
        c.UV_EPIPE, c.UV_ECONNRESET, c.UV_EOF => error.ConnectionClosed,
        c.UV_EAGAIN => error.WouldBlock,
        c.UV_ENOTSUP => error.TlsUnavailable,
        else => error.Unexpected,
    };
}

fn writeError(code: c_int) anyerror {
    return switch (code) {
        c.UV_EPIPE, c.UV_ECONNRESET, c.UV_EOF => error.ConnectionClosed,
        c.UV_EAGAIN => error.WouldBlock,
        c.UV_ENOTSUP => error.TlsUnavailable,
        else => error.Unexpected,
    };
}

fn dataOf(comptime T: type, data: ?*anyopaque) ?*T {
    return if (data) |ptr| @ptrCast(@alignCast(ptr)) else null;
}

fn closeHandle(comptime Handle: type, handle: Handle, comptime on_closed: ?fn (Handle) void) void {
    const Wrapper = struct {
        fn callback(raw: ?*c.uv_handle_t) callconv(.c) void {
            on_closed.?(.{ .handle = @ptrCast(@alignCast(raw.?)) });
        }
    };
    const raw: *c.uv_handle_t = @ptrCast(handle.handle);
    if (c.uv_is_closing(raw) != 0) return;
    c.uv_close(raw, if (on_closed == null) null else Wrapper.callback);
}

test {
    std.testing.refAllDecls(async_core);
    std.testing.refAllDecls(runtime);
    std.testing.refAllDecls(stdin);
    _ = @import("blocking_tcp.zig");
    _ = @import("socket.zig");
    _ = @import("os_socket.zig");
    _ = @import("os_process.zig");
    _ = @import("fs.zig");
}

test "randomBytes fills the buffer" {
    var a: [32]u8 = @splat(0);
    var b: [32]u8 = @splat(0);
    randomBytes(&a);
    randomBytes(&b);
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
    randomBytes(&.{});
}

test "setenv and unsetenv change the environment" {
    try setenv("TAGLINE_UV_TEST_VARIABLE", "one");
    try std.testing.expectEqualStrings("one", os_process.getenv("TAGLINE_UV_TEST_VARIABLE").?);
    try setenv("TAGLINE_UV_TEST_VARIABLE", "two");
    try std.testing.expectEqualStrings("two", os_process.getenv("TAGLINE_UV_TEST_VARIABLE").?);
    try unsetenv("TAGLINE_UV_TEST_VARIABLE");
    try std.testing.expect(os_process.getenv("TAGLINE_UV_TEST_VARIABLE") == null);
    try unsetenv("TAGLINE_UV_TEST_VARIABLE");
}

test "cwd is an absolute path" {
    var buffer: [4096]u8 = undefined;
    const path = try cwd(&buffer);
    try std.testing.expect(path.len > 0 and path[0] == '/');
    var small: [1]u8 = undefined;
    try std.testing.expectError(error.Unexpected, cwd(&small));
}

test "a socket pair carries bytes and makes only the chosen end non-blocking" {
    const pair = try socketPair(.{ false, true });
    defer for (pair) |fd| {
        _ = std.c.close(fd);
    };
    try std.testing.expectEqual(@as(isize, 2), std.c.write(pair[0], "hi", 2));
    var buffer: [4]u8 = undefined;
    try std.testing.expectEqual(@as(usize, 2), try std.posix.read(pair[1], &buffer));
    try std.testing.expectError(error.WouldBlock, std.posix.read(pair[1], &buffer));
}

test "a signal reaches its watcher by name" {
    const State = struct {
        var received: c_int = 0;
        fn onSignal(signal: *Signal, signum: c_int) void {
            received = signum;
            signal.stop();
        }
    };
    State.received = 0;
    var loop_storage: Loop.Storage = undefined;
    const loop = try Loop.init(&loop_storage);
    var storage: Signal.Storage = undefined;
    const signal = try Signal.init(&storage, loop);
    try signal.start(State.onSignal, .USR1);
    try std.posix.raise(.USR1);
    while (State.received == 0) try loop.run(.once);
    try std.testing.expectEqual(@as(c_int, @intCast(@backingInt(std.posix.SIG.USR1))), State.received);
    signal.close(null);
    try loop.run(.default);
    try loop.close();
}

test "a timer fires once and the loop then ends" {
    const State = struct {
        var fired: usize = 0;
        fn onTimer(_: *Timer) void {
            fired += 1;
        }
    };
    State.fired = 0;
    var loop_storage: Loop.Storage = undefined;
    const loop = try Loop.init(&loop_storage);
    var storage: Timer.Storage = undefined;
    const timer = try Timer.init(&storage, loop);
    try timer.start(State.onTimer, 1, 0);
    try loop.run(.default);
    try std.testing.expectEqual(@as(usize, 1), State.fired);
    timer.close(null);
    try loop.run(.default);
    try loop.close();
}
