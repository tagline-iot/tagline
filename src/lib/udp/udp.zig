const std = @import("std");

const uv_mod = @import("uv");

pub const BindError = error{ AddressInUse, BindFailed };
pub const SendStatus = union(enum) { sent, failed: uv_mod.Error };
pub const SendCallback = *const fn (SendStatus) void;
pub const Datagram = struct {
    data: []const u8,
    peer: *const uv_mod.SocketAddress,
};

const State = struct {
    allocator: std.mem.Allocator,
    handle: uv_mod.Udp,
    /// The owner `recvStart` was given, for its callbacks; the handle's own
    /// owner is the state, which its close callback frees.
    receiver: ?*anyopaque = null,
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
        return .{ .state = state };
    }

    pub fn bindIp4(self: Socket, address: [:0]const u8, port: u16) BindError!void {
        self.state.handle.bindIp4(address, port) catch |err| switch (err) {
            error.AddressInUse => return error.AddressInUse,
            else => return error.BindFailed,
        };
    }

    /// Binds to an IPv4 or IPv6 `sockaddr`.
    pub fn bindAddress(self: Socket, address: *const uv_mod.SocketAddress) BindError!void {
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
    pub fn trySend(self: Socket, address: *const uv_mod.SocketAddress, data: []const u8) !void {
        try self.state.handle.trySend(address, data);
    }

    /// Receives into the buffer `alloc_cb(owner, socket, size)` returns
    /// (null for none). `recv_cb(owner, socket, buffer, received)` runs
    /// after every buffer, so the owner gets each one back; `received` says
    /// what it holds. A socket has one receiving owner.
    pub fn recvStart(
        self: Socket,
        owner: anytype,
        comptime alloc_cb: fn (@TypeOf(owner), Socket, usize) ?[]u8,
        comptime recv_cb: fn (@TypeOf(owner), Socket, []u8, uv_mod.Udp.Received) void,
    ) !void {
        const Owner = @TypeOf(owner);
        const Wrapper = struct {
            fn receiver(state: *State) Owner {
                return @ptrCast(@alignCast(state.receiver.?));
            }
            fn alloc(state: *State, _: uv_mod.Udp, suggested_size: usize) ?[]u8 {
                return alloc_cb(receiver(state), .{ .state = state }, suggested_size);
            }
            fn recv(state: *State, _: uv_mod.Udp, buffer: []u8, received: uv_mod.Udp.Received) void {
                recv_cb(receiver(state), .{ .state = state }, buffer, received);
            }
        };
        std.debug.assert(self.state.receiver == null or self.state.receiver == @as(*anyopaque, @ptrCast(@constCast(owner))));
        self.state.receiver = @ptrCast(@constCast(owner));
        try self.state.handle.recvStart(self.state, Wrapper.alloc, Wrapper.recv);
    }

    pub fn recvStop(self: Socket) void {
        self.state.handle.recvStop();
    }

    /// Queues a copied datagram. `data` may be released immediately after this
    /// call; completion runs asynchronously on the libuv loop.
    pub fn send(self: Socket, address: *const uv_mod.SocketAddress, data: []const u8, on_complete: ?SendCallback) !void {
        const pending = try self.state.allocator.create(PendingSend);
        errdefer self.state.allocator.destroy(pending);
        const payload = try self.state.allocator.dupe(u8, data);
        errdefer self.state.allocator.free(payload);

        pending.* = .{
            .allocator = self.state.allocator,
            .payload = payload,
            .on_complete = on_complete,
        };
        self.state.handle.send(&pending.request, address, payload, pending, onSend) catch return error.UdpSendFailed;
    }

    pub fn close(self: Socket) void {
        self.state.handle.closeThen(self.state, onClosed);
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
        try self.socket.recvStart(self, allocateBuffer, receive);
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

    pub fn send(self: *Listener, peer: *const uv_mod.SocketAddress, data: []const u8, on_complete: ?SendCallback) !void {
        return self.socket.send(peer, data, on_complete);
    }
};

fn allocateBuffer(self: *Listener, _: Socket, suggested_size: usize) ?[]u8 {
    return self.allocator.alloc(u8, suggested_size) catch null;
}

fn receive(self: *Listener, _: Socket, buffer: []u8, received: uv_mod.Udp.Received) void {
    defer self.allocator.free(buffer);
    switch (received) {
        // An empty datagram carries nothing for a handler.
        .datagram => |d| if (d.data.len > 0) self.on_datagram(self, .{ .data = d.data, .peer = d.sender }),
        .nothing, .failed => {},
    }
}

const PendingSend = struct {
    allocator: std.mem.Allocator,
    request: uv_mod.Udp.SendRequest = undefined,
    payload: []u8,
    on_complete: ?SendCallback,
};

fn onSend(pending: *PendingSend, _: uv_mod.Udp, result: uv_mod.Error!void) void {
    const callback = pending.on_complete;
    const allocator = pending.allocator;
    allocator.free(pending.payload);
    allocator.destroy(pending);
    const on_complete = callback orelse return;
    result catch |err| return on_complete(.{ .failed = err });
    on_complete(.sent);
}

fn onClosed(state: *State, udp: uv_mod.Udp) void {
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
