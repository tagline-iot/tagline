const std = @import("std");

const db_mod = @import("../../lib/db.zig");
const time_mod = @import("../../lib/time.zig");
const uv_mod = @import("uv");
const outbox = @import("../repository/impl/outbox_repository.zig");
const transport_mod = @import("transport.zig");

const TestPublisher = struct {
    published: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    worker_thread: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    fn transport(self: *TestPublisher) transport_mod.Transport {
        return .{ .context = self, .publish_fn = publish };
    }

    fn publish(context: *anyopaque, _: outbox.Event) transport_mod.PublishResult {
        const self: *TestPublisher = @ptrCast(@alignCast(context));
        self.worker_thread.store(@intCast(std.Thread.getCurrentId()), .release);
        sleepNs(20 * std.time.ns_per_ms);
        _ = self.published.fetchAdd(1, .release);
        return .acknowledged;
    }
};

fn sleepNs(duration: u64) void {
    var remaining: std.c.timespec = .{
        .sec = @intCast(duration / std.time.ns_per_s),
        .nsec = @intCast(duration % std.time.ns_per_s),
    };
    while (std.c.nanosleep(&remaining, &remaining) != 0) {}
}

pub const Config = struct {
    tenant_id: []const u8 = "",
    scan_interval_ms: u64 = 1_000,
    batch_limit: usize = 10,
    lease_duration_ms: i64 = 30_000,
    retry_base_delay_ms: i64 = 1_000,
    retry_max_delay_ms: i64 = 60_000,
    retry_jitter_ms: i64 = 250,
    max_attempts: i64 = 5,
    max_queue_depth: usize = 10_000,
    clock: *const fn (?*anyopaque) i64 = defaultClock,
    clock_context: ?*anyopaque = null,
    jitter: *const fn (?*anyopaque, i64) anyerror!i64 = defaultJitter,
    jitter_context: ?*anyopaque = null,
};

pub const MetricsSnapshot = struct {
    attempts: u64,
    acknowledgements: u64,
    retryable_failures: u64,
    permanent_failures: u64,
    dead_letters: u64,
    stale_updates: u64,
    queue_limit_rejections: u64,
};

pub const RetryPolicy = struct {
    base_delay_ms: i64,
    max_delay_ms: i64,
    jitter_ms: i64,
    max_attempts: i64,
};

pub fn validateRetryPolicy(policy: RetryPolicy) !void {
    if (policy.base_delay_ms <= 0 or policy.max_delay_ms < policy.base_delay_ms or policy.jitter_ms < 0 or policy.max_attempts <= 0) return error.InvalidRetryPolicy;
}

pub fn retryDelay(policy: RetryPolicy, attempt: i64, jitter: *const fn (?*anyopaque, i64) anyerror!i64, context: ?*anyopaque) !i64 {
    try validateRetryPolicy(policy);
    if (attempt <= 0) return error.InvalidAttempt;
    var delay = policy.base_delay_ms;
    var remaining = attempt - 1;
    while (remaining > 0 and delay < policy.max_delay_ms) : (remaining -= 1) {
        if (delay > @divFloor(policy.max_delay_ms, 2)) {
            delay = policy.max_delay_ms;
        } else {
            delay *= 2;
        }
    }
    const jitter_value = try jitter(context, policy.jitter_ms);
    if (jitter_value < 0 or jitter_value > policy.jitter_ms) return error.InvalidJitter;
    if (delay > policy.max_delay_ms - jitter_value) return policy.max_delay_ms;
    return delay + jitter_value;
}

