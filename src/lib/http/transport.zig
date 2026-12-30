const std = @import("std");

const app_mod = @import("../../app.zig");
const logger_mod = @import("../logger.zig");
const uv_mod = @import("uv");

const Config = app_mod.Config;
const max_queued_write_bytes = 8 * 1024 * 1024;
const max_request_bytes = 64 * 1024 * 1024;

/// Idle timeout: a connection that sends no bytes for this long is closed,
/// bounding slowloris-style resource exhaustion from clients that connect and
/// then stall (or never finish a request).
pub const idle_timeout_ms: u64 = 30_000;

pub const InitError = error{
    SocketOpenFailed,
    SocketConfigureFailed,
    SocketBindFailed,
    SocketListenFailed,
};

pub const ReadResult = enum {
    incomplete,
    complete,
};

pub const ServerSocket = struct {
    allocator: std.mem.Allocator,
    loop: uv_mod.Loop,
    tcp: uv_mod.TcpListener,
    data: ?*anyopaque = null,

    pub fn close(self: *ServerSocket) void {
        self.tcp.close(closeServerHandle);
    }
};

pub const Connection = struct {
    pub const Mode = enum {
        http,
        /// A long-lived response (SSE, WebSocket): reads go to the stream
        /// owner and the idle timeout does not apply.
        stream,
    };

    allocator: std.mem.Allocator,
    tcp: uv_mod.Tcp,
    data: ?*anyopaque = null,
    mode: Mode = .http,
    buf: std.ArrayListUnmanaged(u8) = .empty,
    used: usize = 0,
    header_end: ?usize = null,
    content_length: usize = 0,
    sent_continue: bool = false,
    closed: bool = false,
    // Set once a response has been queued for async send; the write-completion
    // callback owns closing the connection. Guards against re-processing the
    // buffer if more bytes arrive before the write finishes.
    responding: bool = false,
    /// Application-owned state for a response whose body is sent in chunks.
    response_data: ?*anyopaque = null,
    /// The `deferred.Deferred` awaiting this connection's response, if any.
    /// Closing the connection detaches it so a late completion is dropped.
    deferred: ?*anyopaque = null,
    pending_writes: usize = 0,
    queued_write_bytes: usize = 0,
    // Idle timer and the coordinated teardown it participates in. `timer` fires
    // when the connection goes quiet; on any close, every owned uv handle (the
    // tcp and, when present, the timer) is closed and the Connection is freed
    // only once the last handle's close callback has run — tracked by
    // `closing_handles`. `handles_closing` guards against starting teardown
    // twice.
    timer: ?uv_mod.ConnTimer = null,
    closing_handles: usize = 0,
    handles_closing: bool = false,
    /// Invoked when the idle timer fires. Set by the owning listener so it can
    /// remove the connection from its bookkeeping before closing it. When null,
    /// expiry falls back to a plain `close()`.
    on_timeout: ?*const fn (*Connection) void = null,
    /// Invoked once every handle has closed, just before the Connection is
    /// freed; set by the listener for stream connections.
    on_destroy: ?*const fn (*Connection) void = null,

    pub fn create(allocator: std.mem.Allocator, tcp: uv_mod.Tcp) !*Connection {
        const self = try allocator.create(Connection);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .tcp = tcp,
        };
        tcp.setData(self);

        // Best-effort idle timer: if it can't be created the connection simply
        // runs without a timeout rather than refusing the client.
        if (uv_mod.ConnTimer.createForTcp(tcp)) |timer| {
            self.timer = timer;
            timer.setData(self);
            self.touchTimer();
        } else |_| {}

        return self;
    }

    pub fn close(self: *Connection) void {
        if (self.closed) return;
        self.closed = true;
        if (self.pending_writes == 0) self.closeHandles();
    }

    /// Begins closing every uv handle owned by the connection. Freeing the
    /// Connection is deferred to `onHandleClosed` once the last handle's close
    /// callback fires, so neither the tcp nor the timer can outlive it.
    fn closeHandles(self: *Connection) void {
        if (self.handles_closing) return;
        self.handles_closing = true;
        // Count all handles before closing any: libuv always defers close
        // callbacks to a later loop turn, but counting up front keeps the
        // teardown correct regardless of callback ordering.
        self.closing_handles = 1; // tcp
        if (self.timer != null) self.closing_handles += 1;
        self.tcp.close(onTcpClosed);
        if (self.timer) |timer| timer.close(onTimerClosed);
    }

    fn onHandleClosed(self: *Connection) void {
        self.closing_handles -= 1;
        if (self.closing_handles == 0) {
            if (self.on_destroy) |callback| callback(self);
            self.buf.deinit(self.allocator);
            self.allocator.destroy(self);
        }
    }

    /// (Re)arms the idle timer. Called on connection setup and on every read so
    /// an active client keeps its connection alive.
    pub fn touchTimer(self: *Connection) void {
        if (self.closed) return;
        if (self.timer) |timer| timer.start(onTimerExpired, idle_timeout_ms);
    }

    pub fn appendRead(self: *Connection, data: []const u8) !ReadResult {
        self.touchTimer();
        if (self.used + data.len > max_request_bytes) return error.RequestTooLarge;
        try self.buf.appendSlice(self.allocator, data);
        self.used += data.len;

        if (self.header_end == null) {
            if (std.mem.indexOf(u8, self.buf.items[0..self.used], "\r\n\r\n")) |idx| {
                self.header_end = idx + 4;
                const headers = self.buf.items[0..idx];
                self.content_length = try parseContentLength(headers);
                if (self.header_end.? + self.content_length > max_request_bytes) return error.RequestTooLarge;
            }
        }

        return if (self.requestBytes() == null) .incomplete else .complete;
    }

    pub fn writeAll(self: *Connection, data: []const u8) !void {
        return self.send(data, writeCompleted);
    }

    /// Queues a copied write. Closing is deferred until all queued writes have
    /// completed, so an HTTP error or WebSocket frame is never discarded by an
    /// immediate uv_close.
    pub fn send(self: *Connection, data: []const u8, comptime on_done: fn (uv_mod.Tcp, uv_mod.Error!void) void) !void {
        const Callback = struct {
            fn callback(tcp: uv_mod.Tcp, data_len: usize, result: uv_mod.Error!void) void {
                const conn = tcp.getData(Connection) orelse return;
                conn.pending_writes -= 1;
                conn.queued_write_bytes -= data_len;
                on_done(tcp, result);
                if (conn.closed and conn.pending_writes == 0) conn.closeHandles();
            }
        };

        if (data.len > max_queued_write_bytes -| self.queued_write_bytes) return error.Backpressure;
        self.pending_writes += 1;
        self.queued_write_bytes += data.len;
        self.tcp.sendCopy(data, Callback.callback) catch |err| {
            self.pending_writes -= 1;
            self.queued_write_bytes -= data.len;
            return err;
        };
    }

    pub fn requestBytes(self: *const Connection) ?[]const u8 {
        const end = self.header_end orelse return null;
        if (self.used < end + self.content_length) return null;
        return self.buf.items[0 .. end + self.content_length];
    }

    pub fn resetRequestBuffer(self: *Connection) void {
        self.used = 0;
        self.header_end = null;
        self.content_length = 0;
        self.sent_continue = false;
    }
};

