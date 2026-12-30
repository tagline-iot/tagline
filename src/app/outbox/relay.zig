//! Delivers a tenant's outbox on threads of its own.
//!
//! Events are delivered in the order they became available, by lane
//! (`Config.lane_sql`): one after the other within a lane, and up to
//! `Config.lanes` lanes at the same time, so an event that takes long holds
//! back its own lane only. By default everything is one lane.
//!
//! A relay looks for events when woken, when the next waiting event is due,
//! and every `scan_interval_ms`, for rows other connections added. It goes on
//! until nothing is ready.

const std = @import("std");
const os = @import("os");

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
        time_mod.sleepNs(20 * std.time.ns_per_ms);
        _ = self.published.fetchAdd(1, .release);
        return .acknowledged;
    }
};

pub const Config = struct {
    tenant_id: []const u8 = "",
    scan_interval_ms: u64 = 1_000,
    batch_limit: usize = 10,
    lease_duration_ms: i64 = 30_000,
    retry_base_delay_ms: i64 = 1_000,
    retry_max_delay_ms: i64 = 60_000,
    retry_jitter_ms: i64 = 250,
    max_attempts: i64 = 5,
    /// How soon an event is tried again whose transport had no room for it.
    deferred_delay_ms: i64 = 100,
    /// Lanes delivered at the same time, each on a thread that is started
    /// when it is first needed.
    lanes: usize = 1,
    /// Names the lane of an event, as an SQL expression over its columns.
    lane_sql: []const u8 = "''",
    /// Whether a lane's events are claimed `batch_limit` at a time, or one
    /// by one: a batch has to be delivered within one lease.
    lane_batches: *const fn (lane: []const u8) bool = allLanesBatch,
    /// Events claimed at the same time, over all relays of the tenant.
    max_queue_depth: usize = 10_000,
    clock: *const fn (?*anyopaque) i64 = defaultClock,
    clock_context: ?*anyopaque = null,
    jitter: *const fn (?*anyopaque, i64) anyerror!i64 = defaultJitter,
    jitter_context: ?*anyopaque = null,
};

fn allLanesBatch(_: []const u8) bool {
    return true;
}

