const std = @import("std");

const app_mod = @import("../../app.zig");
const http_transport_mod = @import("transport.zig");
const logger_mod = @import("../logger.zig");
const uv_mod = @import("../uv.zig");
const context_mod = @import("context.zig");
const pipeline_mod = @import("pipeline.zig");
const request_mod = @import("request.zig");
const response_mod = @import("response.zig");
const services_mod = @import("services.zig");
const deferred_mod = @import("deferred.zig");

const App = app_mod.App;
const Config = app_mod.Config;
const Response = response_mod.Response;
const stream_chunk_size = 64 * 1024;

const FileStream = struct {
    allocator: std.mem.Allocator,
    io_backend: std.Io.Threaded,
    file: std.Io.File,
    path: []u8,
    offset: u64,
    remaining: u64,
    head_only: bool,
};

pub const Connection = http_transport_mod.Connection;

pub const Listener = struct {
    const Self = @This();

    app: *App,
    runtime_config: *const Config,
    loop: uv_mod.Loop,
    dispatcher: *const pipeline_mod.Dispatcher,
    conns: std.ArrayList(*Connection) = .empty,
    serverSocket: ?*http_transport_mod.ServerSocket = null,

    pub fn init(
        app: *App,
        loop: uv_mod.Loop,
        runtime_config: *const Config,
        dispatcher: *const pipeline_mod.Dispatcher,
    ) Self {
        return .{
            .app = app,
            .runtime_config = runtime_config,
            .loop = loop,
            .dispatcher = dispatcher,
        };
    }

    /// Opens the listener. Must be called only after the LoopState is at its
    /// final address: the libuv callbacks receive `self` as their opaque `data`
    /// pointer, so a pointer into a temporary would dangle once init returned.
    pub fn start(self: *Self, allocator: std.mem.Allocator) http_transport_mod.InitError!void {
        const server_sock = try http_transport_mod.initServerSocket(
            allocator,
            self.loop,
            self.runtime_config,
            onConnection,
            self,
        );

        logger_mod.info("http", "listener_started", "http listener started", .{
            .bind_address = self.runtime_config.httpBindAddress(),
            .port = self.runtime_config.http_port,
        });

        self.serverSocket = server_sock;
    }

    pub fn deinit(self: *Self) void {
        for (self.conns.items) |conn| {
            detachDeferred(conn);
            conn.close();
        }
        self.conns.deinit(self.app.allocator);
    }
};

pub fn init(
    allocator: std.mem.Allocator,
    loop: uv_mod.Loop,
    runtime_config: *const Config,
    state: *Listener,
) !*http_transport_mod.ServerSocket {
    const server_sock = try http_transport_mod.initServerSocket(allocator, loop, runtime_config, onConnection, state);

    logger_mod.info("http", "listener_started", "http listener started", .{
        .bind_address = runtime_config.httpBindAddress(),
        .port = runtime_config.http_port,
    });

    return server_sock;
}

pub const ServiceOutcome = enum {
    /// Request not fully received yet; keep the connection open.
    incomplete,
    /// Response fully written; close the connection now.
    close_now,
    /// Response queued for asynchronous send; the write-completion callback
    /// (onResponseWritten) owns closing the connection.
    responded,
};

pub fn serviceBufferedClient(
    app: *App,
    runtime_config: *const Config,
    dispatcher: *const pipeline_mod.Dispatcher,
    conn: *Connection,
) !ServiceOutcome {
    // A response is already in flight; ignore any further buffered bytes until
    // the async write completes and closes the connection.
    if (conn.responding) return .incomplete;

    if (conn.header_end) |idx| {
        const headers = conn.buf.items[0 .. idx - 4];
        if (!conn.sent_continue and expectsContinue(headers)) {
            try conn.writeAll("HTTP/1.1 100 Continue\r\n\r\n");
            conn.sent_continue = true;
        }
    }

    if (conn.requestBytes() == null) return .incomplete;

    var header_buf: [32]request_mod.Header = undefined;
    const req = try request_mod.parseConnection(conn, &header_buf);

    const services = services_mod.Services.init(app, runtime_config);
    var ctx = context_mod.Context.init(app.allocator, services, req);
    defer ctx.deinit();

    dispatcher.handle(&ctx) catch |err| {
        logger_mod.err("http", "dispatcher_failed", "http dispatcher failed", .{
            .path = req.path,
            .error_name = @errorName(err),
        });
        ctx.res.setText(.internal_server_error, "internal server error\n");
    };
    if (ctx.deferred) |deferred| {
        // The handler handed the work elsewhere: keep the connection, carry
        // over headers middleware set, and wait for Deferred.finish.
        deferred.res.deinit();
        deferred.res = ctx.res;
        ctx.res = Response.init(app.allocator);
        deferred.method = req.method;
        deferred.connection = conn;
        deferred.send_fn = sendDeferred;
        deferred.attached = true;
        conn.deferred = deferred;
        conn.responding = true;
        conn.touchTimer();
        return .responded;
    }

    ctx.res.prepare(req) catch |err| {
        logger_mod.err("http", "response_prepare_failed", "failed to prepare http response", .{
            .path = req.path,
            .error_name = @errorName(err),
        });
        ctx.res.setText(.internal_server_error, "internal server error\n");
    };

    if (ctx.res.file != null and (ctx.res.status == .ok or ctx.res.status == .partial_content)) {
        return streamFileResponse(conn, &ctx.res, req.method == .HEAD);
    }

    // Send asynchronously: uv_write lets the event loop drain the socket, so
    // responses larger than the socket send buffer (e.g. bundled JS/CSS) are
    // delivered in full instead of being truncated mid-body.
    const bytes = try ctx.res.renderFullResponse(conn.allocator);
    defer conn.allocator.free(bytes);
    conn.responding = true;
    try conn.send(bytes, onResponseWritten);
    return .responded;
}

