//! A fixed pool of worker threads that run invocations.
//!
//! Each worker owns everything JavaScript-related it touches: the QuickJS
//! runtime of the invocation it is running (one fresh runtime per
//! invocation) and a small cache of tenant stores, each with its own SQLite
//! connection. No runtime, JS value, or store crosses threads; jobs carry
//! plain data in and an `Outcome` out.
//!
//! Admission is bounded: `submit` rejects work when the queue is full, the
//! tenant has too many invocations in flight (unless the submitter bounds
//! itself, `Job.exempt_from_tenant_limit`), or the function has reached
//! its manifest concurrency.

const std = @import("std");
const quickjs = @import("quickjs");
const kvstore = @import("kvstore");
const runtime = @import("runtime.zig");
const sandbox = @import("sandbox.zig");
const ModuleCache = @import("module_cache.zig").ModuleCache;

pub const Isolation = enum {
    /// Run handlers on the worker thread, in the server process.
    thread,
    /// Run handlers in a confined child process per worker (ADR-0007).
    process,
};

pub const Config = struct {
    workers: usize = 2,
    queue_capacity: usize = 64,
    /// Queued plus running invocations per tenant.
    max_per_tenant: usize = 16,
    /// Open tenant stores each worker keeps.
    max_open_stores: usize = 16,
    thread_stack_bytes: usize = 16 * 1024 * 1024,
    isolation: Isolation = .thread,
    /// Compiled functions kept in memory; 0 compiles each invocation's
    /// source. Sandbox processes have caches of their own.
    module_cache_bytes: usize = 64 * 1024 * 1024,
    /// Used with `.process` isolation.
    sandbox: sandbox.Config = .{},
};

pub const SubmitError = error{ QueueFull, TenantBusy, FunctionBusy, ShuttingDown, OutOfMemory };

/// One invocation. The submitter owns the job and everything its request
/// borrows until `on_complete` runs; `on_complete` runs exactly once, on a
/// worker thread (or on the thread calling `deinit` for a cancelled job).
pub const Job = struct {
    /// `request.store` is ignored; the worker supplies the store for
    /// `database_path`.
    request: runtime.Request,
    /// The tenant database, or null for an invocation without data access.
    database_path: ?[]const u8 = null,
    /// Maximum queued plus running invocations of this function.
    concurrency_limit: usize = 4,
    /// Not refused when the tenant is at `max_per_tenant`, and not counted
    /// for it: for submitters that bound themselves, as the relay does.
    exempt_from_tenant_limit: bool = false,
    on_complete: *const fn (job: *Job) void,
    user_data: ?*anyopaque = null,
    /// Set before `on_complete`; the submitter must `deinit` it.
    outcome: ?runtime.Outcome = null,
    /// Time between `submit` and the start of execution.
    queue_ns: u64 = 0,

    next: ?*Job = null,
    submitted_ns: u64 = 0,
};

pub const Metrics = struct {
    submitted: u64,
    rejected: u64,
    succeeded: u64,
    failed: u64,
    timed_out: u64,
    queued: usize,
};

