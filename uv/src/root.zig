//! The libuv wrapper. This is the only module that imports libuv (`uv_c`) and
//! the TCP/TLS shim (`lw_uv_c`, cshim/lw_uv.h): callers use these types and
//! never see a raw handle, a C callback or a libuv constant.
//!
//! Handle memory follows one rule. A handle in its owner takes `Storage`
//! from it (`X.init(&storage, loop)`), which must not move or be freed
//! before the handle closed: free the owner in the `closeThen` callback.
//! `Timer` and `Async`, which may outlive their owner, can also own their
//! storage: `create(allocator, loop)`, then `destroy()`, which frees it on a
//! later turn. `Tcp` and `TcpListener` belong to the C shim, which frees
//! them after their close callback.
//!
//! Conventions every handle follows:
//! - A handle (`Tcp`, `Stream`, `Timer`, ...) is a small value wrapping a
//!   pointer: pass and store it by value. Callbacks get it by value too.
//! - A call that takes a callback takes its owner just before it: a
//!   single-item pointer that the callback gets back, typed, as its first
//!   argument. The handle comes next, then how the operation ended:
//!   `timer.start(100, 0, self, onTimer)` calls
//!   `fn onTimer(self: *Relay, timer: Timer) void`.
//! - A libuv handle (`Stream`, `Udp`, `Timer`, `Idle`, `Async`, `Signal`)
//!   has one owner for all its callbacks; a debug build checks that every
//!   call passes the same one. A request (`write`, a connect, `Udp.send`)
//!   and every callback of `Tcp` and `TcpListener` has its own.
//! - `close()` closes without telling anyone; `closeThen(owner, on_closed)`
//!   calls back once the handle is released. Closing a handle that is
//!   already closing does nothing: the second `on_closed` never runs, so
//!   close each handle once.
//! - A callback learns how its operation ended from its last argument:
//!   `Error!void`, a `ReadResult` or a `Udp.Received`.

const std = @import("std");
const c = @import("uv_c");
const lw = @import("lw_uv_c");

/// Runs an `async` package task queue and clock on a `Loop`.
pub const runtime = @import("runtime.zig");
/// Tells a process when its parent closes its stdin.
pub const stdin = @import("stdin.zig");
/// A TCP client for a thread that waits for each call.
pub const BlockingTcp = @import("blocking_tcp.zig").BlockingTcp;

/// A socket read and written without waiting, for tests that play a peer.
pub const Socket = @import("socket.zig").Socket;

/// What a libuv call fails with, by name. Every fallible call returns it
/// (or a set that includes it), and a callback gets it in its result. A
/// libuv code with no name here is `Unexpected`.
pub const Error = error{
    /// EACCES, EPERM.
    AccessDenied,
    /// EADDRINUSE.
    AddressInUse,
    /// EADDRNOTAVAIL: no local interface has the address.
    AddressNotAvailable,
    /// EAFNOSUPPORT, or a socket of an address family this wrapper cannot read.
    AddressFamilyNotSupported,
    /// EISCONN.
    AlreadyConnected,
    /// EBUSY, as `Loop.close` with handles still open.
    Busy,
    /// ECANCELED: the handle was closed first.
    Canceled,
    /// The peer is gone: EOF, EPIPE, ECONNRESET, ECONNABORTED.
    ConnectionClosed,
    /// ECONNREFUSED.
    ConnectionRefused,
    /// ENOENT.
    FileNotFound,
    /// EHOSTUNREACH.
    HostUnreachable,
    /// EINVAL, including a socket path too long to use whole.
    InvalidArgument,
    /// EMSGSIZE: a datagram too large to send.
    MessageTooLong,
    /// ENAMETOOLONG.
    NameTooLong,
    /// ENETUNREACH.
    NetworkUnreachable,
    /// ENOTCONN.
    NotConnected,
    /// ENOMEM, ENOBUFS.
    OutOfMemory,
    /// EPROTO: a TLS failure.
    ProtocolFailure,
    /// EMFILE, ENFILE: no descriptor left.
    SystemResources,
    /// ETIMEDOUT.
    TimedOut,
    /// ENOTSUP: TLS in a build without OpenSSL.
    TlsUnavailable,
    /// EAGAIN: the call would have to wait.
    WouldBlock,
    Unexpected,
};

/// Whether the shim was built with OpenSSL, so TLS listeners can be opened.
pub fn tlsAvailable() bool {
    return lw.lw_tls_available() != 0;
}

/// How long `Loop.run` runs: until no handle is active, one turn that may
/// wait for I/O, or one turn that does not wait.
pub const RunMode = enum(c.uv_run_mode) {
    default = c.UV_RUN_DEFAULT,
    once = c.UV_RUN_ONCE,
    nowait = c.UV_RUN_NOWAIT,
};

/// An IPv4 or IPv6 address with a port: the standard library's, so it
/// parses (`Address.parse("::1", 1700)`) and prints (`{f}`) as std does.
pub const Address = std.Io.net.IpAddress;

/// The C `sockaddr` of an `Address`, for libuv.
const RawAddress = extern union {
    any: c.sockaddr,
    in: c.sockaddr_in,
    in6: c.sockaddr_in6,
    storage: c.sockaddr_storage,

    fn of(address: Address) RawAddress {
        var raw: RawAddress = .{ .storage = std.mem.zeroes(c.sockaddr_storage) };
        switch (address) {
            .ip4 => |a| {
                raw.in.sin_family = c.AF_INET;
                raw.in.sin_port = std.mem.nativeToBig(u16, a.port);
                @memcpy(std.mem.asBytes(&raw.in.sin_addr), &a.bytes);
            },
            .ip6 => |a| {
                raw.in6.sin6_family = c.AF_INET6;
                raw.in6.sin6_port = std.mem.nativeToBig(u16, a.port);
                raw.in6.sin6_flowinfo = a.flow;
                @memcpy(std.mem.asBytes(&raw.in6.sin6_addr), &a.bytes);
                raw.in6.sin6_scope_id = a.interface.index;
            },
        }
        return raw;
    }

    /// The `Address` of a C `sockaddr`; null for a family other than IPv4
    /// and IPv6.
    fn toAddress(raw: *const c.sockaddr) ?Address {
        switch (raw.sa_family) {
            c.AF_INET => {
                const in: *const c.sockaddr_in = @ptrCast(@alignCast(raw));
                return .{ .ip4 = .{ .bytes = std.mem.asBytes(&in.sin_addr).*, .port = std.mem.bigToNative(u16, in.sin_port) } };
            },
            c.AF_INET6 => {
                const in6: *const c.sockaddr_in6 = @ptrCast(@alignCast(raw));
                return .{ .ip6 = .{
                    .bytes = std.mem.asBytes(&in6.sin6_addr).*,
                    .port = std.mem.bigToNative(u16, in6.sin6_port),
                    .flow = in6.sin6_flowinfo,
                    .interface = .{ .index = in6.sin6_scope_id },
                } };
            },
            else => return null,
        }
    }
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
        const raw = item.*.ai_addr orelse continue;
        out[count] = RawAddress.toAddress(raw) orelse continue;
        count += 1;
    }
    if (count == 0) return error.UnknownHostName;
    return out[0..count];
}

