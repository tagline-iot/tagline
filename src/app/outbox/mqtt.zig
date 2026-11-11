const std = @import("std");
const net = std.Io.net;
const outbox = @import("../repository/impl/outbox_repository.zig");
const transport_mod = @import("transport.zig");

/// MQTT 3.1.1 publisher using QoS 1. `event.destination` is the topic; the
/// configured stream factory owns broker selection. Success requires CONNACK
/// and the matching PUBACK. Connection/protocol failures are retryable, while
/// invalid topics and broker refusal are permanent.
pub const Publisher = struct {
    factory: Factory,
    factory_context: ?*anyopaque = null,
    client_id: []const u8 = "tagline-outbox",

    pub const Factory = *const fn (*anyopaque) anyerror!transport_mod.Stream;

    pub fn transport(self: *Publisher) transport_mod.Transport {
        return .{ .context = self, .publish_fn = publishErased };
    }

    fn publishErased(context: *anyopaque, event: outbox.Event) transport_mod.PublishResult {
        return @as(*Publisher, @ptrCast(@alignCast(context))).publish(event);
    }

    pub fn publish(self: *Publisher, event: outbox.Event) transport_mod.PublishResult {
        if (!validTopic(event.destination)) return .permanent;
        var stream = self.factory(self.factory_context orelse self) catch return .retryable;
        defer stream.close();

        var connect: [128]u8 = undefined;
        const connect_len = connectPacket(&connect, self.client_id) catch return .permanent;
        transport_mod.writeAll(stream, connect[0..connect_len]) catch return .retryable;
        var connack: [4]u8 = undefined;
        transport_mod.readExact(stream, &connack) catch return .retryable;
        // A malformed response indicates a broker/connection protocol
        // failure and is retryable.  Only a structurally valid CONNACK with
        // a nonzero return code is a permanent broker refusal.
        if (connack[0] != 0x20 or connack[1] != 0x02 or connack[2] != 0x00) return .retryable;
        if (connack[3] > 5) return .retryable;
        if (connack[3] != 0) return .permanent;

        const packet_len = 2 + event.destination.len + 2 + event.payload.len;
        if (packet_len > 268_435_455) return .permanent;
        const allocator = std.heap.page_allocator;
        const packet = allocator.alloc(u8, 1 + variableLengthBytes(packet_len) + packet_len) catch return .retryable;
        defer allocator.free(packet);
        var pos: usize = 0;
        packet[pos] = 0x32;
        pos += 1;
        pos += encodeVariableLength(packet[pos..], packet_len);
        std.mem.writeInt(u16, packet[pos..][0..2], @intCast(event.destination.len), .big);
        pos += 2;
        @memcpy(packet[pos .. pos + event.destination.len], event.destination);
        pos += event.destination.len;
        std.mem.writeInt(u16, packet[pos..][0..2], 1, .big);
        pos += 2;
        @memcpy(packet[pos .. pos + event.payload.len], event.payload);
        transport_mod.writeAll(stream, packet) catch return .retryable;

        var puback: [4]u8 = undefined;
        transport_mod.readExact(stream, &puback) catch return .retryable;
        if (!std.mem.eql(u8, &puback, &[_]u8{ 0x40, 0x02, 0x00, 0x01 })) return .retryable;
        return .acknowledged;
    }
};

/// Production connector for the outbound relay. The relay invokes this from
/// its worker thread, so blocking DNS/connect/read/write never runs on the
/// application event loop.
pub const Broker = struct {
    allocator: std.mem.Allocator,
    host: []const u8,
    port: u16,
};

const SocketState = struct {
    allocator: std.mem.Allocator,
    io_backend: std.Io.Threaded,
    stream: net.Stream,
    reader: net.Stream.Reader,
    writer: net.Stream.Writer,
    read_buffer: [8 * 1024]u8 = undefined,
    write_buffer: [8 * 1024]u8 = undefined,
};

pub fn socketFactory(context: *anyopaque) anyerror!transport_mod.Stream {
    const broker: *Broker = @ptrCast(@alignCast(context));
    const state = try broker.allocator.create(SocketState);
    state.* = .{
        .allocator = broker.allocator,
        .io_backend = std.Io.Threaded.init(broker.allocator, .{}),
        .stream = undefined,
        .reader = undefined,
        .writer = undefined,
    };
    errdefer {
        state.io_backend.deinit();
        broker.allocator.destroy(state);
    }
    const io = state.io_backend.io();
    const address = try net.IpAddress.resolve(io, broker.host, broker.port);
    state.stream = try address.connect(io, .{ .mode = .stream });
    state.reader = net.Stream.reader(state.stream, io, &state.read_buffer);
    state.writer = net.Stream.writer(state.stream, io, &state.write_buffer);
    return .{ .context = state, .read_fn = socketRead, .write_fn = socketWrite, .close_fn = socketClose };
}

fn socketRead(context: *anyopaque, buffer: []u8) anyerror!usize {
    const state: *SocketState = @ptrCast(@alignCast(context));
    return state.reader.interface.readSliceShort(buffer);
}

