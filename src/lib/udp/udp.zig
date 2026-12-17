const std = @import("std");

const uv_mod = @import("../uv.zig");

pub const BindError = error{ AddressInUse, BindFailed };
pub const SendStatus = union(enum) { sent, failed: c_int };
pub const SendCallback = *const fn (SendStatus) void;
pub const Datagram = struct {
    data: []const u8,
    peer: *const uv_mod.c.sockaddr,
};

const State = struct {
    allocator: std.mem.Allocator,
    handle: uv_mod.Udp,
    data: ?*anyopaque = null,
};

/// An event-loop-owned UDP endpoint. It is independent of application
/// configuration and protocol, so it can be reused by the Lua actor bridge.
pub const Socket = struct {
    state: *State,

    pub fn create(allocator: std.mem.Allocator, loop: uv_mod.Loop) !Socket {
        const state = try allocator.create(State);
        errdefer allocator.destroy(state);
        const handle = try uv_mod.Udp.init(allocator, loop);
        state.* = .{ .allocator = allocator, .handle = handle };
        handle.setData(state);
        return .{ .state = state };
    }

    pub fn bindIp4(self: Socket, address: [:0]const u8, port: u16) BindError!void {
        self.state.handle.bindIp4(address, port) catch |err| switch (err) {
            error.AddressInUse => return error.AddressInUse,
            else => return error.BindFailed,
        };
    }

    /// Binds to an IPv4 or IPv6 `sockaddr`.
    pub fn bindAddress(self: Socket, address: *const uv_mod.c.sockaddr) BindError!void {
        self.state.handle.bind(address) catch |err| switch (err) {
            error.AddressInUse => return error.AddressInUse,
            else => return error.BindFailed,
        };
    }

    /// Adopts an inherited, already bound datagram socket (for example from
    /// systemd socket activation). `close` closes `fd`.
    pub fn open(self: Socket, fd: std.posix.socket_t) !void {
        try self.state.handle.open(fd);
    }

    /// Sends now, without queueing: `error.WouldBlock` when the kernel
    /// buffer is full.
    pub fn trySend(self: Socket, address: *const uv_mod.c.sockaddr, data: []const u8) !void {
        try self.state.handle.trySend(address, data);
    }

    pub fn setData(self: Socket, data: ?*anyopaque) void {
        self.state.data = data;
    }

    pub fn getData(self: Socket, comptime T: type) ?*T {
        return if (self.state.data) |data| @ptrCast(@alignCast(data)) else null;
    }

    pub fn recvStart(
        self: Socket,
        comptime alloc_cb: fn (*Socket, usize) ?[]u8,
        comptime recv_cb: fn (*Socket, isize, []u8, ?*const uv_mod.c.sockaddr, c_uint) void,
    ) !void {
        try self.state.handle.recvStart(
            struct {
                fn alloc(handle: *uv_mod.Udp, suggested_size: usize) ?[]u8 {
                    const state = handle.getData(State).?;
                    var socket = Socket{ .state = state };
                    return alloc_cb(&socket, suggested_size);
                }
            }.alloc,
            struct {
                fn recv(handle: *uv_mod.Udp, nread: isize, buffer: []u8, address: ?*const uv_mod.c.sockaddr, flags: c_uint) void {
                    const state = handle.getData(State).?;
                    var socket = Socket{ .state = state };
                    recv_cb(&socket, nread, buffer, address, flags);
                }
            }.recv,
        );
    }

    pub fn recvStop(self: Socket) void {
        self.state.handle.recvStop();
    }

    /// Queues a copied datagram. `data` may be released immediately after this
    /// call; completion runs asynchronously on the libuv loop.
    pub fn send(self: Socket, address: *const uv_mod.c.sockaddr, data: []const u8, on_complete: ?SendCallback) !void {
        const pending = try self.state.allocator.create(PendingSend);
        errdefer self.state.allocator.destroy(pending);
        const payload = try self.state.allocator.dupe(u8, data);
        errdefer self.state.allocator.free(payload);

        pending.* = .{
            .allocator = self.state.allocator,
            .payload = payload,
            .buffer = uv_mod.c.uv_buf_init(payload.ptr, @intCast(payload.len)),
            .on_complete = on_complete,
        };
        const result = uv_mod.c.uv_udp_send(&pending.request, self.state.handle.handle, &pending.buffer, 1, address, onSend);
        if (result < 0) return error.UdpSendFailed;
    }

    pub fn close(self: Socket) void {
        self.state.handle.close(onClosed);
    }
};

