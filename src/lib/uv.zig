const std = @import("std");
pub const c = @import("uv_c");
const lw = @import("lw_uv_c");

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

pub const Loop = struct {
    handle: *c.uv_loop_t,

    pub fn default() !Loop {
        return .{ .handle = c.uv_default_loop() orelse return error.LoopUnavailable };
    }

    pub fn run(self: Loop, mode: RunMode) !void {
        try check(c.uv_run(self.handle, @backingInt(mode)));
    }
};

pub const Tcp = struct {
    handle: *lw.lw_tcp,

    pub fn setData(self: Tcp, data: ?*anyopaque) void {
        lw.lw_tcp_set_data(self.handle, data);
    }

    pub fn getData(self: Tcp, comptime T: type) ?*T {
        return if (lw.lw_tcp_get_data(self.handle)) |ptr| @ptrCast(@alignCast(ptr)) else null;
    }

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

    pub fn close(self: Tcp, comptime on_closed: fn (Tcp) void) void {
        const Callback = struct {
            fn callback(_: ?*anyopaque, raw_tcp: ?*lw.lw_tcp, _: c_int) callconv(.c) void {
                on_closed(.{ .handle = raw_tcp.? });
            }
        };
        lw.lw_tcp_close(self.handle, null, Callback.callback);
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

    pub fn close(self: TcpListener, comptime on_closed: fn (TcpListener) void) void {
        const Callback = struct {
            fn callback(_: ?*anyopaque, raw_listener: ?*lw.lw_tcp_listener, _: c_int) callconv(.c) void {
                on_closed(.{ .handle = raw_listener.? });
            }
        };
        lw.lw_tcp_listener_close(self.handle, null, Callback.callback);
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
    const Callback = struct {
        fn callback(_: ?*anyopaque, raw_tcp: ?*lw.lw_tcp, status: c_int) callconv(.c) void {
            if (raw_tcp) |handle| {
                var tcp = Tcp{ .handle = handle };
                on_accept(&tcp, status);
            } else {
                // The accept callback has no TCP object for allocation failures.
                // Callers already ignore a failed accept, so no action is needed.
            }
        }
    };
    var listener: ?*lw.lw_tcp_listener = null;
    try check(lw.lw_tcp_listen_ipv4(
        @ptrCast(loop.handle),
        address.ptr,
        port,
        backlog,
        if (tls_cert_path) |path| path.ptr else null,
        if (tls_key_path) |path| path.ptr else null,
        null,
        Callback.callback,
        &listener,
    ));
    return .{ .handle = listener.? };
}

pub const Udp = struct {
    handle: *c.uv_udp_t,

    pub fn init(allocator: std.mem.Allocator, loop: Loop) !Udp {
        const handle = try allocator.create(c.uv_udp_t);
        errdefer allocator.destroy(handle);

        try check(c.uv_udp_init(loop.handle, handle));
        return .{ .handle = handle };
    }

    pub fn destroy(self: Udp, allocator: std.mem.Allocator) void {
        allocator.destroy(self.handle);
    }

    pub fn asHandle(self: Udp) *c.uv_handle_t {
        return @ptrCast(self.handle);
    }

    pub fn eventLoop(self: Udp) Loop {
        return .{ .handle = c.uv_handle_get_loop(self.asHandle()) };
    }

    pub fn close(self: Udp, cb: c.uv_close_cb) void {
        closeHandle(self.asHandle(), cb);
    }

    pub fn setData(self: Udp, data: ?*anyopaque) void {
        self.handle.data = data;
    }

    pub fn getData(self: Udp, comptime T: type) ?*T {
        return if (self.handle.data) |ptr| @ptrCast(@alignCast(ptr)) else null;
    }

    pub fn bindIp4(self: Udp, address: [:0]const u8, port: u16) !void {
        var addr: c.sockaddr_in = undefined;
        try check(c.uv_ip4_addr(address.ptr, port, &addr));
        try check(c.uv_udp_bind(self.handle, @ptrCast(&addr), c.UV_UDP_REUSEADDR));
    }

    /// Binds to an IPv4 or IPv6 `sockaddr` (no `SO_REUSEADDR`).
    pub fn bind(self: Udp, addr: *const c.sockaddr) !void {
        try check(c.uv_udp_bind(self.handle, addr, 0));
    }

    /// Adopts an existing, already bound datagram socket (`uv_udp_open`).
    /// Closing the handle closes `fd`.
    pub fn open(self: Udp, fd: std.posix.socket_t) !void {
        try check(c.uv_udp_open(self.handle, @intCast(fd)));
    }

    pub fn fileno(self: Udp) !std.posix.socket_t {
        var fd: c.uv_os_fd_t = undefined;
        try check(c.uv_fileno(self.asHandle(), &fd));
        return @intCast(fd);
    }

    pub fn recvStart(
        self: Udp,
        comptime alloc_cb: fn (*Udp, usize) ?[]u8,
        comptime recv_cb: fn (*Udp, isize, []u8, ?*const c.sockaddr, c_uint) void,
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
                addr: ?*const c.sockaddr,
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

    pub fn trySend(self: Udp, addr: *const c.sockaddr, data: []const u8) !void {
        var buf = c.uv_buf_init(@constCast(data.ptr), @intCast(data.len));
        const written = c.uv_udp_try_send(self.handle, &buf, 1, addr);
        if (written < 0) return writeError(written);
        if (@as(usize, @intCast(written)) != data.len) return error.WouldBlock;
    }
};

pub const Timer = struct {
    handle: *c.uv_timer_t,

    pub fn init(handle: *c.uv_timer_t, loop: Loop) !Timer {
        try check(c.uv_timer_init(loop.handle, handle));
        return .{ .handle = handle };
    }

    pub fn asHandle(self: Timer) *c.uv_handle_t {
        return @ptrCast(self.handle);
    }

    pub fn close(self: Timer) void {
        closeHandle(self.asHandle(), null);
    }

    pub fn closeWith(self: Timer, comptime cb: c.uv_close_cb) void {
        closeHandle(self.asHandle(), cb);
    }

    pub fn setData(self: Timer, data: ?*anyopaque) void {
        self.handle.data = data;
    }

    pub fn getData(self: Timer, comptime T: type) ?*T {
        return if (self.handle.data) |ptr| @ptrCast(@alignCast(ptr)) else null;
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

/// Thread-safe wakeup handle. The callback always runs on the owning loop;
/// callers may invoke send from another thread.
pub const Async = struct {
    handle: *c.uv_async_t,

    pub fn init(handle: *c.uv_async_t, loop: Loop, comptime cb: fn (*Async) void) !Async {
        const Wrapper = struct {
            fn callback(raw_handle: ?*c.uv_async_t) callconv(.c) void {
                var async_handle = Async{ .handle = raw_handle.? };
                cb(&async_handle);
            }
        };

        try check(c.uv_async_init(loop.handle, handle, Wrapper.callback));
        return .{ .handle = handle };
    }

    pub fn asHandle(self: Async) *c.uv_handle_t {
        return @ptrCast(self.handle);
    }

    pub fn send(self: Async) !void {
        try check(c.uv_async_send(self.handle));
    }

    pub fn close(self: Async, comptime cb: c.uv_close_cb) void {
        closeHandle(self.asHandle(), cb);
    }

    pub fn setData(self: Async, data: ?*anyopaque) void {
        self.handle.*.data = data;
    }

    pub fn getData(self: Async, comptime T: type) ?*T {
        return if (self.handle.*.data) |ptr| @ptrCast(@alignCast(ptr)) else null;
    }
};

/// `uv_signal_t`: the callback runs on the loop thread, so it may touch
/// loop state (unlike a raw signal handler). A started handle keeps the
/// loop alive.
pub const Signal = struct {
    handle: *c.uv_signal_t,

    pub fn init(handle: *c.uv_signal_t, loop: Loop) !Signal {
        try check(c.uv_signal_init(loop.handle, handle));
        return .{ .handle = handle };
    }

    pub fn asHandle(self: Signal) *c.uv_handle_t {
        return @ptrCast(self.handle);
    }

    pub fn start(self: Signal, comptime cb: fn (*Signal, c_int) void, signum: c_int) !void {
        const Wrapper = struct {
            fn callback(raw_handle: ?*c.uv_signal_t, received: c_int) callconv(.c) void {
                var signal = Signal{ .handle = raw_handle.? };
                cb(&signal, received);
            }
        };
        try check(c.uv_signal_start(self.handle, Wrapper.callback, signum));
    }

    pub fn stop(self: Signal) void {
        _ = c.uv_signal_stop(self.handle);
    }

    pub fn close(self: Signal, comptime cb: c.uv_close_cb) void {
        closeHandle(self.asHandle(), cb);
    }

    pub fn setData(self: Signal, data: ?*anyopaque) void {
        self.handle.*.data = data;
    }

    pub fn getData(self: Signal, comptime T: type) ?*T {
        return if (self.handle.*.data) |ptr| @ptrCast(@alignCast(ptr)) else null;
    }
};

pub const PollEvent = enum(c_int) {
    readable = c.UV_READABLE,
    writable = c.UV_WRITABLE,
};

pub const Poll = struct {
    handle: *c.uv_poll_t,

    pub fn init(handle: *c.uv_poll_t, loop: Loop, fd: c_int) !Poll {
        try check(c.uv_poll_init(loop.handle, handle, fd));
        return .{ .handle = handle };
    }

    pub fn asHandle(self: Poll) *c.uv_handle_t {
        return @ptrCast(self.handle);
    }

    pub fn close(self: Poll) void {
        closeHandle(self.asHandle(), null);
    }

    pub fn setData(self: Poll, data: ?*anyopaque) void {
        self.handle.data = data;
    }

    pub fn getData(self: Poll, comptime T: type) ?*T {
        return if (self.handle.data) |ptr| @ptrCast(@alignCast(ptr)) else null;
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

pub fn check(code: c_int) !void {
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

fn closeHandle(handle: *c.uv_handle_t, cb: c.uv_close_cb) void {
    if (c.uv_is_closing(handle) == 0) {
        c.uv_close(handle, cb);
    }
}
