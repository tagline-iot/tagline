const std = @import("std");

const app_mod = @import("../../app.zig");
const db_mod = @import("../../lib/db.zig");
const outbox = @import("../repository/impl/outbox_repository.zig");
const relay_mod = @import("relay.zig");
const uv_mod = @import("../../lib/uv.zig");
const transport_mod = @import("transport.zig");

const Publisher = struct {
    attempts: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    published: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    fail_first: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    result: transport_mod.PublishResult = .acknowledged,

    fn transport(self: *Publisher) transport_mod.Transport {
        return .{ .context = self, .publish_fn = publish };
    }

    fn publish(context: *anyopaque, _: outbox.Event) transport_mod.PublishResult {
        const self: *Publisher = @ptrCast(@alignCast(context));
        _ = self.attempts.fetchAdd(1, .release);
        if (self.fail_first.swap(false, .acq_rel)) return .retryable;
        if (self.result != .acknowledged) return self.result;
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

fn sleepNs(duration: u64) void {
    var remaining: std.c.timespec = .{ .sec = @intCast(duration / std.time.ns_per_s), .nsec = @intCast(duration % std.time.ns_per_s) };
    while (std.c.nanosleep(&remaining, &remaining) != 0) {}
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

test "relay initialization validates retry policy without sampling jitter" {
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
    var calls: usize = 0;
    const jitter = struct {
        fn sample(context: ?*anyopaque, _: i64) !i64 {
            const calls_ptr: *usize = @ptrCast(@alignCast(context.?));
            calls_ptr.* += 1;
            return error.JitterShouldNotBeSampled;
        }
    }.sample;

    var relay = try relay_mod.Relay.init(std.testing.allocator, loop, app.db(), publisher.transport(), .{
        .jitter = jitter,
        .jitter_context = &calls,
    });
    defer relay.deinit();
    try std.testing.expectEqual(@as(usize, 0), calls);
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
        .retry_base_delay_ms = 1,
        .retry_max_delay_ms = 1,
        .retry_jitter_ms = 0,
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
    const metrics = relay.metrics();
    try std.testing.expectEqual(@as(u64, 2), metrics.attempts);
    try std.testing.expectEqual(@as(u64, 1), metrics.acknowledgements);
    try std.testing.expectEqual(@as(u64, 1), metrics.retryable_failures);
    try std.testing.expectEqual(@as(u64, 0), metrics.dead_letters);
}

test "relay schedules the first retry from the persisted attempt count" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "relay.db" });
    defer std.testing.allocator.free(path);
    var app = try app_mod.App.init(std.testing.allocator, path);
    defer app.deinit();
    try insertEvent(&app, "first-retry");

    var publisher = Publisher{ .result = .retryable };
    const loop = try uv_mod.Loop.default();
    const clock = struct {
        fn now(_: ?*anyopaque) i64 {
            return 100;
        }
    }.now;
    const jitter = struct {
        fn sample(_: ?*anyopaque, _: i64) !i64 {
            return 0;
        }
    }.sample;
    var relay = try relay_mod.Relay.init(std.testing.allocator, loop, app.db(), publisher.transport(), .{
        .scan_interval_ms = 1_000,
        .batch_limit = 1,
        .lease_duration_ms = 1_000,
        .retry_base_delay_ms = 10,
        .retry_max_delay_ms = 100,
        .retry_jitter_ms = 0,
        .clock = clock,
        .jitter = jitter,
    });
    defer relay.deinit();
    try relay.start();
    relay.wake();

    for (0..100) |_| {
        try loop.run(.nowait);
        if (relay.metrics().retryable_failures == 1) break;
        sleepNs(std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(u64, 1), relay.metrics().retryable_failures);

    const row = try app.db().prepare("SELECT state, attempts, available_at_ms FROM outbox WHERE event_id = 'first-retry';");
    defer row.deinit();
    try row.expectRow();
    try std.testing.expectEqualStrings("pending", row.readText(0).?);
    try std.testing.expectEqual(@as(i64, 1), row.readInt64(1));
    try std.testing.expectEqual(@as(i64, 110), row.readInt64(2));
}

test "relay retry delay is bounded, overflow-safe, and jitter-injectable" {
    const zeroJitter = struct {
        fn get(_: ?*anyopaque, _: i64) !i64 {
            return 0;
        }
    }.get;
    const fixedJitter = struct {
        fn get(_: ?*anyopaque, max: i64) !i64 {
            return max;
        }
    }.get;
    const policy = relay_mod.RetryPolicy{ .base_delay_ms = 10, .max_delay_ms = 25, .jitter_ms = 5, .max_attempts = 4 };
    try std.testing.expectEqual(@as(i64, 10), try relay_mod.retryDelay(policy, 1, zeroJitter, null));
    try std.testing.expectEqual(@as(i64, 25), try relay_mod.retryDelay(policy, 3, fixedJitter, null));
    try std.testing.expectEqual(@as(i64, 25), try relay_mod.retryDelay(policy, 100, zeroJitter, null));
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), try relay_mod.retryDelay(.{
        .base_delay_ms = std.math.maxInt(i64) / 2 + 1,
        .max_delay_ms = std.math.maxInt(i64),
        .jitter_ms = 0,
        .max_attempts = 2,
    }, 2, zeroJitter, null));
    try std.testing.expectError(error.InvalidJitter, relay_mod.retryDelay(policy, 1, struct {
        fn get(_: ?*anyopaque, max: i64) !i64 {
            return max + 1;
        }
    }.get, null));
    try std.testing.expectError(error.InvalidAttempt, relay_mod.retryDelay(policy, 0, zeroJitter, null));
}

