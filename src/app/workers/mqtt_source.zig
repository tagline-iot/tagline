//! MQTT 3.1.1 subscriber source for workers (ADR-0008), over plain TCP.
//!
//! Blocking with timeouts, owned by one runner thread. QoS 1 messages are
//! acknowledged (PUBACK) only when the runner calls `ack`, after their
//! batch is committed; until then the broker redelivers them on reconnect.
//! A persistent session (`clean_session: false`) also keeps messages that
//! arrive while the worker is disconnected.
//!
//! Not supported yet: TLS, credentials, QoS 2 (subscriptions ask for at
//! most QoS 1, so a broker never sends QoS 2).

const std = @import("std");
const builtin = @import("builtin");
const functions = @import("functions");
const source_mod = @import("source.zig");

const Mqtt = functions.worker.Mqtt;

pub const connect_timeout_ms = 5_000;
/// Larger packets end the session: they cannot be skipped without reading
/// them, and the batch limit (at most 512 KiB) would drop them anyway.
pub const max_packet_bytes = 1024 * 1024 + 64 * 1024;

pub const Error = error{
    UnknownHostName,
    ConnectionRefused,
    ConnectTimeout,
    ConnectionClosed,
    SocketFailed,
    BrokerRefusedProtocolVersion,
    BrokerRefusedClientId,
    BrokerUnavailable,
    BrokerRefusedCredentials,
    BrokerNotAuthorized,
    SubscriptionRefused,
    KeepaliveTimeout,
    PacketTooLarge,
    ProtocolViolation,
    OutOfMemory,
};

extern "c" fn socket(domain: c_uint, sock_type: c_uint, protocol: c_uint) c_int;

const send_flags: u32 = if (builtin.os.tag == .linux) std.c.MSG.NOSIGNAL else 0;

