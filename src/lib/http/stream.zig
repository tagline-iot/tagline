//! Long-lived responses: Server-Sent Events and WebSocket.
//!
//! A handler that wants to keep the connection calls `ctx.openStream(handler)`
//! after setting the response status and headers (101 for a WebSocket
//! upgrade, 200 with `text/event-stream` for SSE). Once the handler returns,
//! the server writes those headers without a Content-Length and turns the
//! connection into a `Stream`:
//!
//! - `on_open` runs first, on the event-loop thread, with bytes the client
//!   sent after the request (a WebSocket client may send frames at once)
//!   delivered through `on_data` right after it;
//! - `on_data` receives every later read;
//! - `on_close` runs exactly once, after the connection's handles closed
//!   (or at once if the stream could not be opened),
//!   whoever closed it. The `Stream` is freed when it returns, so drop every
//!   reference to it there. `detach` cancels `on_close` for an owner that is
//!   going away first.
//!
//! Streams are not subject to the idle timeout; owners send their own
//! heartbeats. What the bytes mean is the owner's business: this module only
//! moves them.

const std = @import("std");

pub const Handler = struct {
    context: *anyopaque,
    on_open: *const fn (context: *anyopaque, stream: *Stream) void,
    on_data: ?*const fn (context: *anyopaque, stream: *Stream, bytes: []const u8) void = null,
    on_close: *const fn (context: *anyopaque, stream: *Stream) void,
};

pub const WriteError = error{ Closed, Backpressure, OutOfMemory, WriteFailed };

pub const Stream = struct {
    handler: ?Handler,
    /// Owner data; the server never reads it.
    user_data: ?*anyopaque = null,
    /// Bytes queued and not yet written above which `write` fails with
    /// `Backpressure`. Owners usually close a stream that falls this far
    /// behind.
    max_queued_bytes: usize = 1024 * 1024,
    /// Set once the stream was asked to close or the peer went away.
    closed: bool = false,
    /// The server side; set by the transport.
    connection: *anyopaque,
    write_fn: *const fn (connection: *anyopaque, bytes: []const u8) WriteError!void,
    close_fn: *const fn (connection: *anyopaque) void,
    queued_fn: *const fn (connection: *anyopaque) usize,

    /// Queue bytes for the client. The bytes are copied.
    pub fn write(self: *Stream, bytes: []const u8) WriteError!void {
        if (self.closed) return error.Closed;
        if (bytes.len > self.max_queued_bytes -| self.queuedBytes()) return error.Backpressure;
        return self.write_fn(self.connection, bytes);
    }

    /// Close after queued bytes are written. `on_close` runs later, from
    /// the event loop, never from inside this call.
    pub fn close(self: *Stream) void {
        if (self.closed) return;
        self.closed = true;
        self.close_fn(self.connection);
    }

    pub fn queuedBytes(self: *const Stream) usize {
        return self.queued_fn(self.connection);
    }

    /// Stop calling the handler. For an owner released before its streams.
    pub fn detach(self: *Stream) void {
        self.handler = null;
    }
};

// --- Server-Sent Events ---------------------------------------------------------

/// Append one SSE event. `data` may span lines; each becomes a `data:` line.
/// `id` and `event` must not contain line breaks.
pub fn appendSseEvent(out: *std.ArrayList(u8), allocator: std.mem.Allocator, id: ?[]const u8, event: ?[]const u8, data: []const u8) !void {
    if (id) |value| try out.print(allocator, "id: {s}\n", .{value});
    if (event) |value| try out.print(allocator, "event: {s}\n", .{value});
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        try out.appendSlice(allocator, "data: ");
        try out.appendSlice(allocator, std.mem.trimEnd(u8, line, "\r"));
        try out.append(allocator, '\n');
    }
    try out.append(allocator, '\n');
}

// --- WebSocket (RFC 6455) -------------------------------------------------------

pub const websocket_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// `Sec-WebSocket-Accept` for a client's `Sec-WebSocket-Key`.
pub fn websocketAccept(key: []const u8) [28]u8 {
    var hasher = std.crypto.hash.Sha1.init(.{});
    hasher.update(std.mem.trim(u8, key, " \t"));
    hasher.update(websocket_guid);
    var digest: [20]u8 = undefined;
    hasher.final(&digest);
    var out: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&out, &digest);
    return out;
}

/// Whether a header value is a comma-separated list holding `token`.
pub fn headerHasToken(value: ?[]const u8, token: []const u8) bool {
    var parts = std.mem.splitScalar(u8, value orelse return false, ',');
    while (parts.next()) |part| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, part, " \t"), token)) return true;
    }
    return false;
}

pub const Opcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
    _,

    pub fn isControl(self: Opcode) bool {
        return @backingInt(self) >= 8;
    }
};

/// Append an unmasked server frame.
pub fn appendFrame(out: *std.ArrayList(u8), allocator: std.mem.Allocator, opcode: Opcode, payload: []const u8) !void {
    try out.append(allocator, 0x80 | @as(u8, @backingInt(opcode)));
    if (payload.len < 126) {
        try out.append(allocator, @intCast(payload.len));
    } else if (payload.len <= 0xffff) {
        try out.append(allocator, 126);
        var length: [2]u8 = undefined;
        std.mem.writeInt(u16, &length, @intCast(payload.len), .big);
        try out.appendSlice(allocator, &length);
    } else {
        try out.append(allocator, 127);
        var length: [8]u8 = undefined;
        std.mem.writeInt(u64, &length, payload.len, .big);
        try out.appendSlice(allocator, &length);
    }
    try out.appendSlice(allocator, payload);
}