pub const Pool = struct {
    allocator: std.mem.Allocator,
    config: Config,
    io_backend: std.Io.Threaded,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    head: ?*Job = null,
    tail: ?*Job = null,
    queued: usize = 0,
    stopping: bool = false,
    threads: []std.Thread = &.{},
    /// In-flight counts keyed by tenant and by tenant/function.
    counts: std.StringHashMapUnmanaged(usize) = .empty,
    module_cache: ModuleCache,
    submitted: std.atomic.Value(u64) = .init(0),
    rejected: std.atomic.Value(u64) = .init(0),
    succeeded: std.atomic.Value(u64) = .init(0),
    failed: std.atomic.Value(u64) = .init(0),
    timed_out: std.atomic.Value(u64) = .init(0),

    /// `allocator` must be thread-safe; workers allocate outcomes with it.
    pub fn init(allocator: std.mem.Allocator, config: Config) !*Pool {
        if (config.workers == 0 or config.queue_capacity == 0 or config.max_per_tenant == 0 or config.max_open_stores == 0) return error.InvalidConfig;
        const self = try allocator.create(Pool);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .config = config, .io_backend = std.Io.Threaded.init(allocator, .{}), .module_cache = ModuleCache.init(allocator, config.module_cache_bytes) };
        errdefer self.io_backend.deinit();
        self.threads = try allocator.alloc(std.Thread, config.workers);
        var started: usize = 0;
        errdefer {
            self.stop();
            for (self.threads[0..started]) |thread| thread.join();
            allocator.free(self.threads);
        }
        while (started < config.workers) : (started += 1) {
            self.threads[started] = try std.Thread.spawn(.{ .stack_size = config.thread_stack_bytes }, workerMain, .{self});
        }
        return self;
    }

    /// Stops the workers after their current invocations and cancels queued
    /// jobs; their `on_complete` runs on this thread with a `cancelled`
    /// outcome.
    pub fn deinit(self: *Pool) void {
        self.stop();
        for (self.threads) |thread| thread.join();
        while (self.pop()) |job| {
            job.outcome = runtime.Outcome.fail(self.allocator, .cancelled, "the worker pool shut down before the invocation ran");
            self.release(job);
            job.on_complete(job);
        }
        var keys = self.counts.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.counts.deinit(self.allocator);
        self.module_cache.deinit();
        self.allocator.free(self.threads);
        self.io_backend.deinit();
        self.allocator.destroy(self);
    }

    fn io(self: *Pool) std.Io {
        return self.io_backend.io();
    }

    fn stop(self: *Pool) void {
        self.mutex.lockUncancelable(self.io());
        self.stopping = true;
        self.condition.broadcast(self.io());
        self.mutex.unlock(self.io());
    }

    pub fn submit(self: *Pool, job: *Job) SubmitError!void {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        errdefer _ = self.rejected.fetchAdd(1, .monotonic);
        if (self.stopping) return error.ShuttingDown;
        if (self.queued >= self.config.queue_capacity) return error.QueueFull;
        const context = job.request.context;
        var tenant_buffer: [256]u8 = undefined;
        var function_buffer: [512]u8 = undefined;
        const tenant_key = countKey(&tenant_buffer, &.{ "t", context.tenant }) orelse return error.OutOfMemory;
        const function_key = countKey(&function_buffer, &.{ "f", context.tenant, context.function_name }) orelse return error.OutOfMemory;
        if (!job.exempt_from_tenant_limit and self.count(tenant_key) >= self.config.max_per_tenant) return error.TenantBusy;
        if (self.count(function_key) >= job.concurrency_limit) return error.FunctionBusy;
        if (!job.exempt_from_tenant_limit) try self.increment(tenant_key);
        self.increment(function_key) catch |err| {
            if (!job.exempt_from_tenant_limit) self.decrement(tenant_key);
            return err;
        };
        job.next = null;
        job.outcome = null;
        job.submitted_ns = quickjs.monotonicNs();
        if (self.tail) |tail| tail.next = job else self.head = job;
        self.tail = job;
        self.queued += 1;
        _ = self.submitted.fetchAdd(1, .monotonic);
        self.condition.signal(self.io());
    }

    /// Submit and wait for the outcome on the calling thread. The caller
    /// owns the outcome. Do not call from a worker's `on_complete`.
    pub fn invokeBlocking(self: *Pool, job: *Job) SubmitError!runtime.Outcome {
        var waiter = Waiter{ .io = self.io() };
        job.on_complete = Waiter.complete;
        job.user_data = &waiter;
        try self.submit(job);
        waiter.event.waitUncancelable(waiter.io);
        return job.outcome.?;
    }

    pub fn metrics(self: *Pool) Metrics {
        self.mutex.lockUncancelable(self.io());
        const queued = self.queued;
        self.mutex.unlock(self.io());
        return .{
            .submitted = self.submitted.load(.monotonic),
            .rejected = self.rejected.load(.monotonic),
            .succeeded = self.succeeded.load(.monotonic),
            .failed = self.failed.load(.monotonic),
            .timed_out = self.timed_out.load(.monotonic),
            .queued = queued,
        };
    }

    fn pop(self: *Pool) ?*Job {
        const job = self.head orelse return null;
        self.head = job.next;
        if (self.head == null) self.tail = null;
        job.next = null;
        self.queued -= 1;
        return job;
    }

    fn next(self: *Pool) ?*Job {
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        while (self.head == null and !self.stopping) self.condition.waitUncancelable(self.io(), &self.mutex);
        if (self.stopping) return null;
        return self.pop();
    }

    fn release(self: *Pool, job: *Job) void {
        const context = job.request.context;
        var tenant_buffer: [256]u8 = undefined;
        var function_buffer: [512]u8 = undefined;
        self.mutex.lockUncancelable(self.io());
        defer self.mutex.unlock(self.io());
        if (!job.exempt_from_tenant_limit) if (countKey(&tenant_buffer, &.{ "t", context.tenant })) |key| self.decrement(key);
        if (countKey(&function_buffer, &.{ "f", context.tenant, context.function_name })) |key| self.decrement(key);
    }

    fn count(self: *Pool, key: []const u8) usize {
        return self.counts.get(key) orelse 0;
    }

    fn increment(self: *Pool, key: []const u8) error{OutOfMemory}!void {
        if (self.counts.getPtr(key)) |value| {
            value.* += 1;
            return;
        }
        const owned = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned);
        try self.counts.put(self.allocator, owned, 1);
    }

    fn decrement(self: *Pool, key: []const u8) void {
        const entry = self.counts.getEntry(key) orelse return;
        entry.value_ptr.* -= 1;
        if (entry.value_ptr.* != 0) return;
        const owned = entry.key_ptr.*;
        self.counts.removeByPtr(entry.key_ptr);
        self.allocator.free(owned);
    }

    fn workerMain(self: *Pool) void {
        var stores = StoreCache{ .allocator = self.allocator, .capacity = self.config.max_open_stores };
        defer stores.deinit();
        var supervisor: ?sandbox.Supervisor = if (self.config.isolation == .process) sandbox.Supervisor.init(self.allocator, self.config.sandbox) else null;
        defer if (supervisor) |*value| value.deinit();
        while (self.next()) |job| self.run(job, &stores, if (supervisor) |*value| value else null);
    }

    fn run(self: *Pool, job: *Job, stores: *StoreCache, supervisor: ?*sandbox.Supervisor) void {
        job.queue_ns = quickjs.monotonicNs() -| job.submitted_ns;
        var request = job.request;
        request.store = null;
        const outcome = blk: {
            if (job.database_path) |path| {
                request.store = stores.get(path) catch break :blk runtime.Outcome.fail(self.allocator, .internal, "the tenant database could not be opened");
                // A tenant database has the tenant's outbox: deletes queue
                // their nullify and cascade work there (ADR-0015).
                request.store.?.link_outbox_tenant = request.context.tenant;
            }
            defer if (request.store) |store| {
                store.link_outbox_tenant = null;
            };
            if (supervisor) |value| break :blk value.invoke(request);
            if (self.config.module_cache_bytes != 0) request.module_cache = &self.module_cache;
            break :blk runtime.invoke(self.allocator, request);
        };
        if (outcome.failure) |kind| {
            _ = self.failed.fetchAdd(1, .monotonic);
            if (kind == .timeout) _ = self.timed_out.fetchAdd(1, .monotonic);
        } else _ = self.succeeded.fetchAdd(1, .monotonic);
        job.outcome = outcome;
        self.release(job);
        job.on_complete(job);
    }
};