pub const MqttSource = struct {
    allocator: std.mem.Allocator,
    host: [:0]u8,
    port: u16,
    topics: []const []const u8,
    qos: u1,
    client_id: []u8,
    keepalive_ms: i64,
    clean_session: bool,
    fd: ?std.c.fd_t = null,
    rx: std.ArrayList(u8) = .empty,
    /// Start of unparsed bytes in `rx`.
    rx_start: usize = 0,
    /// Bytes of the PUBLISH returned by the last `next`, dropped by the
    /// following call.
    returned_len: usize = 0,
    last_sent_ms: i64 = 0,
    ping_sent_ms: ?i64 = null,
    subscribe_id: u16 = 1,
    subscribed: bool = false,

    pub fn create(allocator: std.mem.Allocator, target: source_mod.Target, mqtt: Mqtt) !*MqttSource {
        const self = try allocator.create(MqttSource);
        errdefer allocator.destroy(self);
        const host = try allocator.dupeSentinel(u8, mqtt.host, 0);
        errdefer allocator.free(host);
        const client_id = if (mqtt.client_id) |id|
            try allocator.dupe(u8, id)
        else
            try std.fmt.allocPrint(allocator, "tagline-{s}-{s}", .{ target.tenant_id, target.worker });
        errdefer allocator.free(client_id);
        self.* = .{
            .allocator = allocator,
            .host = host,
            .port = mqtt.port,
            // The spec outlives the source: the runner owns both.
            .topics = mqtt.topics,
            .qos = mqtt.qos,
            .client_id = client_id,
            .keepalive_ms = @as(i64, mqtt.keepalive_s) * std.time.ms_per_s,
            .clean_session = mqtt.clean_session,
        };
        return self;
    }

    pub fn source(self: *MqttSource) source_mod.Source {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = source_mod.Source.VTable{
        .connect = connectErased,
        .next = nextErased,
        .ack = ackErased,
        .keepalive = keepaliveErased,
        .destroy = destroyErased,
    };

    fn from(ptr: *anyopaque) *MqttSource {
        return @ptrCast(@alignCast(ptr));
    }

    fn connectErased(ptr: *anyopaque) anyerror!void {
        return from(ptr).connect();
    }

    fn nextErased(ptr: *anyopaque, timeout_ms: u32) anyerror!?source_mod.Message {
        return from(ptr).next(timeout_ms);
    }

    fn ackErased(ptr: *anyopaque, token: u64) anyerror!void {
        return from(ptr).ack(@intCast(token));
    }

    fn keepaliveErased(ptr: *anyopaque) anyerror!void {
        return from(ptr).keepalive();
    }

    fn destroyErased(ptr: *anyopaque) void {
        from(ptr).destroy();
    }

    pub fn destroy(self: *MqttSource) void {
        if (self.fd) |fd| {
            self.sendAll(&.{ 0xe0, 0x00 }) catch {};
            _ = std.c.close(fd);
        }
        self.rx.deinit(self.allocator);
        self.allocator.free(self.host);
        self.allocator.free(self.client_id);
        self.allocator.destroy(self);
    }

    /// Connect, wait for CONNACK, and send SUBSCRIBE. The SUBACK is checked
    /// by `next`: with a persistent session the broker may send queued
    /// messages before it.
    pub fn connect(self: *MqttSource) Error!void {
        self.fd = try connectTcp(self.host, self.port, connect_timeout_ms);
        var packet: std.Io.Writer.Allocating = .init(self.allocator);
        defer packet.deinit();
        encodeConnect(&packet.writer, self.client_id, @intCast(@divExact(self.keepalive_ms, std.time.ms_per_s)), self.clean_session) catch return error.OutOfMemory;
        try self.sendAll(packet.written());

        const deadline = monotonicMs() + connect_timeout_ms;
        const connack = (try self.readPacket(deadline)) orelse return error.ConnectTimeout;
        if (connack.kind != 2 or connack.body.len != 2) return error.ProtocolViolation;
        switch (connack.body[1]) {
            0 => {},
            1 => return error.BrokerRefusedProtocolVersion,
            2 => return error.BrokerRefusedClientId,
            3 => return error.BrokerUnavailable,
            4 => return error.BrokerRefusedCredentials,
            5 => return error.BrokerNotAuthorized,
            else => return error.ProtocolViolation,
        }
        self.consume(connack.len);

        packet.clearRetainingCapacity();
        encodeSubscribe(&packet.writer, self.subscribe_id, self.topics, self.qos) catch return error.OutOfMemory;
        try self.sendAll(packet.written());
    }

    pub fn next(self: *MqttSource, timeout_ms: u32) Error!?source_mod.Message {
        if (self.returned_len > 0) {
            self.consume(self.returned_len);
            self.returned_len = 0;
        }
        const deadline = monotonicMs() + timeout_ms;
        while (true) {
            const packet = (try self.readPacket(deadline)) orelse return null;
            switch (packet.kind) {
                3 => {
                    const message = try parsePublish(packet);
                    self.returned_len = packet.len;
                    return message;
                },
                9 => { // SUBACK
                    if (packet.body.len < 3 or std.mem.readInt(u16, packet.body[0..2], .big) != self.subscribe_id) return error.ProtocolViolation;
                    for (packet.body[2..]) |code| if (code == 0x80) return error.SubscriptionRefused;
                    self.subscribed = true;
                },
                13 => self.ping_sent_ms = null, // PINGRESP
                else => return error.ProtocolViolation,
            }
            self.consume(packet.len);
        }
    }

    pub fn ack(self: *MqttSource, packet_id: u16) Error!void {
        var puback = [4]u8{ 0x40, 0x02, 0, 0 };
        std.mem.writeInt(u16, puback[2..4], packet_id, .big);
        try self.sendAll(&puback);
    }

    pub fn keepalive(self: *MqttSource) Error!void {
        if (monotonicMs() - self.last_sent_ms >= @divFloor(self.keepalive_ms, 2)) try self.ping();
    }

    fn ping(self: *MqttSource) Error!void {
        try self.sendAll(&.{ 0xc0, 0x00 });
        if (self.ping_sent_ms == null) self.ping_sent_ms = monotonicMs();
    }

    fn consume(self: *MqttSource, len: usize) void {
        self.rx_start += len;
        if (self.rx_start == self.rx.items.len) {
            self.rx.clearRetainingCapacity();
            self.rx_start = 0;
        }
    }

    /// The next complete packet in the buffer, reading until `deadline`.
    /// Sends keepalive pings while waiting. Null on timeout.
    fn readPacket(self: *MqttSource, deadline: i64) Error!?Packet {
        while (true) {
            if (try parsePacket(self.rx.items[self.rx_start..])) |packet| return packet;
            const now = monotonicMs();
            if (self.ping_sent_ms) |sent| {
                if (now - sent >= self.keepalive_ms) return error.KeepaliveTimeout;
            }
            const ping_due = self.last_sent_ms + @divFloor(self.keepalive_ms, 2);
            if (now >= ping_due) {
                try self.ping();
                continue;
            }
            if (now >= deadline) return null;
            const wait = @min(deadline, ping_due) - now;
            if (!try waitFor(self.fd.?, std.c.POLL.IN, @intCast(wait))) continue;
            try self.fill();
        }
    }

    fn fill(self: *MqttSource) Error!void {
        if (self.rx_start > 0 and self.rx_start >= self.rx.items.len / 2) {
            const live = self.rx.items[self.rx_start..];
            std.mem.copyForwards(u8, self.rx.items[0..live.len], live);
            self.rx.shrinkRetainingCapacity(live.len);
            self.rx_start = 0;
        }
        const chunk = self.rx.addManyAsSlice(self.allocator, 64 * 1024) catch return error.OutOfMemory;
        const received = std.c.recv(self.fd.?, chunk.ptr, chunk.len, 0);
        if (received < 0) {
            self.rx.shrinkRetainingCapacity(self.rx.items.len - chunk.len);
            return switch (std.c.errno(received)) {
                .AGAIN, .INTR => {},
                else => error.ConnectionClosed,
            };
        }
        self.rx.shrinkRetainingCapacity(self.rx.items.len - chunk.len + @as(usize, @intCast(received)));
        if (received == 0) return error.ConnectionClosed;
    }

    fn sendAll(self: *MqttSource, bytes: []const u8) Error!void {
        const fd = self.fd orelse return error.ConnectionClosed;
        var sent: usize = 0;
        while (sent < bytes.len) {
            const rc = std.c.send(fd, bytes[sent..].ptr, bytes.len - sent, send_flags);
            if (rc >= 0) {
                sent += @intCast(rc);
                continue;
            }
            switch (std.c.errno(rc)) {
                .INTR => {},
                .AGAIN => if (!try waitFor(fd, std.c.POLL.OUT, connect_timeout_ms)) return error.ConnectionClosed,
                else => return error.ConnectionClosed,
            }
        }
        self.last_sent_ms = monotonicMs();
    }
};

const Packet = struct {
    /// The control packet type (high nibble of the first byte).
    kind: u4,
    flags: u4,
    body: []const u8,
    /// Header and body.
    len: usize,
};

/// A complete packet at the start of `bytes`, or null if more is needed.
fn parsePacket(bytes: []const u8) Error!?Packet {
    if (bytes.len < 2) return null;
    var remaining: usize = 0;
    var multiplier: usize = 1;
    var index: usize = 1;
    while (true) : (index += 1) {
        if (index > 4) return error.ProtocolViolation;
        if (index >= bytes.len) return null;
        const byte = bytes[index];
        remaining += @as(usize, byte & 0x7f) * multiplier;
        multiplier *= 128;
        if (byte & 0x80 == 0) break;
    }
    if (remaining > max_packet_bytes) return error.PacketTooLarge;
    const header = index + 1;
    if (bytes.len < header + remaining) return null;
    return .{ .kind = @intCast(bytes[0] >> 4), .flags = @intCast(bytes[0] & 0x0f), .body = bytes[header .. header + remaining], .len = header + remaining };
}

fn parsePublish(packet: Packet) Error!source_mod.Message {
    const qos = (packet.flags >> 1) & 0x03;
    if (qos > 1) return error.ProtocolViolation;
    const body = packet.body;
    if (body.len < 2) return error.ProtocolViolation;
    const topic_len = std.mem.readInt(u16, body[0..2], .big);
    var pos: usize = 2 + topic_len;
    if (body.len < pos) return error.ProtocolViolation;
    const topic = body[2..pos];
    var token: ?u64 = null;
    if (qos == 1) {
        if (body.len < pos + 2) return error.ProtocolViolation;
        token = std.mem.readInt(u16, body[pos..][0..2], .big);
        pos += 2;
    }
    return .{ .topic = topic, .payload = body[pos..], .qos = @intCast(qos), .retained = packet.flags & 1 != 0, .ack_token = token };
}

fn writeLength(w: *std.Io.Writer, value: usize) !void {
    var remaining = value;
    while (true) {
        var byte: u8 = @intCast(remaining % 128);
        remaining /= 128;
        if (remaining > 0) byte |= 0x80;
        try w.writeByte(byte);
        if (remaining == 0) return;
    }
}

fn writeString(w: *std.Io.Writer, value: []const u8) !void {
    try w.writeInt(u16, @intCast(value.len), .big);
    try w.writeAll(value);
}

fn encodeConnect(w: *std.Io.Writer, client_id: []const u8, keepalive_s: u16, clean_session: bool) !void {
    try w.writeByte(0x10);
    try writeLength(w, 10 + 2 + client_id.len);
    try writeString(w, "MQTT");
    try w.writeByte(4); // protocol level 3.1.1
    try w.writeByte(if (clean_session) 0x02 else 0x00);
    try w.writeInt(u16, keepalive_s, .big);
    try writeString(w, client_id);
}

fn encodeSubscribe(w: *std.Io.Writer, packet_id: u16, topics: []const []const u8, qos: u1) !void {
    var length: usize = 2;
    for (topics) |topic| length += 2 + topic.len + 1;
    try w.writeByte(0x82);
    try writeLength(w, length);
    try w.writeInt(u16, packet_id, .big);
    for (topics) |topic| {
        try writeString(w, topic);
        try w.writeByte(qos);
    }
}

/// Wait until `fd` is ready for `events`; false on timeout.
fn waitFor(fd: std.c.fd_t, events: i16, timeout_ms: i32) Error!bool {
    var fds = [1]std.c.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    const rc = std.c.poll(&fds, 1, timeout_ms);
    if (rc < 0) return switch (std.c.errno(rc)) {
        .INTR => false,
        else => error.SocketFailed,
    };
    if (rc == 0) return false;
    // Readable with an error or hang-up: let recv/send report it.
    return true;
}

/// Resolve `host` and connect to the first address that answers within
/// the timeout. The socket is left non-blocking.
fn connectTcp(host: [:0]const u8, port: u16, timeout_ms: i32) Error!std.c.fd_t {
    var port_buffer: [6]u8 = undefined;
    const port_text = std.fmt.bufPrintSentinel(&port_buffer, "{d}", .{port}, 0) catch unreachable;
    var hints = std.mem.zeroes(std.c.addrinfo);
    hints.family = std.c.AF.UNSPEC;
    hints.socktype = std.c.SOCK.STREAM;
    var result: ?*std.c.addrinfo = null;
    if (@backingInt(std.c.getaddrinfo(host.ptr, port_text.ptr, &hints, &result)) != 0) return error.UnknownHostName;
    const list = result orelse return error.UnknownHostName;
    defer std.c.freeaddrinfo(list);

    var failure: Error = error.ConnectionRefused;
    var item: ?*std.c.addrinfo = list;
    while (item) |info| : (item = info.next) {
        const address = info.addr orelse continue;
        const fd = socket(@intCast(info.family), @intCast(info.socktype), @intCast(info.protocol));
        if (fd < 0) {
            failure = error.SocketFailed;
            continue;
        }
        if (attempt(fd, address, info.addrlen, timeout_ms)) |_| return fd else |err| {
            _ = std.c.close(fd);
            failure = err;
        }
    }
    return failure;
}

fn attempt(fd: std.c.fd_t, address: *const std.c.sockaddr, length: std.c.socklen_t, timeout_ms: i32) Error!void {
    const flags = std.c.fcntl(fd, std.c.F.GETFL);
    if (flags < 0) return error.SocketFailed;
    const nonblock: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
    if (std.c.fcntl(fd, std.c.F.SETFL, flags | nonblock) < 0) return error.SocketFailed;
    if (builtin.os.tag.isDarwin()) {
        const one: c_int = 1;
        _ = std.c.setsockopt(fd, std.c.SOL.SOCKET, std.c.SO.NOSIGPIPE, &one, @sizeOf(c_int));
    }
    const rc = std.c.connect(fd, address, length);
    if (rc == 0) return;
    switch (std.c.errno(rc)) {
        .INPROGRESS, .INTR => {},
        .CONNREFUSED => return error.ConnectionRefused,
        else => return error.SocketFailed,
    }
    if (!try waitFor(fd, std.c.POLL.OUT, timeout_ms)) return error.ConnectTimeout;
    var code: c_int = 0;
    var code_len: std.c.socklen_t = @sizeOf(c_int);
    if (std.c.getsockopt(fd, std.c.SOL.SOCKET, std.c.SO.ERROR, &code, &code_len) != 0) return error.SocketFailed;
    if (code == 0) return;
    const errno_value: std.c.E = @fromBackingInt(@as(u16, @intCast(code)));
    return switch (errno_value) {
        .CONNREFUSED => error.ConnectionRefused,
        .TIMEDOUT => error.ConnectTimeout,
        else => error.SocketFailed,
    };
}

fn monotonicMs() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * std.time.ms_per_s + @divFloor(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

test "packets encode and parse as MQTT 3.1.1" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try encodeConnect(&out.writer, "abc", 30, false);
    try std.testing.expectEqualSlices(u8, "\x10\x0f\x00\x04MQTT\x04\x00\x00\x1e\x00\x03abc", out.written());
    out.clearRetainingCapacity();
    try encodeSubscribe(&out.writer, 1, &.{ "a/#", "b" }, 1);
    try std.testing.expectEqualSlices(u8, "\x82\x0c\x00\x01\x00\x03a/#\x01\x00\x01b\x01", out.written());

    try std.testing.expectEqual(@as(?Packet, null), try parsePacket("\x30"));
    try std.testing.expectEqual(@as(?Packet, null), try parsePacket("\x32\x09\x00\x01t"));
    const publish = (try parsePacket("\x32\x08\x00\x01t\x00\x07hi!" ++ "\xd0\x00")).?;
    try std.testing.expectEqual(@as(u4, 3), publish.kind);
    try std.testing.expectEqual(@as(usize, 10), publish.len);
    const message = try parsePublish(publish);
    try std.testing.expectEqualStrings("t", message.topic);
    try std.testing.expectEqualStrings("hi!", message.payload);
    try std.testing.expectEqual(@as(?u64, 7), message.ack_token);
    const retained = try parsePublish((try parsePacket("\x31\x04\x00\x01tx")).?);
    try std.testing.expect(retained.retained and retained.ack_token == null);
    try std.testing.expectEqualStrings("x", retained.payload);
    try std.testing.expectError(error.PacketTooLarge, parsePacket("\x30\xff\xff\xff\x7f"));
    try std.testing.expectError(error.ProtocolViolation, parsePublish((try parsePacket("\x34\x03\x00\x01t")).?));
}
