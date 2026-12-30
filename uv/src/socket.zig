//! A socket that its owner drives by hand, without running an event loop:
//! a test peer that reads and writes when it chooses, a C library that
//! needs the descriptor, or a bound port to hold. libuv creates, connects
//! and closes it on a private loop; reads and writes never wait.
//!
//! Every socket costs a private loop. libuv's first loop in a process
//! also opens a signal pipe that stays open: a caller that needs a given
//! descriptor number free must create its socket before checking.

const std = @import("std");
const uv = @import("root.zig");

const Allocator = std.mem.Allocator;

/// One socket and its private loop; see the module notes. Release it with
/// `close`.
pub const Socket = struct {
    allocator: Allocator,
    loop_storage: uv.Loop.Storage = undefined,
    loop: uv.Loop = undefined,
    stream_storage: uv.Stream.Storage = undefined,
    handle: union(enum) { none, stream: uv.Stream, udp: uv.Udp } = .none,
    connect_request: uv.Stream.ConnectRequest = undefined,

    // The connect or read in progress.
    finished: bool = false,
    /// How the connect ended.
    outcome: uv.Error!void = {},
    /// What the read got.
    read_result: uv.ReadResult = .end,
    read_buffer: []u8 = &.{},

    /// What `bind` opens.
    pub const Kind = enum { tcp, udp };

    /// What the socket calls fail with.
    pub const Error = error{ ConnectionRefused, ConnectionClosed, SocketFailed, OutOfMemory };

    /// A Unix stream socket connected to `path`.
    pub fn connectPath(allocator: Allocator, path: [:0]const u8) Error!*Socket {
        const self = try create(allocator);
        errdefer self.close();
        const stream = try self.initStream(.pipe);
        stream.connectPath(&self.connect_request, path, onConnected) catch return error.SocketFailed;
        try self.awaitConnect();
        return self;
    }

    /// A TCP socket connected to 127.0.0.1:`port`.
    pub fn connectLoopback(allocator: Allocator, port: u16) Error!*Socket {
        const self = try create(allocator);
        errdefer self.close();
        const stream = try self.initStream(.tcp);
        const address = uv.ip4("127.0.0.1", port) catch return error.SocketFailed;
        stream.connectTcp(&self.connect_request, &address, onConnected) catch return error.SocketFailed;
        try self.awaitConnect();
        return self;
    }

    /// A socket bound to 127.0.0.1 on a port the system picks (`localPort`
    /// tells it), which nothing else can bind while it is open. A TCP
    /// socket does not listen.
    pub fn bindLoopback(allocator: Allocator, kind: Kind) Error!*Socket {
        const self = try create(allocator);
        errdefer self.close();
        switch (kind) {
            .tcp => {
                const stream = try self.initStream(.tcp);
                stream.bindIp("127.0.0.1", 0) catch return error.SocketFailed;
            },
            .udp => {
                const udp = uv.Udp.init(allocator, self.loop) catch return error.SocketFailed;
                self.handle = .{ .udp = udp };
                // No SO_REUSEADDR: a second bind of the port must fail.
                const address = uv.ip4("127.0.0.1", 0) catch return error.SocketFailed;
                udp.bind(@ptrCast(&address.storage)) catch return error.SocketFailed;
            },
        }
        return self;
    }

    /// Closes the socket and frees it.
    pub fn close(self: *Socket) void {
        switch (self.handle) {
            .none => {},
            .stream => |stream| stream.close(null),
            .udp => |udp| udp.close(null),
        }
        while (self.loop.alive()) self.loop.run(.once);
        if (self.handle == .udp) self.handle.udp.destroy(self.allocator);
        self.loop.close() catch @panic("uv.Socket: a handle is still open on its loop");
        self.allocator.destroy(self);
    }

    /// The descriptor, non-blocking. The socket keeps owning it.
    pub fn descriptor(self: *const Socket) std.posix.fd_t {
        return switch (self.handle) {
            .none => unreachable,
            .stream => |stream| stream.fileno() catch unreachable,
            .udp => |udp| udp.fileno() catch unreachable,
        };
    }

    /// The local port of a TCP or UDP socket.
    pub fn localPort(self: *const Socket) u16 {
        return switch (self.handle) {
            .none => unreachable,
            .stream => |stream| stream.localPort() catch unreachable,
            .udp => |udp| udp.localPort() catch unreachable,
        };
    }

    /// Reads what has arrived into `buffer`: the byte count, 0 at the end
    /// of the stream, or null when nothing came yet. A reset is
    /// `ConnectionClosed`.
    pub fn read(self: *Socket, buffer: []u8) Error!?usize {
        std.debug.assert(buffer.len > 0);
        const stream = self.handle.stream;
        self.finished = false;
        self.read_buffer = buffer;
        stream.readStart(readBuffer, onRead) catch return error.ConnectionClosed;
        self.loop.run(.nowait);
        stream.readStop();
        if (!self.finished) return null;
        return switch (self.read_result) {
            .data => |bytes| bytes.len,
            .end => 0,
            .failed => error.ConnectionClosed,
        };
    }

    /// Writes what the socket takes now: the byte count, 0 when its send
    /// buffer is full.
    pub fn write(self: *Socket, bytes: []const u8) Error!usize {
        return self.handle.stream.tryWrite(bytes) catch error.ConnectionClosed;
    }

    fn create(allocator: Allocator) Error!*Socket {
        const self = try allocator.create(Socket);
        self.* = .{ .allocator = allocator };
        self.loop = uv.Loop.init(&self.loop_storage) catch {
            allocator.destroy(self);
            return error.SocketFailed;
        };
        return self;
    }

    fn initStream(self: *Socket, kind: uv.Stream.Kind) Error!uv.Stream {
        const stream = uv.Stream.init(&self.stream_storage, self.loop, kind) catch return error.SocketFailed;
        stream.setData(self);
        self.handle = .{ .stream = stream };
        return stream;
    }

    fn awaitConnect(self: *Socket) Error!void {
        while (!self.finished) self.loop.run(.once);
        self.outcome catch |err| return switch (err) {
            error.ConnectionRefused => error.ConnectionRefused,
            else => error.SocketFailed,
        };
    }

    fn onConnected(stream: uv.Stream, result: uv.Error!void) void {
        const self = stream.getData(Socket).?;
        self.finished = true;
        self.outcome = result;
    }

    fn readBuffer(stream: uv.Stream) []u8 {
        return stream.getData(Socket).?.read_buffer;
    }

    fn onRead(stream: uv.Stream, result: uv.ReadResult) void {
        const self = stream.getData(Socket).?;
        self.finished = true;
        self.read_result = result;
        stream.readStop();
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;
const net = std.Io.net;

test "a loopback connection reads and writes without waiting" {
    @import("os").process.ignoreBrokenPipe();
    const address = try net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    defer server.deinit(testing.io);
    const socket = try Socket.connectLoopback(testing.allocator, server.socket.address.getPort());
    defer socket.close();
    const peer = try server.accept(testing.io);

    var buffer: [16]u8 = undefined;
    try testing.expectEqual(@as(?usize, null), try socket.read(&buffer));
    try testing.expectEqual(@as(usize, 4), try socket.write("ping"));
    var peer_read_buffer: [16]u8 = undefined;
    var peer_reader = peer.reader(testing.io, &peer_read_buffer);
    var got: [4]u8 = undefined;
    try peer_reader.interface.readSliceAll(&got);
    try testing.expectEqualStrings("ping", &got);

    var peer_write_buffer: [16]u8 = undefined;
    var peer_writer = peer.writer(testing.io, &peer_write_buffer);
    try peer_writer.interface.writeAll("pong");
    try peer_writer.interface.flush();
    peer.close(testing.io);
    var received: usize = 0;
    while (received < 4) received += (try socket.read(buffer[received..])) orelse continue;
    try testing.expectEqualStrings("pong", buffer[0..4]);
    while (true) {
        const n = (try socket.read(&buffer)) orelse continue;
        if (n == 0) break;
    }
}

test "a closed port refuses the connection" {
    const address = try net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(testing.io, .{ .reuse_address = true });
    const closed_port = server.socket.address.getPort();
    server.deinit(testing.io);
    try testing.expectError(error.ConnectionRefused, Socket.connectLoopback(testing.allocator, closed_port));
}

test "a bound port cannot be bound twice" {
    inline for (.{ Socket.Kind.udp, Socket.Kind.tcp }) |kind| {
        const first = try Socket.bindLoopback(testing.allocator, kind);
        defer first.close();
        try testing.expect(first.localPort() != 0);
        try testing.expect(first.descriptor() >= 0);
        if (kind == .udp) {
            const loopback = try net.IpAddress.parse("127.0.0.1", first.localPort());
            try testing.expectError(error.AddressInUse, loopback.bind(testing.io, .{ .mode = .dgram }));
        }
    }
}