fn streamFileResponse(conn: *Connection, response: *const Response, head_only: bool) !ServiceOutcome {
    const file_response = response.file orelse return error.MissingFileResponse;
    var io_backend = std.Io.Threaded.init(conn.allocator, .{});
    errdefer io_backend.deinit();
    const io = io_backend.io();
    const file = try std.Io.Dir.openFileAbsolute(io, file_response.path, .{});
    errdefer file.close(io);
    const stream = try conn.allocator.create(FileStream);
    errdefer conn.allocator.destroy(stream);
    stream.* = .{
        .allocator = conn.allocator,
        .io_backend = io_backend,
        .file = file,
        .path = try conn.allocator.dupe(u8, file_response.path),
        .offset = file_response.start,
        .remaining = file_response.length,
        .head_only = head_only,
    };
    conn.response_data = stream;

    const headers = try response.renderHeaders(conn.allocator);
    defer conn.allocator.free(headers);
    conn.responding = true;
    try conn.send(headers, onFileHeadersWritten);
    return .responded;
}

fn onFileHeadersWritten(tcp: uv_mod.Tcp, status: c_int) void {
    if (status < 0) return closeStreamingConnection(tcp);
    const conn = tcp.getData(Connection) orelse return;
    const stream: *FileStream = @ptrCast(@alignCast(conn.response_data orelse return));
    if (stream.head_only or stream.remaining == 0) return finishFileStream(tcp, conn, stream);
    sendNextFileChunk(tcp, conn, stream);
}

fn sendNextFileChunk(tcp: uv_mod.Tcp, conn: *Connection, stream: *FileStream) void {
    var chunk: [stream_chunk_size]u8 = undefined;
    const wanted = @min(stream.remaining, chunk.len);
    const read = stream.file.readPositionalAll(stream.io_backend.io(), chunk[0..@intCast(wanted)], stream.offset) catch return closeStreamingConnection(tcp);
    if (read == 0) return closeStreamingConnection(tcp);
    stream.offset += read;
    stream.remaining -= read;
    conn.send(chunk[0..read], onFileChunkWritten) catch return closeStreamingConnection(tcp);
}

fn onFileChunkWritten(tcp: uv_mod.Tcp, status: c_int) void {
    if (status < 0) return closeStreamingConnection(tcp);
    const conn = tcp.getData(Connection) orelse return;
    const stream: *FileStream = @ptrCast(@alignCast(conn.response_data orelse return));
    if (stream.remaining == 0) finishFileStream(tcp, conn, stream) else sendNextFileChunk(tcp, conn, stream);
}

fn finishFileStream(tcp: uv_mod.Tcp, conn: *Connection, stream: *FileStream) void {
    stream.file.close(stream.io_backend.io());
    stream.io_backend.deinit();
    conn.allocator.free(stream.path);
    conn.allocator.destroy(stream);
    conn.response_data = null;
    const state: *Listener = @ptrCast(@alignCast(conn.data orelse {
        conn.close();
        return;
    }));
    closeAndRemove(state, conn);
    _ = tcp;
}

fn closeStreamingConnection(tcp: uv_mod.Tcp) void {
    const conn = tcp.getData(Connection) orelse return;
    if (conn.response_data) |data| {
        const stream: *FileStream = @ptrCast(@alignCast(data));
        stream.file.close(stream.io_backend.io());
        stream.io_backend.deinit();
        conn.allocator.free(stream.path);
        conn.allocator.destroy(stream);
        conn.response_data = null;
    }
    const state: *Listener = @ptrCast(@alignCast(conn.data orelse {
        conn.close();
        return;
    }));
    closeAndRemove(state, conn);
}

