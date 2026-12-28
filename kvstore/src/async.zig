//! A host-neutral asynchronous facade for the synchronous kvstore core.
//!
//! `AsyncStore` owns one Store and one worker.  The worker is the only code
//! which touches SQLite.  Completions are handed to the host through `post`;
//! this module never invokes application callbacks itself.

const std = @import("std");
const kvstore = @import("kvstore");

pub const queue_capacity: usize = 16;

pub const CompletionKind = enum { put, get, delete, batch, scan };

pub const Completion = struct {
    kind: CompletionKind,
    callback: CompletionFn,
    context: ?*anyopaque,
    result: Result,
    allocator: std.mem.Allocator,
    accounting: ?*AsyncStore = null,
    budget: ?*QueueBudget = null,
    reserved_bytes: usize = 0,
    delivery: Delivery = .posted,
    pub const Delivery = enum { posted, dropped };
    pub const Result = union(enum) {
        ok: void,
        value: ?[]u8,
        deleted: bool,
        page: kvstore.ScanPage,
        err: kvstore.Error,
    };

    /// Called by the host-loop adapter exactly once after it has dequeued the
    /// completion. The result is released after the callback returns.
    pub fn deliver(self: *Completion) void {
        self.delivery = .posted;
        // Release queue accounting before invoking the callback. A QuickJS
        // callback may remove its pending operation and destroy the owning
        // State; accounting must not retain a pointer into that State until
        // after the callback returns.
        self.releaseAccounting();
        self.callback(self.context, self);
        self.deinit();
    }

    /// Delivers a completion rejected by the host poster on the owner thread.
    /// The callback may use host/runtime state; it is never called by the
    /// storage worker for a dropped completion.
    pub fn deliverDropped(self: *Completion) void {
        self.delivery = .dropped;
        self.releaseAccounting();
        self.callback(self.context, self);
        self.deinit();
    }

    /// Releases result memory when a host cannot accept a posted completion.
    pub fn deinit(self: *Completion) void {
        switch (self.result) {
            .value => |value| if (value) |bytes| self.allocator.free(bytes),
            .page => |*page| page.deinit(),
            else => {},
        }
        self.releaseAccounting();
        self.* = undefined;
    }

    fn releaseAccounting(self: *Completion) void {
        if (self.accounting) |store| {
            store.releaseCompletion(self.reserved_bytes, self.budget);
            self.accounting = null;
        }
    }
};

pub const CompletionFn = *const fn (?*anyopaque, *const Completion) void;
pub const PostFn = *const fn (?*anyopaque, Completion) bool;
pub const WorkerHook = *const fn (?*anyopaque, CompletionKind) void;
pub const WorkerFaultHook = *const fn (?*anyopaque, CompletionKind) bool;

/// A bounded, host-neutral completion handoff for an owner thread.
///
/// `post` is safe to call from worker threads and never invokes a completion
/// callback. The thread which calls `init` owns `drain` and `deinit`; it must
/// keep the queue alive until every accepted completion has been drained or
/// cancelled. A rejected completion remains owned by its caller.
pub const CompletionQueue = struct {
    allocator: std.mem.Allocator,
    storage: []Completion,
    owner_thread: usize,
    mutex: std.atomic.Mutex = .unlocked,
    closed: bool = false,
    released: bool = false,
    head: usize = 0,
    tail: usize = 0,
    count: usize = 0,

    pub const InitError = error{ InvalidLimit, OutOfMemory };

    pub fn init(allocator: std.mem.Allocator, capacity: usize) InitError!CompletionQueue {
        if (capacity == 0) return error.InvalidLimit;
        return .{
            .allocator = allocator,
            .storage = allocator.alloc(Completion, capacity) catch return error.OutOfMemory,
            .owner_thread = std.Thread.getCurrentId(),
        };
    }

    /// A `PostFn`-compatible callback. On success, ownership of `completion`
    /// transfers to the queue. On rejection, the caller retains ownership.
    pub fn post(context: ?*anyopaque, completion: Completion) bool {
        const self: *CompletionQueue = @ptrCast(@alignCast(context.?));
        lock(&self.mutex);
        defer unlock(&self.mutex);
        if (self.closed or self.count == self.storage.len) return false;
        self.storage[self.tail] = completion;
        self.tail = (self.tail + 1) % self.storage.len;
        self.count += 1;
        return true;
    }

    /// Delivers all currently queued completions on the owner thread.
    pub fn drain(self: *CompletionQueue) void {
        std.debug.assert(std.Thread.getCurrentId() == self.owner_thread);
        while (true) {
            lock(&self.mutex);
            if (self.count == 0) {
                unlock(&self.mutex);
                return;
            }
            var completion = self.storage[self.head];
            self.head = (self.head + 1) % self.storage.len;
            self.count -= 1;
            unlock(&self.mutex);
            completion.deliver();
        }
    }

    /// Rejects future posts and releases accepted completions not yet drained.
    /// Repeated calls are safe. Concurrent posts are serialized with shutdown.
    pub fn deinit(self: *CompletionQueue) void {
        std.debug.assert(std.Thread.getCurrentId() == self.owner_thread);
        lock(&self.mutex);
        if (self.released) {
            unlock(&self.mutex);
            return;
        }
        self.closed = true;
        while (self.count != 0) {
            var completion = self.storage[self.head];
            self.head = (self.head + 1) % self.storage.len;
            self.count -= 1;
            completion.deinit();
        }
        const storage = self.storage;
        self.storage = &.{};
        self.released = true;
        unlock(&self.mutex);
        self.allocator.free(storage);
    }
};

pub const SubmitError = error{ QueueFull, QueuedBytesFull, Closed, OutOfMemory };

pub const QueueBudget = struct {
    mutex: std.atomic.Mutex = .unlocked,
    max_bytes: usize,
    used_bytes: usize = 0,

    pub fn init(max_bytes: usize) QueueBudget {
        return .{ .max_bytes = max_bytes };
    }

    fn reserve(self: *QueueBudget, bytes: usize) bool {
        lock(&self.mutex);
        defer unlock(&self.mutex);
        if (bytes > self.max_bytes -| self.used_bytes) return false;
        self.used_bytes += bytes;
        return true;
    }

    fn release(self: *QueueBudget, bytes: usize) void {
        lock(&self.mutex);
        self.used_bytes -= bytes;
        unlock(&self.mutex);
    }
};

