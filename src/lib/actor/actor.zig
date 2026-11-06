const std = @import("std");

const zeromq_mod = @import("../zeromq.zig");

pub const max_message_size = 1024 * 1024;
pub const max_identifier_size = 256;

/// An owned-independent message value. `send` serializes it before returning;
/// the caller can reuse every slice afterwards.
pub const Message = struct {
    version: u8 = 1,
    message_id: []const u8,
    correlation_id: []const u8 = "",
    tenant_id: []const u8,
    kind: []const u8,
    payload: []const u8 = "",
};

pub const Pid = struct {
    system: *System,
    id: usize,

    /// Erlang-style convenience form: `try pid.send(message)`.
    pub fn send(self: Pid, message: Message) !void {
        return self.system.send(self, message);
    }

    pub fn stop(self: Pid) !void {
        return self.system.stop(self);
    }
};

pub const Behavior = *const fn (context: ?*anyopaque, message: Message) anyerror!void;

const stop_kind = "$actor.stop";
const zmq_sndhwm = 23;
const zmq_rcvhwm = 24;
const mailbox_capacity = 1024;

const Actor = struct {
    allocator: std.mem.Allocator,
    behavior: Behavior,
    context: ?*anyopaque,
    socket: zeromq_mod.Socket,
    sender: zeromq_mod.Socket,
    endpoint: [:0]u8,
    thread: ?std.Thread = null,
    stopped: bool = false,

    fn run(self: *Actor) void {
        var buffer: [max_message_size]u8 = undefined;
        while (true) {
            const bytes = self.socket.recv(&buffer) catch break;
            var message = decode(bytes) catch continue;
            defer freeMessage(self.allocator, &message);
            if (std.mem.eql(u8, message.kind, stop_kind)) break;
            self.behavior(self.context, message) catch {};
        }
        self.stopped = true;
    }

    fn deinit(self: *Actor) void {
        if (self.thread) |thread| thread.join();
        self.socket.close();
        self.sender.close();
        self.allocator.free(self.endpoint);
    }
};

/// Erlang-like actor registry backed by ZeroMQ inproc mailboxes.
///
/// Each actor owns its PULL socket and receive loop. The actor system owns one
/// PUSH socket per actor and uses it only from the sending thread, so no
/// ZeroMQ socket is shared across threads. The tenant ID is part of the wire
/// envelope and is mandatory; application code uses it to select the tenant
/// database/session policy. This layer only provides mailbox ownership and
/// message transport.
pub const System = struct {
    allocator: std.mem.Allocator,
    context: zeromq_mod.Context,
    actors: std.ArrayList(*Actor) = .empty,
    next_id: usize = 1,
    stopped: bool = false,

    pub fn init(allocator: std.mem.Allocator) !System {
        return .{ .allocator = allocator, .context = try zeromq_mod.Context.init() };
    }

    pub fn deinit(self: *System) void {
        if (self.stopped) return;
        self.stopAll();
        for (self.actors.items) |actor| {
            actor.deinit();
            self.allocator.destroy(actor);
        }
        self.actors.deinit(self.allocator);
        self.context.deinit();
        self.stopped = true;
    }

    /// Starts an actor and returns its stable process identifier.
    pub fn spawn(self: *System, behavior: Behavior, context: ?*anyopaque) !Pid {
        if (self.stopped) return error.ActorSystemStopped;
        const actor = try self.allocator.create(Actor);
        errdefer self.allocator.destroy(actor);
        const id = self.next_id;
        self.next_id += 1;
        const endpoint = try std.fmt.allocPrintSentinel(self.allocator, "inproc://tagline-actor-{d}", .{id}, 0);
        errdefer self.allocator.free(endpoint);
        var socket = try self.context.socket(.pull);
        errdefer socket.close();
        try socket.setInt(zmq_rcvhwm, mailbox_capacity);
        try socket.bind(endpoint);
        var sender = try self.context.socket(.push);
        errdefer sender.close();
        try sender.setInt(zmq_sndhwm, mailbox_capacity);
        try sender.connect(endpoint);
        actor.* = .{ .allocator = self.allocator, .context = context, .behavior = behavior, .socket = socket, .sender = sender, .endpoint = endpoint };
        actor.thread = try std.Thread.spawn(.{}, Actor.run, .{actor});
        try self.actors.append(self.allocator, actor);
        return .{ .system = self, .id = id };
    }

    /// Sends asynchronously. Delivery to a live actor is guaranteed by the
    /// blocking ZeroMQ send; application-level retries retain `message_id`.
    pub fn send(self: *System, pid: Pid, message: Message) !void {
        if (self.stopped) return error.ActorSystemStopped;
        try validate(message);
        const actor = self.find(pid) orelse return error.UnknownPid;
        var encoded: [max_message_size]u8 = undefined;
        const bytes = try encode(message, &encoded);
        try actor.sender.send(bytes);
    }

    pub fn stop(self: *System, pid: Pid) !void {
        if (self.stopped) return error.ActorSystemStopped;
        const actor = self.find(pid) orelse return error.UnknownPid;
        if (actor.stopped) return;
        try self.send(pid, .{ .message_id = "system-stop", .tenant_id = "system", .kind = stop_kind });
        if (actor.thread) |thread| {
            thread.join();
            actor.thread = null;
        }
        actor.stopped = true;
    }

    pub fn stopAll(self: *System) void {
        for (self.actors.items) |actor| self.stop(.{ .system = self, .id = self.indexOf(actor) }) catch {};
    }

    fn find(self: *System, pid: Pid) ?*Actor {
        for (self.actors.items) |actor| if (self.indexOf(actor) == pid.id) return actor;
        return null;
    }

    fn indexOf(self: *System, actor: *Actor) usize {
        for (self.actors.items, 0..) |candidate, index| if (candidate == actor) return index + 1;
        return 0;
    }
};

