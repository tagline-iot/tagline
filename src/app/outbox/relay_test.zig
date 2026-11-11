const std = @import("std");

const app_mod = @import("../../app.zig");
const outbox = @import("../repository/impl/outbox_repository.zig");
const relay_mod = @import("relay.zig");
const uv_mod = @import("../../lib/uv.zig");
const transport_mod = @import("transport.zig");

const Publisher = struct {
    attempts: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    published: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    fail_first: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn transport(self: *Publisher) transport_mod.Transport {
        return .{ .context = self, .publish_fn = publish };
    }

    fn publish(context: *anyopaque, _: outbox.Event) transport_mod.PublishResult {
        const self: *Publisher = @ptrCast(@alignCast(context));
        _ = self.attempts.fetchAdd(1, .release);
        if (self.fail_first.swap(false, .acq_rel)) return .retryable;
        _ = self.published.fetchAdd(1, .release);
        return .acknowledged;
    }
};

fn insertEvent(app: *app_mod.App, id: []const u8) !void {
    const stmt = try app.db().prepare(
        "INSERT INTO outbox(event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) " ++
            "VALUES(?, 'topic', 'updated', 'aggregate', X'01', 0, 0);",
    );
    defer stmt.deinit();
    stmt.bindText(1, id);
    try stmt.expectDone();
}

fn waitFor(loop: uv_mod.Loop, publisher: *Publisher, expected: usize) !void {
    for (0..200) |_| {
        try loop.run(.nowait);
        if (publisher.published.load(.acquire) >= expected) return;
        var remaining: std.c.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
        while (std.c.nanosleep(&remaining, &remaining) != 0) {}
    }
    return error.TestTimeout;
}

test "relay coalesces lifecycle wakeups and drains bounded batches" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "relay.db" });
    defer std.testing.allocator.free(path);
    var app = try app_mod.App.init(std.testing.allocator, path);
    defer app.deinit();

    try insertEvent(&app, "one");
    try insertEvent(&app, "two");
    try insertEvent(&app, "three");

    var publisher = Publisher{};
    const loop = try uv_mod.Loop.default();
    var relay = try relay_mod.Relay.init(std.testing.allocator, loop, app.db(), publisher.transport(), .{
        .scan_interval_ms = 1_000,
        .batch_limit = 1,
        .lease_duration_ms = 1_000,
    });
    defer relay.deinit();

    // These calls are explicitly part of the public lifecycle contract.
    relay.wake();
    relay.stop();
    relay.stop();

    try relay.start();
    relay.wake();
    relay.wake();
    try waitFor(loop, &publisher, 1);
    try std.testing.expectEqual(@as(usize, 1), publisher.published.load(.acquire));

    relay.wake();
    try waitFor(loop, &publisher, 2);
    relay.wake();
    try waitFor(loop, &publisher, 3);
    try std.testing.expectEqual(@as(usize, 3), publisher.published.load(.acquire));

    relay.stop();
    relay.wake();
}

test "relay rejects invalid scheduling bounds before allocating handles" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "relay.db" });
    defer std.testing.allocator.free(path);
    var app = try app_mod.App.init(std.testing.allocator, path);
    defer app.deinit();
    const loop = try uv_mod.Loop.default();
    var publisher = Publisher{};

    try std.testing.expectError(error.InvalidScanInterval, relay_mod.Relay.init(
        std.testing.allocator,
        loop,
        app.db(),
        publisher.transport(),
        .{ .scan_interval_ms = 0 },
    ));
    try std.testing.expectError(error.InvalidBatchLimit, relay_mod.Relay.init(
        std.testing.allocator,
        loop,
        app.db(),
        publisher.transport(),
        .{ .batch_limit = outbox.max_batch_size + 1 },
    ));
    try std.testing.expectError(error.InvalidLeaseDuration, relay_mod.Relay.init(
        std.testing.allocator,
        loop,
        app.db(),
        publisher.transport(),
        .{ .lease_duration_ms = 0 },
    ));
}

test "relay does not acknowledge a failed publish and recovers it after lease expiry" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "relay.db" });
    defer std.testing.allocator.free(path);
    var app = try app_mod.App.init(std.testing.allocator, path);
    defer app.deinit();
    try insertEvent(&app, "retry-event");

    var publisher = Publisher{};
    publisher.fail_first.store(true, .release);
    const loop = try uv_mod.Loop.default();
    var relay = try relay_mod.Relay.init(std.testing.allocator, loop, app.db(), publisher.transport(), .{
        .scan_interval_ms = 2,
        .batch_limit = 1,
        .lease_duration_ms = 5,
    });
    defer relay.deinit();
    try relay.start();
    relay.wake();

    for (0..200) |_| {
        try loop.run(.nowait);
        if (publisher.attempts.load(.acquire) >= 1) break;
        var remaining: std.c.timespec = .{ .sec = 0, .nsec = std.time.ns_per_ms };
        while (std.c.nanosleep(&remaining, &remaining) != 0) {}
    }
    try std.testing.expectEqual(@as(usize, 0), publisher.published.load(.acquire));
    try waitFor(loop, &publisher, 1);
    try std.testing.expect(publisher.attempts.load(.acquire) >= 2);

    const state = try app.db().prepare("SELECT state FROM outbox WHERE event_id = 'retry-event';");
    defer state.deinit();
    try state.expectRow();
    try std.testing.expectEqualStrings("delivered", state.readText(0).?);
}