const Request = union(enum) {
    put: struct { key: []u8, value: []u8 },
    get: []u8,
    delete: []u8,
    batch: []kvstore.BatchOperation,
    scan: struct { prefix: []u8, cursor: ?[]u8, limit: usize, observed_at_ms: i64 },

    fn deinit(self: *Request, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .put => |put| {
                allocator.free(put.key);
                allocator.free(put.value);
            },
            .get, .delete => |bytes| allocator.free(bytes),
            .batch => |operations| {
                for (operations) |operation| freeOperation(allocator, operation);
                allocator.free(operations);
            },
            .scan => |scan| {
                allocator.free(scan.prefix);
                if (scan.cursor) |cursor| allocator.free(cursor);
            },
        }
        self.* = undefined;
    }
};

const Queued = struct {
    request: Request,
    kind: CompletionKind,
    callback: CompletionFn,
    context: ?*anyopaque,
    reserved_bytes: usize,
    budget: ?*QueueBudget,
};

pub const AsyncStore = struct {
    allocator: std.mem.Allocator,
    path: []u8,
    migrations: []kvstore.Migration,
    post: PostFn,
    post_context: ?*anyopaque,
    worker_hook: ?WorkerHook = null,
    worker_hook_context: ?*anyopaque = null,
    worker_fault_hook: ?WorkerFaultHook = null,
    worker_fault_context: ?*anyopaque = null,
    queue: []Queued,
    dropped: []Completion,
    dropped_count: usize = 0,
    max_queued_bytes: usize = std.math.maxInt(usize),
    queued_bytes: usize = 0,
    active_completions: usize = 0,
    destroy_requested: bool = false,
    head: usize = 0,
    tail: usize = 0,
    count: usize = 0,
    mutex: std.atomic.Mutex = .unlocked,
    stopping: bool = false,
    joined: bool = false,
    thread: std.Thread,
    startup: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),
    startup_error: kvstore.Error = error.Sqlite,
    released: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    /// Opens the worker asynchronously and waits only for worker startup.
    /// `path`, migration entries, and every later request payload are copied.
    pub fn init(
        allocator: std.mem.Allocator,
        path: []const u8,
        migrations: []const kvstore.Migration,
        post: PostFn,
        post_context: ?*anyopaque,
        capacity: usize,
    ) kvstore.Error!*AsyncStore {
        return initWithLimits(allocator, path, migrations, post, post_context, capacity, std.math.maxInt(usize));
    }

    /// Like `init`, with an aggregate bound on copied request bytes retained
    /// by queued and in-flight completions.
    pub fn initWithLimits(
        allocator: std.mem.Allocator,
        path: []const u8,
        migrations: []const kvstore.Migration,
        post: PostFn,
        post_context: ?*anyopaque,
        capacity: usize,
        max_queued_bytes: usize,
    ) kvstore.Error!*AsyncStore {
        return initWithWorkerHookAndLimits(allocator, path, migrations, post, post_context, capacity, max_queued_bytes, null, null);
    }

    /// Variant used by host integrations that need to observe worker ownership
    /// transitions. The hook runs on the worker after dequeue and before the
    /// storage operation; it must not call back into the host runtime.
    pub fn initWithWorkerHook(
        allocator: std.mem.Allocator,
        path: []const u8,
        migrations: []const kvstore.Migration,
        post: PostFn,
        post_context: ?*anyopaque,
        capacity: usize,
        worker_hook: ?WorkerHook,
        worker_hook_context: ?*anyopaque,
    ) kvstore.Error!*AsyncStore {
        return initWithWorkerHookAndLimits(allocator, path, migrations, post, post_context, capacity, std.math.maxInt(usize), worker_hook, worker_hook_context);
    }

    pub fn initWithWorkerHookAndLimits(
        allocator: std.mem.Allocator,
        path: []const u8,
        migrations: []const kvstore.Migration,
        post: PostFn,
        post_context: ?*anyopaque,
        capacity: usize,
        max_queued_bytes: usize,
        worker_hook: ?WorkerHook,
        worker_hook_context: ?*anyopaque,
    ) kvstore.Error!*AsyncStore {
        return initWithHooksAndLimits(allocator, path, migrations, post, post_context, capacity, max_queued_bytes, worker_hook, worker_hook_context, null, null);
    }

    /// Variant used by deterministic failure tests. A hook returning true
    /// after dequeue produces an error completion and releases the request
    /// without touching SQLite.
    pub fn initWithWorkerFaultHook(
        allocator: std.mem.Allocator,
        path: []const u8,
        migrations: []const kvstore.Migration,
        post: PostFn,
        post_context: ?*anyopaque,
        capacity: usize,
        worker_fault_hook: ?WorkerFaultHook,
        worker_fault_context: ?*anyopaque,
    ) kvstore.Error!*AsyncStore {
        return initWithHooksAndLimits(allocator, path, migrations, post, post_context, capacity, std.math.maxInt(usize), null, null, worker_fault_hook, worker_fault_context);
    }

    fn initWithHooksAndLimits(
        allocator: std.mem.Allocator,
        path: []const u8,
        migrations: []const kvstore.Migration,
        post: PostFn,
        post_context: ?*anyopaque,
        capacity: usize,
        max_queued_bytes: usize,
        worker_hook: ?WorkerHook,
        worker_hook_context: ?*anyopaque,
        worker_fault_hook: ?WorkerFaultHook,
        worker_fault_context: ?*anyopaque,
    ) kvstore.Error!*AsyncStore {
        if (capacity == 0) return error.InvalidLimit;
        const owned_path = allocator.dupe(u8, path) catch return error.Sqlite;
        const owned_migrations = allocator.dupe(kvstore.Migration, migrations) catch {
            allocator.free(owned_path);
            return error.Sqlite;
        };
        const queue = allocator.alloc(Queued, capacity) catch {
            allocator.free(owned_migrations);
            allocator.free(owned_path);
            return error.Sqlite;
        };
        const dropped = allocator.alloc(Completion, capacity + 1) catch {
            allocator.free(queue);
            allocator.free(owned_migrations);
            allocator.free(owned_path);
            return error.Sqlite;
        };

        // The handle itself is retained after release so stale repeated
        // close/deinit calls remain safe; use the process allocator so this
        // intentional handle lifetime is not charged as an adapter leak.
        const self = std.heap.page_allocator.create(AsyncStore) catch {
            allocator.free(dropped);
            allocator.free(queue);
            allocator.free(owned_migrations);
            allocator.free(owned_path);
            return error.Sqlite;
        };
        self.* = .{
            .allocator = allocator,
            .path = owned_path,
            .migrations = owned_migrations,
            .post = post,
            .post_context = post_context,
            .worker_hook = worker_hook,
            .worker_hook_context = worker_hook_context,
            .worker_fault_hook = worker_fault_hook,
            .worker_fault_context = worker_fault_context,
            .max_queued_bytes = max_queued_bytes,
            .queue = queue,
            .dropped = dropped,
            .thread = undefined,
        };
        self.thread = std.Thread.spawn(.{}, workerMain, .{self}) catch {
            self.releaseStorageAndDestroy();
            return error.Sqlite;
        };
        while (self.startup.load(.acquire) == 0) std.Thread.yield() catch {};
        if (self.startup.load(.acquire) == 2) {
            self.thread.join();
            const err = self.startup_error;
            self.releaseStorageAndDestroy();
            return err;
        }
        return self;
    }

    /// Stops new admission. Queued work drains before the worker exits.
    /// This method never joins and is safe to call from a host-loop callback.
    pub fn close(self: *AsyncStore) void {
        if (self.released.load(.acquire)) return;
        lock(&self.mutex);
        self.stopping = true;
        unlock(&self.mutex);
    }

    /// Stops admission, joins the worker, and releases adapter-owned memory.
    /// Call this from an owner/lifecycle thread, not from a completion callback.
    pub fn deinit(self: *AsyncStore) void {
        if (self.released.load(.acquire)) return;
        self.close();
        if (!self.joined) {
            self.thread.join();
            self.joined = true;
        }
        lock(&self.mutex);
        while (self.count != 0) {
            var item = self.queue[self.head];
            self.head = (self.head + 1) % self.queue.len;
            self.count -= 1;
            item.request.deinit(self.allocator);
            self.queued_bytes -= item.reserved_bytes;
            if (item.budget) |budget| budget.release(item.reserved_bytes);
        }
        unlock(&self.mutex);
        while (true) {
            lock(&self.mutex);
            if (self.dropped_count == 0) {
                unlock(&self.mutex);
                break;
            }
            self.dropped_count -= 1;
            var completion = self.dropped[self.dropped_count];
            unlock(&self.mutex);
            completion.deinit();
        }
        lock(&self.mutex);
        self.destroy_requested = true;
        const can_release = self.active_completions == 0;
        unlock(&self.mutex);
        if (can_release) self.releaseStorage();
    }

    fn releaseStorage(self: *AsyncStore) void {
        if (self.released.cmpxchgStrong(false, true, .acq_rel, .acquire) != null) return;
        const allocator = self.allocator;
        allocator.free(self.queue);
        allocator.free(self.dropped);
        allocator.free(self.migrations);
        allocator.free(self.path);
        // Keep the small handle allocation alive so repeated close/deinit calls
        // remain lifetime-safe. All owned storage has been released above.
    }

    fn releaseStorageAndDestroy(self: *AsyncStore) void {
        self.releaseStorage();
    }

    /// Delivers completions whose host post was rejected. Call this from the
    /// host/runtime owner thread before draining or destroying the store.
    pub fn drainDropped(self: *AsyncStore) void {
        while (true) {
            lock(&self.mutex);
            if (self.dropped_count == 0) {
                unlock(&self.mutex);
                return;
            }
            self.dropped_count -= 1;
            var completion = self.dropped[self.dropped_count];
            unlock(&self.mutex);
            completion.deliverDropped();
        }
    }

    pub fn submitPut(self: *AsyncStore, key: []const u8, value: []const u8, callback: CompletionFn, context: ?*anyopaque) SubmitError!void {
        return self.submitPutWithBudget(key, value, callback, context, null);
    }

    pub fn submitPutWithBudget(self: *AsyncStore, key: []const u8, value: []const u8, callback: CompletionFn, context: ?*anyopaque, budget: ?*QueueBudget) SubmitError!void {
        const owned_key = self.allocator.dupe(u8, key) catch return error.OutOfMemory;
        errdefer self.allocator.free(owned_key);
        const owned_value = self.allocator.dupe(u8, value) catch return error.OutOfMemory;
        errdefer self.allocator.free(owned_value);
        return self.enqueue(.{ .put = .{ .key = owned_key, .value = owned_value } }, .put, callback, context, key.len + value.len, budget);
    }

    pub fn submitGet(self: *AsyncStore, key: []const u8, callback: CompletionFn, context: ?*anyopaque) SubmitError!void {
        return self.submitGetWithBudget(key, callback, context, null);
    }

    pub fn submitGetWithBudget(self: *AsyncStore, key: []const u8, callback: CompletionFn, context: ?*anyopaque, budget: ?*QueueBudget) SubmitError!void {
        const owned_key = self.allocator.dupe(u8, key) catch return error.OutOfMemory;
        return self.enqueue(.{ .get = owned_key }, .get, callback, context, key.len, budget) catch |err| {
            self.allocator.free(owned_key);
            return err;
        };
    }

    pub fn submitDelete(self: *AsyncStore, key: []const u8, callback: CompletionFn, context: ?*anyopaque) SubmitError!void {
        return self.submitDeleteWithBudget(key, callback, context, null);
    }

    pub fn submitDeleteWithBudget(self: *AsyncStore, key: []const u8, callback: CompletionFn, context: ?*anyopaque, budget: ?*QueueBudget) SubmitError!void {
        const owned_key = self.allocator.dupe(u8, key) catch return error.OutOfMemory;
        return self.enqueue(.{ .delete = owned_key }, .delete, callback, context, key.len, budget) catch |err| {
            self.allocator.free(owned_key);
            return err;
        };
    }

    pub fn submitBatch(self: *AsyncStore, operations: []const kvstore.BatchOperation, callback: CompletionFn, context: ?*anyopaque) SubmitError!void {
        const copied = copyBatch(self.allocator, operations) catch return error.OutOfMemory;
        return self.enqueue(.{ .batch = copied }, .batch, callback, context, batchBytes(operations), null) catch |err| {
            var request = Request{ .batch = copied };
            request.deinit(self.allocator);
            return err;
        };
    }

    pub fn submitScan(self: *AsyncStore, prefix: []const u8, cursor: ?[]const u8, limit: usize, observed_at_ms: i64, callback: CompletionFn, context: ?*anyopaque) SubmitError!void {
        return self.submitScanWithBudget(prefix, cursor, limit, observed_at_ms, callback, context, null);
    }

    pub fn submitScanWithBudget(self: *AsyncStore, prefix: []const u8, cursor: ?[]const u8, limit: usize, observed_at_ms: i64, callback: CompletionFn, context: ?*anyopaque, budget: ?*QueueBudget) SubmitError!void {
        const owned_prefix = self.allocator.dupe(u8, prefix) catch return error.OutOfMemory;
        errdefer self.allocator.free(owned_prefix);
        const owned_cursor = if (cursor) |value| self.allocator.dupe(u8, value) catch return error.OutOfMemory else null;
        errdefer if (owned_cursor) |value| self.allocator.free(value);
        return self.enqueue(.{ .scan = .{ .prefix = owned_prefix, .cursor = owned_cursor, .limit = limit, .observed_at_ms = observed_at_ms } }, .scan, callback, context, prefix.len + if (cursor) |value| value.len else 0, budget);
    }

    fn enqueue(self: *AsyncStore, request: Request, kind: CompletionKind, callback: CompletionFn, context: ?*anyopaque, reserved_bytes: usize, budget: ?*QueueBudget) SubmitError!void {
        lock(&self.mutex);
        defer unlock(&self.mutex);
        if (self.stopping) return error.Closed;
        if (self.count == self.queue.len) return error.QueueFull;
        if (reserved_bytes > self.max_queued_bytes -| self.queued_bytes) return error.QueuedBytesFull;
        if (budget) |account| if (!account.reserve(reserved_bytes)) return error.QueuedBytesFull;
        self.queued_bytes += reserved_bytes;
        self.queue[self.tail] = .{ .request = request, .kind = kind, .callback = callback, .context = context, .reserved_bytes = reserved_bytes, .budget = budget };
        self.tail = (self.tail + 1) % self.queue.len;
        self.count += 1;
    }

    fn releaseCompletion(self: *AsyncStore, bytes: usize, budget: ?*QueueBudget) void {
        var can_release = false;
        lock(&self.mutex);
        self.queued_bytes -= bytes;
        self.active_completions -= 1;
        can_release = self.destroy_requested and self.active_completions == 0;
        unlock(&self.mutex);
        if (budget) |account| account.release(bytes);
        if (can_release) self.releaseStorage();
    }
};

