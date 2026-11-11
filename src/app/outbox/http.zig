const std = @import("std");
const outbox = @import("../repository/impl/outbox_repository.zig");
const transport_mod = @import("transport.zig");

/// HTTP publisher. Destinations are `http://host[:port]/path` URLs. The
/// request is POST with the event payload as an octet-stream and identity in
/// X-Event-ID, X-Event-Type, and X-Aggregate-ID headers. Only 2xx acknowledges;
/// timeout, connection, 408, 429, and 5xx are retryable.
pub const Publisher = struct {
    factory: Factory,
    factory_context: ?*anyopaque = null,

    pub const Factory = *const fn (*anyopaque, []const u8, u16) anyerror!transport_mod.Stream;

    pub fn transport(self: *Publisher) transport_mod.Transport {
        return .{ .context = self, .publish_fn = publishErased };
    }

    fn publishErased(context: *anyopaque, event: outbox.Event) transport_mod.PublishResult {
        return @as(*Publisher, @ptrCast(@alignCast(context))).publish(event);
    }

    pub fn publish(self: *Publisher, event: outbox.Event) transport_mod.PublishResult {
        const target = parseUrl(event.destination) catch return .permanent;
        if (!validHeaderValue(event.event_id) or !validHeaderValue(event.event_type) or !validHeaderValue(event.aggregate_id)) return .permanent;
        var stream = self.factory(self.factory_context orelse self, target.host, target.port) catch return .retryable;
        defer stream.close();
        var request: std.ArrayList(u8) = .empty;
        defer request.deinit(std.heap.page_allocator);
        const host_header = if (target.port == 80)
            std.fmt.allocPrint(std.heap.page_allocator, "{s}", .{target.host}) catch return .retryable
        else
            std.fmt.allocPrint(std.heap.page_allocator, "{s}:{d}", .{ target.host, target.port }) catch return .retryable;
        defer std.heap.page_allocator.free(host_header);
        const headers = std.fmt.allocPrint(std.heap.page_allocator, "POST {s} HTTP/1.1\r\nHost: {s}\r\nContent-Type: application/octet-stream\r\nContent-Length: {d}\r\nX-Event-ID: {s}\r\nX-Event-Type: {s}\r\nX-Aggregate-ID: {s}\r\n\r\n", .{ target.path, host_header, event.payload.len, event.event_id, event.event_type, event.aggregate_id }) catch return .retryable;
        defer std.heap.page_allocator.free(headers);
        request.appendSlice(std.heap.page_allocator, headers) catch return .retryable;
        request.appendSlice(std.heap.page_allocator, event.payload) catch return .retryable;
        transport_mod.writeAll(stream, request.items) catch return .retryable;

        var response: [4096]u8 = undefined;
        var used: usize = 0;
        while (used < response.len) {
            const count = stream.read(response[used..]) catch return .retryable;
            if (count == 0) break;
            used += count;
            if (std.mem.indexOf(u8, response[0..used], "\r\n\r\n") != null) break;
        }
        const status = parseStatus(response[0..used]) catch return .retryable;
        return classifyStatus(status);
    }
};

const Target = struct { host: []const u8, port: u16, path: []const u8 };

fn parseUrl(url: []const u8) !Target {
    const prefix = "http://";
    if (!std.mem.startsWith(u8, url, prefix)) return error.UnsupportedUrl;
    const authority_start = prefix.len;
    const slash = std.mem.indexOfScalarPos(u8, url, authority_start, '/') orelse return error.InvalidUrl;
    const authority = url[authority_start..slash];
    if (authority.len == 0 or std.mem.indexOfScalar(u8, authority, '@') != null) return error.InvalidUrl;
    if (!validRequestField(authority) or !validRequestField(url[slash..])) return error.InvalidUrl;
    var host = authority;
    var port: u16 = 80;
    if (std.mem.indexOfScalar(u8, authority, ':')) |colon| {
        // This slice supports only host[:port] authorities.  In particular,
        // do not reinterpret a second colon as part of the hostname: IPv6
        // literals are not part of this adapter's destination grammar.
        if (std.mem.indexOfScalarPos(u8, authority, colon + 1, ':') != null) {
            return error.InvalidUrl;
        }
        host = authority[0..colon];
        port = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch return error.InvalidUrl;
        if (port == 0) return error.InvalidUrl;
    }
    if (host.len == 0) return error.InvalidUrl;
    return .{ .host = host, .port = port, .path = url[slash..] };
}

fn validRequestField(value: []const u8) bool {
    for (value) |character| {
        if (character <= 0x20 or character == 0x7f) return false;
    }
    return true;
}

fn validHeaderValue(value: []const u8) bool {
    return validRequestField(value);
}

fn parseStatus(response: []const u8) !u16 {
    const line_end = std.mem.indexOf(u8, response, "\r\n") orelse return error.MalformedResponse;
    const line = response[0..line_end];
    const protocol_len: usize = if (std.mem.startsWith(u8, line, "HTTP/1.1 ")) 9 else if (std.mem.startsWith(u8, line, "HTTP/1.0 ")) 9 else return error.MalformedResponse;
    if (line.len < protocol_len + 3) return error.MalformedResponse;
    const code = line[protocol_len .. protocol_len + 3];
    for (code) |character| if (character < '0' or character > '9') return error.MalformedResponse;
    if (line.len <= protocol_len + 3 or line[protocol_len + 3] != ' ') return error.MalformedResponse;
    return std.fmt.parseInt(u16, code, 10) catch error.MalformedResponse;
}

fn classifyStatus(status: u16) transport_mod.PublishResult {
    if (status >= 200 and status < 300) return .acknowledged;
    if (status == 408 or status == 429 or status >= 500) return .retryable;
    return .permanent;
}

test "HTTP publisher validates destination and classifies status" {
    var scripted = Scripted.init("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n");
    defer scripted.written.deinit(std.testing.allocator);
    var publisher = Publisher{ .factory = scriptedFactory, .factory_context = &scripted };
    var event = @import("transport.zig").testEvent();
    defer event.deinit(std.testing.allocator);
    std.testing.allocator.free(event.destination);
    event.destination = try std.testing.allocator.dupe(u8, "http://example.test:8080/events");
    try std.testing.expectEqual(.acknowledged, publisher.publish(event));
    try std.testing.expect(scripted.closed);
    try std.testing.expect(std.mem.indexOf(u8, scripted.written.items, "POST /events HTTP/1.1") != null);
    try std.testing.expect(std.mem.indexOf(u8, scripted.written.items, "\x01\x02\x00") != null);
    try std.testing.expectEqual(@as(u16, 8080), (try parseUrl("http://example.test:8080/events")).port);
    try std.testing.expectError(error.UnsupportedUrl, parseUrl("https://example.test/events"));
    try std.testing.expectEqual(@as(u16, 204), try parseStatus("HTTP/1.1 204 No Content\r\n\r\n"));
    try std.testing.expectEqual(.retryable, classifyStatus(408));
    try std.testing.expectEqual(.retryable, classifyStatus(503));
    try std.testing.expectEqual(.permanent, classifyStatus(302));
    try std.testing.expectEqual(.permanent, classifyStatus(404));
}

const Scripted = struct {
    response: []const u8,
    response_pos: usize = 0,
    written: std.ArrayList(u8) = .empty,
    closed: bool = false,

    fn init(response: []const u8) Scripted {
        return .{ .response = response };
    }
};

fn scriptedFactory(context: *anyopaque, _: []const u8, _: u16) anyerror!transport_mod.Stream {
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
