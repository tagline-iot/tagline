const std = @import("std");
const outbox = @import("../repository/impl/outbox_repository.zig");

/// The result of one publish attempt.  A transport never acknowledges the
/// outbox row; the relay uses `event_id` and `lease_token` after this call.
pub const PublishResult = enum {
    acknowledged,
    retryable,
    permanent,
    /// Not tried: whatever runs it has no room now. Tried again shortly,
    /// without counting as an attempt.
    deferred,
};

/// Stream providers use Timeout for an operation that exceeded their
/// configured deadline. Adapters classify it as retryable and always close
/// the stream through their deferred cleanup.
pub const Error = error{
    Timeout,
    TransportFailure,
};

/// A claimed event is borrowed for the duration of `publish` only.  A
/// publisher must copy anything it retains and must not use a database handle.
pub const Transport = struct {
    context: *anyopaque,
    publish_fn: *const fn (*anyopaque, outbox.Event) PublishResult,

    pub fn publish(self: Transport, event: outbox.Event) PublishResult {
        return self.publish_fn(self.context, event);
    }
};

/// Small synchronous byte-stream seam shared by the protocol adapters. The
/// production composition root can provide a socket-backed stream; providers
/// report a deadline through `Error.Timeout`. Tests use deterministic
/// in-memory streams and therefore never need a broker/service.
pub const Stream = struct {
    context: *anyopaque,
    read_fn: *const fn (*anyopaque, []u8) anyerror!usize,
    write_fn: *const fn (*anyopaque, []const u8) anyerror!usize,
    close_fn: *const fn (*anyopaque) void,

    pub fn read(self: Stream, buffer: []u8) anyerror!usize {
        return self.read_fn(self.context, buffer);
    }

    pub fn write(self: Stream, bytes: []const u8) anyerror!usize {
        return self.write_fn(self.context, bytes);
    }

    pub fn close(self: Stream) void {
        self.close_fn(self.context);
    }
};

pub fn writeAll(stream: Stream, bytes: []const u8) Error!void {
    var written: usize = 0;
    while (written < bytes.len) {
        const count = stream.write(bytes[written..]) catch return Error.TransportFailure;
        if (count == 0) return Error.TransportFailure;
        written += count;
    }
}

pub fn readExact(stream: Stream, buffer: []u8) Error!void {
    var read: usize = 0;
    while (read < buffer.len) {
        const count = stream.read(buffer[read..]) catch return Error.TransportFailure;
        if (count == 0) return Error.TransportFailure;
        read += count;
    }
}

test "transport contract keeps the event borrowed and results explicit" {
    const mock = @import("mock.zig");
    var publisher = mock.Mock.init(std.testing.allocator, .acknowledged);
    defer publisher.deinit();
    var event = testEvent();
    defer event.deinit(std.testing.allocator);

    try std.testing.expectEqual(.acknowledged, publisher.transport().publish(event));
    event.event_id[0] = 'X';
    try std.testing.expectEqualStrings("event-1", publisher.captured.?.event_id);
}

pub fn testEvent() outbox.Event {
    return .{
        .tenant_id = std.testing.allocator.dupe(u8, "tenant-a") catch unreachable,
        .event_id = std.testing.allocator.dupe(u8, "event-1") catch unreachable,
        .destination = std.testing.allocator.dupe(u8, "topic") catch unreachable,
        .event_type = std.testing.allocator.dupe(u8, "updated") catch unreachable,
        .aggregate_id = std.testing.allocator.dupe(u8, "aggregate-1") catch unreachable,
        .payload = std.testing.allocator.dupe(u8, &[_]u8{ 1, 2, 0 }) catch unreachable,
        .attempts = 1,
        .available_at_ms = 0,
        .created_at_ms = 0,
        .lease_token = std.testing.allocator.dupe(u8, "lease-1") catch unreachable,
        .lease_expires_at_ms = 100,
    };
}