fn workerMain(self: *AsyncStore) void {
    var store = kvstore.Store.open(self.allocator, self.path, self.migrations) catch |err| {
        self.startup_error = err;
        self.startup.store(2, .release);
        return;
    };
    defer store.close();
    self.startup.store(1, .release);

    while (true) {
        lock(&self.mutex);
        if (self.count == 0) {
            const should_stop = self.stopping;
            unlock(&self.mutex);
            if (should_stop) break;
            std.Thread.yield() catch {};
            continue;
        }
        var item = self.queue[self.head];
        self.head = (self.head + 1) % self.queue.len;
        self.count -= 1;
        unlock(&self.mutex);
        if (self.worker_hook) |hook| hook(self.worker_hook_context, item.kind);
        const injected = if (self.worker_fault_hook) |hook| hook(self.worker_fault_context, item.kind) else false;
        if (injected) self.close();
        execute(self, &store, &item, if (injected) error.WorkerFailure else null);
    }
}

fn execute(self: *AsyncStore, store: *kvstore.Store, item: *Queued, forced_error: ?kvstore.Error) void {
    lock(&self.mutex);
    self.active_completions += 1;
    unlock(&self.mutex);
    var completion = Completion{ .kind = item.kind, .callback = item.callback, .context = item.context, .result = undefined, .allocator = self.allocator, .accounting = self, .reserved_bytes = item.reserved_bytes, .budget = item.budget };
    if (forced_error) |err| {
        completion.result = .{ .err = err };
    } else switch (item.request) {
        .put => |put| {
            completion.result = if (store.putRaw(put.key, put.value)) |_| .{ .ok = {} } else |err| .{ .err = err };
        },
        .get => |key| {
            completion.result = if (store.getRaw(self.allocator, key)) |value| .{ .value = value } else |err| .{ .err = err };
        },
        .delete => |key| {
            completion.result = if (store.deleteRaw(key)) |deleted| .{ .deleted = deleted } else |err| .{ .err = err };
        },
        .batch => |operations| {
            completion.result = if (store.applyBatch(operations)) |_| .{ .ok = {} } else |err| .{ .err = err };
        },
        .scan => |scan| {
            completion.result = if (store.scan(self.allocator, scan.prefix, scan.cursor, scan.limit, scan.observed_at_ms)) |page| .{ .page = page } else |err| .{ .err = err };
        },
    }
    item.request.deinit(self.allocator);
    if (!self.post(self.post_context, completion)) {
        // A failed post means the host loop can no longer receive ownership
        // of completions. Make the adapter terminal before accepting more
        // work; queued requests still drain and are released by the worker.
        self.close();
        lock(&self.mutex);
        if (self.dropped_count == self.dropped.len) {
            unlock(&self.mutex);
            completion.deinit();
            return;
        }
        self.dropped[self.dropped_count] = completion;
        self.dropped_count += 1;
        unlock(&self.mutex);
    }
}

