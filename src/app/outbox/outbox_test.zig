const std = @import("std");
const http = @import("http.zig");
const mqtt = @import("mqtt.zig");
const mock = @import("mock.zig");
const transport = @import("transport.zig");

const Scripted = struct {
    response: []const u8,
    response_pos: usize = 0,
    written: std.ArrayList(u8) = .empty,
    read_limit: usize = std.math.maxInt(usize),
    write_limit: usize = std.math.maxInt(usize),
    fail_read: bool = false,
    timeout_read: bool = false,
    fail_write: bool = false,
    closed: bool = false,

    fn init(response: []const u8) Scripted {
        return .{ .response = response };
    }

    fn deinit(self: *Scripted) void {
        self.written.deinit(std.testing.allocator);
    }

    fn stream(self: *Scripted) transport.Stream {
        return .{
            .context = self,
            .read_fn = read,
            .write_fn = write,
            .close_fn = close,
        };
    }

    fn read(context: *anyopaque, buffer: []u8) anyerror!usize {
        const self: *Scripted = @ptrCast(@alignCast(context));
        if (self.timeout_read) return transport.Error.Timeout;
        if (self.fail_read) return error.ConnectionClosed;
        if (self.response_pos == self.response.len) return 0;
        const count = @min(@min(buffer.len, self.read_limit), self.response.len - self.response_pos);
        @memcpy(buffer[0..count], self.response[self.response_pos .. self.response_pos + count]);
        self.response_pos += count;
        return count;
    }

    fn write(context: *anyopaque, bytes: []const u8) anyerror!usize {
        const self: *Scripted = @ptrCast(@alignCast(context));
        if (self.fail_write) return error.ConnectionClosed;
        const count = @min(bytes.len, self.write_limit);
        try self.written.appendSlice(std.testing.allocator, bytes[0..count]);
        return count;
    }

    fn close(context: *anyopaque) void {
        const self: *Scripted = @ptrCast(@alignCast(context));
        self.closed = true;
    }
};

fn httpFactory(context: *anyopaque, _: []const u8, _: u16) anyerror!transport.Stream {
    return (@as(*Scripted, @ptrCast(@alignCast(context)))).stream();
}

fn mqttFactory(context: *anyopaque) anyerror!transport.Stream {
    return (@as(*Scripted, @ptrCast(@alignCast(context)))).stream();
}

fn event() std.mem.Allocator.Error!@import("../repository/impl/outbox_repository.zig").Event {
    return transport.testEvent();
}

test "MQTT accepts fragmented wire I/O only after matching PUBACK" {
    var scripted = Scripted.init("\x20\x02\x00\x00\x40\x02\x00\x01");
    defer scripted.deinit();
    scripted.read_limit = 1;
    scripted.write_limit = 2;
    var publisher = mqtt.Publisher{ .factory = mqttFactory, .factory_context = &scripted };
    var claimed = try event();
    defer claimed.deinit(std.testing.allocator);

    try std.testing.expectEqual(.acknowledged, publisher.publish(claimed));
    try std.testing.expect(scripted.closed);
    try std.testing.expect(std.mem.indexOf(u8, scripted.written.items, "MQTT") != null);
    try std.testing.expect(std.mem.indexOf(u8, scripted.written.items, &[_]u8{ 1, 2, 0 }) != null);
}

test "MQTT rejects mismatched PUBACK and closes on truncated response" {
    var wrong_id = Scripted.init("\x20\x02\x00\x00\x40\x02\x00\x02");
    defer wrong_id.deinit();
    var wrong_publisher = mqtt.Publisher{ .factory = mqttFactory, .factory_context = &wrong_id };
    var claimed = try event();
    defer claimed.deinit(std.testing.allocator);
    try std.testing.expectEqual(.retryable, wrong_publisher.publish(claimed));
    try std.testing.expect(wrong_id.closed);

    var malformed_connack = Scripted.init("\x20\x01\x00");
    defer malformed_connack.deinit();
    var malformed_publisher = mqtt.Publisher{ .factory = mqttFactory, .factory_context = &malformed_connack };
    try std.testing.expectEqual(.retryable, malformed_publisher.publish(claimed));
    try std.testing.expect(malformed_connack.closed);

    var truncated = Scripted.init("\x20\x02\x00");
    defer truncated.deinit();
    var truncated_publisher = mqtt.Publisher{ .factory = mqttFactory, .factory_context = &truncated };
    try std.testing.expectEqual(.retryable, truncated_publisher.publish(claimed));
    try std.testing.expect(truncated.closed);
}