pub const Frame = struct {
    fin: bool,
    opcode: Opcode,
    /// Unmasked in place; borrowed from the reader's buffer until the next
    /// `next` call.
    payload: []const u8,
};

pub const FrameError = error{ ProtocolError, MessageTooLarge, OutOfMemory };

/// Reassembles client frames from arbitrary read chunks. Client frames must
/// be masked; control frames must be final and at most 125 bytes.
pub const FrameReader = struct {
    buffer: std.ArrayList(u8) = .empty,
    consumed: usize = 0,
    max_frame_bytes: usize,

    pub fn init(max_frame_bytes: usize) FrameReader {
        return .{ .max_frame_bytes = max_frame_bytes };
    }

    pub fn deinit(self: *FrameReader, allocator: std.mem.Allocator) void {
        self.buffer.deinit(allocator);
    }

    pub fn feed(self: *FrameReader, allocator: std.mem.Allocator, bytes: []const u8) FrameError!void {
        if (self.consumed > 0) {
            const rest = self.buffer.items.len - self.consumed;
            std.mem.copyForwards(u8, self.buffer.items[0..rest], self.buffer.items[self.consumed..]);
            self.buffer.items.len = rest;
            self.consumed = 0;
        }
        // One frame at most, plus one read's worth of following frames.
        if (self.buffer.items.len + bytes.len > self.max_frame_bytes + 14 + 64 * 1024) return error.MessageTooLarge;
        try self.buffer.appendSlice(allocator, bytes);
    }

    /// The next complete frame, or null until more bytes arrive.
    pub fn next(self: *FrameReader) FrameError!?Frame {
        const data = self.buffer.items[self.consumed..];
        if (data.len < 2) return null;
        const fin = data[0] & 0x80 != 0;
        if (data[0] & 0x70 != 0) return error.ProtocolError; // no extensions
        const opcode: Opcode = @fromBackingInt(@intCast(@as(u4, @truncate(data[0]))));
        if (data[1] & 0x80 == 0) return error.ProtocolError; // clients mask
        var length: u64 = data[1] & 0x7f;
        var offset: usize = 2;
        if (length == 126) {
            if (data.len < 4) return null;
            length = std.mem.readInt(u16, data[2..4], .big);
            offset = 4;
        } else if (length == 127) {
            if (data.len < 10) return null;
            length = std.mem.readInt(u64, data[2..10], .big);
            offset = 10;
        }
        if (opcode.isControl() and (!fin or length > 125)) return error.ProtocolError;
        if (length > self.max_frame_bytes) return error.MessageTooLarge;
        const size: usize = @intCast(length);
        if (data.len < offset + 4 + size) return null;
        const mask = data[offset..][0..4].*;
        const payload = data[offset + 4 ..][0..size];
        for (payload, 0..) |*byte, index| byte.* ^= mask[index % 4];
        self.consumed += offset + 4 + size;
        return .{ .fin = fin, .opcode = opcode, .payload = payload };
    }
};

test "SSE events split data lines and carry ids" {
    const allocator = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try appendSseEvent(&out, allocator, "42", "point", "{\"a\":1}\nsecond\r");
    try appendSseEvent(&out, allocator, null, null, "");
    try std.testing.expectEqualStrings("id: 42\nevent: point\ndata: {\"a\":1}\ndata: second\n\ndata: \n\n", out.items);
}

test "WebSocket accept key matches RFC 6455" {
    const accept = websocketAccept("dGhlIHNhbXBsZSBub25jZQ==");
    try std.testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &accept);
    try std.testing.expect(headerHasToken("keep-alive, Upgrade", "upgrade"));
    try std.testing.expect(!headerHasToken("keep-alive", "upgrade"));
    try std.testing.expect(!headerHasToken(null, "upgrade"));
}

test "WebSocket frames encode and decode across chunk boundaries" {
    const allocator = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try appendFrame(&out, allocator, .text, "hi");
    try std.testing.expectEqualSlices(u8, &.{ 0x81, 2, 'h', 'i' }, out.items);
    out.clearRetainingCapacity();
    const long: [300]u8 = @splat('x');
    try appendFrame(&out, allocator, .binary, &long);
    try std.testing.expectEqualSlices(u8, &.{ 0x82, 126, 1, 44 }, out.items[0..4]);

    // A masked client frame "Hello" (RFC 6455 section 5.7), then a ping.
    const hello = [_]u8{ 0x81, 0x85, 0x37, 0xfa, 0x21, 0x3d, 0x7f, 0x9f, 0x4d, 0x51, 0x58 };
    const ping = [_]u8{ 0x89, 0x80, 1, 2, 3, 4 };
    var reader = FrameReader.init(1024);
    defer reader.deinit(allocator);
    try reader.feed(allocator, hello[0..3]);
    try std.testing.expect((try reader.next()) == null);
    try reader.feed(allocator, hello[3..]);
    try reader.feed(allocator, &ping);
    const first = (try reader.next()).?;
    try std.testing.expect(first.fin and first.opcode == .text);
    try std.testing.expectEqualStrings("Hello", first.payload);
    const second = (try reader.next()).?;
    try std.testing.expect(second.opcode == .ping and second.payload.len == 0);
    try std.testing.expect((try reader.next()) == null);

    // Unmasked client frames and oversized messages are rejected.
    var strict = FrameReader.init(4);
    defer strict.deinit(allocator);
    try strict.feed(allocator, &.{ 0x81, 0x02, 'h', 'i' });
    try std.testing.expectError(error.ProtocolError, strict.next());
    var small = FrameReader.init(4);
    defer small.deinit(allocator);
    try small.feed(allocator, &hello);
    try std.testing.expectError(error.MessageTooLarge, small.next());
}