fn copyBatch(allocator: std.mem.Allocator, operations: []const kvstore.BatchOperation) ![]kvstore.BatchOperation {
    const copied = try allocator.alloc(kvstore.BatchOperation, operations.len);
    var initialized: usize = 0;
    errdefer {
        for (copied[0..initialized]) |operation| freeOperation(allocator, operation);
        allocator.free(copied);
    }
    for (operations, 0..) |operation, index| {
        copied[index] = try copyOperation(allocator, operation);
        initialized += 1;
    }
    return copied;
}

fn copyOperation(allocator: std.mem.Allocator, operation: kvstore.BatchOperation) !kvstore.BatchOperation {
    return switch (operation) {
        .put => |put| blk: {
            const key = try allocator.dupe(u8, put.key);
            errdefer allocator.free(key);
            const value = try allocator.dupe(u8, put.value);
            break :blk .{ .put = .{ .key = key, .value = value } };
        },
        .delete => |key| .{ .delete = try allocator.dupe(u8, key) },
        .increment => |increment| .{ .increment = .{ .key = try allocator.dupe(u8, increment.key), .amount = increment.amount } },
        .compare_and_swap => |cas| blk: {
            const key = try allocator.dupe(u8, cas.key);
            errdefer allocator.free(key);
            const value = try allocator.dupe(u8, cas.value);
            break :blk .{ .compare_and_swap = .{ .key = key, .expected_version = cas.expected_version, .value = value } };
        },
    };
}

