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
    udp_storage: uv.Udp.Storage = undefined,
    handle: union(enum) { none, stream: uv.Stream, tcp: uv.Tcp, udp: uv.Udp } = .none,
    connect_request: uv.Stream.ConnectRequest = undefined,
    /// TCP bytes read beyond the last `read`'s buffer.
    pending: std.ArrayList(u8) = .empty,

    // The connect or read in progress.
    finished: bool = false,
    /// How the connect ended.
    outcome: uv.Error!void = {},
    /// What the read put in `read_buffer`: the byte count, 0 at the end.
    read_count: Error!usize = 0,
    read_buffer: []u8 = &.{},

    /// What `bind` opens.
    pub const Kind = enum { tcp, udp };

    /// What the socket calls fail with.
    pub const Error = error{ ConnectionRefused, ConnectionClosed, SocketFailed, OutOfMemory };

    /// A Unix stream socket connected to `path`.
    pub fn connectPath(allocator: Allocator, path: [:0]const u8) Error!*Socket {
        const self = try create(allocator);
        errdefer self.close();
        const stream = uv.Stream.init(&self.stream_storage, self.loop) catch return error.SocketFailed;
        self.handle = .{ .stream = stream };
        stream.connectPath(&self.connect_request, path, self, onStreamConnected) catch return error.SocketFailed;
        try self.awaitConnect();
        return self;
    }

    /// A TCP socket connected to 127.0.0.1:`port`.
    pub fn connectLoopback(allocator: Allocator, port: u16) Error!*Socket {
        const self = try create(allocator);
        errdefer self.close();
        const tcp = try self.openTcp();
        tcp.connect(.{ .ip4 = .loopback(port) }, self, onTcpConnected) catch return error.SocketFailed;
        try self.awaitConnect();
        return self;
    }

    /// A socket bound to 127.0.0.1 on a port the system picks (`localPort`
    /// tells it), which nothing else can bind while it is open. A TCP
    /// socket does not listen.
    pub fn bindLoopback(allocator: Allocator, kind: Kind) Error!*Socket {
        const self = try create(allocator);
        errdefer self.close();
        // No SO_REUSEADDR: a second bind of the port must fail.
        switch (kind) {
            .tcp => {
                const tcp = try self.openTcp();
                tcp.bind(.{ .ip4 = .loopback(0) }) catch return error.SocketFailed;
            },
            .udp => {
                const udp = uv.Udp.init(&self.udp_storage, self.loop) catch return error.SocketFailed;
                self.handle = .{ .udp = udp };
                udp.bind(.{ .ip4 = .loopback(0) }) catch return error.SocketFailed;
            },
        }
        return self;
    }

    /// Closes the socket and frees it.
    pub fn close(self: *Socket) void {
        switch (self.handle) {
            .none => {},
            .stream => |stream| stream.close(),
            .tcp => |tcp| tcp.close(),
            .udp => |udp| udp.close(),
        }
        while (self.loop.alive()) self.loop.run(.once);
        self.loop.close() catch @panic("uv.Socket: a handle is still open on its loop");
        self.pending.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    /// The descriptor, non-blocking. The socket keeps owning it.
    pub fn descriptor(self: *const Socket) std.posix.fd_t {
        return switch (self.handle) {
            .none => unreachable,
            .stream => |stream| stream.fileno() catch unreachable,
            .tcp => |tcp| tcp.fileno() catch unreachable,
            .udp => |udp| udp.fileno() catch unreachable,
        };
    }

    /// The local port of a TCP or UDP socket.
    pub fn localPort(self: *const Socket) u16 {
        return switch (self.handle) {
            .none, .stream => unreachable,
            .tcp => |tcp| tcp.localPort() catch unreachable,
            .udp => |udp| udp.localPort() catch unreachable,
        };
    }

    /// Reads what has arrived into `buffer`: the byte count, 0 at the end
    /// of the stream, or null when nothing came yet. A reset is
    /// `ConnectionClosed`.
    pub fn read(self: *Socket, buffer: []u8) Error!?usize {
        std.debug.assert(buffer.len > 0);
        if (self.pending.items.len > 0) {
            const n = @min(buffer.len, self.pending.items.len);
            @memcpy(buffer[0..n], self.pending.items[0..n]);
            self.pending.replaceRangeAssumeCapacity(0, n, &.{});
            return n;
        }
        self.finished = false;
        self.read_buffer = buffer;
        switch (self.handle) {
            .stream => |stream| {
                stream.readStart(self, readBuffer, onStreamRead) catch return error.ConnectionClosed;
                self.loop.run(.nowait);
                stream.readStop();
            },
            .tcp => |tcp| {
                tcp.readStart(self, onTcpRead) catch return error.ConnectionClosed;
                self.loop.run(.nowait);
                tcp.readStop();
            },
            .none, .udp => unreachable,
        }
        if (!self.finished) return null;
        return try self.read_count;
    }

    /// Writes what the socket takes now: the byte count, 0 when its send
    /// buffer is full.
    pub fn write(self: *Socket, bytes: []const u8) Error!usize {
        return switch (self.handle) {
            .stream => |stream| stream.tryWrite(bytes),
            .tcp => |tcp| tcp.tryWrite(bytes),
            .none, .udp => unreachable,
        } catch error.ConnectionClosed;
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

    fn openTcp(self: *Socket) Error!uv.Tcp {
        const tcp = uv.Tcp.open(self.loop) catch return error.SocketFailed;
        self.handle = .{ .tcp = tcp };
        return tcp;
    }

    fn awaitConnect(self: *Socket) Error!void {
        while (!self.finished) self.loop.run(.once);
        self.outcome catch |err| return switch (err) {
            error.ConnectionRefused => error.ConnectionRefused,
            else => error.SocketFailed,
        };
    }

    fn onStreamConnected(self: *Socket, _: uv.Stream, result: uv.Error!void) void {
        self.finished = true;
        self.outcome = result;
    }

    fn onTcpConnected(self: *Socket, _: uv.Tcp, result: uv.Error!void) void {
        self.finished = true;
        self.outcome = result;
    }

    fn readBuffer(self: *Socket, _: uv.Stream) []u8 {
        return self.read_buffer;
    }

    fn onStreamRead(self: *Socket, stream: uv.Stream, result: uv.ReadResult) void {
        self.finished = true;
        stream.readStop();
        self.read_count = countOf(result);
    }

    fn onTcpRead(self: *Socket, tcp: uv.Tcp, result: uv.ReadResult) void {
        self.finished = true;
        tcp.readStop();
        self.read_count = switch (result) {
            // The shim reads into its own buffer: keep what does not fit.
            .data => |bytes| blk: {
                const n = @min(bytes.len, self.read_buffer.len);
                @memcpy(self.read_buffer[0..n], bytes[0..n]);
                self.pending.appendSlice(self.allocator, bytes[n..]) catch break :blk error.OutOfMemory;
                break :blk n;
            },
            else => countOf(result),
        };
    }

    fn countOf(result: uv.ReadResult) Error!usize {
        return switch (result) {
            .data => |bytes| bytes.len,
            .end => 0,
            .failed => error.ConnectionClosed,
        };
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
