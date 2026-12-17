//! Minimal OTLP/HTTP JSON client: one `POST` per batch on a fresh loopback
//! TCP connection with `Connection: close`. Only the status line of the
//! response is read. Deadlines are applied by the caller (`Exporter`), which
//! cancels the request; a canceled send closes its connection.
//!
//! Port of lib/observability/export/otlp_http.ml.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const c = @import("uv_c");
const core = @import("../../async/async_core.zig");
const Result = @import("../../result.zig").Result;
const config = @import("otlp_config.zig");
const otlp_json = @import("otlp_json.zig");

pub const Error = union(enum) {
    /// The connection could not be opened.
    unreachable_,
    /// I/O failed or the peer closed before a status line.
    connection_lost,
    /// The status line is not HTTP/1.x.
    bad_response,
    /// A non-2xx status, such as 429 or 503.
    status: u16,

    /// `error_to_string`; contains no header value.
    pub fn format(self: Error, w: *Writer) Writer.Error!void {
        switch (self) {
            .unreachable_ => try w.writeAll("collector unreachable"),
            .connection_lost => try w.writeAll("connection lost"),
            .bad_response => try w.writeAll("malformed HTTP response"),
            .status => |code| try w.print("HTTP status {d}", .{code}),
        }
    }

    pub fn eql(a: Error, b: Error) bool {
        return std.meta.eql(a, b);
    }
};

/// The complete HTTP/1.1 request for a JSON body.
pub fn writeRequest(w: *Writer, endpoint: config.Endpoint, headers: []const config.Header, signal: otlp_json.Signal, body: []const u8) Writer.Error!void {
    try w.print("POST {s}{s} HTTP/1.1\r\nHost: ", .{ endpoint.base_path, signal.path() });
    try endpoint.writeAuthority(w);
    try w.print("\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n", .{body.len});
    for (headers) |h| try w.print("{s}: {s}\r\n", .{ h.name, h.value });
    try w.writeAll("\r\n");
    try w.writeAll(body);
}