fn freeOperation(allocator: std.mem.Allocator, operation: kvstore.BatchOperation) void {
    switch (operation) {
        .put => |put| {
            allocator.free(put.key);
            allocator.free(put.value);
        },
        .delete => |key| allocator.free(key),
        .increment => |increment| allocator.free(increment.key),
        .compare_and_swap => |cas| {
            allocator.free(cas.key);
            allocator.free(cas.value);
        },
    }
}

fn batchBytes(operations: []const kvstore.BatchOperation) usize {
    var total: usize = 0;
    for (operations) |operation| total += switch (operation) {
        .put => |put| put.key.len + put.value.len,
        .delete => |key| key.len,
        .increment => |increment| increment.key.len,
        .compare_and_swap => |cas| cas.key.len + cas.value.len,
    };
    return total;
}

fn lock(mutex: *std.atomic.Mutex) void {
    while (!mutex.tryLock()) std.atomic.spinLoopHint();
}

fn unlock(mutex: *std.atomic.Mutex) void {
    mutex.unlock();
}

fn noopMigration(_: *kvstore.Store) anyerror!void {}

const Poster = struct {
    allocator: std.mem.Allocator,
    mutex: std.atomic.Mutex = .unlocked,
    completions: std.ArrayListUnmanaged(Completion) = .empty,
    callback_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    hold_post: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    post_entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn post(context: ?*anyopaque, completion: Completion) bool {
        const self: *Poster = @ptrCast(@alignCast(context.?));
        if (self.hold_post.load(.acquire)) {
            self.post_entered.store(true, .release);
            while (self.hold_post.load(.acquire)) std.Thread.yield() catch {};
        }
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();
        self.completions.append(self.allocator, completion) catch return false;
        return true;
    }

    fn callback(context: ?*anyopaque, completion: *const Completion) void {
        _ = completion;
        const self: *Poster = @ptrCast(@alignCast(context.?));
        _ = self.callback_count.fetchAdd(1, .monotonic);
    }

    fn drain(self: *Poster) void {
        while (true) {
            while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
            if (self.completions.items.len == 0) {
                self.mutex.unlock();
                return;
            }
            var completion = self.completions.orderedRemove(0);
            self.mutex.unlock();
            completion.deliver();
        }
    }

    fn deinit(self: *Poster) void {
        self.drain();
        self.completions.deinit(self.allocator);
    }

    fn hasCompletions(self: *Poster) bool {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();
        return self.completions.items.len != 0;
    }
};

const QueueProbe = struct {
    callbacks: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    owner_thread: usize,
    wrong_thread: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn callback(context: ?*anyopaque, completion: *const Completion) void {
        _ = completion;
        const self: *QueueProbe = @ptrCast(@alignCast(context.?));
        if (std.Thread.getCurrentId() != self.owner_thread) self.wrong_thread.store(true, .release);
        _ = self.callbacks.fetchAdd(1, .monotonic);
    }
};

fn testCompletion(allocator: std.mem.Allocator, callback: CompletionFn, context: ?*anyopaque) Completion {
    return .{
        .kind = .put,
        .callback = callback,
        .context = context,
        .result = .{ .ok = {} },
        .allocator = allocator,
    };
}

test "completion queue bounds posts and drains only on its owner" {
    var queue = try CompletionQueue.init(std.testing.allocator, 1);
    defer queue.deinit();
    var probe = QueueProbe{ .owner_thread = std.Thread.getCurrentId() };

    try std.testing.expect(CompletionQueue.post(&queue, testCompletion(std.testing.allocator, QueueProbe.callback, &probe)));
    try std.testing.expectEqual(@as(usize, 0), probe.callbacks.load(.monotonic));
    var rejected = testCompletion(std.testing.allocator, QueueProbe.callback, &probe);
    try std.testing.expect(!CompletionQueue.post(&queue, rejected));
    rejected.deinit();
    queue.drain();
    try std.testing.expectEqual(@as(usize, 1), probe.callbacks.load(.monotonic));
    try std.testing.expect(!probe.wrong_thread.load(.acquire));
    queue.drain();
}

test "completion queue concurrently accepts posts and deinit releases undrained work" {
    var queue = try CompletionQueue.init(std.testing.allocator, 32);
    var probe = QueueProbe{ .owner_thread = std.Thread.getCurrentId() };
    const Worker = struct {
        queue: *CompletionQueue,
        probe: *QueueProbe,

        fn run(self: *@This()) void {
            var index: usize = 0;
            while (index < 8) : (index += 1) {
                const completion = testCompletion(std.testing.allocator, QueueProbe.callback, self.probe);
                while (!CompletionQueue.post(self.queue, completion)) std.Thread.yield() catch {};
            }
        }
    };
    var workers: [4]std.Thread = undefined;
    var worker_state: [4]Worker = undefined;
    for (&worker_state, 0..) |*state, index| {
        state.* = .{ .queue = &queue, .probe = &probe };
        workers[index] = try std.Thread.spawn(.{}, Worker.run, .{state});
    }
    while (probe.callbacks.load(.acquire) < 32) {
        queue.drain();
        std.Thread.yield() catch {};
    }
    for (workers) |worker| worker.join();
    queue.drain();
    try std.testing.expectEqual(@as(usize, 32), probe.callbacks.load(.monotonic));
    queue.deinit();
    queue.deinit();

    var gpa = std.heap.DebugAllocator(.{}){};
    var cleanup_queue = try CompletionQueue.init(gpa.allocator(), 1);
    const result = try gpa.allocator().dupe(u8, "undrained");
    const undrained = Completion{
        .kind = .get,
        .callback = QueueProbe.callback,
        .context = &probe,
        .result = .{ .value = result },
        .allocator = gpa.allocator(),
    };
    try std.testing.expect(CompletionQueue.post(&cleanup_queue, undrained));
    cleanup_queue.deinit();
    cleanup_queue.deinit();
    try std.testing.expectEqual(std.heap.Check.ok, gpa.deinit());
}