pub const Relay = struct {
    allocator: std.mem.Allocator,
    io_backend: std.Io.Threaded,
    loop: uv_mod.Loop,
    database: *db_mod.Db,
    transport: transport_mod.Transport,
    config: Config,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    pending: bool = false,
    stopping: bool = false,
    started: bool = false,
    joined: bool = false,
    deinitialized: bool = false,
    worker: ?std.Thread = null,
    async_handle: ?uv_mod.Async = null,
    timer: ?uv_mod.Timer = null,
    attempts: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    acknowledgements: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    retryable_failures: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    permanent_failures: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    dead_letters: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    stale_updates: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    queue_limit_rejections: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub fn init(
        allocator: std.mem.Allocator,
        loop: uv_mod.Loop,
        database: *db_mod.Db,
        transport: transport_mod.Transport,
        config: Config,
    ) !Relay {
        if (config.scan_interval_ms == 0) return error.InvalidScanInterval;
        if (config.tenant_id.len == 0) return error.InvalidTenantId;
        if (config.batch_limit == 0 or config.batch_limit > outbox.max_batch_size) return error.InvalidBatchLimit;
        if (config.lease_duration_ms <= 0 or config.lease_duration_ms > outbox.max_lease_duration_ms) return error.InvalidLeaseDuration;
        try validateRetryPolicy(.{
            .base_delay_ms = config.retry_base_delay_ms,
            .max_delay_ms = config.retry_max_delay_ms,
            .jitter_ms = config.retry_jitter_ms,
            .max_attempts = config.max_attempts,
        });
        if (config.max_queue_depth == 0) return error.InvalidQueueDepth;

        var self = Relay{
            .allocator = allocator,
            .io_backend = std.Io.Threaded.init(allocator, .{}),
            .loop = loop,
            .database = database,
            .transport = transport,
            .config = config,
        };
        errdefer self.io_backend.deinit();
        self.async_handle = try uv_mod.Async.create(allocator, loop, onAsync);
        errdefer {
            self.async_handle.?.destroy();
            loop.run(.nowait) catch {};
        }
        self.timer = try uv_mod.Timer.create(allocator, loop);
        return self;
    }

    pub fn start(self: *Relay) !void {
        self.mutex.lockUncancelable(self.io_backend.io());
        if (self.started) {
            self.mutex.unlock(self.io_backend.io());
            return error.RelayAlreadyStarted;
        }
        if (self.stopping) {
            self.mutex.unlock(self.io_backend.io());
            return error.RelayStopped;
        }
        self.async_handle.?.setData(self);
        self.timer.?.setData(self);
        self.worker = std.Thread.spawn(.{}, workerMain, .{self}) catch |err| {
            self.mutex.unlock(self.io_backend.io());
            return err;
        };
        self.started = true;
        self.mutex.unlock(self.io_backend.io());

        self.timer.?.start(onTimer, self.config.scan_interval_ms, self.config.scan_interval_ms) catch |err| {
            self.stop();
            return err;
        };
    }

    /// Coalesces with an outstanding scan and is safe before start and after stop.
    pub fn wake(self: *Relay) void {
        self.mutex.lockUncancelable(self.io_backend.io());
        if (!self.stopping) {
            self.pending = true;
            self.condition.signal(self.io_backend.io());
            if (self.async_handle) |async_handle| async_handle.send() catch {};
        }
        self.mutex.unlock(self.io_backend.io());
    }

    pub fn metrics(self: *const Relay) MetricsSnapshot {
        return .{
            .attempts = self.attempts.load(.acquire),
            .acknowledgements = self.acknowledgements.load(.acquire),
            .retryable_failures = self.retryable_failures.load(.acquire),
            .permanent_failures = self.permanent_failures.load(.acquire),
            .dead_letters = self.dead_letters.load(.acquire),
            .stale_updates = self.stale_updates.load(.acquire),
            .queue_limit_rejections = self.queue_limit_rejections.load(.acquire),
        };
    }

    pub fn stop(self: *Relay) void {
        self.mutex.lockUncancelable(self.io_backend.io());
        if (!self.started or self.joined) {
            self.mutex.unlock(self.io_backend.io());
            return;
        }
        self.stopping = true;
        self.condition.broadcast(self.io_backend.io());
        const worker = self.worker.?;
        self.mutex.unlock(self.io_backend.io());

        worker.join();
        self.mutex.lockUncancelable(self.io_backend.io());
        self.joined = true;
        self.worker = null;
        self.mutex.unlock(self.io_backend.io());
    }

    pub fn deinit(self: *Relay) void {
        if (self.deinitialized) return;
        self.stop();
        self.mutex.lockUncancelable(self.io_backend.io());
        self.stopping = true;
        self.mutex.unlock(self.io_backend.io());
        if (self.timer) |timer| {
            timer.destroy();
            self.timer = null;
        }
        if (self.async_handle) |async_handle| {
            async_handle.destroy();
            self.async_handle = null;
        }
        self.loop.run(.nowait) catch {};
        self.io_backend.deinit();
        self.deinitialized = true;
    }

    fn signalWorker(self: *Relay) void {
        self.mutex.lockUncancelable(self.io_backend.io());
        if (!self.stopping) {
            self.pending = true;
            self.condition.signal(self.io_backend.io());
        }
        self.mutex.unlock(self.io_backend.io());
    }

    fn workerMain(self: *Relay) void {
        while (true) {
            self.mutex.lockUncancelable(self.io_backend.io());
            while (!self.pending and !self.stopping) self.condition.waitUncancelable(self.io_backend.io(), &self.mutex);
            if (self.stopping) {
                self.mutex.unlock(self.io_backend.io());
                return;
            }
            self.pending = false;
            self.mutex.unlock(self.io_backend.io());
            self.scan();
        }
    }

    fn scan(self: *Relay) void {
        const now = self.config.clock(self.config.clock_context);
        _ = outbox.Repository.init(self.database).recoverExpired(self.config.tenant_id, now) catch return;
        var batch = outbox.Repository.init(self.database).claimReadyBounded(
            self.allocator,
            self.config.tenant_id,
            now,
            self.config.batch_limit,
            self.config.lease_duration_ms,
            self.config.max_queue_depth,
        ) catch |err| {
            if (err == error.QueueLimitReached) _ = self.queue_limit_rejections.fetchAdd(1, .release);
            return;
        };
        defer batch.deinit(self.allocator);

        for (batch.events) |event| {
            _ = self.attempts.fetchAdd(1, .release);
            const result = self.transport.publish(event);
            const repository = outbox.Repository.init(self.database);
            switch (result) {
                .acknowledged => {
                    const updated = repository.acknowledgeDelivered(event.tenant_id, event.event_id, event.lease_token, self.config.clock(self.config.clock_context)) catch false;
                    if (updated) _ = self.acknowledgements.fetchAdd(1, .release) else _ = self.stale_updates.fetchAdd(1, .release);
                },
                // Each outcome is persisted before any metric moves, so a
                // reader that observes a metric also observes the row state.
                // Failure counters move before dead_letters/stale_updates.
                .retryable => {
                    const current_attempt = if (event.attempts == std.math.maxInt(i64)) self.config.max_attempts else event.attempts + 1;
                    if (current_attempt >= self.config.max_attempts) {
                        const updated = repository.deadLetter(event.tenant_id, event.event_id, event.lease_token, "maximum retry attempts exceeded") catch false;
                        _ = self.retryable_failures.fetchAdd(1, .release);
                        if (updated) _ = self.dead_letters.fetchAdd(1, .release) else _ = self.stale_updates.fetchAdd(1, .release);
                    } else {
                        const delay = retryDelay(.{
                            .base_delay_ms = self.config.retry_base_delay_ms,
                            .max_delay_ms = self.config.retry_max_delay_ms,
                            .jitter_ms = self.config.retry_jitter_ms,
                            .max_attempts = self.config.max_attempts,
                        }, current_attempt, self.config.jitter, self.config.jitter_context) catch {
                            _ = self.retryable_failures.fetchAdd(1, .release);
                            continue;
                        };
                        const available = if (now > std.math.maxInt(i64) - delay) std.math.maxInt(i64) else now + delay;
                        const updated = repository.scheduleRetry(event.tenant_id, event.event_id, event.lease_token, available, "retryable publish failure") catch false;
                        _ = self.retryable_failures.fetchAdd(1, .release);
                        if (!updated) _ = self.stale_updates.fetchAdd(1, .release);
                    }
                },
                .permanent => {
                    const updated = repository.deadLetter(event.tenant_id, event.event_id, event.lease_token, "permanent publish failure") catch false;
                    _ = self.permanent_failures.fetchAdd(1, .release);
                    if (updated) _ = self.dead_letters.fetchAdd(1, .release) else _ = self.stale_updates.fetchAdd(1, .release);
                },
            }
        }
    }

    fn onAsync(async_handle: *uv_mod.Async) void {
        if (async_handle.getData(Relay)) |self| self.signalWorker();
    }

    fn onTimer(timer: *uv_mod.Timer) void {
        if (timer.getData(Relay)) |self| self.signalWorker();
    }
};