fn validate(message: Message) !void {
    if (message.version == 0) return error.UnsupportedVersion;
    if (message.message_id.len == 0 or message.message_id.len > max_identifier_size) return error.InvalidMessageId;
    if (message.tenant_id.len == 0 or message.tenant_id.len > max_identifier_size) return error.InvalidTenantId;
    if (message.kind.len == 0 or message.kind.len > max_identifier_size) return error.InvalidMessageKind;
}

fn encode(message: Message, buffer: []u8) ![]const u8 {
    var offset: usize = 0;
    if (buffer.len == 0) return error.MessageTooLarge;
    buffer[offset] = message.version;
    offset += 1;
    for ([_][]const u8{ message.message_id, message.correlation_id, message.tenant_id, message.kind, message.payload }) |part| {
        if (part.len > std.math.maxInt(u32) or offset + 4 + part.len > buffer.len) return error.MessageTooLarge;
        const length: u32 = @intCast(part.len);
        buffer[offset] = @intCast(length);
        buffer[offset + 1] = @intCast(length >> 8);
        buffer[offset + 2] = @intCast(length >> 16);
        buffer[offset + 3] = @intCast(length >> 24);
        offset += 4;
        @memcpy(buffer[offset .. offset + part.len], part);
        offset += part.len;
    }
    return buffer[0..offset];
}

fn decode(bytes: []const u8) !Message {
    if (bytes.len == 0) return error.InvalidMessage;
    const version = bytes[0];
    var offset: usize = 1;
    var parts: [5][]const u8 = undefined;
    for (&parts) |*part| {
        if (bytes.len - offset < 4) return error.InvalidMessage;
        const length: u32 = @as(u32, bytes[offset]) |
            (@as(u32, bytes[offset + 1]) << 8) |
            (@as(u32, bytes[offset + 2]) << 16) |
            (@as(u32, bytes[offset + 3]) << 24);
        offset += 4;
        if (length > bytes.len - offset) return error.InvalidMessage;
        part.* = bytes[offset .. offset + length];
        offset += length;
    }
    if (offset != bytes.len) return error.InvalidMessage;
    return .{ .version = version, .message_id = parts[0], .correlation_id = parts[1], .tenant_id = parts[2], .kind = parts[3], .payload = parts[4] };
}

fn freeMessage(_: std.mem.Allocator, _: *Message) void {}

test "zeroMQ actors receive tenant-aware messages and stop" {
    const noop = struct {
        fn handle(context: ?*anyopaque, message: Message) !void {
            const received: *std.atomic.Value(usize) = @ptrCast(@alignCast(context.?));
            if (std.mem.eql(u8, message.tenant_id, "tenant-a") and std.mem.eql(u8, message.kind, "uplink.accept")) {
                _ = received.fetchAdd(1, .monotonic);
            }
        }
    }.handle;
    var received = std.atomic.Value(usize).init(0);
    var system = try System.init(std.testing.allocator);
    defer system.deinit();
    const pid = try system.spawn(noop, &received);
    try pid.send(.{ .message_id = "m-1", .correlation_id = "c-1", .tenant_id = "tenant-a", .kind = "uplink.accept", .payload = "phy" });
    try pid.stop();
    try std.testing.expectEqual(@as(usize, 1), received.load(.monotonic));
}