/// `request`; caller frees.
pub fn request(gpa: Allocator, endpoint: config.Endpoint, headers: []const config.Header, signal: otlp_json.Signal, body: []const u8) Allocator.Error![]u8 {
    var out: Writer.Allocating = try .initCapacity(gpa, body.len + 256);
    defer out.deinit();
    writeRequest(&out.writer, endpoint, headers, signal, body) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// The status line (without its line ending): 2xx is success.
pub fn parseStatus(line: []const u8) Result(void, Error) {
    var parts = std.mem.splitScalar(u8, line, ' ');
    const version = parts.next().?;
    if (!std.mem.eql(u8, version, "HTTP/1.1") and !std.mem.eql(u8, version, "HTTP/1.0")) return .{ .err = .bad_response };
    const code_text = parts.next() orelse return .{ .err = .bad_response };
    if (code_text.len != 3) return .{ .err = .bad_response };
    // `int_of_string_opt` of three characters: only decimal digits can give
    // a value in 100..599 ("0x1", "+20", "1_0" all fall below 100).
    var code: u16 = 0;
    for (code_text) |ch| {
        if (ch < '0' or ch > '9') return .{ .err = .bad_response };
        code = code * 10 + (ch - '0');
    }
    if (code >= 200 and code < 300) return .ok;
    if (code >= 100 and code < 600) return .{ .err = .{ .status = code } };
    return .{ .err = .bad_response };
}

/// `Eio.Buf_read ~max_size:4096`: a status line longer than this is lost.
pub const max_response_line = 4096;

/// One request in flight: owned by its caller until `on_done` runs (or the
/// caller fires `cancel`, after which `on_done` never runs).
pub const Send = struct {
    on_done: *const fn (*Send, Result(void, Error)) void,
    /// Fire to abandon the request; the connection then closes on its own.
    cancel: *core.Cancel,
    hook: core.Cancel.Hook = .{ .fire = onCancel },
    conn: ?*Conn = null,

    fn onCancel(hook: *core.Cancel.Hook) void {
        const self: *Send = @fieldParentPtr("hook", hook);
        if (self.conn) |conn| {
            conn.send = null;
            self.conn = null;
            conn.close();
        }
    }
};

const Conn = struct {
    gpa: Allocator,
    send: ?*Send,
    tcp: c.uv_tcp_t = undefined,
    connect_req: c.uv_connect_t = undefined,
    write_req: c.uv_write_t = undefined,
    message: []u8,
    line: [max_response_line]u8 = undefined,
    line_len: usize = 0,
    read_buf: [1024]u8 = undefined,
    closing: bool = false,
    /// The connect could not start: `unreachable_` once the handle closed.
    failed: bool = false,

    fn finish(self: *Conn, outcome: Result(void, Error)) void {
        const send = self.send orelse return;
        self.send = null;
        send.conn = null;
        send.cancel.unregister(&send.hook);
        self.close();
        send.on_done(send, outcome);
    }

    fn close(self: *Conn) void {
        if (self.closing) return;
        self.closing = true;
        c.uv_close(@ptrCast(&self.tcp), onClose);
    }

    fn onClose(raw: [*c]c.uv_handle_t) callconv(.c) void {
        const self: *Conn = @ptrCast(@alignCast(raw.*.data));
        const send = self.send;
        self.gpa.free(self.message);
        self.gpa.destroy(self);
        if (send) |s| {
            s.conn = null;
            s.cancel.unregister(&s.hook);
            s.on_done(s, .{ .err = .unreachable_ });
        }
    }

    fn onConnect(req: [*c]c.uv_connect_t, status: c_int) callconv(.c) void {
        const self: *Conn = @ptrCast(@alignCast(req.*.data));
        if (self.send == null) return;
        if (status != 0) return self.finish(.{ .err = .unreachable_ });
        const buf = c.uv_buf_init(self.message.ptr, @intCast(self.message.len));
        self.write_req.data = self;
        if (c.uv_write(&self.write_req, @ptrCast(&self.tcp), &buf, 1, onWrite) != 0) return self.finish(.{ .err = .connection_lost });
        if (c.uv_read_start(@ptrCast(&self.tcp), onAlloc, onRead) != 0) return self.finish(.{ .err = .connection_lost });
    }

    fn onWrite(req: [*c]c.uv_write_t, status: c_int) callconv(.c) void {
        const self: *Conn = @ptrCast(@alignCast(req.*.data));
        if (status != 0) self.finish(.{ .err = .connection_lost });
    }

    fn onAlloc(raw: [*c]c.uv_handle_t, _: usize, buf: [*c]c.uv_buf_t) callconv(.c) void {
        const self: *Conn = @ptrCast(@alignCast(raw.*.data));
        buf.* = c.uv_buf_init(&self.read_buf, self.read_buf.len);
    }

    fn onRead(raw: [*c]c.uv_stream_t, nread: isize, buf: [*c]const c.uv_buf_t) callconv(.c) void {
        const self: *Conn = @ptrCast(@alignCast(raw.*.data));
        if (self.send == null) return;
        if (nread == c.UV_EOF) {
            // `Buf_read.line` returns the unterminated rest at end of input.
            if (self.line_len == 0) return self.finish(.{ .err = .connection_lost });
            return self.finish(parseStatus(self.line[0..self.line_len]));
        }
        if (nread < 0) return self.finish(.{ .err = .connection_lost });
        for (buf.*.base[0..@intCast(nread)]) |ch| {
            if (ch == '\n') {
                var line = self.line[0..self.line_len];
                if (std.mem.endsWith(u8, line, "\r")) line = line[0 .. line.len - 1];
                return self.finish(parseStatus(line));
            }
            if (self.line_len == self.line.len) return self.finish(.{ .err = .connection_lost });
            self.line[self.line_len] = ch;
            self.line_len += 1;
        }
    }
};

/// `send ~net endpoint ~headers signal body` on `loop`: posts one batch and
/// calls `send.on_done` once (never inline). Fails with `error.Canceled`
/// when `send.cancel` is already canceled, and `OutOfMemory` or `Uv` without
/// starting.
pub fn start(gpa: Allocator, loop: *c.uv_loop_t, endpoint: config.Endpoint, headers: []const config.Header, signal: otlp_json.Signal, body: []const u8, send: *Send) error{ OutOfMemory, Canceled, Uv }!void {
    const message = try request(gpa, endpoint, headers, signal, body);
    errdefer gpa.free(message);
    const conn = try gpa.create(Conn);
    errdefer gpa.destroy(conn);
    try send.cancel.register(&send.hook);
    conn.* = .{ .gpa = gpa, .send = send, .message = message };
    send.conn = conn;
    if (c.uv_tcp_init(loop, &conn.tcp) != 0) {
        send.cancel.unregister(&send.hook);
        send.conn = null;
        gpa.free(message);
        gpa.destroy(conn);
        return error.Uv;
    }
    conn.tcp.data = conn;
    conn.connect_req.data = conn;
    var storage: c.struct_sockaddr_storage = std.mem.zeroes(c.struct_sockaddr_storage);
    switch (endpoint.host) {
        .v4 => |a| {
            const sin: *c.struct_sockaddr_in = @ptrCast(&storage);
            sin.sin_family = c.AF_INET;
            sin.sin_port = std.mem.nativeToBig(u16, endpoint.port);
            @memcpy(std.mem.asBytes(&sin.sin_addr), &a);
        },
        .v6 => |a| {
            const sin6: *c.struct_sockaddr_in6 = @ptrCast(&storage);
            sin6.sin6_family = c.AF_INET6;
            sin6.sin6_port = std.mem.nativeToBig(u16, endpoint.port);
            @memcpy(std.mem.asBytes(&sin6.sin6_addr), &a);
        },
    }
    if (c.uv_tcp_connect(&conn.connect_req, &conn.tcp, @ptrCast(&storage), Conn.onConnect) != 0) {
        // Reported from the close callback, so never inside `start`.
        conn.failed = true;
        conn.close();
    }
}

// PORT STATUS
// source: lib/observability/export/otlp_http.ml (+ .mli)
// status: complete
// divergences: `send ~net` → `start` on a libuv loop with a completion
//   callback and a `core.Cancel` (the Eio cancellation of a deadline);
//   `error_to_string` → `Error.format`; `Unreachable` → `.unreachable_`;
//   `request` allocates (and has a Writer variant).
