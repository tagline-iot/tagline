const std = @import("std");

const uv_mod = @import("../uv.zig");

pub const Connection = struct {
    allocator: std.mem.Allocator,
    tcp: uv_mod.Tcp,
    on_data: *const fn (*Connection, i64, []const u8) void,
    closed: bool = false,

    pub fn send(self: *Connection, data: []const u8) !void {
        try self.tcp.sendCopy(data, onSent);
    }

    pub fn close(self: *Connection) void {
        if (self.closed) return;
        self.closed = true;
        self.tcp.close(onClosed);
    }
};

pub const Listener = struct {
    allocator: std.mem.Allocator,
    listener: uv_mod.TcpListener,

    pub fn init(
        allocator: std.mem.Allocator,
        loop: uv_mod.Loop,
        address: [:0]const u8,
        port: u16,
        comptime on_data: fn (*Connection, i64, []const u8) void,
    ) !*Listener {
        const Accept = struct {
            fn call(tcp: *uv_mod.Tcp, status: c_int) void {
                const listener = tcp.getData(Listener) orelse return;
                if (status < 0) return;

                const connection = listener.allocator.create(Connection) catch {
                    tcp.close(onRejected);
                    return;
                };
                connection.* = .{ .allocator = listener.allocator, .tcp = tcp.*, .on_data = on_data };
                tcp.setData(connection);

                tcp.readStart(onRead) catch connection.close();
            }
        };
        const self = try allocator.create(Listener);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .listener = try uv_mod.listenIp4(loop, address, port, 128, Accept.call),
        };
        self.listener.setData(self);
        return self;
    }

    pub fn deinit(self: *Listener) void {
        self.listener.close(onListenerClosed);
        self.allocator.destroy(self);
    }
};

fn onSent(_: uv_mod.Tcp, _: c_int, _: usize) void {}

fn onRejected(_: uv_mod.Tcp) void {}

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

fn onListenerClosed(_: uv_mod.TcpListener) void {}

fn testOnData(_: *Connection, _: i64, _: []const u8) void {}

test "TCP listener binds and closes" {
    const loop = try uv_mod.Loop.default();
    const listener = try Listener.init(std.testing.allocator, loop, "127.0.0.1", 0, testOnData);
    listener.deinit();
    try loop.run(.nowait);
}
