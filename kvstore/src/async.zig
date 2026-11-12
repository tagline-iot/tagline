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
