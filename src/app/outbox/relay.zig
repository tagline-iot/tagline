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
    scan_interval_ms: u64 = 1_000,
    batch_limit: usize = 10,
    lease_duration_ms: i64 = 30_000,
    clock: *const fn (?*anyopaque) i64 = defaultClock,
    clock_context: ?*anyopaque = null,
};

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

    pub fn init(
        allocator: std.mem.Allocator,
        loop: uv_mod.Loop,
        database: *db_mod.Db,
        transport: transport_mod.Transport,
        config: Config,
    ) !Relay {
        if (config.scan_interval_ms == 0) return error.InvalidScanInterval;
        if (config.batch_limit == 0 or config.batch_limit > outbox.max_batch_size) return error.InvalidBatchLimit;
        if (config.lease_duration_ms <= 0 or config.lease_duration_ms > outbox.max_lease_duration_ms) return error.InvalidLeaseDuration;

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
        _ = outbox.Repository.init(self.database).recoverExpired(now) catch return;
        var batch = outbox.Repository.init(self.database).claimReady(
            self.allocator,
            now,
            self.config.batch_limit,
            self.config.lease_duration_ms,
        ) catch return;
        defer batch.deinit(self.allocator);

        for (batch.events) |event| {
            if (self.transport.publish(event) != .acknowledged) continue;
            _ = outbox.Repository.init(self.database).acknowledgeDelivered(
                event.event_id,
                event.lease_token,
                self.config.clock(self.config.clock_context),
            ) catch {};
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
    const insert = try app.db().prepare("INSERT INTO outbox(event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('relay-event', 'topic', 'updated', 'aggregate', X'01', 0, 0);");
    defer insert.deinit();
    try insert.expectDone();

    var publisher = TestPublisher{};
    var loop = try uv_mod.Loop.default();
    var relay = try Relay.init(std.testing.allocator, loop, app.db(), publisher.transport(), .{ .scan_interval_ms = 5, .batch_limit = 1, .lease_duration_ms = 1_000 });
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

    const second = try app.db().prepare("INSERT INTO outbox(event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('timer-event', 'topic', 'updated', 'aggregate', X'02', 0, 0);");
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
