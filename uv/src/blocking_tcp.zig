//! A TCP client for a thread that waits for each call, such as a worker
//! that pulls messages. It runs its own private libuv loop: each call
//! starts the operation, then turns the loop on the calling thread until
//! the operation finishes or its timeout fires. Never use it on a thread
//! that runs another loop's callbacks.
//!
//! Writes go through libuv's plain `write`: call `os.process.ignoreBrokenPipe` at
//! startup, or a peer that closes the connection ends the process.
//!
//! Bytes that arrive beyond the buffer a `receive` gives wait for the next
//! one.

const std = @import("std");
const uv = @import("root.zig");

const Allocator = std.mem.Allocator;

/// A TCP connection and its private loop; see the module notes.
pub const BlockingTcp = struct {
    allocator: Allocator,
    loop_storage: uv.Loop.Storage = undefined,
    loop: uv.Loop = undefined,
    timer_storage: uv.Timer.Storage = undefined,
    timer: uv.Timer = undefined,
    /// Null once the connection failed or was closed.
    tcp: ?uv.Tcp = null,
    /// Bytes read beyond the last `receive`'s buffer.
    pending: std.ArrayList(u8) = .empty,

    // The operation in progress.
    finished: bool = false,
    expired: bool = false,
    /// How the connect or write ended.
    outcome: uv.Error!void = {},
    /// The byte count a read put in `read_buffer`; null at the end of the
    /// stream or on a failure.
    read_count: ?usize = null,
    read_buffer: []u8 = &.{},

    /// What the calls fail with. A send or receive that fails closes the
    /// connection: later calls fail with `ConnectionClosed`.
    pub const Error = error{
        UnknownHostName,
        ConnectionRefused,
        ConnectTimeout,
        ConnectionClosed,
        SocketFailed,
        OutOfMemory,
    };

    /// Resolves `host` and connects to the first address that answers
    /// within `timeout_ms`. Release it with `close`.
    pub fn connect(allocator: Allocator, host: [:0]const u8, port: u16, timeout_ms: u64) Error!*BlockingTcp {
        const self = try allocator.create(BlockingTcp);
        self.* = .{ .allocator = allocator };
        self.loop = uv.Loop.init(&self.loop_storage) catch {
            allocator.destroy(self);
            return error.SocketFailed;
        };
        self.timer = uv.Timer.init(&self.timer_storage, self.loop) catch {
            // Nothing was opened on the loop yet, so it closes.
            self.loop.close() catch unreachable;
            allocator.destroy(self);
            return error.SocketFailed;
        };
        errdefer self.close();

        var addresses: [16]uv.Address = undefined;
        const list = uv.resolveTcp(self.loop, host, port, &addresses) catch return error.UnknownHostName;
        var failure: Error = error.ConnectionRefused;
        for (list) |address| {
            if (self.attempt(address, timeout_ms)) |_| return self else |err| failure = err;
        }
        return failure;
    }

    /// Closes the connection and frees the client.
    pub fn close(self: *BlockingTcp) void {
        self.closeStream();
        self.timer.close();
        self.drain();
        self.pending.deinit(self.allocator);
        self.loop.close() catch @panic("BlockingTcp: a handle is still open on its loop");
        self.allocator.destroy(self);
    }

    /// Sends all of `bytes`. A send that does not reach the kernel within
    /// `timeout_ms`, or fails, closes the connection: `ConnectionClosed`.
    pub fn send(self: *BlockingTcp, bytes: []const u8, timeout_ms: u64) Error!void {
        const tcp = self.tcp orelse return error.ConnectionClosed;
        if (bytes.len == 0) return;
        self.begin();
        tcp.sendCopy(bytes, self, onSent) catch {
            self.closeStream();
            return error.ConnectionClosed;
        };
        try self.wait(timeout_ms);
        if (!self.finished) {
            self.closeStream();
            return error.ConnectionClosed;
        }
        self.outcome catch {
            self.closeStream();
            return error.ConnectionClosed;
        };
    }

    /// Reads what arrives within `timeout_ms` into `buffer`: the byte
    /// count, or null when nothing came. The end of the stream or a failure
    /// closes the connection: `ConnectionClosed`.
    pub fn receive(self: *BlockingTcp, buffer: []u8, timeout_ms: u64) Error!?usize {
        std.debug.assert(buffer.len > 0);
        if (self.pending.items.len > 0) return self.takePending(buffer);
        const tcp = self.tcp orelse return error.ConnectionClosed;
        self.begin();
        self.read_buffer = buffer;
        tcp.readStart(self, onRead) catch {
            self.closeStream();
            return error.ConnectionClosed;
        };
        self.wait(timeout_ms) catch |err| {
            tcp.readStop();
            return err;
        };
        tcp.readStop();
        if (!self.finished) return null;
        return self.read_count orelse {
            self.closeStream();
            return error.ConnectionClosed;
        };
    }

    /// Moves what fits of `pending` into `buffer`.
    fn takePending(self: *BlockingTcp, buffer: []u8) usize {
        const n = @min(buffer.len, self.pending.items.len);
        @memcpy(buffer[0..n], self.pending.items[0..n]);
        self.pending.replaceRangeAssumeCapacity(0, n, &.{});
        return n;
    }

    fn attempt(self: *BlockingTcp, address: uv.Address, timeout_ms: u64) Error!void {
        const tcp = uv.Tcp.open(self.loop) catch return error.SocketFailed;
        self.tcp = tcp;
        errdefer self.closeStream();
        self.begin();
        tcp.connect(address, self, onConnected) catch return error.SocketFailed;
        try self.wait(timeout_ms);
        if (!self.finished) return error.ConnectTimeout;
        self.outcome catch |err| return switch (err) {
            error.ConnectionRefused => error.ConnectionRefused,
            error.TimedOut => error.ConnectTimeout,
            else => error.SocketFailed,
        };
    }

    fn begin(self: *BlockingTcp) void {
        self.finished = false;
        self.expired = false;
        self.outcome = {};
    }

    /// Turns the loop until the operation finishes or `timeout_ms` passes.
    fn wait(self: *BlockingTcp, timeout_ms: u64) Error!void {
        self.timer.start(timeout_ms, 0, self, onExpired);
        defer self.timer.stop();
        while (!self.finished and !self.expired) self.loop.run(.once);
    }

    /// Closes the connection; a pending connect or write ends with a
    /// failure.
    fn closeStream(self: *BlockingTcp) void {
        const tcp = self.tcp orelse return;
        self.tcp = null;
        tcp.close();
        self.drain();
    }

    /// Turns the loop until closing handles and cancelled requests are done.
    fn drain(self: *BlockingTcp) void {
        while (self.loop.alive()) self.loop.run(.once);
    }

    fn onExpired(self: *BlockingTcp, _: uv.Timer) void {
        self.expired = true;
    }

    fn onConnected(self: *BlockingTcp, _: uv.Tcp, result: uv.Error!void) void {
        self.finished = true;
        self.outcome = result;
    }

    fn onSent(self: *BlockingTcp, _: uv.Tcp, _: usize, result: uv.Error!void) void {
        self.finished = true;
        self.outcome = result;
    }

    fn onRead(self: *BlockingTcp, tcp: uv.Tcp, result: uv.ReadResult) void {
        self.finished = true;
        tcp.readStop();
        self.read_count = switch (result) {
            .data => |bytes| self.keep(bytes),
            .end, .failed => null,
        };
    }

    /// Copies what fits of `bytes` into `read_buffer` and keeps the rest;
    /// null when the rest cannot be kept.
    fn keep(self: *BlockingTcp, bytes: []const u8) ?usize {
        const n = @min(bytes.len, self.read_buffer.len);
        @memcpy(self.read_buffer[0..n], bytes[0..n]);
        self.pending.appendSlice(self.allocator, bytes[n..]) catch return null;
        return n;
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;
const net = std.Io.net;

fn listenLoopback() !net.Server {
    const address = try net.IpAddress.parse("127.0.0.1", 0);
    return address.listen(testing.io, .{ .reuse_address = true });
}

test "connect, send and receive against a local server" {
    @import("os").process.ignoreBrokenPipe();
    var server = try listenLoopback();
    defer server.deinit(testing.io);
    const tcp = try BlockingTcp.connect(testing.allocator, "127.0.0.1", server.socket.address.getPort(), 1_000);
    defer tcp.close();
    const peer = try server.accept(testing.io);
    defer peer.close(testing.io);

    try tcp.send("ping", 1_000);
    var peer_read_buffer: [16]u8 = undefined;
    var peer_reader = peer.reader(testing.io, &peer_read_buffer);
    var got: [4]u8 = undefined;
    try peer_reader.interface.readSliceAll(&got);
    try testing.expectEqualStrings("ping", &got);

    var peer_write_buffer: [16]u8 = undefined;
    var peer_writer = peer.writer(testing.io, &peer_write_buffer);
    try peer_writer.interface.writeAll("pong");
    try peer_writer.interface.flush();
    var buffer: [16]u8 = undefined;
    const n = (try tcp.receive(&buffer, 1_000)).?;
    try testing.expectEqualStrings("pong", buffer[0..n]);
}

test "receive returns null when nothing arrives in time" {
    var server = try listenLoopback();
    defer server.deinit(testing.io);
    const tcp = try BlockingTcp.connect(testing.allocator, "localhost", server.socket.address.getPort(), 1_000);
    defer tcp.close();
    const peer = try server.accept(testing.io);
    defer peer.close(testing.io);

    var buffer: [16]u8 = undefined;
    try testing.expectEqual(@as(?usize, null), try tcp.receive(&buffer, 20));
}

test "the end of the stream closes the connection" {
    @import("os").process.ignoreBrokenPipe();
    var server = try listenLoopback();
    defer server.deinit(testing.io);
    const tcp = try BlockingTcp.connect(testing.allocator, "127.0.0.1", server.socket.address.getPort(), 1_000);
    defer tcp.close();
    const peer = try server.accept(testing.io);
    peer.close(testing.io);

    var buffer: [16]u8 = undefined;
    try testing.expectError(error.ConnectionClosed, tcp.receive(&buffer, 1_000));
    try testing.expectError(error.ConnectionClosed, tcp.send("late", 1_000));
}

test "a closed port refuses the connection" {
    var server = try listenLoopback();
    const port = server.socket.address.getPort();
    server.deinit(testing.io);
    try testing.expectError(error.ConnectionRefused, BlockingTcp.connect(testing.allocator, "127.0.0.1", port, 1_000));
}

test "bytes beyond the receive buffer wait for the next receive" {
    @import("os").process.ignoreBrokenPipe();
    var server = try listenLoopback();
    defer server.deinit(testing.io);
    const tcp = try BlockingTcp.connect(testing.allocator, "127.0.0.1", server.socket.address.getPort(), 1_000);
    defer tcp.close();
    const peer = try server.accept(testing.io);
    defer peer.close(testing.io);

    var peer_write_buffer: [16]u8 = undefined;
    var peer_writer = peer.writer(testing.io, &peer_write_buffer);
    try peer_writer.interface.writeAll("abcdefghij");
    try peer_writer.interface.flush();
    var got: [10]u8 = undefined;
    var len: usize = 0;
    while (len < got.len) {
        var buffer: [4]u8 = undefined;
        const n = (try tcp.receive(&buffer, 1_000)).?;
        @memcpy(got[len..][0..n], buffer[0..n]);
        len += n;
    }
    try testing.expectEqualStrings("abcdefghij", &got);
}