const Waiter = struct {
    io: std.Io,
    event: std.Io.Event = .unset,

    fn complete(job: *Job) void {
        const self: *Waiter = @ptrCast(@alignCast(job.user_data.?));
        self.event.set(self.io);
    }
};

/// Tenant stores opened by one worker, closed least-recently-opened first.
const StoreCache = struct {
    allocator: std.mem.Allocator,
    capacity: usize,
    entries: std.ArrayList(Entry) = .empty,

    const Entry = struct { path: []u8, store: *kvstore.Store };

    fn get(self: *StoreCache, path: []const u8) !*kvstore.Store {
        for (self.entries.items) |entry| if (std.mem.eql(u8, entry.path, path)) return entry.store;
        if (self.entries.items.len >= self.capacity) {
            const evicted = self.entries.orderedRemove(0);
            self.close(evicted);
        }
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        const store = try self.allocator.create(kvstore.Store);
        errdefer self.allocator.destroy(store);
        store.* = try kvstore.Store.open(self.allocator, path, &.{});
        errdefer store.close();
        try self.entries.append(self.allocator, .{ .path = owned_path, .store = store });
        return store;
    }

    fn close(self: *StoreCache, entry: Entry) void {
        entry.store.close();
        self.allocator.destroy(entry.store);
        self.allocator.free(entry.path);
    }

    fn deinit(self: *StoreCache) void {
        for (self.entries.items) |entry| self.close(entry);
        self.entries.deinit(self.allocator);
    }
};