/// Monotonic nanoseconds.
pub fn hrtime() u64 {
    return c.uv_hrtime();
}

/// What a read callback gets.
pub const ReadResult = union(enum) {
    /// Bytes that arrived; valid only during the callback.
    data: []const u8,
    /// The peer ended the stream (for TLS, with a close_notify).
    end,
    /// The stream failed; close it.
    failed: Error,

    /// A libuv read status and its bytes; null for a status of 0, which
    /// reports nothing.
    fn of(status: i64, bytes: []const u8) ?ReadResult {
        if (status > 0) return .{ .data = bytes };
        if (status == 0) return null;
        if (status == c.UV_EOF) return .end;
        return .{ .failed = errorOf(@intCast(status)) };
    }
};

/// An event loop. Every handle belongs to one loop and is used only on the
/// thread that runs it (`Async.send` excepted).
pub const Loop = struct {
    handle: *c.uv_loop_t,

    /// The memory of a private loop (`init`).
    pub const Storage = c.uv_loop_t;
    /// The memory of one `queueWork` call.
    pub const WorkRequest = c.uv_work_t;

    /// A private loop, released with `close`.
    pub fn init(storage: *Storage) Error!Loop {
        try check(c.uv_loop_init(storage));
        return .{ .handle = storage };
    }

    /// Fails while handles are open: close them and run the loop first.
    pub fn close(self: Loop) Error!void {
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
    ) Error!void {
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

    /// libuv's process-wide default loop; it is never closed.
    pub fn default() Error!Loop {
        // libuv fails to create it only without memory.
        return .{ .handle = c.uv_default_loop() orelse return error.OutOfMemory };
    }

    /// Runs the loop in `mode`. libuv's `uv_run` cannot fail: it returns
    /// whether handles are still active, which `alive` also tells.
    pub fn run(self: Loop, mode: RunMode) void {
        _ = c.uv_run(self.handle, @backingInt(mode));
    }
};

/// A TLS 1.2-1.3 server context (no renegotiation, no early data).
pub const TlsServer = struct {
    handle: *lw.lw_tls_server,

    /// Unusable PEM, no OpenSSL in this build, or no memory.
    pub const Error = error{ InvalidTlsMaterial, Unsupported, OutOfMemory };

    /// The server certificate chain and key, in PEM.
    pub const Options = struct {
        cert_pem: []const u8,
        key_pem: []const u8,
        /// Anchors for required client certificates.
        client_ca_pem: ?[]const u8 = null,
        /// Unix seconds replacing the current time for certificate
        /// validation (tests only); 0 is the current time.
        verify_time: i64 = 0,
    };

    /// A context from `options`; release it with `deinit`.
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

    /// The number of certificates in `pem`.
    pub fn certificateCount(pem: []const u8) TlsServer.Error!usize {
        const count = lw.lw_tls_pem_certificate_count(pem.ptr, pem.len);
        return switch (count) {
            c.UV_ENOTSUP => error.Unsupported,
            c.UV_ENOMEM => error.OutOfMemory,
            else => if (count < 0) error.InvalidTlsMaterial else @intCast(count),
        };
    }

    /// Whether the server certificate is valid for `host`.
    pub fn matchesHost(self: TlsServer, host: [:0]const u8) bool {
        return lw.lw_tls_server_matches_host(self.handle, host.ptr) == 1;
    }

    /// Listeners keep their own reference.
    pub fn deinit(self: TlsServer) void {
        lw.lw_tls_server_free(self.handle);
    }
};

/// A TCP connection, plaintext or TLS: accepted by a `TcpListener`, or
/// opened with `open` and connected. The C shim owns its memory and frees
/// it after its close callback. Each callback has its own owner.
pub const Tcp = struct {
    handle: *lw.lw_tcp,

    /// An unconnected plaintext connection on `event_loop`, to `connect` or
    /// `bind`; release it with `close`.
    pub fn open(event_loop: Loop) Error!Tcp {
        var handle: ?*lw.lw_tcp = null;
        try check(lw.lw_tcp_open(@ptrCast(event_loop.handle), &handle));
        return .{ .handle = handle.? };
    }

    /// Binds to `address` (no `SO_REUSEADDR`).
    pub fn bind(self: Tcp, address: Address) Error!void {
        const raw = RawAddress.of(address);
        try check(lw.lw_tcp_bind(self.handle, @ptrCast(&raw.any)));
    }

    /// Connects to `address`; the outcome reaches
    /// `on_connected(owner, tcp, result)`: success, `ConnectionRefused`,
    /// `TimedOut`, or another failure (`Canceled` when the connection is
    /// closed first). On an error here the callback does not run.
    pub fn connect(self: Tcp, address: Address, owner: anytype, comptime on_connected: fn (@TypeOf(owner), Tcp, Error!void) void) Error!void {
        const Wrapper = struct {
            fn callback(context: ?*anyopaque, raw_tcp: ?*lw.lw_tcp, status: c_int) callconv(.c) void {
                on_connected(restore(@TypeOf(owner), context), .{ .handle = raw_tcp.? }, check(status));
            }
        };
        const raw = RawAddress.of(address);
        try check(lw.lw_tcp_connect(self.handle, @ptrCast(&raw.any), erase(owner), Wrapper.callback));
    }

    /// The local port of a bound or connected socket.
    pub fn localPort(self: Tcp) Error!u16 {
        const value = lw.lw_tcp_local_port(self.handle);
        try check(value);
        return @intCast(value);
    }

    /// The descriptor, still owned by the connection.
    pub fn fileno(self: Tcp) Error!std.posix.fd_t {
        const value = lw.lw_tcp_fileno(self.handle);
        try check(value);
        return @intCast(value);
    }

    /// Writes what the socket takes now, without queueing: the byte count,
    /// 0 when it would block. Plaintext only: TLS is `InvalidArgument`.
    pub fn tryWrite(self: Tcp, data: []const u8) Error!usize {
        const written = lw.lw_tcp_try_write(self.handle, data.ptr, data.len);
        if (written == c.UV_EAGAIN) return 0;
        try check(written);
        return @intCast(written);
    }

    /// Calls `read_cb(owner, tcp, result)` for what arrives; a failure is
    /// the owner's to answer by closing (a TLS failure is
    /// `ProtocolFailure`). The callback may run before `readStart` returns
    /// when it resumes a TLS stream that has buffered plaintext.
    pub fn readStart(
        self: Tcp,
        owner: anytype,
        comptime read_cb: fn (@TypeOf(owner), Tcp, ReadResult) void,
    ) Error!void {
        const Wrapper = struct {
            fn callback(context: ?*anyopaque, raw_tcp: ?*lw.lw_tcp, data: [*c]const u8, len: usize, status: i64) callconv(.c) void {
                const result = ReadResult.of(status, if (data == null) "" else data[0..len]) orelse return;
                read_cb(restore(@TypeOf(owner), context), .{ .handle = raw_tcp.? }, result);
            }
        };

        try check(lw.lw_tcp_read_start(self.handle, erase(owner), Wrapper.callback));
    }

    /// Stops reading until the next `readStart`.
    pub fn readStop(self: Tcp) void {
        _ = lw.lw_tcp_read_stop(self.handle);
    }

    /// The loop the connection runs on, for its other handles (such as an
    /// idle timeout `Timer`).
    pub fn loop(self: Tcp) Loop {
        return .{ .handle = @ptrCast(@alignCast(lw.lw_tcp_loop(self.handle).?)) };
    }

    /// Copies `data` into the write queue (TLS: encrypts it now).
    pub fn write(self: Tcp, data: []const u8) Error!void {
        try check(lw.lw_tcp_write_copy(self.handle, data.ptr, data.len, null, null));
    }

    /// Bytes not yet handed to the kernel.
    pub fn unflushed(self: Tcp) usize {
        return lw.lw_tcp_unflushed(self.handle);
    }

    /// `on_drain(owner, tcp)` runs each time all written bytes reached the
    /// kernel.
    pub fn onDrain(self: Tcp, owner: anytype, comptime on_drain: fn (@TypeOf(owner), Tcp) void) void {
        const Wrapper = struct {
            fn callback(context: ?*anyopaque, raw_tcp: ?*lw.lw_tcp) callconv(.c) void {
                on_drain(restore(@TypeOf(owner), context), .{ .handle = raw_tcp.? });
            }
        };
        lw.lw_tcp_on_drain(self.handle, erase(owner), Wrapper.callback);
    }

    /// TLS close_notify, then a write-side TCP shutdown after the queued
    /// output; `on_done(owner, tcp, result)` runs once.
    pub fn shutdown(self: Tcp, owner: anytype, comptime on_done: fn (@TypeOf(owner), Tcp, Error!void) void) Error!void {
        const Wrapper = struct {
            fn callback(context: ?*anyopaque, raw_tcp: ?*lw.lw_tcp, status: c_int) callconv(.c) void {
                on_done(restore(@TypeOf(owner), context), .{ .handle = raw_tcp.? }, check(status));
            }
        };
        try check(lw.lw_tcp_shutdown(self.handle, erase(owner), Wrapper.callback));
    }

    /// The verified peer certificate's DER, copied into `buffer`; null
    /// without one. `error.NoSpaceLeft` when it does not fit.
    pub fn peerCertificateDer(self: Tcp, buffer: []u8) (Error || error{NoSpaceLeft})!?[]const u8 {
        const len = lw.lw_tcp_peer_certificate_der(self.handle, buffer.ptr, buffer.len);
        if (len < 0) return errorOf(@intCast(len));
        if (len == 0) return null;
        if (len > buffer.len) return error.NoSpaceLeft;
        return buffer[0..@intCast(len)];
    }

    /// The peer's IP address as text, in `buffer` (46 bytes fit IPv6).
    pub fn peerIp(self: Tcp, buffer: []u8) Error![]const u8 {
        try check(lw.lw_tcp_peer_ip(self.handle, buffer.ptr, buffer.len));
        return std.mem.sliceTo(buffer, 0);
    }

    /// `write`, then `on_done(owner, tcp, len, result)` once the copy of
    /// `len` bytes reached the kernel or failed. On an error it does not
    /// run.
    pub fn sendCopy(self: Tcp, data: []const u8, owner: anytype, comptime on_done: fn (@TypeOf(owner), Tcp, usize, Error!void) void) Error!void {
        const Wrapper = struct {
            fn callback(context: ?*anyopaque, raw_tcp: ?*lw.lw_tcp, status: c_int, len: usize) callconv(.c) void {
                on_done(restore(@TypeOf(owner), context), .{ .handle = raw_tcp.? }, len, check(status));
            }
        };
        try check(lw.lw_tcp_write_copy(self.handle, data.ptr, data.len, erase(owner), Wrapper.callback));
    }

    /// Closes the connection, dropping unwritten output.
    pub fn close(self: Tcp) void {
        lw.lw_tcp_close(self.handle, null, null);
    }

    /// `close`, then `on_closed(owner, tcp)` once libuv released it (see
    /// the module notes on closing).
    pub fn closeThen(self: Tcp, owner: anytype, comptime on_closed: fn (@TypeOf(owner), Tcp) void) void {
        const Wrapper = struct {
            fn callback(context: ?*anyopaque, raw_tcp: ?*lw.lw_tcp, _: c_int) callconv(.c) void {
                on_closed(restore(@TypeOf(owner), context), .{ .handle = raw_tcp.? });
            }
        };
        lw.lw_tcp_close(self.handle, erase(owner), Wrapper.callback);
    }
};

/// A listening TCP socket, with TLS when it was given a `TlsServer`. One
/// from `listenTcp` accepts every client; one from `listenTcpDeferred`
/// waits for `accept`.
pub const TcpListener = struct {
    handle: *lw.lw_tcp_listener,

    /// Takes the client `listenTcpDeferred` announced. The listener polls
    /// again once it is taken.
    pub fn accept(self: TcpListener) Error!Tcp {
        var client: ?*lw.lw_tcp = null;
        try check(lw.lw_tcp_listener_accept(self.handle, &client));
        return .{ .handle = client.? };
    }

    /// The bound local port (for a listener on port 0).
    pub fn port(self: TcpListener) Error!u16 {
        const value = lw.lw_tcp_listener_port(self.handle);
        try check(value);
        return @intCast(value);
    }

    /// Stops listening; connections already accepted stay open.
    pub fn close(self: TcpListener) void {
        lw.lw_tcp_listener_close(self.handle, null, null);
    }

    /// `close`, then `on_closed(owner, listener)` once libuv released it.
    pub fn closeThen(self: TcpListener, owner: anytype, comptime on_closed: fn (@TypeOf(owner), TcpListener) void) void {
        const Wrapper = struct {
            fn callback(context: ?*anyopaque, raw_listener: ?*lw.lw_tcp_listener, _: c_int) callconv(.c) void {
                on_closed(restore(@TypeOf(owner), context), .{ .handle = raw_listener.? });
            }
        };
        lw.lw_tcp_listener_close(self.handle, erase(owner), Wrapper.callback);
    }
};

/// Listens on an IPv4 or IPv6 literal, with TLS when `tls` is given, and
/// accepts every client: `on_accept(owner, tcp)` gets each connection. A
/// failed accept is not reported: the listener goes on listening.
pub fn listenTcp(
    loop: Loop,
    address: [:0]const u8,
    port: u16,
    backlog: u31,
    tls: ?TlsServer,
    owner: anytype,
    comptime on_accept: fn (@TypeOf(owner), Tcp) void,
) Error!TcpListener {
    const Wrapper = struct {
        fn callback(context: ?*anyopaque, raw_tcp: ?*lw.lw_tcp, _: c_int) callconv(.c) void {
            // The shim reports a failed accept without a connection.
            on_accept(restore(@TypeOf(owner), context), .{ .handle = raw_tcp orelse return });
        }
    };
    var listener: ?*lw.lw_tcp_listener = null;
    try check(lw.lw_tcp_listen(
        @ptrCast(loop.handle),
        address.ptr,
        port,
        backlog,
        if (tls) |t| t.handle else null,
        erase(owner),
        Wrapper.callback,
        &listener,
    ));
    return .{ .handle = listener.? };
}

/// Listens like `listenTcp`, but only announces a client:
/// `on_pending(owner, listener, result)` runs, and libuv stops polling the
/// listener until `accept` takes it. A server that is full leaves clients
/// waiting in the backlog.
pub fn listenTcpDeferred(
    loop: Loop,
    address: [:0]const u8,
    port: u16,
    backlog: u31,
    tls: ?TlsServer,
    owner: anytype,
    comptime on_pending: fn (@TypeOf(owner), TcpListener, Error!void) void,
) Error!TcpListener {
    const Wrapper = struct {
        fn callback(context: ?*anyopaque, raw_listener: ?*lw.lw_tcp_listener, status: c_int) callconv(.c) void {
            on_pending(restore(@TypeOf(owner), context), .{ .handle = raw_listener.? }, check(status));
        }
    };
    var listener: ?*lw.lw_tcp_listener = null;
    try check(lw.lw_tcp_listen_deferred(
        @ptrCast(loop.handle),
        address.ptr,
        port,
        backlog,
        if (tls) |t| t.handle else null,
        erase(owner),
        Wrapper.callback,
        &listener,
    ));
    return .{ .handle = listener.? };
}

/// A Unix socket or stdin, in caller storage (TCP is `Tcp`). Its handle
/// callbacks share one owner; a `write` or a connect has its own.
pub const Stream = struct {
    handle: *c.uv_stream_t,

    /// The memory of a stream, in its owner.
    pub const Storage = extern union {
        pipe: c.uv_pipe_t,
        tty: c.uv_tty_t,
    };
    /// The memory of one `write`, valid until its callback.
    pub const WriteRequest = c.uv_write_t;
    /// The memory of one connect, valid until its callback.
    pub const ConnectRequest = c.uv_connect_t;

    /// An unconnected Unix socket in `storage`.
    pub fn init(storage: *Storage, loop: Loop) Error!Stream {
        try check(c.uv_pipe_init(loop.handle, &storage.pipe, 0));
        const self: Stream = .{ .handle = @ptrCast(storage) };
        self.handle.data = null;
        return self;
    }

    /// Opens stdin when it is a terminal or a pipe. A regular file or
    /// /dev/null cannot be watched and fails.
    pub fn openStdin(storage: *Storage, loop: Loop) (Error || error{Unwatchable})!Stream {
        switch (c.uv_guess_handle(0)) {
            c.UV_TTY => {
                try check(c.uv_tty_init(loop.handle, &storage.tty, 0, 1));
                const self: Stream = .{ .handle = @ptrCast(storage) };
                self.handle.data = null;
                return self;
            },
            c.UV_NAMED_PIPE => {
                const self = try init(storage, loop);
                errdefer self.close();
                try check(c.uv_pipe_open(&storage.pipe, 0));
                return self;
            },
            else => return error.Unwatchable,
        }
    }

    /// Binds the socket to a filesystem path. A path too long for a socket
    /// address fails (`InvalidArgument`) rather than binding a shortened
    /// one.
    pub fn bindPath(self: Stream, path: []const u8) Error!void {
        try check(c.uv_pipe_bind2(@ptrCast(self.handle), path.ptr, path.len, c.UV_PIPE_NO_TRUNCATE));
    }

    /// `on_connection(owner, listener, result)` announces a client, or a
    /// failure to take one. libuv stops polling the listener until the
    /// client is taken with `accept`.
    pub fn listen(self: Stream, backlog: u31, owner: anytype, comptime on_connection: fn (@TypeOf(owner), Stream, Error!void) void) Error!void {
        const Wrapper = struct {
            fn callback(raw: ?*c.uv_stream_t, status: c_int) callconv(.c) void {
                on_connection(restore(@TypeOf(owner), raw.?.data), .{ .handle = raw.? }, check(status));
            }
        };
        attach(self.handle, owner);
        try check(c.uv_listen(self.handle, backlog, Wrapper.callback));
    }

    /// Takes the announced client into `client`.
    pub fn accept(self: Stream, client: Stream) Error!void {
        try check(c.uv_accept(self.handle, client.handle));
    }

    /// Connects to the socket at `path`; the outcome
    /// reaches `on_connected(owner, stream, result)`. A path too long for a
    /// socket address fails here (`InvalidArgument`), and then the callback
    /// does not run.
    pub fn connectPath(
        self: Stream,
        request: *ConnectRequest,
        path: []const u8,
        owner: anytype,
        comptime on_connected: fn (@TypeOf(owner), Stream, Error!void) void,
    ) Error!void {
        const Wrapper = struct {
            fn callback(raw: ?*c.uv_connect_t, status: c_int) callconv(.c) void {
                on_connected(restore(@TypeOf(owner), raw.?.data), .{ .handle = @ptrCast(raw.?.handle) }, check(status));
            }
        };
        request.data = erase(owner);
        try check(c.uv_pipe_connect2(request, @ptrCast(self.handle), path.ptr, path.len, c.UV_PIPE_NO_TRUNCATE, Wrapper.callback));
    }

    /// Reads into the buffer `alloc_cb(owner, stream)` returns, and calls
    /// `read_cb(owner, stream, result)` for what arrives.
    pub fn readStart(
        self: Stream,
        owner: anytype,
        comptime alloc_cb: fn (@TypeOf(owner), Stream) []u8,
        comptime read_cb: fn (@TypeOf(owner), Stream, ReadResult) void,
    ) Error!void {
        const Wrapper = struct {
            fn alloc(raw: ?*c.uv_handle_t, _: usize, buf: ?*c.uv_buf_t) callconv(.c) void {
                const mem = alloc_cb(restore(@TypeOf(owner), raw.?.data), .{ .handle = @ptrCast(raw.?) });
                buf.?.* = c.uv_buf_init(mem.ptr, @intCast(mem.len));
            }
            fn read(raw: ?*c.uv_stream_t, nread: isize, buf: ?*const c.uv_buf_t) callconv(.c) void {
                const result = ReadResult.of(nread, if (nread > 0) buf.?.base[0..@intCast(nread)] else "") orelse return;
                read_cb(restore(@TypeOf(owner), raw.?.data), .{ .handle = raw.? }, result);
            }
        };
        attach(self.handle, owner);
        try check(c.uv_read_start(self.handle, Wrapper.alloc, Wrapper.read));
    }

    /// Stops reading until the next `readStart`.
    pub fn readStop(self: Stream) void {
        _ = c.uv_read_stop(self.handle);
    }

    /// Writes what the socket takes now, without waiting: the byte count,
    /// 0 when it would block.
    pub fn tryWrite(self: Stream, data: []const u8) Error!usize {
        const buf = c.uv_buf_init(@constCast(data.ptr), @intCast(data.len));
        const written = c.uv_try_write(self.handle, &buf, 1);
        if (written == c.UV_EAGAIN) return 0;
        try check(written);
        return @intCast(written);
    }

    /// The descriptor, still owned by the stream.
    pub fn fileno(self: Stream) Error!std.posix.fd_t {
        var fd: c.uv_os_fd_t = undefined;
        try check(c.uv_fileno(@ptrCast(self.handle), &fd));
        return @intCast(fd);
    }

    /// Writes `data`, which must stay valid with `request` until
    /// `on_written(owner, stream, result)` runs. On an error the callback
    /// does not run.
    pub fn write(
        self: Stream,
        request: *WriteRequest,
        data: []const u8,
        owner: anytype,
        comptime on_written: fn (@TypeOf(owner), Stream, Error!void) void,
    ) Error!void {
        const Wrapper = struct {
            fn callback(raw: ?*c.uv_write_t, status: c_int) callconv(.c) void {
                on_written(restore(@TypeOf(owner), raw.?.data), .{ .handle = @ptrCast(raw.?.handle) }, check(status));
            }
        };
        request.data = erase(owner);
        const buf = c.uv_buf_init(@constCast(data.ptr), @intCast(data.len));
        try check(c.uv_write(request, self.handle, &buf, 1, Wrapper.callback));
    }

    /// Closes the stream; pending writes fail with `Canceled`.
    pub fn close(self: Stream) void {
        closeHandle(self.handle, null);
    }

    /// `close`, then `on_closed(owner, stream)` once libuv released it.
    pub fn closeThen(self: Stream, owner: anytype, comptime on_closed: fn (@TypeOf(owner), Stream) void) void {
        closeHandleThen(Stream, self, owner, on_closed);
    }
};

/// A UDP socket. Its handle callbacks share one owner; a `send` has its own.
pub const Udp = struct {
    handle: *c.uv_udp_t,

    /// The memory of a UDP socket in its owner.
    pub const Storage = c.uv_udp_t;
    /// The memory of one `send`, valid until its callback.
    pub const SendRequest = c.uv_udp_send_t;

    /// An unbound socket in `storage`; release it with `close`.
    pub fn init(storage: *Storage, loop: Loop) Error!Udp {
        try check(c.uv_udp_init(loop.handle, storage));
        storage.data = null;
        return .{ .handle = storage };
    }

    /// Closes the socket; pending sends fail with `Canceled`.
    pub fn close(self: Udp) void {
        closeHandle(self.handle, null);
    }

    /// `close`, then `on_closed(owner, udp)` once libuv released it.
    pub fn closeThen(self: Udp, owner: anytype, comptime on_closed: fn (@TypeOf(owner), Udp) void) void {
        closeHandleThen(Udp, self, owner, on_closed);
    }

    /// Binds to an IPv4 literal, with `SO_REUSEADDR`.
    pub fn bindIp4(self: Udp, address: [:0]const u8, port: u16) Error!void {
        var addr: c.sockaddr_in = undefined;
        try check(c.uv_ip4_addr(address.ptr, port, &addr));
        try check(c.uv_udp_bind(self.handle, @ptrCast(&addr), c.UV_UDP_REUSEADDR));
    }

    /// Binds to an IPv4 or IPv6 address (no `SO_REUSEADDR`).
    pub fn bind(self: Udp, address: Address) Error!void {
        const raw = RawAddress.of(address);
        try check(c.uv_udp_bind(self.handle, &raw.any, 0));
    }

    /// Adopts an existing, already bound datagram socket (`uv_udp_open`).
    /// Closing the handle closes `fd`.
    pub fn open(self: Udp, fd: std.posix.socket_t) Error!void {
        try check(c.uv_udp_open(self.handle, @intCast(fd)));
    }

    /// The descriptor, still owned by the handle.
    pub fn fileno(self: Udp) Error!std.posix.socket_t {
        var fd: c.uv_os_fd_t = undefined;
        try check(c.uv_fileno(@ptrCast(self.handle), &fd));
        return @intCast(fd);
    }

    /// The bound local port (for a socket bound to port 0).
    pub fn localPort(self: Udp) Error!u16 {
        var raw: RawAddress = undefined;
        var len: c_int = @sizeOf(RawAddress);
        try check(c.uv_udp_getsockname(self.handle, &raw.any, &len));
        const address = RawAddress.toAddress(&raw.any) orelse return error.AddressFamilyNotSupported;
        return address.getPort();
    }

    /// What a receive callback gets.
    pub const Received = union(enum) {
        /// A datagram (maybe empty), at the start of the buffer.
        datagram: struct {
            data: []u8,
            sender: Address,
            /// The datagram did not fit the buffer and was cut.
            truncated: bool,
        },
        /// Nothing more to read now.
        nothing,
        /// The receive failed; with no buffer from `alloc_cb`,
        /// `OutOfMemory`; from a sender that is not IPv4 or IPv6,
        /// `AddressFamilyNotSupported`.
        failed: Error,
    };

    /// Receives datagrams into the buffer `alloc_cb(owner, udp, size)`
    /// returns (null for none). `recv_cb(owner, udp, buffer, received)` runs
    /// after every buffer, so the owner gets each one back; `received` says
    /// what it holds.
    pub fn recvStart(
        self: Udp,
        owner: anytype,
        comptime alloc_cb: fn (@TypeOf(owner), Udp, usize) ?[]u8,
        comptime recv_cb: fn (@TypeOf(owner), Udp, []u8, Received) void,
    ) Error!void {
        const Wrapper = struct {
            fn alloc(handle: ?*c.uv_handle_t, suggested_size: usize, buf: ?*c.uv_buf_t) callconv(.c) void {
                const mem = alloc_cb(restore(@TypeOf(owner), handle.?.data), .{ .handle = @ptrCast(@alignCast(handle.?)) }, suggested_size) orelse {
                    buf.?.* = c.uv_buf_init(undefined, 0);
                    return;
                };
                buf.?.* = c.uv_buf_init(mem.ptr, @intCast(mem.len));
            }

            fn recv(
                handle: ?*c.uv_udp_t,
                nread: isize,
                buf: ?*const c.uv_buf_t,
                addr: ?*const c.sockaddr,
                flags: c_uint,
            ) callconv(.c) void {
                const raw = buf.?;
                const buffer: []u8 = if (raw.len == 0) &.{} else raw.base[0..raw.len];
                const received: Received = if (nread < 0)
                    .{ .failed = errorOf(@intCast(nread)) }
                else if (addr) |raw_sender| if (RawAddress.toAddress(raw_sender)) |sender|
                    .{ .datagram = .{ .data = buffer[0..@intCast(nread)], .sender = sender, .truncated = flags & c.UV_UDP_PARTIAL != 0 } }
                else
                    .{ .failed = error.AddressFamilyNotSupported } else .nothing;
                recv_cb(restore(@TypeOf(owner), handle.?.data), .{ .handle = handle.? }, buffer, received);
            }
        };

        attach(self.handle, owner);
        try check(c.uv_udp_recv_start(self.handle, Wrapper.alloc, Wrapper.recv));
    }

    /// Stops receiving until the next `recvStart`.
    pub fn recvStop(self: Udp) void {
        _ = c.uv_udp_recv_stop(self.handle);
    }

    /// Sends now without queueing: `error.WouldBlock` when the kernel
    /// buffer is full.
    pub fn trySend(self: Udp, address: Address, data: []const u8) Error!void {
        var buf = c.uv_buf_init(@constCast(data.ptr), @intCast(data.len));
        const raw = RawAddress.of(address);
        const written = c.uv_udp_try_send(self.handle, &buf, 1, &raw.any);
        try check(written);
        if (@as(usize, @intCast(written)) != data.len) return error.WouldBlock;
    }

    /// Queues a datagram to `address`, which libuv copies. `data` and
    /// `request` must stay valid until `on_sent(owner, udp, result)` runs;
    /// on an error it does not run.
    pub fn send(
        self: Udp,
        request: *SendRequest,
        address: Address,
        data: []const u8,
        owner: anytype,
        comptime on_sent: fn (@TypeOf(owner), Udp, Error!void) void,
    ) Error!void {
        const Wrapper = struct {
            fn callback(raw: ?*c.uv_udp_send_t, status: c_int) callconv(.c) void {
                on_sent(restore(@TypeOf(owner), raw.?.data), .{ .handle = raw.?.handle.? }, check(status));
            }
        };
        request.data = erase(owner);
        const buf = c.uv_buf_init(@constCast(data.ptr), @intCast(data.len));
        const raw = RawAddress.of(address);
        try check(c.uv_udp_send(request, self.handle, &buf, 1, &raw.any, Wrapper.callback));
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

        fn free(raw: ?*c.uv_handle_t) callconv(.c) void {
            const self: *@This() = @alignCast(@fieldParentPtr("storage", @as(*Handle.Storage, @ptrCast(@alignCast(raw.?)))));
            self.allocator.destroy(self);
        }
    };
}

/// A one-shot or repeating timer.
pub const Timer = struct {
    handle: *c.uv_timer_t,

    /// The memory of a timer in its owner (`init`).
    pub const Storage = c.uv_timer_t;

    /// A stopped timer in `storage`; release it with `close`.
    pub fn init(storage: *Storage, loop: Loop) Error!Timer {
        try check(c.uv_timer_init(loop.handle, storage));
        storage.data = null;
        return .{ .handle = storage };
    }

    /// A timer that owns its storage; release it with `destroy`, never
    /// `close`.
    pub fn create(allocator: std.mem.Allocator, loop: Loop) Error!Timer {
        const owned = try Owned(Timer).create(allocator);
        errdefer allocator.destroy(owned);
        return init(&owned.storage, loop);
    }

    /// Closes the timer. The loop frees it on a later turn with the allocator
    /// given to `create`, so the owner may be gone by then.
    pub fn destroy(self: Timer) void {
        closeHandle(self.handle, Owned(Timer).free);
    }

    /// Stops and closes a timer from `init` (one from `create`: `destroy`).
    pub fn close(self: Timer) void {
        closeHandle(self.handle, null);
    }

    /// `close`, then `on_closed(owner, timer)` once libuv released it.
    pub fn closeThen(self: Timer, owner: anytype, comptime on_closed: fn (@TypeOf(owner), Timer) void) void {
        closeHandleThen(Timer, self, owner, on_closed);
    }

    /// Disarms the timer; `start` arms it again.
    pub fn stop(self: Timer) void {
        _ = c.uv_timer_stop(self.handle);
    }

    /// Whether the active timer keeps the loop running (the default).
    pub fn keepAlive(self: Timer, keep: bool) void {
        if (keep) c.uv_ref(@ptrCast(self.handle)) else c.uv_unref(@ptrCast(self.handle));
    }

    /// Arms the timer to call `cb(owner, timer)` after `timeout_ms`, then
    /// every `repeat_ms` unless that is 0; a timer already armed starts
    /// over. libuv refuses only a timer that is closing, which would never
    /// fire anyway.
    pub fn start(self: Timer, timeout_ms: u64, repeat_ms: u64, owner: anytype, comptime cb: fn (@TypeOf(owner), Timer) void) void {
        const Wrapper = struct {
            fn callback(handle: ?*c.uv_timer_t) callconv(.c) void {
                cb(restore(@TypeOf(owner), handle.?.data), .{ .handle = handle.? });
            }
        };

        attach(self.handle, owner);
        _ = c.uv_timer_start(self.handle, Wrapper.callback, timeout_ms, repeat_ms);
    }
};

/// Runs its callback on every loop turn while started; the loop then does not
/// block for I/O.
pub const Idle = struct {
    handle: *c.uv_idle_t,

    /// The memory of an idle handle in its owner.
    pub const Storage = c.uv_idle_t;

    /// A stopped idle handle in `storage`; release it with `close`.
    pub fn init(storage: *Storage, loop: Loop) Error!Idle {
        try check(c.uv_idle_init(loop.handle, storage));
        storage.data = null;
        return .{ .handle = storage };
    }

    /// Calls `cb(owner, idle)` on every loop turn until `stop`; starting a
    /// started handle does nothing. libuv's `uv_idle_start` fails only
    /// without a callback.
    pub fn start(self: Idle, owner: anytype, comptime cb: fn (@TypeOf(owner), Idle) void) void {
        const Wrapper = struct {
            fn callback(raw: ?*c.uv_idle_t) callconv(.c) void {
                cb(restore(@TypeOf(owner), raw.?.data), .{ .handle = raw.? });
            }
        };
        attach(self.handle, owner);
        _ = c.uv_idle_start(self.handle, Wrapper.callback);
    }

    /// Stops the callback; the loop may block for I/O again.
    pub fn stop(self: Idle) void {
        _ = c.uv_idle_stop(self.handle);
    }

    /// Stops and closes the handle.
    pub fn close(self: Idle) void {
        closeHandle(self.handle, null);
    }

    /// `close`, then `on_closed(owner, idle)` once libuv released it.
    pub fn closeThen(self: Idle, owner: anytype, comptime on_closed: fn (@TypeOf(owner), Idle) void) void {
        closeHandleThen(Idle, self, owner, on_closed);
    }
};

/// Thread-safe wakeup handle. The callback always runs on the owning loop;
/// callers may invoke send from another thread.
pub const Async = struct {
    handle: *c.uv_async_t,

    /// The memory of an async handle in its owner (`init`).
    pub const Storage = c.uv_async_t;

    /// See `Timer.create`.
    pub fn create(allocator: std.mem.Allocator, loop: Loop, owner: anytype, comptime cb: fn (@TypeOf(owner), Async) void) Error!Async {
        const owned = try Owned(Async).create(allocator);
        errdefer allocator.destroy(owned);
        return init(&owned.storage, loop, owner, cb);
    }

    /// See `Timer.destroy`.
    pub fn destroy(self: Async) void {
        closeHandle(self.handle, Owned(Async).free);
    }

    /// An async handle in `storage` that calls `cb(owner, async)` on the
    /// loop after `send`; release it with `close`.
    pub fn init(storage: *Storage, loop: Loop, owner: anytype, comptime cb: fn (@TypeOf(owner), Async) void) Error!Async {
        const Wrapper = struct {
            fn callback(raw: ?*c.uv_async_t) callconv(.c) void {
                cb(restore(@TypeOf(owner), raw.?.data), .{ .handle = raw.? });
            }
        };

        try check(c.uv_async_init(loop.handle, storage, Wrapper.callback));
        storage.data = erase(owner);
        return .{ .handle = storage };
    }

    /// Wakes the loop to run the callback, from any thread. Sends before
    /// the callback runs coalesce into one call. libuv's `uv_async_send`
    /// cannot fail.
    pub fn send(self: Async) void {
        _ = c.uv_async_send(self.handle);
    }

    /// Closes a handle from `init`; a pending `send` may not run `cb`.
    pub fn close(self: Async) void {
        closeHandle(self.handle, null);
    }

    /// `close`, then `on_closed(owner, async)` once libuv released it.
    pub fn closeThen(self: Async, owner: anytype, comptime on_closed: fn (@TypeOf(owner), Async) void) void {
        closeHandleThen(Async, self, owner, on_closed);
    }
};

/// `uv_signal_t`: the callback runs on the loop thread, so it may touch
/// loop state (unlike a raw signal handler). A started handle keeps the
/// loop alive.
pub const Signal = struct {
    handle: *c.uv_signal_t,

    /// The memory of a signal watcher in its owner.
    pub const Storage = c.uv_signal_t;

    /// A watcher in `storage` that watches nothing until `start`.
    pub fn init(storage: *Storage, loop: Loop) Error!Signal {
        try check(c.uv_signal_init(loop.handle, storage));
        storage.data = null;
        return .{ .handle = storage };
    }

    /// Watches for `signal`; `cb(owner, watcher, received)` gets the signal
    /// that arrived.
    pub fn start(self: Signal, signal: std.posix.SIG, owner: anytype, comptime cb: fn (@TypeOf(owner), Signal, std.posix.SIG) void) Error!void {
        const Wrapper = struct {
            fn callback(raw: ?*c.uv_signal_t, received: c_int) callconv(.c) void {
                cb(restore(@TypeOf(owner), raw.?.data), .{ .handle = raw.? }, @fromBackingInt(@intCast(received)));
            }
        };
        attach(self.handle, owner);
        try check(c.uv_signal_start(self.handle, Wrapper.callback, @intCast(@backingInt(signal))));
    }

    /// Stops watching; once no watcher is left, the signal has its default
    /// action again.
    pub fn stop(self: Signal) void {
        _ = c.uv_signal_stop(self.handle);
    }

    /// Stops watching and closes the watcher.
    pub fn close(self: Signal) void {
        closeHandle(self.handle, null);
    }

    /// `close`, then `on_closed(owner, watcher)` once libuv released it.
    pub fn closeThen(self: Signal, owner: anytype, comptime on_closed: fn (@TypeOf(owner), Signal) void) void {
        closeHandleThen(Signal, self, owner, on_closed);
    }
};

/// The error of a negative libuv status, such as a callback's.
fn errorOf(code: c_int) Error {
    std.debug.assert(code < 0);
    return switch (code) {
        c.UV_EACCES, c.UV_EPERM => error.AccessDenied,
        c.UV_EADDRINUSE => error.AddressInUse,
        c.UV_EADDRNOTAVAIL => error.AddressNotAvailable,
        c.UV_EAFNOSUPPORT => error.AddressFamilyNotSupported,
        c.UV_EISCONN => error.AlreadyConnected,
        c.UV_EBUSY => error.Busy,
        c.UV_ECANCELED => error.Canceled,
        c.UV_EOF, c.UV_EPIPE, c.UV_ECONNRESET, c.UV_ECONNABORTED => error.ConnectionClosed,
        c.UV_ECONNREFUSED => error.ConnectionRefused,
        c.UV_ENOENT => error.FileNotFound,
        c.UV_EHOSTUNREACH => error.HostUnreachable,
        c.UV_EINVAL => error.InvalidArgument,
        c.UV_EMSGSIZE => error.MessageTooLong,
        c.UV_ENAMETOOLONG => error.NameTooLong,
        c.UV_ENETUNREACH => error.NetworkUnreachable,
        c.UV_ENOTCONN => error.NotConnected,
        c.UV_ENOMEM, c.UV_ENOBUFS => error.OutOfMemory,
        c.UV_EPROTO => error.ProtocolFailure,
        c.UV_EMFILE, c.UV_ENFILE => error.SystemResources,
        c.UV_ETIMEDOUT => error.TimedOut,
        c.UV_ENOTSUP => error.TlsUnavailable,
        c.UV_EAGAIN => error.WouldBlock,
        else => error.Unexpected,
    };
}

/// A libuv status as a result: success, or the named failure.
fn check(code: c_int) Error!void {
    if (code < 0) return errorOf(code);
}

/// Checks that `owner` is a single-item pointer, the only kind a callback
/// can get back, and erases its type for C.
fn erase(owner: anytype) *anyopaque {
    const Owner = @TypeOf(owner);
    const info = @typeInfo(Owner);
    if (info != .pointer or info.pointer.size != .one)
        @compileError("a callback's owner is a single-item pointer, such as *Server, not " ++ @typeName(Owner));
    return @ptrCast(@constCast(owner));
}

/// The owner `erase` stored, with its type back.
fn restore(comptime Owner: type, data: ?*anyopaque) Owner {
    return @ptrCast(@alignCast(data.?));
}

/// Makes `owner` the owner of a libuv handle's callbacks. They share the
/// handle's one `data` field, so every call passes the same owner; a debug
/// build checks it.
fn attach(raw: anytype, owner: anytype) void {
    const data = erase(owner);
    std.debug.assert(raw.data == null or raw.data == data);
    raw.data = data;
}

fn closeHandle(raw: anytype, on_closed: c.uv_close_cb) void {
    const handle: *c.uv_handle_t = @ptrCast(raw);
    if (c.uv_is_closing(handle) != 0) return;
    c.uv_close(handle, on_closed);
}

fn closeHandleThen(
    comptime Handle: type,
    handle: Handle,
    owner: anytype,
    comptime on_closed: fn (@TypeOf(owner), Handle) void,
) void {
    const Wrapper = struct {
        fn callback(raw: ?*c.uv_handle_t) callconv(.c) void {
            on_closed(restore(@TypeOf(owner), raw.?.data), .{ .handle = @ptrCast(@alignCast(raw.?)) });
        }
    };
    if (c.uv_is_closing(@ptrCast(handle.handle)) != 0) return;
    attach(handle.handle, owner);
    c.uv_close(@ptrCast(handle.handle), Wrapper.callback);
}

test {
    std.testing.refAllDecls(runtime);
    std.testing.refAllDecls(stdin);
    _ = @import("blocking_tcp.zig");
    _ = @import("socket.zig");
}

test "errorOf names libuv statuses" {
    try std.testing.expectEqual(error.ConnectionRefused, errorOf(c.UV_ECONNREFUSED));
    try std.testing.expectEqual(error.ConnectionClosed, errorOf(c.UV_EOF));
    try std.testing.expectEqual(error.AccessDenied, errorOf(c.UV_EPERM));
    try std.testing.expectEqual(error.TimedOut, errorOf(c.UV_ETIMEDOUT));
    try std.testing.expectEqual(error.Unexpected, errorOf(c.UV_E2BIG));
    try check(0);
    try std.testing.expectError(error.WouldBlock, check(c.UV_EAGAIN));
}

test "a socket path too long is refused rather than shortened" {
    var loop_storage: Loop.Storage = undefined;
    const loop = try Loop.init(&loop_storage);
    const long_path: []const u8 = "/tmp/" ++ @as([200]u8, @splat('a'));
    var server_storage: Stream.Storage = undefined;
    const server = try Stream.init(&server_storage, loop);
    try std.testing.expectError(error.InvalidArgument, server.bindPath(long_path));
    var client_storage: Stream.Storage = undefined;
    const client = try Stream.init(&client_storage, loop);
    var request: Stream.ConnectRequest = undefined;
    var connected = false;
    const Never = struct {
        fn onConnected(_: *bool, _: Stream, _: Error!void) void {
            unreachable; // a refused path runs no callback
        }
    };
    try std.testing.expectError(error.InvalidArgument, client.connectPath(&request, long_path, &connected, Never.onConnected));
    server.close();
    client.close();
    loop.run(.default);
    try loop.close();
}

test "a signal reaches its watcher by name" {
    const Watch = struct {
        received: ?std.posix.SIG = null,

        fn onSignal(self: *@This(), signal: Signal, signum: std.posix.SIG) void {
            self.received = signum;
            signal.stop();
        }
    };
    var watch: Watch = .{};
    var loop_storage: Loop.Storage = undefined;
    const loop = try Loop.init(&loop_storage);
    var storage: Signal.Storage = undefined;
    const signal = try Signal.init(&storage, loop);
    try signal.start(.USR1, &watch, Watch.onSignal);
    try std.posix.raise(.USR1);
    while (watch.received == null) loop.run(.once);
    try std.testing.expectEqual(std.posix.SIG.USR1, watch.received.?);
    signal.close();
    loop.run(.default);
    try loop.close();
}

test "a timer fires once, and its owner hears when it is closed" {
    const Count = struct {
        fired: usize = 0,
        closed: bool = false,

        fn onTimer(self: *@This(), _: Timer) void {
            self.fired += 1;
        }

        fn onClosed(self: *@This(), _: Timer) void {
            self.closed = true;
        }
    };
    var count: Count = .{};
    var loop_storage: Loop.Storage = undefined;
    const loop = try Loop.init(&loop_storage);
    var storage: Timer.Storage = undefined;
    const timer = try Timer.init(&storage, loop);
    timer.start(1, 0, &count, Count.onTimer);
    loop.run(.default);
    try std.testing.expectEqual(@as(usize, 1), count.fired);
    timer.closeThen(&count, Count.onClosed);
    loop.run(.default);
    try std.testing.expect(count.closed);
    try loop.close();
}

test "an address survives the trip through a C sockaddr" {
    const addresses = [_]Address{
        .{ .ip4 = .loopback(1700) },
        try Address.parse("fe80::1", 443),
    };
    for (addresses) |address| {
        const raw = RawAddress.of(address);
        try std.testing.expect(RawAddress.toAddress(&raw.any).?.eql(&address));
    }
    var other: RawAddress = .{ .storage = std.mem.zeroes(c.sockaddr_storage) };
    other.any.sa_family = c.AF_UNIX;
    try std.testing.expectEqual(@as(?Address, null), RawAddress.toAddress(&other.any));
}