test "completion queue rejects closed posts without taking ownership" {
    try std.testing.expectError(
        error.InvalidLimit,
        CompletionQueue.init(std.testing.allocator, 0),
    );

    var gpa = std.heap.DebugAllocator(.{}){};
    var queue = try CompletionQueue.init(gpa.allocator(), 1);
    var probe = QueueProbe{ .owner_thread = std.Thread.getCurrentId() };

    const accepted_result = try gpa.allocator().dupe(u8, "accepted");
    const accepted = Completion{
        .kind = .get,
        .callback = QueueProbe.callback,
        .context = &probe,
        .result = .{ .value = accepted_result },
        .allocator = gpa.allocator(),
    };
    try std.testing.expect(CompletionQueue.post(&queue, accepted));
    queue.deinit();

    const rejected_result = try gpa.allocator().dupe(u8, "rejected");
    var rejected = Completion{
        .kind = .get,
        .callback = QueueProbe.callback,
        .context = &probe,
        .result = .{ .value = rejected_result },
        .allocator = gpa.allocator(),
    };
    try std.testing.expect(!CompletionQueue.post(&queue, rejected));
    try std.testing.expectEqual(@as(usize, 0), probe.callbacks.load(.monotonic));
    rejected.deinit();
    queue.deinit();

    try std.testing.expectEqual(std.heap.Check.ok, gpa.deinit());
}

test "completion queue integrates AsyncStore accepted and rejected delivery" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var queue = try CompletionQueue.init(std.testing.allocator, 1);
    var probe = QueueProbe{ .owner_thread = std.Thread.getCurrentId() };
    var store = try AsyncStore.init(
        std.testing.allocator,
        path,
        &.{},
        CompletionQueue.post,
        &queue,
        2,
    );

    try store.submitPut("accepted", "value", QueueProbe.callback, &probe);
    try store.submitPut("rejected", "value", QueueProbe.callback, &probe);
    while (probe.callbacks.load(.acquire) == 0) {
        store.drainDropped();
        std.Thread.yield() catch {};
    }
    queue.drain();
    store.drainDropped();
    store.deinit();
    queue.deinit();
    try std.testing.expectEqual(@as(usize, 2), probe.callbacks.load(.monotonic));
    try std.testing.expect(!probe.wrong_thread.load(.acquire));
}

fn databasePath(tmp: *std.testing.TmpDir) ![]u8 {
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    return std.fs.path.join(std.testing.allocator, &.{ directory, "async.db" });
}

test "async worker copies requests and posts completions off the submit path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 4);
    defer store.deinit();

    var key = [_]u8{ 0, 0xff };
    var value = [_]u8{ 'o', 'r', 'i', 'g', 'i', 'n', 'a', 'l' };
    try store.submitPut(&key, &value, Poster.callback, &poster);
    key[0] = 9;
    value[0] = 'x';
    try store.submitGet(&[_]u8{ 0, 0xff }, Poster.callback, &poster);
    try std.testing.expectEqual(@as(usize, 0), poster.callback_count.load(.monotonic));
    while (poster.callback_count.load(.monotonic) < 2) {
        poster.drain();
        std.Thread.yield() catch {};
    }
    poster.drain();
    try std.testing.expectEqual(@as(usize, 2), poster.callback_count.load(.monotonic));
}

test "async worker rejects full and closed queues and drains on deinit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 1);

    poster.hold_post.store(true, .release);
    try store.submitPut("key", "value", Poster.callback, &poster);
    while (!poster.post_entered.load(.acquire)) std.Thread.yield() catch {};
    try store.submitPut("key2", "value", Poster.callback, &poster);
    try std.testing.expectError(error.QueueFull, store.submitPut("key3", "value", Poster.callback, &poster));
    store.close();
    try std.testing.expectError(error.Closed, store.submitGet("key", Poster.callback, &poster));
    poster.hold_post.store(false, .release);
    store.deinit();
    try std.testing.expectEqual(@as(usize, 2), poster.completions.items.len);
    poster.drain();
    try std.testing.expectEqual(@as(usize, 2), poster.callback_count.load(.monotonic));
}

test "async worker releases queued byte reservations after completion" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try AsyncStore.initWithLimits(std.testing.allocator, path, &.{}, Poster.post, &poster, 2, 4);
    defer store.deinit();

    try store.submitPut("a", "123", Poster.callback, &poster);
    while (!poster.hasCompletions()) std.Thread.yield() catch {};
    try std.testing.expectError(error.QueuedBytesFull, store.submitPut("b", "12", Poster.callback, &poster));
    poster.drain();
    try store.submitPut("b", "12", Poster.callback, &poster);
    while (poster.callback_count.load(.monotonic) < 2) {
        poster.drain();
        std.Thread.yield() catch {};
    }
}

test "async batch copies every operation payload" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 4);
    defer store.deinit();
    var key = [_]u8{1};
    var value = [_]u8{'v'};
    try store.submitBatch(&.{.{ .put = .{ .key = &key, .value = &value } }}, Poster.callback, &poster);
    key[0] = 2;
    value[0] = 'x';
    while (poster.callback_count.load(.monotonic) == 0) {
        poster.drain();
        std.Thread.yield() catch {};
    }
    poster.drain();
    var check = try kvstore.Store.open(std.testing.allocator, path, &.{});
    defer check.close();
    try std.testing.expect(try check.exists(&[_]u8{1}));
    try std.testing.expect(!(try check.exists(&[_]u8{2})));
}

test "async worker reports operation errors exactly once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 2);
    defer store.deinit();
    var saw_error = false;
    const error_callback = struct {
        fn check(context: ?*anyopaque, completion: *const Completion) void {
            const saw: *bool = @ptrCast(@alignCast(context.?));
            saw.* = switch (completion.result) {
                .err => |err| err == error.InvalidLimit,
                else => false,
            };
        }
    }.check;
    try store.submitScan("prefix", null, 0, 0, error_callback, &saw_error);
    while (!saw_error) {
        poster.drain();
        std.Thread.yield() catch {};
    }
}