fn countKey(buffer: []u8, parts: []const []const u8) ?[]const u8 {
    var len: usize = 0;
    for (parts, 0..) |part, index| {
        if (index != 0) {
            if (len >= buffer.len) return null;
            buffer[len] = 0;
            len += 1;
        }
        if (len + part.len > buffer.len) return null;
        @memcpy(buffer[len .. len + part.len], part);
        len += part.len;
    }
    return buffer[0..len];
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

fn testJob(source: []const u8, function_name: []const u8) Job {
    return .{
        .request = .{
            .source = source,
            .context = .{ .invocation_id = "inv", .function_name = function_name, .tenant = "acme", .trigger = "test" },
            .limits = .{ .timeout_ns = 2 * std.time.ns_per_s },
        },
        .on_complete = undefined,
    };
}

test "runs invocations on worker threads and returns outcomes" {
    const pool = try Pool.init(std.heap.smp_allocator, .{ .workers = 2 });
    defer pool.deinit();
    var job = testJob("export async function handler(e) { return e; }", "echo");
    job.request.event_json = "{\"a\":1}";
    var outcome = try pool.invokeBlocking(&job);
    defer outcome.deinit();
    try testing.expect(outcome.failure == null);
    try testing.expectEqualStrings("{\"a\":1}", outcome.body);
    try testing.expectEqual(@as(u64, 1), pool.metrics().succeeded);
}

test "a runaway invocation does not poison the worker" {
    const pool = try Pool.init(std.heap.smp_allocator, .{ .workers = 1 });
    defer pool.deinit();
    var runaway = testJob("export function handler() { for (;;) {} }", "spin");
    runaway.request.limits.cpu_time_ns = 20 * std.time.ns_per_ms;
    var failed = try pool.invokeBlocking(&runaway);
    defer failed.deinit();
    try testing.expectEqual(runtime.FailureKind.cpu_time, failed.failure.?);
    var ok = testJob("export const handler = () => 1;", "one");
    var outcome = try pool.invokeBlocking(&ok);
    defer outcome.deinit();
    try testing.expectEqualStrings("1", outcome.body);
}

const Gate = struct {
    done: std.atomic.Value(usize) = .init(0),

    fn complete(job: *Job) void {
        const self: *Gate = @ptrCast(@alignCast(job.user_data.?));
        _ = self.done.fetchAdd(1, .release);
    }
};

test "admission rejects over the function, tenant, and queue limits" {
    const pool = try Pool.init(std.heap.smp_allocator, .{ .workers = 1, .queue_capacity = 8, .max_per_tenant = 3 });
    var stopped = false;
    // The jobs live on this stack: stop the workers before returning.
    defer if (!stopped) pool.deinit();
    var gate = Gate{};
    var jobs: [4]Job = undefined;
    for (&jobs) |*job| {
        job.* = testJob("export async function handler() { const t = Date.now(); while (Date.now() - t < 300) {} }", "slow");
        job.request.limits.cpu_time_ns = null;
        job.concurrency_limit = 2;
        job.on_complete = Gate.complete;
        job.user_data = &gate;
    }
    try pool.submit(&jobs[0]);
    try pool.submit(&jobs[1]);
    try testing.expectError(error.FunctionBusy, pool.submit(&jobs[2]));
    jobs[2].request.context.function_name = "other";
    try pool.submit(&jobs[2]);
    jobs[3].request.context.function_name = "third";
    try testing.expectError(error.TenantBusy, pool.submit(&jobs[3]));
    jobs[3].exempt_from_tenant_limit = true;
    try pool.submit(&jobs[3]);
    pool.deinit();
    stopped = true;
    // Every accepted job completed or was cancelled, exactly once.
    try testing.expectEqual(@as(usize, 4), gate.done.load(.acquire));
    for (jobs[0..3]) |*job| job.outcome.?.deinit();
}

test "workers keep tenant stores and share data across invocations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const path = try std.fs.path.join(testing.allocator, &.{ directory, "acme.db" });
    defer testing.allocator.free(path);

    const pool = try Pool.init(std.heap.smp_allocator, .{ .workers = 2 });
    defer pool.deinit();
    for (0..4) |_| {
        var job = testJob(
            \\import { kv } from "tagline:data";
            \\export const handler = () => kv.increment("n");
        , "count");
        job.request.grants = .{ .kv_read = true, .kv_write = true };
        job.database_path = path;
        var outcome = try pool.invokeBlocking(&job);
        outcome.deinit();
    }
    var job = testJob(
        \\import { kv } from "tagline:data";
        \\export const handler = () => kv.get("n");
    , "count");
    job.request.grants = .{ .kv_read = true };
    job.database_path = path;
    var outcome = try pool.invokeBlocking(&job);
    defer outcome.deinit();
    try testing.expectEqualStrings("4", outcome.body);
}