fn sendDeferred(deferred: *deferred_mod.Deferred) void {
    const conn: *Connection = @ptrCast(@alignCast(deferred.connection orelse return));
    conn.deferred = null;
    deferred.connection = null;
    const req = request_mod.Request.init(deferred.method, "/", "/", "", &.{});
    deferred.res.prepare(req) catch deferred.res.setText(.internal_server_error, "internal server error\n");
    const bytes = deferred.res.renderFullResponse(conn.allocator) catch return abandonConnection(conn);
    defer conn.allocator.free(bytes);
    conn.send(bytes, onResponseWritten) catch abandonConnection(conn);
}

fn abandonConnection(conn: *Connection) void {
    const state: *Listener = @ptrCast(@alignCast(conn.data orelse {
        conn.close();
        return;
    }));
    closeAndRemove(state, conn);
}

/// A connection closing before its deferred response is ready drops the
/// response when it arrives.
fn detachDeferred(conn: *Connection) void {
    const raw = conn.deferred orelse return;
    const deferred: *deferred_mod.Deferred = @ptrCast(@alignCast(raw));
    deferred.detach();
    conn.deferred = null;
}

fn onResponseWritten(tcp: uv_mod.Tcp, status: c_int) void {
    _ = status;
    const conn = tcp.getData(Connection) orelse return;
    const state: *Listener = @ptrCast(@alignCast(conn.data orelse {
        conn.close();
        return;
    }));
    closeAndRemove(state, conn);
}

pub fn broadcastTimelineEvents(allocator: std.mem.Allocator, conns: *std.ArrayList(*Connection)) void {
    _ = allocator;
    _ = conns;
}

fn onConnection(server_tcp: *uv_mod.Tcp, status: c_int) void {
    if (status < 0) return;

    const server_sock = server_tcp.getData(http_transport_mod.ServerSocket).?;
    const state: *Listener = @ptrCast(@alignCast(server_sock.data orelse return));
    const conn = Connection.create(state.app.allocator, server_tcp.*) catch return;
    conn.data = state;
    conn.on_timeout = onIdleTimeout;
    state.conns.append(state.app.allocator, conn) catch {
        conn.close();
        return;
    };
    conn.tcp.readStart(onRead) catch {
        closeAndRemove(state, conn);
    };
}

fn onRead(tcp: *uv_mod.Tcp, nread: i64, buf: []const u8) void {
    const conn = tcp.getData(Connection).?;
    const state: *Listener = @ptrCast(@alignCast(conn.data orelse {
        conn.close();
        return;
    }));
    if (nread < 0) {
        closeAndRemove(state, conn);
        return;
    }
    if (nread == 0) return;

    const bytes = buf[0..@intCast(nread)];
    _ = conn.appendRead(bytes) catch |err| {
        rejectAndClose(state, conn, err);
        return;
    };
    const outcome = serviceBufferedClient(state.app, state.runtime_config, state.dispatcher, conn) catch {
        closeAndRemove(state, conn);
        return;
    };
    switch (outcome) {
        .incomplete => {}, // keep waiting for more request bytes
        .close_now => closeAndRemove(state, conn),
        .responded => {}, // onResponseWritten closes once the async write finishes
    }
}

fn onBroadcastTimer(timer: *uv_mod.Timer) void {
    const state = timer.getData(Listener).?;
    broadcastTimelineEvents(state.app.allocator, &state.conns);
}

fn onIdleTimeout(conn: *Connection) void {
    const state: *Listener = @ptrCast(@alignCast(conn.data orelse {
        conn.close();
        return;
    }));
    // A deferred response is still being produced; whoever deferred it bounds
    // the wait (functions enforce their own deadline), so keep the connection.
    if (conn.deferred != null) {
        conn.touchTimer();
        return;
    }
    logger_mod.debug("http", "connection_idle_timeout", "closing idle http connection", .{});
    closeAndRemove(state, conn);
}

fn closeAndRemove(state: *Listener, conn: *Connection) void {
    var i: usize = 0;
    while (i < state.conns.items.len) : (i += 1) {
        if (state.conns.items[i] == conn) {
            _ = state.conns.orderedRemove(i);
            break;
        }
    }
    detachDeferred(conn);
    conn.close();
}

fn rejectAndClose(state: *Listener, conn: *Connection, err: anyerror) void {
    const response = switch (err) {
        error.RequestTooLarge => "HTTP/1.1 413 Payload Too Large\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        error.UnsupportedTransferEncoding => "HTTP/1.1 501 Not Implemented\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        else => "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
    };
    conn.writeAll(response) catch {};
    closeAndRemove(state, conn);
}

fn expectsContinue(headers: []const u8) bool {
    var it = std.mem.tokenizeSequence(u8, headers, "\r\n");
    _ = it.next();
    while (it.next()) |line| {
        if (std.ascii.startsWithIgnoreCase(line, "Expect:")) {
            const value = std.mem.trim(u8, line["Expect:".len..], " \t");
            if (std.ascii.eqlIgnoreCase(value, "100-continue")) return true;
        }
    }
    return false;
}