test "MQTT classifies malformed CONNACK as retryable and closes" {
    var malformed = Scripted.init("\x30\x02\x00\x00");
    defer malformed.deinit();
    var publisher = mqtt.Publisher{ .factory = mqttFactory, .factory_context = &malformed };
    var claimed = try event();
    defer claimed.deinit(std.testing.allocator);

    try std.testing.expectEqual(.retryable, publisher.publish(claimed));
    try std.testing.expect(malformed.closed);
}

test "MQTT rejects invalid topics before opening a stream" {
    var scripted = Scripted.init("");
    defer scripted.deinit();
    var publisher = mqtt.Publisher{ .factory = mqttFactory, .factory_context = &scripted };
    var claimed = try event();
    defer claimed.deinit(std.testing.allocator);
    std.testing.allocator.free(claimed.destination);
    claimed.destination = try std.testing.allocator.dupe(u8, "devices/#");

    try std.testing.expectEqual(.permanent, publisher.publish(claimed));
    try std.testing.expect(!scripted.closed);
    try std.testing.expectEqual(@as(usize, 0), scripted.written.items.len);

    std.testing.allocator.free(claimed.destination);
    claimed.destination = try std.testing.allocator.dupe(u8, "devices/one\x00suffix");
    try std.testing.expectEqual(.permanent, publisher.publish(claimed));
    try std.testing.expect(!scripted.closed);
    try std.testing.expectEqual(@as(usize, 0), scripted.written.items.len);
}

test "MQTT classifies connection and I/O failures as retryable and closes" {
    var write_failed = Scripted.init("\x20\x02\x00\x00");
    defer write_failed.deinit();
    write_failed.fail_write = true;
    var write_publisher = mqtt.Publisher{ .factory = mqttFactory, .factory_context = &write_failed };
    var claimed = try event();
    defer claimed.deinit(std.testing.allocator);
    try std.testing.expectEqual(.retryable, write_publisher.publish(claimed));
    try std.testing.expect(write_failed.closed);

    var read_failed = Scripted.init("\x20\x02\x00\x00");
    defer read_failed.deinit();
    read_failed.fail_read = true;
    var read_publisher = mqtt.Publisher{ .factory = mqttFactory, .factory_context = &read_failed };
    try std.testing.expectEqual(.retryable, read_publisher.publish(claimed));
    try std.testing.expect(read_failed.closed);
}

test "MQTT classifies timeout as retryable and closes" {
    var scripted = Scripted.init("");
    defer scripted.deinit();
    scripted.timeout_read = true;
    var publisher = mqtt.Publisher{ .factory = mqttFactory, .factory_context = &scripted };
    var claimed = try event();
    defer claimed.deinit(std.testing.allocator);

    try std.testing.expectEqual(.retryable, publisher.publish(claimed));
    try std.testing.expect(scripted.closed);
}

