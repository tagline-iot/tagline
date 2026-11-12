const std = @import("std");

extern fn zmq_ctx_new() ?*anyopaque;
extern fn zmq_ctx_term(context: *anyopaque) c_int;
extern fn zmq_socket(context: *anyopaque, socket_type: c_int) ?*anyopaque;
extern fn zmq_close(socket: *anyopaque) c_int;
extern fn zmq_bind(socket: *anyopaque, endpoint: [*:0]const u8) c_int;
extern fn zmq_connect(socket: *anyopaque, endpoint: [*:0]const u8) c_int;
extern fn zmq_send(socket: *anyopaque, buffer: [*]const u8, length: usize, flags: c_int) c_int;
extern fn zmq_recv(socket: *anyopaque, buffer: [*]u8, length: usize, flags: c_int) c_int;
extern fn zmq_setsockopt(socket: *anyopaque, option: c_int, value: *const anyopaque, value_size: usize) c_int;

pub const SocketType = enum(c_int) {
    pair = 0,
    pub_socket = 1,
    sub = 2,
    req = 3,
    rep = 4,
    dealer = 5,
    router = 6,
    pull = 7,
    push = 8,
};

/// Owns one ZeroMQ context. Call `deinit` before discarding it.
pub const Context = struct {
    handle: ?*anyopaque,

    pub fn init() !Context {
        return .{ .handle = zmq_ctx_new() orelse return error.ContextCreationFailed };
    }

    pub fn deinit(self: *Context) void {
        const handle = self.handle orelse return;
        _ = zmq_ctx_term(handle);
        self.handle = null;
    }

    pub fn isAvailable(self: *const Context) bool {
        return self.handle != null;
    }

    pub fn socket(self: *const Context, socket_type: SocketType) !Socket {
        const handle = self.handle orelse return error.ContextTerminated;
        return .{ .handle = zmq_socket(handle, @intFromEnum(socket_type)) orelse return error.SocketCreationFailed };
    }
};

pub const Socket = struct {
    handle: ?*anyopaque,

    pub fn bind(self: *Socket, endpoint: [:0]const u8) !void {
        if (zmq_bind(self.handle orelse return error.SocketClosed, endpoint.ptr) != 0) return error.BindFailed;
    }

    pub fn connect(self: *Socket, endpoint: [:0]const u8) !void {
        if (zmq_connect(self.handle orelse return error.SocketClosed, endpoint.ptr) != 0) return error.ConnectFailed;
    }

    pub fn send(self: *Socket, data: []const u8) !void {
        return self.sendFlags(data, 0);
    }

    pub fn sendFlags(self: *Socket, data: []const u8, flags: c_int) !void {
        if (data.len == 0) return error.EmptyMessage;
        if (zmq_send(self.handle orelse return error.SocketClosed, data.ptr, data.len, flags) < 0) return error.SendFailed;
    }

    pub fn recv(self: *Socket, buffer: []u8) ![]u8 {
        const received = zmq_recv(self.handle orelse return error.SocketClosed, buffer.ptr, buffer.len, 0);
        if (received < 0) return error.ReceiveFailed;
        if (@as(usize, @intCast(received)) == buffer.len) return error.MessageTooLarge;
        return buffer[0..@intCast(received)];
    }

    pub fn setInt(self: *Socket, option: c_int, value: c_int) !void {
        if (zmq_setsockopt(self.handle orelse return error.SocketClosed, option, &value, @sizeOf(c_int)) != 0) return error.SocketOptionFailed;
    }

    pub fn close(self: *Socket) void {
        if (self.handle) |handle| _ = zmq_close(handle);
        self.handle = null;
    }
};

test "context is available until it is terminated" {
    var context = try Context.init();

    try std.testing.expect(context.isAvailable());

    context.deinit();
    try std.testing.expect(!context.isAvailable());
}