fn defaultClock(_: ?*anyopaque) i64 {
    return time_mod.milliTimestamp();
}

fn defaultJitter(_: ?*anyopaque, max_jitter_ms: i64) !i64 {
    if (max_jitter_ms == 0) return 0;
    var bytes: [@sizeOf(u64)]u8 = undefined;
    std.c.arc4random_buf(&bytes, bytes.len);
    const random_value = std.mem.readInt(u64, &bytes, .little);
    return @intCast(random_value % (@as(u64, @intCast(max_jitter_ms)) + 1));
}

test "relay wakeup claims and acknowledges on a worker while loop remains responsive" {
    const app_mod = @import("../../app.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "relay.db" });
    defer std.testing.allocator.free(path);
    var app = try app_mod.App.init(std.testing.allocator, path);
    defer app.deinit();
    const insert = try app.db().prepare("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', 'relay-event', 'topic', 'updated', 'aggregate', X'01', 0, 0);");
    defer insert.deinit();
    try insert.expectDone();

    var publisher = TestPublisher{};
    var loop = try uv_mod.Loop.default();
    var relay = try Relay.init(std.testing.allocator, loop, app.db(), publisher.transport(), .{ .tenant_id = "tenant-a", .scan_interval_ms = 5, .batch_limit = 1, .lease_duration_ms = 1_000 });
    defer relay.deinit();
    try relay.start();
    relay.wake();

    var heartbeat: usize = 0;
    const Heartbeat = struct {
        fn tick(timer: *uv_mod.Timer) void {
            const value: *usize = @ptrCast(@alignCast(timer.getData(usize).?));
            value.* += 1;
        }
    };
    var heartbeat_timer = try uv_mod.Timer.create(std.testing.allocator, loop);
    heartbeat_timer.setData(&heartbeat);
    try heartbeat_timer.start(Heartbeat.tick, 1, 1);
    defer {
        heartbeat_timer.destroy();
        loop.run(.nowait) catch {};
    }
    for (0..100) |_| {
        try loop.run(.nowait);
        if (publisher.published.load(.acquire) != 0) break;
        sleepNs(1 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(usize, 1), publisher.published.load(.acquire));
    try std.testing.expect(heartbeat > 0);
    try std.testing.expect(publisher.worker_thread.load(.acquire) != @as(usize, @intCast(std.Thread.getCurrentId())));

    const second = try app.db().prepare("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', 'timer-event', 'topic', 'updated', 'aggregate', X'02', 0, 0);");
    defer second.deinit();
    try second.expectDone();
    for (0..100) |_| {
        try loop.run(.nowait);
        if (publisher.published.load(.acquire) == 2) break;
        sleepNs(1 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(usize, 2), publisher.published.load(.acquire));
    relay.stop();
}

const test_app_mod = @import("../../app.zig");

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

const IdempotentRecorder = struct {
    calls: usize = 0,
    unique_events: usize = 0,
    event_id: ?[]u8 = null,
    payload: ?[]u8 = null,

    fn deinit(self: *IdempotentRecorder) void {
        if (self.event_id) |value| std.testing.allocator.free(value);
        if (self.payload) |value| std.testing.allocator.free(value);
        self.* = .{};
    }

    fn transport(self: *IdempotentRecorder) transport_mod.Transport {
        return .{ .context = self, .publish_fn = publish };
    }

    fn publish(context: *anyopaque, event: outbox.Event) transport_mod.PublishResult {
        const self: *IdempotentRecorder = @ptrCast(@alignCast(context));
        self.calls += 1;
        if (self.event_id) |first_id| {
            if (std.mem.eql(u8, first_id, event.event_id) and std.mem.eql(u8, self.payload.?, event.payload)) return .acknowledged;
            return .permanent;
        }
        self.event_id = std.testing.allocator.dupe(u8, event.event_id) catch return .retryable;
        self.payload = std.testing.allocator.dupe(u8, event.payload) catch return .retryable;
        self.unique_events = 1;
        return .acknowledged;
    }
};

const CommitFault = struct {
    calls: usize = 0,

    fn inject(context: ?*anyopaque, point: db_mod.FaultPoint) !void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        if (point == .commit) {
            self.calls += 1;
            return error.FaultInjected;
        }
    }
};

fn insertEvent(app: *test_app_mod.App, id: []const u8) !void {
    const stmt = try app.db().prepare(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) " ++
            "VALUES('tenant-a', ?, 'topic', 'updated', 'aggregate', X'01', 0, 0);",
    );
    defer stmt.deinit();
    try stmt.bindText(1, id);
    try stmt.expectDone();
}

fn insertBinaryEvent(app: *test_app_mod.App, id: []const u8, payload: []const u8) !void {
    const digits = "0123456789ABCDEF";
    const hex = try std.testing.allocator.alloc(u8, payload.len * 2);
    defer std.testing.allocator.free(hex);
    for (payload, 0..) |byte, index| {
        hex[index * 2] = digits[byte >> 4];
        hex[index * 2 + 1] = digits[byte & 0x0f];
    }
    const sql = try std.fmt.allocPrint(
        std.testing.allocator,
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', '{s}', 'topic', 'updated', 'aggregate', X'{s}', 0, 0);",
        .{ id, hex },
    );
    defer std.testing.allocator.free(sql);
    const stmt = try app.db().prepare(sql);
    defer stmt.deinit();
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

fn test_sleepNs(duration: u64) void {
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
    var app = try test_app_mod.App.init(std.testing.allocator, path);
    defer app.deinit();

    try insertEvent(&app, "one");
    try insertEvent(&app, "two");
    try insertEvent(&app, "three");

    var publisher = Publisher{};
    const loop = try uv_mod.Loop.default();
    var relay = try Relay.init(std.testing.allocator, loop, app.db(), publisher.transport(), .{
        .tenant_id = "tenant-a",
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
    var app = try test_app_mod.App.init(std.testing.allocator, path);
    defer app.deinit();
    const loop = try uv_mod.Loop.default();
    var publisher = Publisher{};

    try std.testing.expectError(error.InvalidScanInterval, Relay.init(
        std.testing.allocator,
        loop,
        app.db(),
        publisher.transport(),
        .{ .tenant_id = "tenant-a", .scan_interval_ms = 0 },
    ));
    try std.testing.expectError(error.InvalidBatchLimit, Relay.init(
        std.testing.allocator,
        loop,
        app.db(),
        publisher.transport(),
        .{ .tenant_id = "tenant-a", .batch_limit = outbox.max_batch_size + 1 },
    ));
    try std.testing.expectError(error.InvalidLeaseDuration, Relay.init(
        std.testing.allocator,
        loop,
        app.db(),
        publisher.transport(),
        .{ .tenant_id = "tenant-a", .lease_duration_ms = 0 },
    ));
}

test "relay initialization validates retry policy without sampling jitter" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "relay.db" });
    defer std.testing.allocator.free(path);
    var app = try test_app_mod.App.init(std.testing.allocator, path);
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

    var relay = try Relay.init(std.testing.allocator, loop, app.db(), publisher.transport(), .{
        .tenant_id = "tenant-a",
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
    var app = try test_app_mod.App.init(std.testing.allocator, path);
    defer app.deinit();
    try insertEvent(&app, "retry-event");

    var publisher = Publisher{};
    publisher.fail_first.store(true, .release);
    const loop = try uv_mod.Loop.default();
    var relay = try Relay.init(std.testing.allocator, loop, app.db(), publisher.transport(), .{
        .tenant_id = "tenant-a",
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
    // The publisher counts before the relay commits the acknowledgement and
    // bumps its metric; wait for the relay's side too.
    for (0..200) |_| {
        if (relay.metrics().acknowledgements >= 1) break;
        try loop.run(.nowait);
        test_sleepNs(std.time.ns_per_ms);
    }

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
    var app = try test_app_mod.App.init(std.testing.allocator, path);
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
    var relay = try Relay.init(std.testing.allocator, loop, app.db(), publisher.transport(), .{
        .tenant_id = "tenant-a",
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
        test_sleepNs(std.time.ns_per_ms);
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
    const policy = RetryPolicy{ .base_delay_ms = 10, .max_delay_ms = 25, .jitter_ms = 5, .max_attempts = 4 };
    try std.testing.expectEqual(@as(i64, 10), try retryDelay(policy, 1, zeroJitter, null));
    try std.testing.expectEqual(@as(i64, 25), try retryDelay(policy, 3, fixedJitter, null));
    try std.testing.expectEqual(@as(i64, 25), try retryDelay(policy, 100, zeroJitter, null));
    try std.testing.expectEqual(@as(i64, std.math.maxInt(i64)), try retryDelay(.{
        .base_delay_ms = std.math.maxInt(i64) / 2 + 1,
        .max_delay_ms = std.math.maxInt(i64),
        .jitter_ms = 0,
        .max_attempts = 2,
    }, 2, zeroJitter, null));
    try std.testing.expectError(error.InvalidJitter, retryDelay(policy, 1, struct {
        fn get(_: ?*anyopaque, max: i64) !i64 {
            return max + 1;
        }
    }.get, null));
    try std.testing.expectError(error.InvalidAttempt, retryDelay(policy, 0, zeroJitter, null));
}

test "relay retry delay propagates jitter-source failure" {
    const policy = RetryPolicy{ .base_delay_ms = 10, .max_delay_ms = 100, .jitter_ms = 5, .max_attempts = 4 };
    const failingJitter = struct {
        fn get(_: ?*anyopaque, _: i64) !i64 {
            return error.RandomSourceUnavailable;
        }
    }.get;
    try std.testing.expectError(error.RandomSourceUnavailable, retryDelay(policy, 1, failingJitter, null));
}

test "relay default jitter varies within its configured bound" {
    const config = Config{ .tenant_id = "tenant-a" };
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
    var app = try test_app_mod.App.init(std.testing.allocator, path);
    defer app.deinit();
    try insertEvent(&app, "permanent");
    var publisher = Publisher{ .result = .permanent };
    const loop = try uv_mod.Loop.default();
    var relay = try Relay.init(std.testing.allocator, loop, app.db(), publisher.transport(), .{ .tenant_id = "tenant-a", .scan_interval_ms = 2, .batch_limit = 1, .lease_duration_ms = 100, .max_queue_depth = 10 });
    defer relay.deinit();
    try relay.start();
    relay.wake();
    for (0..100) |_| {
        try loop.run(.nowait);
        // dead_letters is recorded after permanent_failures, on the relay thread.
        if (relay.metrics().dead_letters == 1) break;
        test_sleepNs(std.time.ns_per_ms);
    }
    const metrics = relay.metrics();
    try std.testing.expectEqual(@as(u64, 1), metrics.attempts);
    try std.testing.expectEqual(@as(u64, 1), metrics.permanent_failures);
    try std.testing.expectEqual(@as(u64, 1), metrics.dead_letters);

    relay.stop();
    try insertEvent(&app, "queued");
    var blocked_publisher = Publisher{};
    const blocked_loop = try uv_mod.Loop.default();
    var blocked = try Relay.init(std.testing.allocator, blocked_loop, app.db(), blocked_publisher.transport(), .{ .tenant_id = "tenant-a", .scan_interval_ms = 2, .batch_limit = 1, .lease_duration_ms = 100, .max_queue_depth = 1 });
    defer blocked.deinit();
    try blocked.start();
    blocked.wake();
    for (0..20) |_| {
        try blocked_loop.run(.nowait);
        if (blocked.metrics().queue_limit_rejections != 0) break;
        test_sleepNs(std.time.ns_per_ms);
    }
    // The scan timer keeps firing on the relay thread, so later scans may add
    // more rejections; only require that backpressure rejected without publishing.
    const blocked_metrics = blocked.metrics();
    try std.testing.expect(blocked_metrics.queue_limit_rejections >= 1);
    try std.testing.expectEqual(@as(u64, 0), blocked_metrics.attempts);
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
    var app = try test_app_mod.App.init(std.testing.allocator, path);
    defer app.deinit();
    try insertEvent(&app, "stale-result");

    const FencedPublisher = struct {
        database: *db_mod.Db,

        fn transport(self: *@This()) transport_mod.Transport {
            return .{ .context = self, .publish_fn = publish };
        }

        fn publish(context: *anyopaque, event: outbox.Event) transport_mod.PublishResult {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = outbox.Repository.init(self.database).acknowledgeDelivered(event.tenant_id, event.event_id, event.lease_token, 1) catch {};
            return .acknowledged;
        }
    };
    var publisher = FencedPublisher{ .database = app.db() };
    const loop = try uv_mod.Loop.default();
    var relay = try Relay.init(std.testing.allocator, loop, app.db(), publisher.transport(), .{
        .tenant_id = "tenant-a",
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
        test_sleepNs(std.time.ns_per_ms);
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
    var app = try test_app_mod.App.init(std.testing.allocator, path);
    defer app.deinit();
    try insertEvent(&app, "exhausted");

    var publisher = Publisher{ .result = .retryable };
    const loop = try uv_mod.Loop.default();
    var relay = try Relay.init(std.testing.allocator, loop, app.db(), publisher.transport(), .{
        .tenant_id = "tenant-a",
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
        test_sleepNs(std.time.ns_per_ms);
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

test "outbox crash before publish recovers the committed event unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "fault-before-publish.db" });
    defer std.testing.allocator.free(path);
    const payload = [_]u8{ 0, 0xff, 0x10, 0x80 };

    {
        var app = try test_app_mod.App.init(std.testing.allocator, path);
        defer app.deinit();
        try insertBinaryEvent(&app, "fault-event", &payload);
        var first = try outbox.Repository.init(app.db()).claimReady(std.testing.allocator, "tenant-a", 0, 1, 10);
        defer first.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), first.events.len);
        try std.testing.expectEqualSlices(u8, &payload, first.events[0].payload);
    }

    var reopened = try test_app_mod.App.init(std.testing.allocator, path);
    defer reopened.deinit();
    try std.testing.expectEqual(@as(usize, 1), try outbox.Repository.init(reopened.db()).recoverExpired("tenant-a", 10));
    var recovered = try outbox.Repository.init(reopened.db()).claimReady(std.testing.allocator, "tenant-a", 10, 1, 10);
    defer recovered.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("fault-event", recovered.events[0].event_id);
    try std.testing.expectEqualSlices(u8, &payload, recovered.events[0].payload);
}

test "outbox fault before and after commit preserve atomic outcomes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "fault-commit.db" });
    defer std.testing.allocator.free(path);
    const payload = [_]u8{ 0, 0xff, 0x20, 0x80 };

    var fault = CommitFault{};
    {
        var app = try test_app_mod.App.init(std.testing.allocator, path);
        defer app.deinit();

        var before_commit = try app.db().beginTransaction();
        const before_db = before_commit.db();
        try before_db.exec(
            "INSERT INTO users(name, password_hash) VALUES('fault-before-commit', 'hash');" ++
                "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', 'fault-before-commit', 'topic', 'updated', 'aggregate', X'00FF2080', 0, 0);",
        );
        try std.testing.expectError(error.FaultInjected, before_commit.commitWithFault(CommitFault.inject, &fault));
        try std.testing.expectEqual(@as(usize, 1), fault.calls);

        const absent = try app.db().prepare("SELECT COUNT(*) FROM outbox WHERE event_id = 'fault-before-commit';");
        defer absent.deinit();
        try absent.expectRow();
        try std.testing.expectEqual(@as(i64, 0), absent.readInt64(0));

        var after_commit = try app.db().beginTransaction();
        const after_db = after_commit.db();
        try after_db.exec(
            "INSERT INTO users(name, password_hash) VALUES('fault-after-commit', 'hash');" ++
                "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', 'fault-after-commit', 'topic', 'updated', 'aggregate', X'00FF2080', 0, 0);",
        );
        try after_commit.commit();
    }

    var reopened = try test_app_mod.App.init(std.testing.allocator, path);
    defer reopened.deinit();
    const durable = try reopened.db().prepare(
        "SELECT users.name, outbox.payload FROM users JOIN outbox ON outbox.aggregate_id = 'aggregate' WHERE outbox.event_id = 'fault-after-commit';",
    );
    defer durable.deinit();
    try durable.expectRow();
    try std.testing.expectEqualStrings("fault-after-commit", durable.readText(0).?);
    try std.testing.expectEqualSlices(u8, &payload, durable.readBlob(1).?);
    try std.testing.expect(durable.step() == .done);
}

test "outbox crash after transport acknowledgement safely republishes duplicate" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "fault-after-ack.db" });
    defer std.testing.allocator.free(path);
    const payload = [_]u8{ 0x01, 0, 0xfe, 0x7f };

    var recorder = IdempotentRecorder{};
    defer recorder.deinit();
    {
        var app = try test_app_mod.App.init(std.testing.allocator, path);
        defer app.deinit();
        try insertBinaryEvent(&app, "duplicate-event", &payload);
        var first = try outbox.Repository.init(app.db()).claimReady(std.testing.allocator, "tenant-a", 0, 1, 10);
        defer first.deinit(std.testing.allocator);
        try std.testing.expectEqual(.acknowledged, recorder.transport().publish(first.events[0]));
        // The simulated stop is after the transport accepted the event and before
        // the conditional delivered-state transaction is attempted.
    }

    var reopened = try test_app_mod.App.init(std.testing.allocator, path);
    defer reopened.deinit();
    try std.testing.expectEqual(@as(usize, 1), try outbox.Repository.init(reopened.db()).recoverExpired("tenant-a", 10));
    var second = try outbox.Repository.init(reopened.db()).claimReady(std.testing.allocator, "tenant-a", 10, 1, 10);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(.acknowledged, recorder.transport().publish(second.events[0]));
    try std.testing.expectEqual(@as(usize, 2), recorder.calls);
    try std.testing.expectEqual(@as(usize, 1), recorder.unique_events);
    try std.testing.expectEqualSlices(u8, &payload, recorder.payload.?);
    try std.testing.expect(try outbox.Repository.init(reopened.db()).acknowledgeDelivered(
        "tenant-a",
        second.events[0].event_id,
        second.events[0].lease_token,
        11,
    ));
    const state = try reopened.db().prepare("SELECT state FROM outbox WHERE event_id = 'duplicate-event';");
    defer state.deinit();
    try state.expectRow();
    try std.testing.expectEqualStrings("delivered", state.readText(0).?);
}