test "HTTP preserves binary request metadata with fragmented I/O" {
    var scripted = Scripted.init("HTTP/1.1 201 Created\r\nContent-Length: 0\r\n\r\n");
    defer scripted.deinit();
    scripted.read_limit = 2;
    scripted.write_limit = 3;
    var publisher = http.Publisher{ .factory = httpFactory, .factory_context = &scripted };
    var claimed = try event();
    defer claimed.deinit(std.testing.allocator);
    std.testing.allocator.free(claimed.destination);
    claimed.destination = try std.testing.allocator.dupe(u8, "http://example.test:8080/events");

    try std.testing.expectEqual(.acknowledged, publisher.publish(claimed));
    try std.testing.expect(scripted.closed);
    try std.testing.expect(std.mem.indexOf(u8, scripted.written.items, "X-Event-ID: event-1\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, scripted.written.items, "X-Event-Type: updated\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, scripted.written.items, "X-Aggregate-ID: aggregate-1\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, scripted.written.items, "Host: example.test:8080\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, scripted.written.items, "Content-Length: 3\r\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, scripted.written.items, "\r\n\r\n\x01\x02\x00"));
}

test "HTTP classifies malformed and retryable responses and always closes" {
    const cases = [_]struct { response: []const u8, expected: transport.PublishResult }{
        .{ .response = "garbage", .expected = .retryable },
        .{ .response = "HTTP/1.1 408 Request Timeout\r\n\r\n", .expected = .retryable },
        .{ .response = "HTTP/1.1 429 Too Many Requests\r\n\r\n", .expected = .retryable },
        .{ .response = "HTTP/1.1 503 Service Unavailable\r\n\r\n", .expected = .retryable },
        .{ .response = "HTTP/1.1 302 Found\r\n\r\n", .expected = .permanent },
        .{ .response = "HTTP/1.1 400 Bad Request\r\n\r\n", .expected = .permanent },
    };

    for (cases) |case| {
        var scripted = Scripted.init(case.response);
        defer scripted.deinit();
        var publisher = http.Publisher{ .factory = httpFactory, .factory_context = &scripted };
        var claimed = try event();
        defer claimed.deinit(std.testing.allocator);
        std.testing.allocator.free(claimed.destination);
        claimed.destination = try std.testing.allocator.dupe(u8, "http://example.test/events");

        try std.testing.expectEqual(case.expected, publisher.publish(claimed));
        try std.testing.expect(scripted.closed);
    }
}

test "HTTP classifies connection and I/O failures as retryable and preserves empty bodies" {
    var write_failed = Scripted.init("HTTP/1.1 204 No Content\r\n\r\n");
    defer write_failed.deinit();
    write_failed.fail_write = true;
    var write_publisher = http.Publisher{ .factory = httpFactory, .factory_context = &write_failed };
    var claimed = try event();
    defer claimed.deinit(std.testing.allocator);
    std.testing.allocator.free(claimed.destination);
    claimed.destination = try std.testing.allocator.dupe(u8, "http://example.test/events");
    std.testing.allocator.free(claimed.payload);
    claimed.payload = try std.testing.allocator.dupe(u8, "");
    try std.testing.expectEqual(.retryable, write_publisher.publish(claimed));
    try std.testing.expect(write_failed.closed);

    var read_failed = Scripted.init("HTTP/1.1 204 No Content\r\n\r\n");
    defer read_failed.deinit();
    read_failed.fail_read = true;
    var read_publisher = http.Publisher{ .factory = httpFactory, .factory_context = &read_failed };
    try std.testing.expectEqual(.retryable, read_publisher.publish(claimed));
    try std.testing.expect(read_failed.closed);

    var empty_success = Scripted.init("HTTP/1.1 204 No Content\r\n\r\n");
    defer empty_success.deinit();
    var empty_publisher = http.Publisher{ .factory = httpFactory, .factory_context = &empty_success };
    try std.testing.expectEqual(.acknowledged, empty_publisher.publish(claimed));
    try std.testing.expect(std.mem.endsWith(u8, empty_success.written.items, "Content-Length: 0\r\nX-Event-ID: event-1\r\nX-Event-Type: updated\r\nX-Aggregate-ID: aggregate-1\r\n\r\n"));
    try std.testing.expect(empty_success.closed);
}

test "HTTP classifies timeout as retryable and closes" {
    var scripted = Scripted.init("");
    defer scripted.deinit();
    scripted.timeout_read = true;
    var publisher = http.Publisher{ .factory = httpFactory, .factory_context = &scripted };
    var claimed = try event();
    defer claimed.deinit(std.testing.allocator);
    std.testing.allocator.free(claimed.destination);
    claimed.destination = try std.testing.allocator.dupe(u8, "http://example.test/events");

    try std.testing.expectEqual(.retryable, publisher.publish(claimed));
    try std.testing.expect(scripted.closed);
}

test "HTTP acknowledges only a valid status line" {
    const responses = [_][]const u8{
        "not-http 200 OK\r\n\r\n",
        "HTTP/1.1 20 OK\r\n\r\n",
        "HTTP/1.1 200X OK\r\n\r\n",
        "HTTP/1.1 200OK\r\n\r\n",
    };
    for (responses) |response| {
        var scripted = Scripted.init(response);
        defer scripted.deinit();
        var publisher = http.Publisher{ .factory = httpFactory, .factory_context = &scripted };
        var claimed = try event();
        defer claimed.deinit(std.testing.allocator);
        std.testing.allocator.free(claimed.destination);
        claimed.destination = try std.testing.allocator.dupe(u8, "http://example.test/events");
        try std.testing.expectEqual(.retryable, publisher.publish(claimed));
        try std.testing.expect(scripted.closed);
    }
}

test "HTTP publisher rejects unsupported and malformed destinations without opening a stream" {
    const destinations = [_][]const u8{
        "https://example.test/events",
        "http://example.test",
        "http://:8080/events",
        "http://example.test:not-a-port/events",
        "http://example.test:0/events",
        "http://example.test:80:90/events",
        "http://user@example.test/events",
        "http://example.test/events\r\nX-Injected: yes",
        "http://example.test/evil path",
    };

    for (destinations) |destination| {
        var scripted = Scripted.init("");
        defer scripted.deinit();
        var publisher = http.Publisher{ .factory = httpFactory, .factory_context = &scripted };
        var claimed = try event();
        defer claimed.deinit(std.testing.allocator);
        std.testing.allocator.free(claimed.destination);
        claimed.destination = try std.testing.allocator.dupe(u8, destination);

        try std.testing.expectEqual(.permanent, publisher.publish(claimed));
        try std.testing.expect(!scripted.closed);
        try std.testing.expectEqual(@as(usize, 0), scripted.written.items.len);
    }
}

test "HTTP rejects control characters in request fields before opening a stream" {
    const fields = [_]struct { field: enum { event_id, event_type, aggregate_id }, value: []const u8 }{
        .{ .field = .event_id, .value = "event-1\r\nX-Injected: yes" },
        .{ .field = .event_type, .value = "updated\nX-Injected: yes" },
        .{ .field = .aggregate_id, .value = "aggregate-1\r" },
    };
    for (fields) |test_case| {
        var scripted = Scripted.init("");
        defer scripted.deinit();
        var publisher = http.Publisher{ .factory = httpFactory, .factory_context = &scripted };
        var claimed = try event();
        defer claimed.deinit(std.testing.allocator);
        switch (test_case.field) {
            .event_id => {
                std.testing.allocator.free(claimed.event_id);
                claimed.event_id = try std.testing.allocator.dupe(u8, test_case.value);
            },
            .event_type => {
                std.testing.allocator.free(claimed.event_type);
                claimed.event_type = try std.testing.allocator.dupe(u8, test_case.value);
            },
            .aggregate_id => {
                std.testing.allocator.free(claimed.aggregate_id);
                claimed.aggregate_id = try std.testing.allocator.dupe(u8, test_case.value);
            },
        }
        try std.testing.expectEqual(.permanent, publisher.publish(claimed));
        try std.testing.expect(!scripted.closed);
        try std.testing.expectEqual(@as(usize, 0), scripted.written.items.len);
    }
}

test "mock transport deep-copies every retained event field" {
    var publisher = mock.Mock.init(std.testing.allocator, .acknowledged);
    defer publisher.deinit();
    var claimed = try event();
    defer claimed.deinit(std.testing.allocator);

    try std.testing.expectEqual(.acknowledged, publisher.transport().publish(claimed));
    @memset(claimed.event_id, 'x');
    @memset(claimed.destination, 'x');
    @memset(claimed.event_type, 'x');
    @memset(claimed.aggregate_id, 'x');
    @memset(claimed.payload, 0xff);
    @memset(claimed.lease_token, 'x');
    try std.testing.expectEqualStrings("event-1", publisher.captured.?.event_id);
    try std.testing.expectEqualStrings("topic", publisher.captured.?.destination);
    try std.testing.expectEqualStrings("updated", publisher.captured.?.event_type);
    try std.testing.expectEqualStrings("aggregate-1", publisher.captured.?.aggregate_id);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 2, 0 }, publisher.captured.?.payload);
    try std.testing.expectEqualStrings("lease-1", publisher.captured.?.lease_token);
}
