const std = @import("std");
const outbox = @import("../repository/impl/outbox_repository.zig");
const transport_mod = @import("transport.zig");

pub const Mock = struct {
    allocator: std.mem.Allocator,
    result: transport_mod.PublishResult,
    captured: ?outbox.Event = null,

    pub fn init(allocator: std.mem.Allocator, result: transport_mod.PublishResult) Mock {
        return .{ .allocator = allocator, .result = result };
    }

    pub fn deinit(self: *Mock) void {
        if (self.captured) |*event| event.deinit(self.allocator);
        self.captured = null;
    }

    pub fn transport(self: *Mock) transport_mod.Transport {
        return .{ .context = self, .publish_fn = publish };
    }

    fn publish(context: *anyopaque, event: outbox.Event) transport_mod.PublishResult {
        const self: *Mock = @ptrCast(@alignCast(context));
        if (self.captured) |*previous| previous.deinit(self.allocator);
        self.captured = copyEvent(self.allocator, event) catch return .retryable;
        return self.result;
    }
};

fn copyEvent(allocator: std.mem.Allocator, event: outbox.Event) !outbox.Event {
    var copy = outbox.Event{
        .tenant_id = &.{},
        .event_id = &.{},
        .destination = &.{},
        .event_type = &.{},
        .aggregate_id = &.{},
        .payload = &.{},
        .attempts = event.attempts,
        .available_at_ms = event.available_at_ms,
        .created_at_ms = event.created_at_ms,
        .lease_token = &.{},
        .lease_expires_at_ms = event.lease_expires_at_ms,
    };
    errdefer copy.deinit(allocator);
    copy.event_id = try allocator.dupe(u8, event.event_id);
    copy.tenant_id = try allocator.dupe(u8, event.tenant_id);
    copy.destination = try allocator.dupe(u8, event.destination);
    copy.event_type = try allocator.dupe(u8, event.event_type);
    copy.aggregate_id = try allocator.dupe(u8, event.aggregate_id);
    copy.payload = try allocator.dupe(u8, event.payload);
    copy.lease_token = try allocator.dupe(u8, event.lease_token);
    return copy;
}

test "mock transport passes retryable and permanent results through" {
    var retry = Mock.init(std.testing.allocator, .retryable);
    defer retry.deinit();
    var permanent = Mock.init(std.testing.allocator, .permanent);
    defer permanent.deinit();
    var event = @import("transport.zig").testEvent();
    defer event.deinit(std.testing.allocator);
    try std.testing.expectEqual(.retryable, retry.transport().publish(event));
    try std.testing.expectEqual(.permanent, permanent.transport().publish(event));
}