pub const Listener = struct {
    allocator: std.mem.Allocator,
    socket: Socket,
    on_datagram: *const fn (*Listener, Datagram) void,
    data: ?*anyopaque = null,

    /// Binds an asynchronous UDP listener. Application logic belongs in
    /// `on_datagram`; this type owns socket setup and receive buffers.
    pub fn init(
        allocator: std.mem.Allocator,
        loop: uv_mod.Loop,
        address: [:0]const u8,
        port: u16,
        comptime on_datagram: anytype,
    ) !*Listener {
        const self = try allocator.create(Listener);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .socket = try Socket.create(allocator, loop),
            .on_datagram = struct {
                fn call(listener: *Listener, datagram: Datagram) void {
                    on_datagram(listener, datagram);
                }
            }.call,
        };
        errdefer self.socket.close();

        try self.socket.bindIp4(address, port);
        self.socket.setData(self);
        try self.socket.recvStart(allocateBuffer, receive);
        return self;
    }

    pub fn deinit(self: *Listener) void {
        self.socket.recvStop();
        self.socket.close();
        self.allocator.destroy(self);
    }

    pub fn setData(self: *Listener, data: ?*anyopaque) void {
        self.data = data;
    }

    pub fn getData(self: *Listener, comptime T: type) ?*T {
        return if (self.data) |data| @ptrCast(@alignCast(data)) else null;
    }

    pub fn send(self: *Listener, peer: *const uv_mod.c.sockaddr, data: []const u8, on_complete: ?SendCallback) !void {
        return self.socket.send(peer, data, on_complete);
    }
};

fn allocateBuffer(socket: *Socket, suggested_size: usize) ?[]u8 {
    const self = socket.getData(Listener) orelse return null;
    return self.allocator.alloc(u8, suggested_size) catch null;
}

fn receive(socket: *Socket, nread: isize, buffer: []u8, address: ?*const uv_mod.c.sockaddr, _: c_uint) void {
    const self = socket.getData(Listener) orelse return;
    defer self.allocator.free(buffer);
    if (nread <= 0) return;
    const peer = address orelse return;
    self.on_datagram(self, .{ .data = buffer[0..@intCast(nread)], .peer = peer });
}

const PendingSend = struct {
    allocator: std.mem.Allocator,
    request: uv_mod.c.uv_udp_send_t = undefined,
    payload: []u8,
    buffer: uv_mod.c.uv_buf_t,
    on_complete: ?SendCallback,
};

fn onSend(request: ?*uv_mod.c.uv_udp_send_t, status: c_int) callconv(.c) void {
    const pending: *PendingSend = @fieldParentPtr("request", request.?);
    const callback = pending.on_complete;
    const allocator = pending.allocator;
    allocator.free(pending.payload);
    allocator.destroy(pending);
    if (callback) |on_complete| on_complete(if (status < 0) .{ .failed = status } else .sent);
}

fn onClosed(handle: ?*uv_mod.c.uv_handle_t) callconv(.c) void {
    const udp = uv_mod.Udp{ .handle = @ptrCast(@alignCast(handle.?)) };
    const state = udp.getData(State) orelse return;
    udp.destroy(state.allocator);
    state.allocator.destroy(state);
}

test "UDP socket public API compiles" {
    _ = Socket.create;
    _ = Socket.bindIp4;
    _ = Socket.recvStart;
    _ = Socket.send;
    _ = Socket.close;
    _ = Listener.init;
    _ = Listener.send;
    _ = Listener.deinit;
}
