const std = @import("std");

const app_mod = @import("../../app.zig");
const http_transport_mod = @import("transport.zig");
const logger_mod = @import("../logger.zig");
const uv_mod = @import("uv");
const context_mod = @import("context.zig");
const pipeline_mod = @import("pipeline.zig");
const request_mod = @import("request.zig");
const response_mod = @import("response.zig");
const services_mod = @import("services.zig");
const deferred_mod = @import("deferred.zig");
const stream_mod = @import("stream.zig");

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
    var ip_buffer: [64]u8 = undefined;
    ctx.client_ip = clientIp(conn, req, runtime_config.trusted_reverse_proxy, &ip_buffer);

    dispatcher.handle(&ctx) catch |err| {
        logger_mod.err("http", "dispatcher_failed", "http dispatcher failed", .{
            .path = req.path,
            .error_name = @errorName(err),
        });
        ctx.res.setText(.internal_server_error, "internal server error\n");
    };
    if (ctx.stream_handler) |handler| {
        const request_len = conn.requestBytes().?.len;
        return openStream(conn, &ctx.res, handler, request_len);
    }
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

/// Turn the connection into a `stream.Stream`: write the headers, then hand
/// it to the owner. Bytes the client sent after the request go to `on_data`.
fn openStream(conn: *Connection, response: *const Response, handler: stream_mod.Handler, request_len: usize) !ServiceOutcome {
    const headers = try response.renderStreamHeaders(conn.allocator);
    defer conn.allocator.free(headers);
    const stream = try conn.allocator.create(stream_mod.Stream);
    errdefer conn.allocator.destroy(stream);
    stream.* = .{
        .handler = handler,
        .connection = conn,
        .write_fn = streamWrite,
        .close_fn = streamClose,
        .queued_fn = streamQueued,
    };
    conn.send(headers, onStreamWritten) catch |err| {
        // on_close runs exactly once, even for a stream that never opened.
        handler.on_close(handler.context, stream);
        return err;
    };
    // From here the connection owns the stream and frees it in on_destroy.
    conn.mode = .stream;
    conn.response_data = stream;
    conn.on_destroy = onStreamDestroyed;
    conn.responding = true;

    const leftover = conn.buf.items[request_len..conn.used];
    var early: ?[]u8 = null;
    if (leftover.len != 0) early = conn.allocator.dupe(u8, leftover) catch null;
    defer if (early) |bytes| conn.allocator.free(bytes);
    conn.buf.clearAndFree(conn.allocator);
    conn.resetRequestBuffer();

    handler.on_open(handler.context, stream);
    if (early) |bytes| deliverStreamData(stream, bytes);
    return .responded;
}

fn deliverStreamData(stream: *stream_mod.Stream, bytes: []const u8) void {
    if (stream.closed) return;
    const handler = stream.handler orelse return;
    if (handler.on_data) |on_data| on_data(handler.context, stream, bytes);
}

fn streamWrite(raw: *anyopaque, bytes: []const u8) stream_mod.WriteError!void {
    const conn: *Connection = @ptrCast(@alignCast(raw));
    if (conn.closed) return error.Closed;
    conn.send(bytes, onStreamWritten) catch |err| return switch (err) {
        error.Backpressure => error.Backpressure,
        else => error.WriteFailed,
    };
}

fn streamClose(raw: *anyopaque) void {
    const conn: *Connection = @ptrCast(@alignCast(raw));
    // Already closing, possibly by a listener that has since gone away.
    if (conn.closed) return;
    abandonConnection(conn);
}

fn streamQueued(raw: *anyopaque) usize {
    const conn: *Connection = @ptrCast(@alignCast(raw));
    return conn.queued_write_bytes;
}

fn onStreamWritten(tcp: uv_mod.Tcp, result: uv_mod.Error!void) void {
    result catch {
        const conn = tcp.getData(Connection) orelse return;
        if (conn.response_data) |raw| {
            const stream: *stream_mod.Stream = @ptrCast(@alignCast(raw));
            stream.closed = true;
        }
        abandonConnection(conn);
    };
}

fn onStreamDestroyed(conn: *Connection) void {
    const stream: *stream_mod.Stream = @ptrCast(@alignCast(conn.response_data orelse return));
    conn.response_data = null;
    stream.closed = true;
    if (stream.handler) |handler| handler.on_close(handler.context, stream);
    conn.allocator.destroy(stream);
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

fn onFileHeadersWritten(tcp: uv_mod.Tcp, result: uv_mod.Error!void) void {
    result catch return closeStreamingConnection(tcp);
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

fn onFileChunkWritten(tcp: uv_mod.Tcp, result: uv_mod.Error!void) void {
    result catch return closeStreamingConnection(tcp);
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

fn onResponseWritten(tcp: uv_mod.Tcp, _: uv_mod.Error!void) void {
    // Written or not, the response is the last thing the connection does.
    const conn = tcp.getData(Connection) orelse return;
    const state: *Listener = @ptrCast(@alignCast(conn.data orelse {
        conn.close();
        return;
    }));
    closeAndRemove(state, conn);
}

fn onConnection(server_tcp: uv_mod.Tcp) void {
    const server_sock = server_tcp.getData(http_transport_mod.ServerSocket).?;
    const state: *Listener = @ptrCast(@alignCast(server_sock.data orelse return));
    const conn = Connection.create(state.app.allocator, server_tcp) catch return;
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

fn onRead(tcp: uv_mod.Tcp, result: uv_mod.ReadResult) void {
    const conn = tcp.getData(Connection).?;
    const state: *Listener = @ptrCast(@alignCast(conn.data orelse {
        conn.close();
        return;
    }));
    const bytes = switch (result) {
        .data => |bytes| bytes,
        .end, .failed => return closeAndRemove(state, conn),
    };
    if (conn.mode == .stream) {
        if (conn.response_data) |raw| deliverStreamData(@ptrCast(@alignCast(raw)), bytes);
        return;
    }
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

fn onIdleTimeout(conn: *Connection) void {
    const state: *Listener = @ptrCast(@alignCast(conn.data orelse {
        conn.close();
        return;
    }));
    // A deferred response is still being produced; whoever deferred it bounds
    // the wait (functions enforce their own deadline), so keep the connection.
    // Streams send their own heartbeats and live until either side closes.
    if (conn.deferred != null or conn.mode == .stream) {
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
    // The connection closes either way: a status that cannot be queued
    // (a full write queue, a peer already gone) only goes unsent.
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

/// The peer address, or behind a trusted reverse proxy the hop it appended
/// last to `X-Forwarded-For` (earlier hops are client-supplied).
fn clientIp(conn: *Connection, req: request_mod.Request, trusted_proxy: bool, buffer: []u8) ?[]const u8 {
    if (trusted_proxy) {
        if (req.header("X-Forwarded-For")) |value| {
            const last = std.mem.findScalarLast(u8, value, ',');
            const hop = std.mem.trim(u8, if (last) |index| value[index + 1 ..] else value, " \t");
            if (hop.len != 0) return hop;
        }
    }
    return conn.tcp.peerIp(buffer) catch null;
}