pub fn initServerSocket(
    allocator: std.mem.Allocator,
    loop: uv_mod.Loop,
    runtime_config: *const Config,
    comptime connection_cb: fn (uv_mod.Tcp) void,
    data: ?*anyopaque,
) InitError!*ServerSocket {
    const server = allocator.create(ServerSocket) catch return error.SocketOpenFailed;
    errdefer allocator.destroy(server);

    const bind_address = allocator.dupeSentinel(u8, runtime_config.httpBindAddress(), 0) catch return error.SocketConfigureFailed;
    defer allocator.free(bind_address);

    const tcp = uv_mod.listenTcp(loop, bind_address, runtime_config.http_port, 128, null, connection_cb) catch |err| switch (err) {
        error.AddressInUse => {
            logUvFailure("socket_bind_failed", "failed to bind HTTP socket", runtime_config, err);
            return error.SocketBindFailed;
        },
        else => {
            logUvFailure("socket_configure_failed", "failed to configure HTTP socket", runtime_config, err);
            return error.SocketConfigureFailed;
        },
    };

    server.* = .{
        .allocator = allocator,
        .loop = loop,
        .tcp = tcp,
    };
    server.data = data;
    tcp.setData(server);

    return server;
}

fn closeServerHandle(tcp: uv_mod.TcpListener) void {
    const server = tcp.getData(ServerSocket).?;
    server.allocator.destroy(server);
}

fn onTcpClosed(tcp: uv_mod.Tcp) void {
    // The shim frees the tcp only after this callback returns, so `getData`
    // still resolves the Connection here.
    const conn = tcp.getData(Connection).?;
    conn.onHandleClosed();
}

fn onTimerClosed(timer: uv_mod.ConnTimer) void {
    const conn = timer.getData(Connection).?;
    conn.onHandleClosed();
}

fn onTimerExpired(timer: uv_mod.ConnTimer) void {
    const conn = timer.getData(Connection).?;
    if (conn.on_timeout) |cb| cb(conn) else conn.close();
}

fn writeCompleted(_: uv_mod.Tcp, _: uv_mod.Error!void) void {}

fn parseContentLength(headers: []const u8) !usize {
    var it = std.mem.tokenizeSequence(u8, headers, "\r\n");
    _ = it.next();
    var content_length: ?usize = null;
    while (it.next()) |line| {
        if (std.ascii.startsWithIgnoreCase(line, "Content-Length:")) {
            const value = std.mem.trim(u8, line["Content-Length:".len..], " \t");
            const parsed = std.fmt.parseInt(usize, value, 10) catch return error.InvalidContentLength;
            if (content_length) |previous| {
                if (previous != parsed) return error.ConflictingContentLength;
            } else {
                content_length = parsed;
            }
        }
        if (std.ascii.startsWithIgnoreCase(line, "Transfer-Encoding:")) {
            return error.UnsupportedTransferEncoding;
        }
    }
    return content_length orelse 0;
}

fn logUvFailure(event: []const u8, message: []const u8, runtime_config: *const Config, err: anyerror) void {
    logger_mod.err("http", event, message, .{
        .bind_address = runtime_config.httpBindAddress(),
        .port = runtime_config.http_port,
        .error_name = @errorName(err),
    });
}