test "relay retry delay propagates jitter-source failure" {
    const policy = relay_mod.RetryPolicy{ .base_delay_ms = 10, .max_delay_ms = 100, .jitter_ms = 5, .max_attempts = 4 };
    const failingJitter = struct {
        fn get(_: ?*anyopaque, _: i64) !i64 {
            return error.RandomSourceUnavailable;
        }
    }.get;
    try std.testing.expectError(error.RandomSourceUnavailable, relay_mod.retryDelay(policy, 1, failingJitter, null));
}

test "relay default jitter varies within its configured bound" {
    const config = relay_mod.Config{};
    var first: ?i64 = null;
    var varied = false;
    for (0..64) |_| {
        const value = try config.jitter(config.jitter_context, config.retry_jitter_ms);
        try std.testing.expect(value >= 0 and value <= config.retry_jitter_ms);
        if (first) |initial| {
            if (value != initial) varied = true;
        } else {
            first = value;
        }
    }
    try std.testing.expect(varied);
}

test "relay records permanent failures and queue backpressure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "relay.db" });
    defer std.testing.allocator.free(path);
    var app = try app_mod.App.init(std.testing.allocator, path);
    defer app.deinit();
    try insertEvent(&app, "permanent");
    var publisher = Publisher{ .result = .permanent };
    const loop = try uv_mod.Loop.default();
    var relay = try relay_mod.Relay.init(std.testing.allocator, loop, app.db(), publisher.transport(), .{ .scan_interval_ms = 2, .batch_limit = 1, .lease_duration_ms = 100, .max_queue_depth = 10 });
    defer relay.deinit();
    try relay.start();
    relay.wake();
    for (0..100) |_| {
        try loop.run(.nowait);
        if (relay.metrics().permanent_failures == 1) break;
        sleepNs(std.time.ns_per_ms);
    }
    const metrics = relay.metrics();
    try std.testing.expectEqual(@as(u64, 1), metrics.attempts);
    try std.testing.expectEqual(@as(u64, 1), metrics.permanent_failures);
    try std.testing.expectEqual(@as(u64, 1), metrics.dead_letters);

    relay.stop();
    try insertEvent(&app, "queued");
    var blocked_publisher = Publisher{};
    const blocked_loop = try uv_mod.Loop.default();
    var blocked = try relay_mod.Relay.init(std.testing.allocator, blocked_loop, app.db(), blocked_publisher.transport(), .{ .scan_interval_ms = 2, .batch_limit = 1, .lease_duration_ms = 100, .max_queue_depth = 1 });
    defer blocked.deinit();
    try blocked.start();
    blocked.wake();
    for (0..20) |_| {
        try blocked_loop.run(.nowait);
        if (blocked.metrics().queue_limit_rejections != 0) break;
        sleepNs(std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(u64, 1), blocked.metrics().queue_limit_rejections);
    try std.testing.expectEqual(@as(u64, 0), blocked.metrics().attempts);
    const queued_state = try app.db().prepare("SELECT state FROM outbox WHERE event_id = 'queued';");
    defer queued_state.deinit();
    try queued_state.expectRow();
    try std.testing.expectEqualStrings("pending", queued_state.readText(0).?);
}