test "async worker fault after dequeue is terminal and releases the request" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();

    const Fault = struct {
        calls: usize = 0,
        fn inject(context: ?*anyopaque, kind: CompletionKind) bool {
            _ = kind;
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            return self.calls == 1;
        }
    };
    const Probe = struct {
        calls: usize = 0,
        saw_failure: bool = false,
        fn callback(context: ?*anyopaque, completion: *const Completion) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            self.saw_failure = switch (completion.result) {
                .err => |err| err == error.WorkerFailure,
                else => false,
            };
        }
    };
    var fault = Fault{};
    var probe = Probe{};
    var store = try AsyncStore.initWithWorkerFaultHook(
        std.testing.allocator,
        path,
        &.{},
        Poster.post,
        &poster,
        2,
        Fault.inject,
        &fault,
    );
    defer store.deinit();

    try store.submitPut("discarded", "value", Probe.callback, &probe);
    while (probe.calls == 0) {
        poster.drain();
        std.Thread.yield() catch {};
    }
    poster.drain();
    try std.testing.expect(probe.saw_failure);
    try std.testing.expectEqual(@as(usize, 1), fault.calls);
    try std.testing.expectError(error.Closed, store.submitPut("rejected", "value", Probe.callback, &probe));
    var reopened = try kvstore.Store.open(std.testing.allocator, path, &.{});
    defer reopened.close();
    try std.testing.expect(!(try reopened.exists("discarded")));
}

test "async worker continues after an operation error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 2);
    defer store.deinit();

    const Probe = struct {
        calls: usize = 0,
        errors: usize = 0,
        puts: usize = 0,

        fn callback(context: ?*anyopaque, completion: *const Completion) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            switch (completion.result) {
                .err => |err| {
                    if (err == error.InvalidLimit) self.errors += 1;
                },
                .ok => {
                    if (completion.kind == .put) self.puts += 1;
                },
                else => {},
            }
        }
    };
    var probe = Probe{};
    try store.submitScan("prefix", null, 0, 0, Probe.callback, &probe);
    try store.submitPut("key", "value", Probe.callback, &probe);
    while (probe.calls < 2) {
        poster.drain();
        std.Thread.yield() catch {};
    }
    poster.drain();

    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.errors);
    try std.testing.expectEqual(@as(usize, 1), probe.puts);
}

const ResultProbe = struct {
    callback_thread: usize = 0,
    put_ok: bool = false,
    value_ok: bool = false,
    deleted_ok: bool = false,
    page_ok: bool = false,
    calls: usize = 0,

    fn callback(context: ?*anyopaque, completion: *const Completion) void {
        const self: *ResultProbe = @ptrCast(@alignCast(context.?));
        self.callback_thread = std.Thread.getCurrentId();
        self.calls += 1;
        switch (completion.kind) {
            .put => self.put_ok = switch (completion.result) {
                .ok => true,
                else => false,
            },
            .get => self.value_ok = switch (completion.result) {
                .value => |value| value != null and std.mem.eql(u8, value.?, "value"),
                else => false,
            },
            .delete => self.deleted_ok = switch (completion.result) {
                .deleted => |deleted| deleted,
                else => false,
            },
            .scan => self.page_ok = switch (completion.result) {
                .page => |page| page.entries.len == 1 and
                    std.mem.eql(u8, page.entries[0].key, "prefix/key") and
                    std.mem.eql(u8, page.entries[0].value, "value"),
                else => false,
            },
            .batch => {},
        }
    }
};

test "async completions deliver owned get and scan results on the host thread" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 8);
    defer store.deinit();

    var probe = ResultProbe{};
    const host_thread = std.Thread.getCurrentId();
    try store.submitPut("prefix/key", "value", ResultProbe.callback, &probe);
    try store.submitGet("prefix/key", ResultProbe.callback, &probe);
    try store.submitDelete("prefix/key", ResultProbe.callback, &probe);
    try store.submitPut("prefix/key", "value", ResultProbe.callback, &probe);
    try store.submitScan("prefix", null, 4, 0, ResultProbe.callback, &probe);
    while (probe.calls < 5) {
        poster.drain();
        std.Thread.yield() catch {};
    }
    poster.drain();

    try std.testing.expectEqual(host_thread, probe.callback_thread);
    try std.testing.expect(probe.put_ok);
    try std.testing.expect(probe.value_ok);
    try std.testing.expect(probe.deleted_ok);
    try std.testing.expect(probe.page_ok);
}

const RejectingPoster = struct {
    calls: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    fn post(context: ?*anyopaque, completion: Completion) bool {
        _ = completion;
        const self: *RejectingPoster = @ptrCast(@alignCast(context.?));
        _ = self.calls.fetchAdd(1, .monotonic);
        return false;
    }
};

test "rejected host posts release operation-owned completion results" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = RejectingPoster{};
    var store = try AsyncStore.init(std.testing.allocator, path, &.{}, RejectingPoster.post, &poster, 2);
    try store.submitPut("key", "value", Poster.callback, &poster);
    try store.submitGet("key", Poster.callback, &poster);
    store.deinit();
    try std.testing.expectEqual(@as(usize, 2), poster.calls.load(.monotonic));
}

test "rejected host post closes the worker before accepting more work" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = RejectingPoster{};
    var store = try AsyncStore.init(std.testing.allocator, path, &.{}, RejectingPoster.post, &poster, 2);
    defer store.deinit();

    try store.submitPut("key", "value", Poster.callback, &poster);
    while (poster.calls.load(.acquire) == 0) std.Thread.yield() catch {};
    try std.testing.expectError(error.Closed, store.submitGet("key", Poster.callback, &poster));
}

test "rejected host post drains queued work without reopening admission" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = RejectingPoster{};
    var store = try AsyncStore.init(std.testing.allocator, path, &.{}, RejectingPoster.post, &poster, 3);

    try store.submitPut("first", "value", Poster.callback, &poster);
    try store.submitPut("second", "value", Poster.callback, &poster);
    while (poster.calls.load(.acquire) == 0) std.Thread.yield() catch {};
    try std.testing.expectError(error.Closed, store.submitPut("third", "value", Poster.callback, &poster));

    store.deinit();
    try std.testing.expectEqual(@as(usize, 2), poster.calls.load(.monotonic));
}

