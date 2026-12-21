//! A TCP or TLS listener whose connections report failures to their owner,
//! with context-pointer callbacks (the Basic Station WSS transport, D6).
//!
//! Wraps the reporting entry points of the lw_uv shim
//! (src/cshim/lw_uv.h: `lw_tls_server_new`, `lw_tcp_listen`, drain and
//! shutdown). TLS failures arrive as read status `UV_EPROTO`, end of stream
//! (including a TLS close_notify) as `UV_EOF`; the owner then closes.

const std = @import("std");
const lw = @import("lw_uv_c");
const uv = @import("uv_c");

pub const Error = error{ InvalidTlsMaterial, Unsupported, OutOfMemory, Uv };

fn check(status: c_int) error{Uv}!void {
    if (status < 0) return error.Uv;
}

/// libuv's `UV_EOF` and `UV_EPROTO` statuses.
pub const eof: i64 = uv.UV_EOF;
pub const eproto: i64 = uv.UV_EPROTO;

/// A TLS 1.2–1.3 server context (no renegotiation, no early data).
pub const TlsServer = struct {
    handle: *lw.lw_tls_server,

    pub const Options = struct {
        cert_pem: []const u8,
        key_pem: []const u8,
        /// Anchors for required client certificates.
        client_ca_pem: ?[]const u8 = null,
        /// Unix seconds replacing the current time for certificate
        /// validation (tests only); 0 is the current time.
        verify_time: i64 = 0,
    };

    pub fn init(options: Options) Error!TlsServer {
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
            uv.UV_ENOTSUP => error.Unsupported,
            uv.UV_ENOMEM => error.OutOfMemory,
            else => error.InvalidTlsMaterial,
        };
    }

    pub fn certificateCount(pem: []const u8) Error!usize {
        const count = lw.lw_tls_pem_certificate_count(pem.ptr, pem.len);
        return switch (count) {
            uv.UV_ENOTSUP => error.Unsupported,
            uv.UV_ENOMEM => error.OutOfMemory,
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

pub const Stream = struct {
    handle: *lw.lw_tcp,

    /// `on_read(ctx, data, status)`: status > 0 is the byte count, < 0 a
    /// failure (see the module doc). May run before `readStart` returns when
    /// resuming a TLS stream with buffered plaintext.
    pub fn readStart(self: Stream, comptime T: type, ctx: *T, comptime on_read: fn (*T, []const u8, i64) void) error{Uv}!void {
        const Wrapper = struct {
            fn callback(raw: ?*anyopaque, _: ?*lw.lw_tcp, data: [*c]const u8, len: usize, status: i64) callconv(.c) void {
                const bytes: []const u8 = if (len == 0) &.{} else data[0..len];
                on_read(@ptrCast(@alignCast(raw.?)), bytes, status);
            }
        };
        try check(lw.lw_tcp_read_start(self.handle, ctx, Wrapper.callback));
    }

    pub fn readStop(self: Stream) void {
        _ = lw.lw_tcp_read_stop(self.handle);
    }

    /// Copies `data` into the write queue (TLS: encrypts it now).
    pub fn write(self: Stream, data: []const u8) error{Uv}!void {
        try check(lw.lw_tcp_write_copy(self.handle, data.ptr, data.len, null, null));
    }

    /// Bytes not yet handed to the kernel.
    pub fn unflushed(self: Stream) usize {
        return lw.lw_tcp_unflushed(self.handle);
    }

    /// `on_drain(ctx)` runs each time all written bytes reached the kernel.
    pub fn onDrain(self: Stream, comptime T: type, ctx: *T, comptime on_drain: fn (*T) void) void {
        const Wrapper = struct {
            fn callback(raw: ?*anyopaque, _: ?*lw.lw_tcp) callconv(.c) void {
                on_drain(@ptrCast(@alignCast(raw.?)));
            }
        };
        lw.lw_tcp_on_drain(self.handle, ctx, Wrapper.callback);
    }

    /// TLS close_notify, then a write-side TCP shutdown after the queued
    /// output; `on_done(ctx, status)` runs once.
    pub fn shutdown(self: Stream, comptime T: type, ctx: *T, comptime on_done: fn (*T, c_int) void) error{Uv}!void {
        const Wrapper = struct {
            fn callback(raw: ?*anyopaque, _: ?*lw.lw_tcp, status: c_int) callconv(.c) void {
                on_done(@ptrCast(@alignCast(raw.?)), status);
            }
        };
        try check(lw.lw_tcp_shutdown(self.handle, ctx, Wrapper.callback));
    }

    /// Releases the connection; `on_closed(ctx)` runs from the loop.
    pub fn close(self: Stream, comptime T: type, ctx: *T, comptime on_closed: fn (*T) void) void {
        const Wrapper = struct {
            fn callback(raw: ?*anyopaque, _: ?*lw.lw_tcp, _: c_int) callconv(.c) void {
                on_closed(@ptrCast(@alignCast(raw.?)));
            }
        };
        lw.lw_tcp_close(self.handle, ctx, Wrapper.callback);
    }

    /// The verified peer certificate's DER, copied into `buffer`; null
    /// without one. `error.NoSpaceLeft` when it does not fit.
    pub fn peerCertificateDer(self: Stream, buffer: []u8) error{ NoSpaceLeft, Uv }!?[]const u8 {
        const len = lw.lw_tcp_peer_certificate_der(self.handle, buffer.ptr, buffer.len);
        if (len < 0) return error.Uv;
        if (len == 0) return null;
        if (len > buffer.len) return error.NoSpaceLeft;
        return buffer[0..@intCast(len)];
    }
};

pub const Listener = struct {
    handle: *lw.lw_tcp_listener,

    /// Listens on an IPv4 or IPv6 literal. `on_accept(ctx, stream)` gets
    /// null when an accept failed.
    pub fn listen(
        loop: *uv.uv_loop_t,
        address: [:0]const u8,
        bind_port: u16,
        backlog: c_int,
        tls: ?TlsServer,
        comptime T: type,
        ctx: *T,
        comptime on_accept: fn (*T, ?Stream) void,
    ) error{Uv}!Listener {
        const Wrapper = struct {
            fn callback(raw: ?*anyopaque, client: ?*lw.lw_tcp, status: c_int) callconv(.c) void {
                const stream: ?Stream = if (status < 0 or client == null) null else .{ .handle = client.? };
                on_accept(@ptrCast(@alignCast(raw.?)), stream);
            }
        };
        var out: ?*lw.lw_tcp_listener = null;
        try check(lw.lw_tcp_listen(@ptrCast(loop), address.ptr, bind_port, backlog, if (tls) |t| t.handle else null, ctx, Wrapper.callback, &out));
        return .{ .handle = out.? };
    }

    pub fn port(self: Listener) error{Uv}!u16 {
        const value = lw.lw_tcp_listener_port(self.handle);
        try check(value);
        return @intCast(value);
    }

    pub fn close(self: Listener, comptime T: type, ctx: *T, comptime on_closed: fn (*T) void) void {
        const Wrapper = struct {
            fn callback(raw: ?*anyopaque, _: ?*lw.lw_tcp_listener, _: c_int) callconv(.c) void {
                on_closed(@ptrCast(@alignCast(raw.?)));
            }
        };
        lw.lw_tcp_listener_close(self.handle, ctx, Wrapper.callback);
    }
};