test "relay counts a fenced delivery result as a stale update" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "relay.db" });
    defer std.testing.allocator.free(path);
    var app = try app_mod.App.init(std.testing.allocator, path);
    defer app.deinit();
    try insertEvent(&app, "stale-result");

    const FencedPublisher = struct {
        database: *db_mod.Db,

        fn transport(self: *@This()) transport_mod.Transport {
            return .{ .context = self, .publish_fn = publish };
        }

        fn publish(context: *anyopaque, event: outbox.Event) transport_mod.PublishResult {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = outbox.Repository.init(self.database).acknowledgeDelivered(event.event_id, event.lease_token, 1) catch {};
            return .acknowledged;
        }
    };
    var publisher = FencedPublisher{ .database = app.db() };
    const loop = try uv_mod.Loop.default();
    var relay = try relay_mod.Relay.init(std.testing.allocator, loop, app.db(), publisher.transport(), .{
        .scan_interval_ms = 2,
        .batch_limit = 1,
        .lease_duration_ms = 100,
    });
    defer relay.deinit();
    try relay.start();
    relay.wake();
    for (0..100) |_| {
        try loop.run(.nowait);
        if (relay.metrics().stale_updates == 1) break;
        sleepNs(std.time.ns_per_ms);
    }

    const metrics = relay.metrics();
    try std.testing.expectEqual(@as(u64, 1), metrics.attempts);
    try std.testing.expectEqual(@as(u64, 0), metrics.acknowledgements);
    try std.testing.expectEqual(@as(u64, 1), metrics.stale_updates);
}

test "relay dead-letters a retryable result at the attempt limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "relay.db" });
    defer std.testing.allocator.free(path);
    var app = try app_mod.App.init(std.testing.allocator, path);
    defer app.deinit();
    try insertEvent(&app, "exhausted");

    var publisher = Publisher{ .result = .retryable };
    const loop = try uv_mod.Loop.default();
    var relay = try relay_mod.Relay.init(std.testing.allocator, loop, app.db(), publisher.transport(), .{
        .scan_interval_ms = 2,
        .batch_limit = 1,
        .lease_duration_ms = 100,
        .max_attempts = 1,
        .retry_jitter_ms = 0,
    });
    defer relay.deinit();
    try relay.start();
    relay.wake();
    for (0..100) |_| {
        try loop.run(.nowait);
        if (relay.metrics().dead_letters == 1) break;
        sleepNs(std.time.ns_per_ms);
    }
    const metrics = relay.metrics();
    try std.testing.expectEqual(@as(u64, 1), metrics.attempts);
    try std.testing.expectEqual(@as(u64, 1), metrics.retryable_failures);
    try std.testing.expectEqual(@as(u64, 1), metrics.dead_letters);
    const row = try app.db().prepare("SELECT state, last_error FROM outbox WHERE event_id = 'exhausted';");
    defer row.deinit();
    try row.expectRow();
    try std.testing.expectEqualStrings("dead", row.readText(0).?);
    try std.testing.expectEqualStrings("maximum retry attempts exceeded", row.readText(1).?);
}