test "rejected host post releases its queued-byte reservation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var rejecting = RejectingPoster{};
    var callback_owner = Poster{ .allocator = std.testing.allocator };
    defer callback_owner.deinit();
    var store = try AsyncStore.initWithLimits(
        std.testing.allocator,
        path,
        &.{},
        RejectingPoster.post,
        &rejecting,
        2,
        5,
    );

    try store.submitPut("k", "1234", Poster.callback, &callback_owner);
    while (true) {
        while (!store.mutex.tryLock()) std.atomic.spinLoopHint();
        const dropped = store.dropped_count != 0;
        store.mutex.unlock();
        if (dropped) break;
        std.Thread.yield() catch {};
    }
    while (true) {
        while (!store.mutex.tryLock()) std.atomic.spinLoopHint();
        const reserved = store.queued_bytes;
        store.mutex.unlock();
        if (reserved == 5) break;
        std.Thread.yield() catch {};
    }
    store.drainDropped();
    while (!store.mutex.tryLock()) std.atomic.spinLoopHint();
    const remaining = store.queued_bytes;
    store.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 0), remaining);
    store.deinit();
}

test "cancelling an accepted completion releases bytes for later work" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try AsyncStore.initWithLimits(std.testing.allocator, path, &.{}, Poster.post, &poster, 2, 5);
    defer store.deinit();

    try store.submitPut("k", "1234", Poster.callback, &poster);
    while (!poster.hasCompletions()) std.Thread.yield() catch {};
    while (!store.mutex.tryLock()) std.atomic.spinLoopHint();
    const reserved_before_cancel = store.queued_bytes;
    store.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 5), reserved_before_cancel);

    while (!poster.mutex.tryLock()) std.atomic.spinLoopHint();
    var completion = poster.completions.orderedRemove(0);
    poster.mutex.unlock();
    completion.deinit();

    while (!store.mutex.tryLock()) std.atomic.spinLoopHint();
    const remaining = store.queued_bytes;
    store.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 0), remaining);
    try store.submitPut("z", "1234", Poster.callback, &poster);
}

test "deinit defers storage release until accepted completion is released" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try AsyncStore.initWithLimits(std.testing.allocator, path, &.{}, Poster.post, &poster, 1, 5);

    try store.submitPut("k", "1234", Poster.callback, &poster);
    while (!poster.hasCompletions()) std.Thread.yield() catch {};

    store.deinit();
    try std.testing.expectEqual(@as(usize, 1), poster.completions.items.len);
    poster.drain();
    store.deinit();
}

test "batch payloads consume and release queued-byte reservations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try AsyncStore.initWithLimits(std.testing.allocator, path, &.{}, Poster.post, &poster, 2, 3);
    defer store.deinit();

    try store.submitBatch(&.{.{ .put = .{ .key = "a", .value = "12" } }}, Poster.callback, &poster);
    while (!poster.hasCompletions()) std.Thread.yield() catch {};
    try std.testing.expectError(
        error.QueuedBytesFull,
        store.submitBatch(&.{.{ .put = .{ .key = "ab", .value = "12" } }}, Poster.callback, &poster),
    );
    poster.drain();
    try store.submitBatch(&.{.{ .put = .{ .key = "ab", .value = "1" } }}, Poster.callback, &poster);
    while (poster.callback_count.load(.monotonic) < 2) {
        poster.drain();
        std.Thread.yield() catch {};
    }
}

test "async store deinit is idempotent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 1);
    store.deinit();
    store.deinit();
}

test "async worker rejects startup failure without accepting work" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "missing", "async.db" });
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();

    try std.testing.expectError(
        error.InvalidPath,
        AsyncStore.init(
            std.testing.allocator,
            path,
            &.{.{ .version = 1, .apply = noopMigration }},
            Poster.post,
            &poster,
            2,
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), poster.completions.items.len);
}

test "async worker startup failure releases adapter allocations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "missing", "async.db" });
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();

    var gpa = std.heap.DebugAllocator(.{}){};
    const result = AsyncStore.init(
        gpa.allocator(),
        path,
        &.{.{ .version = 1, .apply = noopMigration }},
        Poster.post,
        &poster,
        2,
    );
    try std.testing.expectError(error.InvalidPath, result);
    try std.testing.expectEqual(std.heap.Check.ok, gpa.deinit());
}

test "async worker rejects zero queue capacity before startup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();

    try std.testing.expectError(
        error.InvalidLimit,
        AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 0),
    );
    try std.testing.expectEqual(@as(usize, 0), poster.completions.items.len);
}

test "async worker close is idempotent before deinit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 2);
    store.close();
    store.close();
    try std.testing.expectError(error.Closed, store.submitPut("key", "value", Poster.callback, &poster));
    store.deinit();
}

test "async queued byte budgets are independent and reusable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try AsyncStore.initWithLimits(std.testing.allocator, path, &.{}, Poster.post, &poster, 4, 64);
    defer store.deinit();
    var tenant_a = QueueBudget.init(3);
    var tenant_b = QueueBudget.init(3);

    poster.hold_post.store(true, .release);
    try store.submitPutWithBudget("a", "x", Poster.callback, &poster, &tenant_a);
    while (!poster.post_entered.load(.acquire)) std.Thread.yield() catch {};
    try std.testing.expectError(error.QueuedBytesFull, store.submitPutWithBudget("b", "x", Poster.callback, &poster, &tenant_a));
    try store.submitPutWithBudget("b", "x", Poster.callback, &poster, &tenant_b);
    poster.hold_post.store(false, .release);
    while (poster.callback_count.load(.monotonic) < 2) {
        poster.drain();
        std.Thread.yield() catch {};
    }
    try store.submitPutWithBudget("c", "x", Poster.callback, &poster, &tenant_a);
    while (poster.callback_count.load(.monotonic) < 3) {
        poster.drain();
        std.Thread.yield() catch {};
    }
}

test "async store repeated deinit remains safe beyond tombstone capacity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();

    var index: usize = 0;
    while (index < 4100) : (index += 1) {
        var store = try AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 1);
        store.deinit();
        store.deinit();
    }
}
