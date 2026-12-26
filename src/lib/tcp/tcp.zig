const std = @import("std");

const uv_mod = @import("../uv.zig");

pub const Connection = struct {
    allocator: std.mem.Allocator,
    tcp: uv_mod.Tcp,
    on_data: *const fn (*Connection, i64, []const u8) void,
    /// The listener's `data` when the connection was accepted.
    data: ?*anyopaque = null,
    /// Null once closed.
    listener: ?*Listener,
    node: std.DoublyLinkedList.Node = .{},
    closed: bool = false,

    pub fn getData(self: *const Connection, comptime T: type) ?*T {
        return if (self.data) |data| @ptrCast(@alignCast(data)) else null;
    }

    pub fn send(self: *Connection, data: []const u8) !void {
        try self.tcp.sendCopy(data, onSent);
    }

    /// Sends the last bytes: stops reading, then closes once they are written.
    pub fn sendAndClose(self: *Connection, data: []const u8) void {
        self.tcp.readStop();
        self.tcp.onDrain(onLastSent);
        self.tcp.write(data) catch self.close();
    }

    pub fn close(self: *Connection) void {
        if (self.closed) return;
        self.closed = true;
        if (self.listener) |listener| listener.connections.remove(&self.node);
        self.listener = null;
        self.tcp.close(onClosed);
    }
};

pub const Listener = struct {
    allocator: std.mem.Allocator,
    listener: uv_mod.TcpListener,
    connections: std.DoublyLinkedList = .{},
    /// Handed to every accepted connection.
    data: ?*anyopaque = null,

    pub fn init(
        allocator: std.mem.Allocator,
        loop: uv_mod.Loop,
        address: [:0]const u8,
        port: u16,
        tls_cert_path: ?[:0]const u8,
        tls_key_path: ?[:0]const u8,
        comptime on_data: fn (*Connection, i64, []const u8) void,
    ) !*Listener {
        const Accept = struct {
            fn call(tcp: *uv_mod.Tcp, status: c_int) void {
                const listener = tcp.getData(Listener) orelse return;
                if (status < 0) return;

                const connection = listener.allocator.create(Connection) catch {
                    tcp.close(null);
                    return;
                };
                connection.* = .{ .allocator = listener.allocator, .tcp = tcp.*, .on_data = on_data, .data = listener.data, .listener = listener };
                listener.connections.append(&connection.node);
                tcp.setData(connection);

                tcp.readStart(onRead) catch connection.close();
            }
        };
        const self = try allocator.create(Listener);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .listener = try uv_mod.listenIp4Tls(loop, address, port, 128, tls_cert_path, tls_key_path, Accept.call),
        };
        self.listener.setData(self);
        return self;
    }

    /// Closes the listener and every connection it accepted.
    pub fn deinit(self: *Listener) void {
        while (self.connections.first) |node| {
            const connection: *Connection = @fieldParentPtr("node", node);
            connection.close();
        }
        self.listener.close(null);
        self.allocator.destroy(self);
    }
};

fn onSent(_: uv_mod.Tcp, _: c_int, _: usize) void {}

fn onLastSent(tcp: uv_mod.Tcp) void {
    if (tcp.getData(Connection)) |connection| connection.close();
}

fn onRead(tcp: *uv_mod.Tcp, status: i64, data: []const u8) void {
    const connection = tcp.getData(Connection) orelse return;
    if (status <= 0) {
        connection.close();
        return;
    }
    connection.on_data(connection, status, data);
}

fn onClosed(tcp: uv_mod.Tcp) void {
    const connection = tcp.getData(Connection) orelse return;
    connection.allocator.destroy(connection);
}

fn testOnData(_: *Connection, _: i64, _: []const u8) void {}

test "TCP listener binds and closes" {
    const loop = try uv_mod.Loop.default();
    const listener = try Listener.init(std.testing.allocator, loop, "127.0.0.1", 0, null, null, testOnData);
    listener.deinit();
    try loop.run(.nowait);
}

test "TLS listener rejects missing certificate files before binding" {
    const loop = try uv_mod.Loop.default();
    const expected_error = if (uv_mod.tlsAvailable()) error.Unexpected else error.TlsUnavailable;
    try std.testing.expectError(
        expected_error,
        Listener.init(std.testing.allocator, loop, "127.0.0.1", 0, "missing.crt", "missing.key", testOnData),
    );
}