fn socketWrite(context: *anyopaque, bytes: []const u8) anyerror!usize {
    const state: *SocketState = @ptrCast(@alignCast(context));
    try state.writer.interface.writeAll(bytes);
    return bytes.len;
}

fn socketClose(context: *anyopaque) void {
    const state: *SocketState = @ptrCast(@alignCast(context));
    state.stream.close(state.io_backend.io());
    state.io_backend.deinit();
    state.allocator.destroy(state);
}

fn validTopic(topic: []const u8) bool {
    if (topic.len == 0 or topic.len > 65_535) return false;
    // MQTT 3.1.1 UTF-8 strings cannot contain U+0000. The adapter otherwise
    // leaves UTF-8 validation to the broker and only enforces wire-critical
    // byte restrictions plus the publish-topic wildcard rule.
    for (topic) |ch| if (ch == 0 or ch == '#' or ch == '+') return false;
    return true;
}

fn connectPacket(buffer: []u8, client_id: []const u8) !usize {
    if (client_id.len == 0 or client_id.len > 23) return error.InvalidClientId;
    const remaining = 10 + 2 + client_id.len;
    if (buffer.len < 2 + remaining) return error.BufferTooSmall;
    buffer[0] = 0x10;
    const length = encodeVariableLength(buffer[1..], remaining);
    var pos = 1 + length;
    std.mem.writeInt(u16, buffer[pos..][0..2], 4, .big);
    pos += 2;
    @memcpy(buffer[pos .. pos + 4], "MQTT");
    pos += 4;
    buffer[pos] = 4;
    buffer[pos + 1] = 2;
    std.mem.writeInt(u16, buffer[pos + 2 ..][0..2], 60, .big);
    pos += 4;
    std.mem.writeInt(u16, buffer[pos..][0..2], @intCast(client_id.len), .big);
    pos += 2;
    @memcpy(buffer[pos .. pos + client_id.len], client_id);
    return pos + client_id.len;
}

fn variableLengthBytes(value: usize) usize {
    if (value < 128) return 1;
    if (value < 16_384) return 2;
    if (value < 2_097_152) return 3;
    return 4;
}

fn encodeVariableLength(buffer: []u8, value: usize) usize {
    var remaining = value;
    var pos: usize = 0;
    while (true) {
        var encoded: u8 = @intCast(remaining % 128);
        remaining /= 128;
        if (remaining > 0) encoded |= 0x80;
        buffer[pos] = encoded;
        pos += 1;
        if (remaining == 0) return pos;
    }
}

test "MQTT publisher waits for CONNACK and PUBACK and maps a binary event" {
    var scripted = Scripted.init("\x20\x02\x00\x00\x40\x02\x00\x01");
    defer scripted.deinit();
    var publisher = Publisher{ .factory = scriptedFactory, .factory_context = &scripted };
    var event = @import("transport.zig").testEvent();
    defer event.deinit(std.testing.allocator);
    std.testing.allocator.free(event.destination);
    event.destination = try std.testing.allocator.dupe(u8, "devices/one");
    try std.testing.expectEqual(.acknowledged, publisher.publish(event));
    try std.testing.expect(scripted.closed);
    try std.testing.expect(std.mem.indexOf(u8, scripted.written.items, "MQTT") != null);
    try std.testing.expect(validTopic("devices/one"));
    try std.testing.expect(!validTopic("devices/#"));

    var rejected = Scripted.init("\x20\x02\x00\x05");
    defer rejected.deinit();
    var rejected_publisher = Publisher{ .factory = scriptedFactory, .factory_context = &rejected };
    try std.testing.expectEqual(.permanent, rejected_publisher.publish(event));
    try std.testing.expect(rejected.closed);
}

const Scripted = struct {
    response: []const u8,
    response_pos: usize = 0,
    written: std.ArrayList(u8) = .empty,
    closed: bool = false,

    fn init(response: []const u8) Scripted {
        return .{ .response = response };
    }

    fn deinit(self: *Scripted) void {
        self.written.deinit(std.testing.allocator);
    }
};

fn scriptedFactory(context: *anyopaque) anyerror!transport_mod.Stream {
    return .{ .context = context, .read_fn = scriptedRead, .write_fn = scriptedWrite, .close_fn = scriptedClose };
}

fn scriptedRead(context: *anyopaque, buffer: []u8) anyerror!usize {
    const stream: *Scripted = @ptrCast(@alignCast(context));
    if (stream.response_pos == stream.response.len) return 0;
    const count = @min(buffer.len, stream.response.len - stream.response_pos);
    @memcpy(buffer[0..count], stream.response[stream.response_pos .. stream.response_pos + count]);
    stream.response_pos += count;
    return count;
}

fn scriptedWrite(context: *anyopaque, bytes: []const u8) anyerror!usize {
    const stream: *Scripted = @ptrCast(@alignCast(context));
    try stream.written.appendSlice(std.testing.allocator, bytes);
    return bytes.len;
}

fn scriptedClose(context: *anyopaque) void {
    const stream: *Scripted = @ptrCast(@alignCast(context));
    stream.closed = true;
}