pub const MetricsSnapshot = struct {
    attempts: u64,
    acknowledgements: u64,
    retryable_failures: u64,
    permanent_failures: u64,
    dead_letters: u64,
    stale_updates: u64,
    queue_limit_rejections: u64,
    deferred: u64,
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
    /// When the next waiting event is due, by the relay's clock; one of the
    /// waiting threads takes it.
    next_due_ms: ?i64 = null,
    /// Threads waiting for work.
    waiting: usize = 0,
    stopping: bool = false,
    started: bool = false,
    joined: bool = false,
    deinitialized: bool = false,
    workers: [max_lanes]?std.Thread = @splat(null),
    /// Held over a claim, so that no two threads claim from one lane.
    claim_mutex: std.Io.Mutex = .init,
    /// The lane each thread delivers.
    busy: [max_lanes]?[]const u8 = @splat(null),
    async_handle: ?uv_mod.Async = null,
    timer: ?uv_mod.Timer = null,
    attempts: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    acknowledgements: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    retryable_failures: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    permanent_failures: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    dead_letters: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    stale_updates: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    queue_limit_rejections: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    deferred: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),

    pub const max_lanes = outbox.Repository.Lanes.max_busy;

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
        if (config.lanes == 0 or config.lanes > max_lanes) return error.InvalidLanes;
        if (config.deferred_delay_ms < 0) return error.InvalidRetryPolicy;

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
            loop.run(.nowait);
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
        self.workers[0] = std.Thread.spawn(.{}, workerMain, .{ self, 0 }) catch |err| {
            self.mutex.unlock(self.io_backend.io());
            return err;
        };
        self.started = true;
        self.mutex.unlock(self.io_backend.io());

        self.timer.?.start(onTimer, self.config.scan_interval_ms, self.config.scan_interval_ms);
    }

    /// Coalesces with an outstanding scan and is safe before start and after stop.
    pub fn wake(self: *Relay) void {
        self.mutex.lockUncancelable(self.io_backend.io());
        if (!self.stopping) {
            self.pending = true;
            self.condition.signal(self.io_backend.io());
            if (self.async_handle) |async_handle| async_handle.send();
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
            .deferred = self.deferred.load(.acquire),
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
        self.mutex.unlock(self.io_backend.io());

        // No thread is started once `stopping` is set.
        for (&self.workers) |*slot| if (slot.*) |worker| {
            worker.join();
            slot.* = null;
        };
        self.mutex.lockUncancelable(self.io_backend.io());
        self.joined = true;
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
        self.loop.run(.nowait);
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

    fn workerMain(self: *Relay, slot: usize) void {
        const io = self.io_backend.io();
        while (true) {
            self.mutex.lockUncancelable(io);
            while (!self.pending and !self.stopping) {
                const due = self.next_due_ms;
                self.waiting += 1;
                defer self.waiting -= 1;
                if (due) |at| {
                    const now = self.config.clock(self.config.clock_context);
                    self.condition.waitTimeout(io, &self.mutex, .{ .duration = .{
                        .raw = .fromMilliseconds(@max(1, at -| now)),
                        .clock = .awake,
                    } }) catch {
                        // The others go on waiting for whatever comes next.
                        if (self.next_due_ms == due) {
                            self.next_due_ms = null;
                            self.pending = true;
                        }
                    };
                } else self.condition.waitUncancelable(io, &self.mutex);
            }
            if (self.stopping) {
                self.mutex.unlock(io);
                return;
            }
            self.pending = false;
            self.mutex.unlock(io);
            while (self.deliverNext(slot)) {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                if (self.stopping) return;
            }
        }
    }

    /// Claim and deliver the next events of a lane nobody else delivers.
    /// Returns whether there were any.
    fn deliverNext(self: *Relay, slot: usize) bool {
        const now = self.config.clock(self.config.clock_context);
        var batch = self.claim(slot, now) orelse return false;
        defer batch.deinit(self.allocator);
        defer {
            self.claim_mutex.lockUncancelable(self.io_backend.io());
            self.busy[slot] = null;
            self.claim_mutex.unlock(self.io_backend.io());
        }
        // Another lane may have something ready too.
        if (self.config.lanes > 1) self.callAnother();
        self.deliver(batch.events, now);
        return true;
    }

    fn claim(self: *Relay, slot: usize, now: i64) ?outbox.Batch {
        const io = self.io_backend.io();
        const repository = outbox.Repository.init(self.database);
        self.claim_mutex.lockUncancelable(io);
        defer self.claim_mutex.unlock(io);
        var busy: [max_lanes][]const u8 = undefined;
        var count: usize = 0;
        for (self.busy) |lane| if (lane) |name| {
            busy[count] = name;
            count += 1;
        };
        var batch = repository.claim(
            self.allocator,
            self.config.tenant_id,
            now,
            self.config.batch_limit,
            self.config.lease_duration_ms,
            self.config.max_queue_depth,
            .{ .lane_sql = self.config.lane_sql, .busy = busy[0..count], .batches = self.config.lane_batches },
        ) catch |err| {
            if (err == error.QueueLimitReached) _ = self.queue_limit_rejections.fetchAdd(1, .release);
            return null;
        };
        if (batch.events.len != 0) {
            self.busy[slot] = batch.lane.?;
            return batch;
        }
        batch.deinit(self.allocator);
        // Nothing left: be back when the next waiting event is due.
        const due = repository.nextDue(self.config.tenant_id, now) catch null;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.next_due_ms = due;
        if (due != null and self.waiting != 0) self.condition.signal(io);
        return null;
    }

    /// Have another thread look for events too, starting one if all are busy.
    fn callAnother(self: *Relay) void {
        const io = self.io_backend.io();
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.stopping) return;
        if (self.waiting != 0) {
            self.pending = true;
            self.condition.signal(io);
            return;
        }
        for (self.workers[0..self.config.lanes], 0..) |*worker, slot| {
            if (worker.* != null) continue;
            self.pending = true;
            worker.* = std.Thread.spawn(.{}, workerMain, .{ self, slot }) catch null;
            return;
        }
    }

    fn deliver(self: *Relay, events: []const outbox.Event, now: i64) void {
        for (events) |event| {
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
                .deferred => {
                    const clock = self.config.clock(self.config.clock_context);
                    const updated = repository.putBack(event.tenant_id, event.event_id, event.lease_token, clock +| self.config.deferred_delay_ms) catch false;
                    _ = self.deferred.fetchAdd(1, .release);
                    if (!updated) _ = self.stale_updates.fetchAdd(1, .release);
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
    os.randomBytes(&bytes);
    const random_value = std.mem.readInt(u64, &bytes, .little);
    return @intCast(random_value % (@as(u64, @intCast(max_jitter_ms)) + 1));
}

test "relay wakeup claims and acknowledges on a worker while loop remains responsive" {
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
    heartbeat_timer.start(Heartbeat.tick, 1, 1);
    defer {
        heartbeat_timer.destroy();
        loop.run(.nowait);
    }
    for (0..100) |_| {
        loop.run(.nowait);
        if (publisher.published.load(.acquire) != 0) break;
        time_mod.sleepNs(1 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(usize, 1), publisher.published.load(.acquire));
    try std.testing.expect(heartbeat > 0);
    try std.testing.expect(publisher.worker_thread.load(.acquire) != @as(usize, @intCast(std.Thread.getCurrentId())));

    const second = try app.db().prepare("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', 'timer-event', 'topic', 'updated', 'aggregate', X'02', 0, 0);");
    defer second.deinit();
    try second.expectDone();
    for (0..100) |_| {
        loop.run(.nowait);
        if (publisher.published.load(.acquire) == 2) break;
        time_mod.sleepNs(1 * std.time.ns_per_ms);
    }
    try std.testing.expectEqual(@as(usize, 2), publisher.published.load(.acquire));
    relay.stop();
}

const app_mod = @import("../../app.zig");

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

fn insertEvent(app: *app_mod.App, id: []const u8) !void {
    const stmt = try app.db().prepare(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) " ++
            "VALUES('tenant-a', ?, 'topic', 'updated', 'aggregate', X'01', 0, 0);",
    );
    defer stmt.deinit();
    try stmt.bindText(1, id);
    try stmt.expectDone();
}

fn insertBinaryEvent(app: *app_mod.App, id: []const u8, payload: []const u8) !void {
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
        loop.run(.nowait);
        if (publisher.published.load(.acquire) >= expected) return;
        time_mod.sleepMs(1);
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
    // One wake is enough for all of them, although a batch holds one.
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
    var app = try app_mod.App.init(std.testing.allocator, path);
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
        loop.run(.nowait);
        if (publisher.attempts.load(.acquire) >= 1) break;
        time_mod.sleepMs(1);
    }
    try std.testing.expectEqual(@as(usize, 0), publisher.published.load(.acquire));
    try waitFor(loop, &publisher, 1);
    try std.testing.expect(publisher.attempts.load(.acquire) >= 2);
    // The publisher counts before the relay commits the acknowledgement and
    // bumps its metric; wait for the relay's side too.
    for (0..200) |_| {
        if (relay.metrics().acknowledgements >= 1) break;
        loop.run(.nowait);
        time_mod.sleepNs(std.time.ns_per_ms);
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
        loop.run(.nowait);
        if (relay.metrics().retryable_failures == 1) break;
        time_mod.sleepNs(std.time.ns_per_ms);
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
    var app = try app_mod.App.init(std.testing.allocator, path);
    defer app.deinit();
    try insertEvent(&app, "permanent");
    var publisher = Publisher{ .result = .permanent };
    const loop = try uv_mod.Loop.default();
    var relay = try Relay.init(std.testing.allocator, loop, app.db(), publisher.transport(), .{ .tenant_id = "tenant-a", .scan_interval_ms = 2, .batch_limit = 1, .lease_duration_ms = 100, .max_queue_depth = 10 });
    defer relay.deinit();
    try relay.start();
    relay.wake();
    for (0..100) |_| {
        loop.run(.nowait);
        // dead_letters is recorded after permanent_failures, on the relay thread.
        if (relay.metrics().dead_letters == 1) break;
        time_mod.sleepNs(std.time.ns_per_ms);
    }
    const metrics = relay.metrics();
    try std.testing.expectEqual(@as(u64, 1), metrics.attempts);
    try std.testing.expectEqual(@as(u64, 1), metrics.permanent_failures);
    try std.testing.expectEqual(@as(u64, 1), metrics.dead_letters);

    relay.stop();
    // Someone else holds as many leases as there may be.
    try insertEvent(&app, "held");
    var held = try outbox.Repository.init(app.db()).claimReady(std.testing.allocator, "tenant-a", time_mod.milliTimestamp(), 1, 60_000);
    defer held.deinit(std.testing.allocator);
    try insertEvent(&app, "queued");
    var blocked_publisher = Publisher{};
    const blocked_loop = try uv_mod.Loop.default();
    var blocked = try Relay.init(std.testing.allocator, blocked_loop, app.db(), blocked_publisher.transport(), .{ .tenant_id = "tenant-a", .scan_interval_ms = 2, .batch_limit = 1, .lease_duration_ms = 100, .max_queue_depth = 1 });
    defer blocked.deinit();
    try blocked.start();
    blocked.wake();
    for (0..20) |_| {
        blocked_loop.run(.nowait);
        if (blocked.metrics().queue_limit_rejections != 0) break;
        time_mod.sleepNs(std.time.ns_per_ms);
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
    var app = try app_mod.App.init(std.testing.allocator, path);
    defer app.deinit();
    try insertEvent(&app, "stale-result");

    const FencedPublisher = struct {
        database: *db_mod.Db,
        failure: ?anyerror = null,

        fn transport(self: *@This()) transport_mod.Transport {
            return .{ .context = self, .publish_fn = publish };
        }

        fn publish(context: *anyopaque, event: outbox.Event) transport_mod.PublishResult {
            const self: *@This() = @ptrCast(@alignCast(context));
            _ = outbox.Repository.init(self.database).acknowledgeDelivered(event.tenant_id, event.event_id, event.lease_token, 1) catch |err| {
                self.failure = err;
            };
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
        loop.run(.nowait);
        if (relay.metrics().stale_updates == 1) break;
        time_mod.sleepNs(std.time.ns_per_ms);
    }

    if (publisher.failure) |err| return err;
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
        loop.run(.nowait);
        if (relay.metrics().dead_letters == 1) break;
        time_mod.sleepNs(std.time.ns_per_ms);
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
        var app = try app_mod.App.init(std.testing.allocator, path);
        defer app.deinit();
        try insertBinaryEvent(&app, "fault-event", &payload);
        var first = try outbox.Repository.init(app.db()).claimReady(std.testing.allocator, "tenant-a", 0, 1, 10);
        defer first.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(usize, 1), first.events.len);
        try std.testing.expectEqualSlices(u8, &payload, first.events[0].payload);
    }

    var reopened = try app_mod.App.init(std.testing.allocator, path);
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
        var app = try app_mod.App.init(std.testing.allocator, path);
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

    var reopened = try app_mod.App.init(std.testing.allocator, path);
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
        var app = try app_mod.App.init(std.testing.allocator, path);
        defer app.deinit();
        try insertBinaryEvent(&app, "duplicate-event", &payload);
        var first = try outbox.Repository.init(app.db()).claimReady(std.testing.allocator, "tenant-a", 0, 1, 10);
        defer first.deinit(std.testing.allocator);
        try std.testing.expectEqual(.acknowledged, recorder.transport().publish(first.events[0]));
        // The simulated stop is after the transport accepted the event and before
        // the conditional delivered-state transaction is attempted.
    }

    var reopened = try app_mod.App.init(std.testing.allocator, path);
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

/// Delivers events named `slow…` only after `release`, and notes the order.
const LaneRecorder = struct {
    mutex: std.atomic.Mutex = .unlocked,
    order: std.ArrayList(u8) = .empty,
    open: std.atomic.Value(bool) = .init(false),
    refuse: std.atomic.Value(usize) = .init(0),

    fn transport(self: *LaneRecorder) transport_mod.Transport {
        return .{ .context = self, .publish_fn = publish };
    }

    fn publish(context: *anyopaque, event: outbox.Event) transport_mod.PublishResult {
        const self: *LaneRecorder = @ptrCast(@alignCast(context));
        if (self.refuse.load(.acquire) > 0) {
            _ = self.refuse.fetchSub(1, .acq_rel);
            return .deferred;
        }
        if (std.mem.startsWith(u8, event.event_id, "slow")) {
            while (!self.open.load(.acquire)) time_mod.sleepMs(1);
        }
        self.lock();
        defer self.mutex.unlock();
        self.order.print(std.testing.allocator, "{s} ", .{event.event_id}) catch return .retryable;
        return .acknowledged;
    }

    fn lock(self: *LaneRecorder) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn waitForText(self: *LaneRecorder, loop: uv_mod.Loop, needle: []const u8) !void {
        for (0..2_000) |_| {
            loop.run(.nowait);
            {
                self.lock();
                defer self.mutex.unlock();
                if (std.mem.indexOf(u8, self.order.items, needle) != null) return;
            }
            time_mod.sleepMs(1);
        }
        return error.TestTimeout;
    }
};

const LaneFixture = struct {
    tmp: std.testing.TmpDir,
    directory: [:0]u8,
    app: app_mod.App,

    fn init(self: *LaneFixture) !void {
        self.tmp = std.testing.tmpDir(.{});
        self.directory = try self.tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        const path = try std.fs.path.join(std.testing.allocator, &.{ self.directory, "relay.db" });
        defer std.testing.allocator.free(path);
        self.app = try app_mod.App.init(std.testing.allocator, path);
    }

    fn deinit(self: *LaneFixture) void {
        self.app.deinit();
        std.testing.allocator.free(self.directory);
        self.tmp.cleanup();
    }

    fn insert(self: *LaneFixture, id: []const u8, destination: []const u8, available_at_ms: i64) !void {
        try outbox.enqueueInTransaction(self.app.db(), .{
            .tenant_id = "tenant-a",
            .event_id = id,
            .destination = destination,
            .event_type = "x",
            .aggregate_id = "a",
            .payload = "p",
            .available_at_ms = available_at_ms,
            .created_at_ms = 0,
        });
    }

    fn count(self: *LaneFixture, comptime where: []const u8) !i64 {
        self.app.db().lock();
        defer self.app.db().unlock();
        const stmt = try self.app.db().prepare("SELECT COUNT(*) FROM outbox WHERE " ++ where ++ ";");
        defer stmt.deinit();
        try stmt.expectRow();
        return stmt.readInt64(0);
    }
};

test "a slow event holds back its own lane only, and lanes keep their order" {
    var fixture: LaneFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.insert("slow", "function:slow", 0);
    try fixture.insert("slow-next", "function:slow", 1);
    try fixture.insert("s1", "stream:a", 2);
    try fixture.insert("s2", "stream:a", 3);
    try fixture.insert("f1", "function:quick", 4);
    try fixture.insert("f2", "function:quick", 5);

    var recorder = LaneRecorder{};
    defer recorder.order.deinit(std.testing.allocator);
    const loop = try uv_mod.Loop.default();
    var relay = try Relay.init(std.testing.allocator, loop, fixture.app.db(), recorder.transport(), .{
        .tenant_id = "tenant-a",
        .scan_interval_ms = 60_000,
        .lanes = 3,
        .lane_sql = "destination",
    });
    defer relay.deinit();
    defer recorder.open.store(true, .release);
    try relay.start();
    relay.wake();
    try recorder.waitForText(loop, "s2");
    try recorder.waitForText(loop, "f2");
    {
        recorder.lock();
        defer recorder.mutex.unlock();
        const order = recorder.order.items;
        try std.testing.expect(std.mem.indexOf(u8, order, "slow") == null);
        try std.testing.expect(std.mem.indexOf(u8, order, "s1").? < std.mem.indexOf(u8, order, "s2").?);
        try std.testing.expect(std.mem.indexOf(u8, order, "f1").? < std.mem.indexOf(u8, order, "f2").?);
    }
    recorder.open.store(true, .release);
    try recorder.waitForText(loop, "slow slow-next");
}

test "a waiting event is delivered when it is due, not at the next scan" {
    var fixture: LaneFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const due = time_mod.milliTimestamp() + 150;
    try fixture.insert("later", "topic", due);
    try fixture.insert("much-later", "topic", due + 3_600_000);

    var recorder = LaneRecorder{};
    defer recorder.order.deinit(std.testing.allocator);
    const loop = try uv_mod.Loop.default();
    var relay = try Relay.init(std.testing.allocator, loop, fixture.app.db(), recorder.transport(), .{ .tenant_id = "tenant-a", .scan_interval_ms = 60_000, .lanes = 2 });
    defer relay.deinit();
    try relay.start();
    relay.wake();
    try recorder.waitForText(loop, "later");
    try std.testing.expect(time_mod.milliTimestamp() >= due);
    try std.testing.expectEqualStrings("later ", recorder.order.items);
}

test "an event the transport has no room for is tried again without using up its attempts" {
    var fixture: LaneFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.insert("event", "topic", 0);

    var recorder = LaneRecorder{};
    defer recorder.order.deinit(std.testing.allocator);
    recorder.refuse.store(10, .release);
    const loop = try uv_mod.Loop.default();
    var relay = try Relay.init(std.testing.allocator, loop, fixture.app.db(), recorder.transport(), .{ .tenant_id = "tenant-a", .scan_interval_ms = 60_000, .max_attempts = 2, .deferred_delay_ms = 1 });
    defer relay.deinit();
    try relay.start();
    relay.wake();
    try recorder.waitForText(loop, "event");
    relay.stop();
    try std.testing.expectEqual(@as(u64, 10), relay.metrics().deferred);
    try std.testing.expectEqual(@as(u64, 0), relay.metrics().dead_letters);
    try std.testing.expectEqual(@as(i64, 1), try fixture.count("state = 'delivered' AND attempts = 1"));
}

test "events that wait for their time do not stop the relay" {
    var fixture: LaneFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const later = time_mod.milliTimestamp() + 3_600_000;
    var id: [16]u8 = undefined;
    for (0..20) |n| try fixture.insert(try std.fmt.bufPrint(&id, "waits-{d}", .{n}), "topic", later);
    try fixture.insert("ready", "topic", 0);

    var recorder = LaneRecorder{};
    defer recorder.order.deinit(std.testing.allocator);
    const loop = try uv_mod.Loop.default();
    var relay = try Relay.init(std.testing.allocator, loop, fixture.app.db(), recorder.transport(), .{ .tenant_id = "tenant-a", .scan_interval_ms = 60_000, .max_queue_depth = 10 });
    defer relay.deinit();
    try relay.start();
    relay.wake();
    try recorder.waitForText(loop, "ready");
}

test "leases of a process that is gone are released" {
    var fixture: LaneFixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.insert("event", "topic", 0);
    const repository = outbox.Repository.init(fixture.app.db());
    var batch = try repository.claimReady(std.testing.allocator, "tenant-a", 1, 10, 120_000);
    defer batch.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), batch.events.len);
    try std.testing.expectEqual(@as(usize, 1), try repository.releaseLeases("tenant-a"));
    try std.testing.expectEqual(@as(i64, 1), try fixture.count("state = 'pending' AND attempts = 1 AND lease_token IS NULL"));
    // Whoever held the lease cannot finish the event any more.
    try std.testing.expect(!try repository.acknowledgeDelivered("tenant-a", "event", batch.events[0].lease_token, 2));
}
