const std = @import("std");

const db_mod = @import("../../lib/db.zig");
const time_mod = @import("../../lib/time.zig");
const uv_mod = @import("../../lib/uv.zig");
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
        const async_memory = try allocator.create(uv_mod.c.uv_async_t);
        errdefer allocator.destroy(async_memory);
        self.async_handle = try uv_mod.Async.init(async_memory, loop, onAsync);
        errdefer {
            self.async_handle.?.close(null);
            loop.run(.nowait) catch {};
        }

        const timer_memory = try allocator.create(uv_mod.c.uv_timer_t);
        errdefer allocator.destroy(timer_memory);
        self.timer = try uv_mod.Timer.init(timer_memory, loop);
        errdefer {
            self.timer.?.close();
            self.async_handle.?.close(null);
            loop.run(.nowait) catch {};
        }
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
        if (self.timer) |timer| timer.setData(self);
        if (self.async_handle) |async_handle| async_handle.setData(self);
        self.mutex.unlock(self.io_backend.io());
        if (self.timer) |timer| {
            timer.closeWith(onTimerClosed);
            self.timer = null;
        }
        if (self.async_handle) |async_handle| {
            async_handle.close(onAsyncClosed);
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

    fn onAsyncClosed(raw_handle: ?*uv_mod.c.uv_handle_t) callconv(.c) void {
        const handle: *uv_mod.c.uv_async_t = @ptrCast(@alignCast(raw_handle.?));
        const self: *Relay = @ptrCast(@alignCast(handle.data.?));
        self.allocator.destroy(handle);
    }

    fn onTimerClosed(raw_handle: ?*uv_mod.c.uv_handle_t) callconv(.c) void {
        const handle: *uv_mod.c.uv_timer_t = @ptrCast(@alignCast(raw_handle.?));
        const self: *Relay = @ptrCast(@alignCast(handle.data.?));
        self.allocator.destroy(handle);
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
    const timer_memory = try std.testing.allocator.create(uv_mod.c.uv_timer_t);
    defer std.testing.allocator.destroy(timer_memory);
    const Heartbeat = struct {
        fn tick(timer: *uv_mod.Timer) void {
            const value: *usize = @ptrCast(@alignCast(timer.getData(usize).?));
            value.* += 1;
        }
    };
    var heartbeat_timer = try uv_mod.Timer.init(timer_memory, loop);
    heartbeat_timer.setData(&heartbeat);
    try heartbeat_timer.start(Heartbeat.tick, 1, 1);
    defer {
        heartbeat_timer.close();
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
