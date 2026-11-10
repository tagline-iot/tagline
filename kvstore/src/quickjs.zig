//! Capability-scoped QuickJS collection bindings.
//!
//! JavaScript receives only a host-created collection object. The binding
//! submits copied payloads to AsyncStore and settles rooted Promise functions
//! on the host thread; it never exposes SQL, SQLite, or a Store handle.

const std = @import("std");
const async_kvstore = @import("kvstore_async");
const kvstore = @import("kvstore");
const qjs = @cImport({
    @cInclude("quickjs.h");
});

extern fn kvstore_js_undefined() qjs.JSValue;
extern fn kvstore_js_null() qjs.JSValue;
extern fn kvstore_js_exception() qjs.JSValue;
extern fn kvstore_copy_bytes(dst: [*]u8, src: [*]const u8, len: usize) void;
extern fn kvstore_to_bytes(ctx: *qjs.JSContext, value: qjs.JSValueConst, dst: [*]u8, capacity: usize) c_int;

pub const Error = error{ InvalidCapability, InvalidCollection, InvalidValue, Closed, QueueFull, OutOfMemory, Storage };
pub const max_collection_name = 128;

pub const Capability = struct {
    token: []const u8,
    collection: []const u8,

    pub fn init(token: []const u8, collection: []const u8) Error!Capability {
        if (token.len == 0) return error.InvalidCapability;
        if (collection.len == 0 or collection.len > max_collection_name or std.mem.indexOfScalar(u8, collection, 0) != null) {
            return error.InvalidCollection;
        }
        return .{ .token = token, .collection = collection };
    }
};

const Pending = struct {
    runtime: *State,
    promise: qjs.JSValue,
    resolve: qjs.JSValue,
    reject: qjs.JSValue,
    notified: bool = false,
};

const State = struct {
    allocator: std.mem.Allocator,
    ctx: *qjs.JSContext,
    store: *async_kvstore.AsyncStore,
    prefix: []u8,
    pending: std.AutoHashMapUnmanaged(*Pending, void) = .empty,
    class_id: qjs.JSClassID = 0,
    closed: bool = false,
    deinit_requested: bool = false,
    destroyed: bool = false,
    collection_refs: usize = 0,

    fn init(allocator: std.mem.Allocator, ctx: *qjs.JSContext, store: *async_kvstore.AsyncStore, capability: Capability) Error!*State {
        const self = allocator.create(State) catch return error.OutOfMemory;
        errdefer allocator.destroy(self);
        const prefix = allocator.alloc(u8, capability.collection.len + 1) catch return error.OutOfMemory;
        @memcpy(prefix[0..capability.collection.len], capability.collection);
        prefix[capability.collection.len] = 0;
        errdefer allocator.free(prefix);
        self.* = .{ .allocator = allocator, .ctx = ctx, .store = store, .prefix = prefix };
        const runtime = qjs.JS_GetRuntime(ctx);
        _ = qjs.JS_NewClassID(runtime, &self.class_id);
        if (qjs.JS_NewClass(runtime, self.class_id, &class_def) < 0) {
            return error.Storage;
        }
        return self;
    }

    fn collection(self: *State) qjs.JSValue {
        const object = qjs.JS_NewObjectClass(self.ctx, self.class_id);
        if (qjs.JS_IsException(object)) return object;
        self.collection_refs += 1;
        _ = qjs.JS_SetOpaque(object, self);
        const methods = [_]struct {
            name: [*:0]const u8,
            function: *const fn (?*qjs.JSContext, qjs.JSValue, c_int, [*c]qjs.JSValue) callconv(.c) qjs.JSValue,
        }{
            .{ .name = "put", .function = &put },       .{ .name = "get", .function = &get },
            .{ .name = "delete", .function = &delete }, .{ .name = "scan", .function = &scan },
        };
        for (methods) |method| {
            const function = qjs.JS_NewCFunction(self.ctx, method.function, method.name, 2);
            if (qjs.JS_IsException(function) or qjs.JS_SetPropertyStr(self.ctx, object, method.name, function) < 0) {
                self.releaseCollection();
                qjs.JS_FreeValue(self.ctx, object);
                return kvstore_js_exception();
            }
        }
        return object;
    }

    fn close(self: *State) void {
        if (self.closed) return;
        self.closed = true;
        self.store.close();
        var it = self.pending.iterator();
        while (it.next()) |entry| rejectClosed(self, entry.key_ptr.*);
    }

    /// The owner must drain/cancel posted completions before this call.
    fn deinit(self: *State) void {
        // The public Runtime handle becomes an idempotent null handle; this
        // state remains heap-stable until collections and completions release it.
        if (self.destroyed) return;
        if (self.deinit_requested) return;
        self.deinit_requested = true;
        self.close();
        self.maybeDestroy();
    }

    /// Cancel a completion that the host poster accepted but will not deliver.
    /// This must run on the runtime owner thread, and transfers the same
    /// exactly-once ownership used by AsyncStore.drainDropped to the adapter.
    fn cancelCompletion(self: *State, item: *async_kvstore.Completion) void {
        if (self.destroyed) {
            item.deinit();
            return;
        }
        const pending: *Pending = @ptrCast(@alignCast(item.context orelse return));
        if (pending.runtime != self or !self.pending.contains(pending)) return;
        item.deliverDropped();
    }

    fn releaseCollection(self: *State) void {
        if (self.destroyed) return;
        std.debug.assert(self.collection_refs != 0);
        self.collection_refs -= 1;
        self.maybeDestroy();
    }

    fn maybeDestroy(self: *State) void {
        if (self.destroyed or !self.deinit_requested or self.collection_refs != 0 or self.pending.count() != 0) return;
        self.pending.deinit(self.allocator);
        self.allocator.free(self.prefix);
        self.destroyed = true;
        self.allocator.destroy(self);
    }
};

pub const Runtime = struct {
    state: ?*State,

    pub fn init(allocator: std.mem.Allocator, ctx: *qjs.JSContext, store: *async_kvstore.AsyncStore, capability: Capability) Error!Runtime {
        return .{ .state = try State.init(allocator, ctx, store, capability) };
    }

    pub fn collection(self: *Runtime) qjs.JSValue {
        return self.state.?.collection();
    }

    pub fn close(self: *Runtime) void {
        if (self.state) |state| state.close();
    }

    /// The owner must drain/cancel posted completions before this call.
    pub fn deinit(self: *Runtime) void {
        const state = self.state orelse return;
        self.state = null;
        state.deinit();
    }

    pub fn cancelCompletion(self: *Runtime, item: *async_kvstore.Completion) void {
        if (self.state) |state| state.cancelCompletion(item) else item.deinit();
    }
};

const class_def = qjs.JSClassDef{ .class_name = "KvCollection", .finalizer = finalizer, .gc_mark = null, .call = null, .exotic = null };
fn finalizer(_: ?*qjs.JSRuntime, value: qjs.JSValueConst) callconv(.c) void {
    var class_id: qjs.JSClassID = 0;
    const pointer = qjs.JS_GetAnyOpaque(value, &class_id) orelse return;
    const self: *State = @ptrCast(@alignCast(pointer));
    self.releaseCollection();
}

fn collectionFromThis(this_val: qjs.JSValueConst) ?*State {
    var class_id: qjs.JSClassID = 0;
    const pointer = qjs.JS_GetAnyOpaque(this_val, &class_id) orelse return null;
    const self: *State = @ptrCast(@alignCast(pointer));
    if (class_id != self.class_id) return null;
    return self;
}

fn keyBytes(ctx: *qjs.JSContext, value: qjs.JSValueConst, allocator: std.mem.Allocator) ![]u8 {
    var array_length: usize = 0;
    const array_ptr = qjs.JS_GetUint8Array(ctx, &array_length, value);
    if (array_ptr != null) {
        const result = allocator.alloc(u8, array_length) catch return error.OutOfMemory;
        if (array_length != 0) kvstore_copy_bytes(result.ptr, array_ptr.?, array_length);
        return result;
    }
    clearException(ctx);

    var length: usize = 0;
    const text = qjs.JS_ToCStringLen2(ctx, &length, value, false) orelse return error.InvalidValue;
    qjs.JS_FreeCString(ctx, text);
    const result = allocator.alloc(u8, length) catch return error.OutOfMemory;
    if (kvstore_to_bytes(ctx, value, result.ptr, length) != length) {
        allocator.free(result);
        return error.InvalidValue;
    }
    return result;
}

fn encodedValue(ctx: *qjs.JSContext, value: qjs.JSValueConst, allocator: std.mem.Allocator) ![]u8 {
    var array_length: usize = 0;
    const array_ptr = qjs.JS_GetUint8Array(ctx, &array_length, value);
    if (array_ptr != null) {
        const result = try allocator.alloc(u8, array_length + 1);
        result[0] = 2;
        kvstore_copy_bytes(result.ptr + 1, array_ptr.?, array_length);
        return result;
    }
    qjs.JS_FreeValue(ctx, qjs.JS_GetException(ctx));
    const json = qjs.JS_JSONStringify(ctx, value, undefinedValue(), undefinedValue());
    if (qjs.JS_IsException(json)) return error.InvalidValue;
    defer qjs.JS_FreeValue(ctx, json);
    if (!qjs.JS_IsString(json) or qjs.JS_IsUndefined(json)) return error.InvalidValue;
    var length: usize = 0;
    const text = qjs.JS_ToCStringLen2(ctx, &length, json, false) orelse return error.InvalidValue;
    qjs.JS_FreeCString(ctx, text);
    const result = try allocator.alloc(u8, length + 1);
    result[0] = 1;
    if (kvstore_to_bytes(ctx, json, result.ptr + 1, length) != length) {
        allocator.free(result);
        return error.InvalidValue;
    }
    return result;
}

fn scopedKey(self: *State, key: []const u8) ![]u8 {
    const result = try self.allocator.alloc(u8, self.prefix.len + key.len);
    @memcpy(result[0..self.prefix.len], self.prefix);
    @memcpy(result[self.prefix.len..], key);
    return result;
}

fn newPending(self: *State) !*Pending {
    var funcs: [2]qjs.JSValue = undefined;
    const promise = qjs.JS_NewPromiseCapability(self.ctx, &funcs);
    if (qjs.JS_IsException(promise)) return error.InvalidValue;
    const pending = self.allocator.create(Pending) catch {
        qjs.JS_FreeValue(self.ctx, funcs[0]);
        qjs.JS_FreeValue(self.ctx, funcs[1]);
        qjs.JS_FreeValue(self.ctx, promise);
        return error.OutOfMemory;
    };
    pending.* = .{ .runtime = self, .promise = promise, .resolve = funcs[0], .reject = funcs[1] };
    self.pending.put(self.allocator, pending, {}) catch {
        freePending(pending);
        return error.OutOfMemory;
    };
    return pending;
}

fn freePending(pending: *Pending) void {
    const self = pending.runtime;
    qjs.JS_FreeValue(self.ctx, pending.resolve);
    qjs.JS_FreeValue(self.ctx, pending.reject);
    qjs.JS_FreeValue(self.ctx, pending.promise);
    self.allocator.destroy(pending);
}

fn submitError(self: *State, pending: *Pending, err: anyerror) qjs.JSValue {
    _ = self.pending.remove(pending);
    freePending(pending);
    return switch (err) {
        error.Closed => qjs.JS_ThrowTypeError(self.ctx, "storage is closed"),
        error.QueueFull => qjs.JS_ThrowInternalError(self.ctx, "storage queue is full"),
        else => qjs.JS_ThrowInternalError(self.ctx, "storage submission failed"),
    };
}

fn put(maybe_ctx: ?*qjs.JSContext, this_val: qjs.JSValueConst, argc: c_int, argv: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
    const ctx = maybe_ctx.?;
    if (argc != 2) return qjs.JS_ThrowTypeError(ctx, "put expects key and value");
    const self = collectionFromThis(this_val) orelse return qjs.JS_ThrowTypeError(ctx, "invalid collection");
    if (self.closed) return qjs.JS_ThrowTypeError(ctx, "storage is closed");
    const key = keyBytes(ctx, argv[0], self.allocator) catch return qjs.JS_ThrowTypeError(ctx, "key must be string-like");
    defer self.allocator.free(key);
    const value = encodedValue(ctx, argv[1], self.allocator) catch return qjs.JS_ThrowTypeError(ctx, "value must be JSON-compatible or Uint8Array");
    defer self.allocator.free(value);
    const scoped = scopedKey(self, key) catch return qjs.JS_ThrowOutOfMemory(ctx);
    defer self.allocator.free(scoped);
    const pending = newPending(self) catch return qjs.JS_ThrowOutOfMemory(ctx);
    self.store.submitPut(scoped, value, completion, pending) catch |err| return submitError(self, pending, err);
    return qjs.JS_DupValue(ctx, pending.promise);
}

fn get(maybe_ctx: ?*qjs.JSContext, this_val: qjs.JSValueConst, argc: c_int, argv: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
    const ctx = maybe_ctx.?;
    if (argc != 1) return qjs.JS_ThrowTypeError(ctx, "get expects a key");
    const self = collectionFromThis(this_val) orelse return qjs.JS_ThrowTypeError(ctx, "invalid collection");
    if (self.closed) return qjs.JS_ThrowTypeError(ctx, "storage is closed");
    const key = keyBytes(ctx, argv[0], self.allocator) catch return qjs.JS_ThrowTypeError(ctx, "key must be string-like");
    defer self.allocator.free(key);
    const scoped = scopedKey(self, key) catch return qjs.JS_ThrowOutOfMemory(ctx);
    defer self.allocator.free(scoped);
    const pending = newPending(self) catch return qjs.JS_ThrowOutOfMemory(ctx);
    self.store.submitGet(scoped, completion, pending) catch |err| return submitError(self, pending, err);
    return qjs.JS_DupValue(ctx, pending.promise);
}

fn delete(maybe_ctx: ?*qjs.JSContext, this_val: qjs.JSValueConst, argc: c_int, argv: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
    const ctx = maybe_ctx.?;
    if (argc != 1) return qjs.JS_ThrowTypeError(ctx, "delete expects a key");
    const self = collectionFromThis(this_val) orelse return qjs.JS_ThrowTypeError(ctx, "invalid collection");
    if (self.closed) return qjs.JS_ThrowTypeError(ctx, "storage is closed");
    const key = keyBytes(ctx, argv[0], self.allocator) catch return qjs.JS_ThrowTypeError(ctx, "key must be string-like");
    defer self.allocator.free(key);
    const scoped = scopedKey(self, key) catch return qjs.JS_ThrowOutOfMemory(ctx);
    defer self.allocator.free(scoped);
    const pending = newPending(self) catch return qjs.JS_ThrowOutOfMemory(ctx);
    self.store.submitDelete(scoped, completion, pending) catch |err| return submitError(self, pending, err);
    return qjs.JS_DupValue(ctx, pending.promise);
}

fn scan(maybe_ctx: ?*qjs.JSContext, this_val: qjs.JSValueConst, argc: c_int, argv: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
    const ctx = maybe_ctx.?;
    if (argc < 1 or argc > 2) return qjs.JS_ThrowTypeError(ctx, "scan expects prefix and optional limit");
    const self = collectionFromThis(this_val) orelse return qjs.JS_ThrowTypeError(ctx, "invalid collection");
    if (self.closed) return qjs.JS_ThrowTypeError(ctx, "storage is closed");
    const prefix = keyBytes(ctx, argv[0], self.allocator) catch return qjs.JS_ThrowTypeError(ctx, "prefix must be string-like");
    defer self.allocator.free(prefix);
    var limit: usize = 128;
    if (argc == 2) {
        var number: i32 = 0;
        if (qjs.JS_ToInt32(ctx, &number, argv[1]) < 0 or number <= 0) return qjs.JS_ThrowRangeError(ctx, "limit must be positive");
        limit = @intCast(number);
    }
    const scoped = scopedKey(self, prefix) catch return qjs.JS_ThrowOutOfMemory(ctx);
    defer self.allocator.free(scoped);
    const pending = newPending(self) catch return qjs.JS_ThrowOutOfMemory(ctx);
    self.store.submitScan(scoped, null, limit, 0, completion, pending) catch |err| return submitError(self, pending, err);
    return qjs.JS_DupValue(ctx, pending.promise);
}

fn rejectClosed(self: *State, pending: *Pending) void {
    if (pending.notified) return;
    pending.notified = true;
    var reason = qjs.JS_NewString(self.ctx, "storage is closed");
    _ = qjs.JS_Call(self.ctx, pending.reject, undefinedValue(), 1, &reason);
    qjs.JS_FreeValue(self.ctx, reason);
}

fn undefinedValue() qjs.JSValue {
    return kvstore_js_undefined();
}

fn resolvePending(pending: *Pending, value: qjs.JSValue) void {
    const self = pending.runtime;
    if (!pending.notified and !self.closed) {
        pending.notified = true;
        var argument = value;
        _ = qjs.JS_Call(self.ctx, pending.resolve, undefinedValue(), 1, &argument);
    }
    qjs.JS_FreeValue(self.ctx, value);
}

fn rejectPending(pending: *Pending, message: []const u8) void {
    const self = pending.runtime;
    if (!pending.notified and !self.closed) {
        pending.notified = true;
        var reason = qjs.JS_NewStringLen(self.ctx, message.ptr, message.len);
        _ = qjs.JS_Call(self.ctx, pending.reject, undefinedValue(), 1, &reason);
        qjs.JS_FreeValue(self.ctx, reason);
    }
}

fn parseJson(self: *State, bytes: []const u8) !qjs.JSValue {
    const buffer = self.allocator.alloc(u8, bytes.len + 1) catch return error.OutOfMemory;
    defer self.allocator.free(buffer);
    @memcpy(buffer[0..bytes.len], bytes);
    buffer[bytes.len] = 0;
    const value = qjs.JS_ParseJSON(self.ctx, buffer.ptr, bytes.len, "kvstore");
    if (qjs.JS_IsException(value)) {
        clearException(self.ctx);
        return error.InvalidValue;
    }
    return value;
}

fn clearException(ctx: *qjs.JSContext) void {
    qjs.JS_FreeValue(ctx, qjs.JS_GetException(ctx));
}

fn decodeStored(self: *State, encoded: []const u8) !qjs.JSValue {
    if (encoded.len < 1) return error.InvalidValue;
    return switch (encoded[0]) {
        2 => blk: {
            const value = qjs.JS_NewUint8ArrayCopy(self.ctx, encoded[1..].ptr, encoded.len - 1);
            if (qjs.JS_IsException(value)) {
                clearException(self.ctx);
                break :blk error.InvalidValue;
            }
            break :blk value;
        },
        1 => parseJson(self, encoded[1..]),
        else => error.InvalidValue,
    };
}

fn decodeScanEntry(self: *State, entry: kvstore.ScanEntry) !qjs.JSValue {
    if (entry.key.len < self.prefix.len or !std.mem.startsWith(u8, entry.key, self.prefix)) return error.InvalidValue;
    const object = qjs.JS_NewObject(self.ctx);
    if (qjs.JS_IsException(object)) {
        clearException(self.ctx);
        return error.InvalidValue;
    }
    errdefer qjs.JS_FreeValue(self.ctx, object);

    const key = qjs.JS_NewUint8ArrayCopy(self.ctx, entry.key[self.prefix.len..].ptr, entry.key.len - self.prefix.len);
    if (qjs.JS_IsException(key)) {
        clearException(self.ctx);
        return error.InvalidValue;
    }
    if (qjs.JS_SetPropertyStr(self.ctx, object, "key", key) < 0) {
        clearException(self.ctx);
        return error.InvalidValue;
    }

    const value = decodeStored(self, entry.value) catch return error.InvalidValue;
    if (qjs.JS_SetPropertyStr(self.ctx, object, "value", value) < 0) {
        clearException(self.ctx);
        return error.InvalidValue;
    }
    return object;
}

fn completion(context: ?*anyopaque, result: *const async_kvstore.Completion) void {
    const pending: *Pending = @ptrCast(@alignCast(context.?));
    const self = pending.runtime;
    if (result.delivery == .dropped) {
        if (!pending.notified) rejectPending(pending, "host completion delivery failed");
        _ = self.pending.remove(pending);
        freePending(pending);
        self.maybeDestroy();
        return;
    }
    defer {
        _ = self.pending.remove(pending);
        freePending(pending);
        self.maybeDestroy();
    }
    switch (result.result) {
        .ok => resolvePending(pending, undefinedValue()),
        .deleted => |deleted| resolvePending(pending, qjs.JS_NewBool(self.ctx, deleted)),
        .err => rejectPending(pending, "storage operation failed"),
        .value => |value| if (value) |encoded| {
            const converted = decodeStored(self, encoded) catch {
                rejectPending(pending, "invalid stored value");
                return;
            };
            resolvePending(pending, converted);
        } else resolvePending(pending, kvstore_js_null()),
        .page => |page| {
            const array = qjs.JS_NewArray(self.ctx);
            if (qjs.JS_IsException(array)) {
                clearException(self.ctx);
                rejectPending(pending, "invalid stored scan result");
                return;
            }
            var failed = false;
            for (page.entries, 0..) |entry, index| {
                const object = decodeScanEntry(self, entry) catch {
                    failed = true;
                    break;
                };
                if (qjs.JS_SetPropertyUint32(self.ctx, array, @intCast(index), object) < 0) {
                    clearException(self.ctx);
                    failed = true;
                    break;
                }
            }
            if (failed) {
                rejectPending(pending, "invalid stored scan result");
                qjs.JS_FreeValue(self.ctx, array);
            } else resolvePending(pending, array);
        },
    }
}

test "capability rejects empty authority and collection" {
    try std.testing.expectError(error.InvalidCapability, Capability.init("", "c"));
    try std.testing.expectError(error.InvalidCollection, Capability.init("t", ""));
    try std.testing.expectError(error.InvalidCollection, Capability.init("t", "a\x00"));
}

const TestPoster = struct {
    allocator: std.mem.Allocator,
    reject_posts: bool = false,
    mutex: std.atomic.Mutex = .unlocked,
    completions: std.ArrayListUnmanaged(async_kvstore.Completion) = .empty,

    fn post(context: ?*anyopaque, item: async_kvstore.Completion) bool {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        if (self.reject_posts) return false;
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();
        self.completions.append(self.allocator, item) catch return false;
        return true;
    }

    fn drain(self: *@This()) void {
        while (true) {
            while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
            if (self.completions.items.len == 0) {
                self.mutex.unlock();
                return;
            }
            const item = self.completions.orderedRemove(0);
            self.mutex.unlock();
            var delivered = item;
            delivered.deliver();
        }
    }

    fn hasCompletions(self: *@This()) bool {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();
        return self.completions.items.len != 0;
    }

    fn deinit(self: *@This()) void {
        self.drain();
        self.completions.deinit(self.allocator);
    }
};

const WorkerGate = struct {
    mutex: std.atomic.Mutex = .unlocked,
    entered: bool = false,
    released: bool = false,

    fn hook(context: ?*anyopaque, _: async_kvstore.CompletionKind) void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        while (true) {
            while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
            self.entered = true;
            const released = self.released;
            self.mutex.unlock();
            if (released) return;
            std.Thread.yield() catch {};
        }
    }

    fn waitEntered(self: *@This()) void {
        while (true) {
            while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
            const entered = self.entered;
            self.mutex.unlock();
            if (entered) return;
            std.Thread.yield() catch {};
        }
    }

    fn release(self: *@This()) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        self.released = true;
        self.mutex.unlock();
    }
};

fn testDatabasePath(tmp: *std.testing.TmpDir) ![]u8 {
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    return std.fs.path.join(std.testing.allocator, &.{ directory, "quickjs.db" });
}

fn eval(ctx: *qjs.JSContext, source: [:0]const u8) !qjs.JSValue {
    const result = qjs.JS_Eval(ctx, source.ptr, source.len, "test.js", qjs.JS_EVAL_TYPE_GLOBAL);
    if (qjs.JS_IsException(result)) return error.InvalidValue;
    return result;
}

fn evalIsException(ctx: *qjs.JSContext, source: [:0]const u8) bool {
    const result = qjs.JS_Eval(ctx, source.ptr, source.len, "test.js", qjs.JS_EVAL_TYPE_GLOBAL);
    const failed = qjs.JS_IsException(result);
    qjs.JS_FreeValue(ctx, result);
    return failed;
}

fn installCollectionAfterOwnerScope(ctx: *qjs.JSContext, store: *async_kvstore.AsyncStore) !void {
    var binding = try Runtime.init(std.testing.allocator, ctx, store, try Capability.init("opaque", "outlives-owner"));
    const object = binding.collection();
    const global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, global, "collection", object) >= 0);
    qjs.JS_FreeValue(ctx, global);
    // The collection owns the heap-stable State after this caller-owned
    // Runtime value goes out of scope.
    binding.deinit();
}

fn pump(ctx: *qjs.JSContext, poster: *TestPoster) void {
    poster.drain();
    while (true) {
        var job_ctx: ?*qjs.JSContext = null;
        if (qjs.JS_ExecutePendingJob(qjs.JS_GetRuntime(ctx), &job_ctx) <= 0) break;
    }
}

fn waitForPromise(ctx: *qjs.JSContext, poster: *TestPoster, promise: qjs.JSValue) void {
    while (qjs.JS_PromiseState(ctx, promise) == qjs.JS_PROMISE_PENDING) {
        pump(ctx, poster);
        std.Thread.yield() catch {};
    }
    pump(ctx, poster);
}

test "quickjs promises preserve JSON and Uint8Array values" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = TestPoster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, TestPoster.post, &poster, 4);
    defer store.deinit();

    const runtime = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    const ctx = qjs.JS_NewContext(runtime) orelse return error.OutOfMemory;
    const capability = try Capability.init("opaque", "alpha");
    var binding = try Runtime.init(std.testing.allocator, ctx, store, capability);
    const object = binding.collection();
    try std.testing.expect(!qjs.JS_IsException(object));
    const global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, global, "collection", object) >= 0);
    qjs.JS_FreeValue(ctx, global);

    const put_promise = try eval(ctx, "collection.put('json', {answer: 42})");
    const bytes = try eval(ctx, "collection.put('bytes', new Uint8Array([0, 255, 7]))");
    while (qjs.JS_PromiseState(ctx, put_promise) == qjs.JS_PROMISE_PENDING or qjs.JS_PromiseState(ctx, bytes) == qjs.JS_PROMISE_PENDING) {
        pump(ctx, &poster);
        std.Thread.yield() catch {};
    }
    qjs.JS_FreeValue(ctx, put_promise);
    qjs.JS_FreeValue(ctx, bytes);

    const get_json = try eval(ctx, "collection.get('json')");
    const get_bytes = try eval(ctx, "collection.get('bytes')");
    while (qjs.JS_PromiseState(ctx, get_json) == qjs.JS_PROMISE_PENDING or qjs.JS_PromiseState(ctx, get_bytes) == qjs.JS_PROMISE_PENDING) {
        pump(ctx, &poster);
        std.Thread.yield() catch {};
    }
    const json = qjs.JS_PromiseResult(ctx, get_json);
    const answer = qjs.JS_GetPropertyStr(ctx, json, "answer");
    var answer_int: i32 = 0;
    try std.testing.expect(qjs.JS_ToInt32(ctx, &answer_int, answer) >= 0 and answer_int == 42);
    qjs.JS_FreeValue(ctx, answer);
    qjs.JS_FreeValue(ctx, json);
    const binary = qjs.JS_PromiseResult(ctx, get_bytes);
    var binary_len: usize = 0;
    const binary_ptr = qjs.JS_GetUint8Array(ctx, &binary_len, binary) orelse return error.InvalidValue;
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 7 }, binary_ptr[0..binary_len]);
    qjs.JS_FreeValue(ctx, binary);
    qjs.JS_FreeValue(ctx, get_json);
    qjs.JS_FreeValue(ctx, get_bytes);
    const cleanup_global = qjs.JS_GetGlobalObject(ctx);
    _ = qjs.JS_SetPropertyStr(ctx, cleanup_global, "collection", undefinedValue());
    qjs.JS_FreeValue(ctx, cleanup_global);
    qjs.JS_RunGC(runtime);
    binding.deinit();
    binding.deinit();
    qjs.JS_FreeContext(ctx);
    qjs.JS_FreeRuntime(runtime);
}

test "quickjs collection is capability scoped and close is GC safe" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = TestPoster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    const store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, TestPoster.post, &poster, 2);
    defer store.deinit();
    const runtime = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    const ctx = qjs.JS_NewContext(runtime) orelse return error.OutOfMemory;
    var binding = try Runtime.init(std.testing.allocator, ctx, store, try Capability.init("opaque", "one"));
    const object = binding.collection();
    const global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, global, "collection", object) >= 0);
    qjs.JS_FreeValue(ctx, global);
    const pending = try eval(ctx, "collection.put('x', new Uint8Array([1]))");
    qjs.JS_FreeValue(ctx, pending);
    qjs.JS_RunGC(runtime);
    binding.close();
    while (!poster.hasCompletions()) {
        std.Thread.yield() catch {};
    }
    pump(ctx, &poster);
    const cleanup_global = qjs.JS_GetGlobalObject(ctx);
    _ = qjs.JS_SetPropertyStr(ctx, cleanup_global, "collection", undefinedValue());
    qjs.JS_FreeValue(ctx, cleanup_global);
    qjs.JS_RunGC(runtime);
    binding.deinit();
    binding.deinit();
    qjs.JS_FreeContext(ctx);
    qjs.JS_FreeRuntime(runtime);
}

test "quickjs collection finalizer is safe after owner storage goes out of scope" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = TestPoster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, TestPoster.post, &poster, 2);
    defer store.deinit();
    const runtime = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    const ctx = qjs.JS_NewContext(runtime) orelse return error.OutOfMemory;
    try installCollectionAfterOwnerScope(ctx, store);

    // The method call reaches the heap-stable state, not the Runtime value
    // that no longer exists, and deterministically observes the close.
    try std.testing.expect(evalIsException(ctx, "collection.put('x', {safe:true})"));

    const global = qjs.JS_GetGlobalObject(ctx);
    _ = qjs.JS_SetPropertyStr(ctx, global, "collection", undefinedValue());
    qjs.JS_FreeValue(ctx, global);
    qjs.JS_RunGC(runtime);
    qjs.JS_FreeContext(ctx);
    qjs.JS_FreeRuntime(runtime);
}

test "quickjs close settles queued and worker-in-flight operations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = TestPoster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var gate = WorkerGate{};
    var store = try async_kvstore.AsyncStore.initWithWorkerHook(
        std.testing.allocator,
        path,
        &.{},
        TestPoster.post,
        &poster,
        2,
        WorkerGate.hook,
        &gate,
    );
    defer store.deinit();
    const runtime = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    const ctx = qjs.JS_NewContext(runtime) orelse return error.OutOfMemory;
    var binding = try Runtime.init(std.testing.allocator, ctx, store, try Capability.init("opaque", "shutdown"));
    const object = binding.collection();
    const global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, global, "collection", object) >= 0);
    qjs.JS_FreeValue(ctx, global);

    const in_flight = try eval(ctx, "collection.put('first', 1)");
    gate.waitEntered();
    const queued = try eval(ctx, "collection.put('second', 2)");
    try std.testing.expectEqual(@as(c_uint, qjs.JS_PROMISE_PENDING), qjs.JS_PromiseState(ctx, in_flight));
    try std.testing.expectEqual(@as(c_uint, qjs.JS_PROMISE_PENDING), qjs.JS_PromiseState(ctx, queued));

    binding.close();
    try std.testing.expectEqual(@as(c_uint, qjs.JS_PROMISE_REJECTED), qjs.JS_PromiseState(ctx, in_flight));
    try std.testing.expectEqual(@as(c_uint, qjs.JS_PROMISE_REJECTED), qjs.JS_PromiseState(ctx, queued));
    gate.release();
    while (true) {
        while (!poster.mutex.tryLock()) std.atomic.spinLoopHint();
        const count = poster.completions.items.len;
        poster.mutex.unlock();
        if (count == 2) break;
        std.Thread.yield() catch {};
    }
    pump(ctx, &poster);
    qjs.JS_FreeValue(ctx, in_flight);
    qjs.JS_FreeValue(ctx, queued);
    const cleanup = qjs.JS_GetGlobalObject(ctx);
    _ = qjs.JS_SetPropertyStr(ctx, cleanup, "collection", undefinedValue());
    qjs.JS_FreeValue(ctx, cleanup);
    qjs.JS_RunGC(runtime);
    binding.deinit();
    binding.deinit();
    qjs.JS_FreeContext(ctx);
    qjs.JS_FreeRuntime(runtime);
}

test "quickjs collections scan, delete, isolate prefixes, and reject unsupported values" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp);
    defer std.testing.allocator.free(path);
    var seed = try kvstore.Store.open(std.testing.allocator, path, &.{});
    defer seed.close();
    const malformed_key = [_]u8{ 'a', 'l', 'p', 'h', 'a', 0, 'z' };
    try seed.put(&malformed_key, &.{9});
    seed.close();
    var poster = TestPoster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, TestPoster.post, &poster, 8);
    defer store.deinit();
    const runtime = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    const ctx = qjs.JS_NewContext(runtime) orelse return error.OutOfMemory;
    var binding = try Runtime.init(std.testing.allocator, ctx, store, try Capability.init("opaque", "alpha"));
    const object = binding.collection();
    const global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, global, "collection", object) >= 0);
    qjs.JS_FreeValue(ctx, global);

    const first = try eval(ctx, "collection.put('p.one', {ok:true})");
    waitForPromise(ctx, &poster, first);
    try std.testing.expectEqual(@as(c_uint, qjs.JS_PROMISE_FULFILLED), qjs.JS_PromiseState(ctx, first));
    qjs.JS_FreeValue(ctx, first);
    const second = try eval(ctx, "collection.put('p.two', new Uint8Array([0,255,0]))");
    waitForPromise(ctx, &poster, second);
    qjs.JS_FreeValue(ctx, second);

    const binary_key = try eval(ctx, "collection.put(new Uint8Array([0,255,7]), 9)");
    waitForPromise(ctx, &poster, binary_key);
    qjs.JS_FreeValue(ctx, binary_key);
    const empty_key = try eval(ctx, "collection.put(new Uint8Array([]), 10)");
    waitForPromise(ctx, &poster, empty_key);
    qjs.JS_FreeValue(ctx, empty_key);

    const binary_get = try eval(ctx, "collection.get(new Uint8Array([0,255,7]))");
    waitForPromise(ctx, &poster, binary_get);
    const binary_value = qjs.JS_PromiseResult(ctx, binary_get);
    var binary_int: i32 = 0;
    try std.testing.expect(qjs.JS_ToInt32(ctx, &binary_int, binary_value) >= 0 and binary_int == 9);
    qjs.JS_FreeValue(ctx, binary_value);
    qjs.JS_FreeValue(ctx, binary_get);
    const empty_get = try eval(ctx, "collection.get(new Uint8Array([]))");
    waitForPromise(ctx, &poster, empty_get);
    const empty_value = qjs.JS_PromiseResult(ctx, empty_get);
    var empty_int: i32 = 0;
    try std.testing.expect(qjs.JS_ToInt32(ctx, &empty_int, empty_value) >= 0 and empty_int == 10);
    qjs.JS_FreeValue(ctx, empty_value);
    qjs.JS_FreeValue(ctx, empty_get);

    const binary_page = try eval(ctx, "collection.scan(new Uint8Array([0,255]), 10)");
    waitForPromise(ctx, &poster, binary_page);
    const binary_entries = qjs.JS_PromiseResult(ctx, binary_page);
    var binary_entry_count: i64 = 0;
    try std.testing.expect(qjs.JS_GetLength(ctx, binary_entries, &binary_entry_count) >= 0);
    try std.testing.expectEqual(@as(i64, 1), binary_entry_count);
    const binary_entry = qjs.JS_GetPropertyUint32(ctx, binary_entries, 0);
    const binary_entry_key = qjs.JS_GetPropertyStr(ctx, binary_entry, "key");
    var binary_entry_key_len: usize = 0;
    const binary_entry_key_ptr = qjs.JS_GetUint8Array(ctx, &binary_entry_key_len, binary_entry_key) orelse return error.InvalidValue;
    try std.testing.expectEqualSlices(u8, &.{ 0, 255, 7 }, binary_entry_key_ptr[0..binary_entry_key_len]);
    qjs.JS_FreeValue(ctx, binary_entry_key);
    qjs.JS_FreeValue(ctx, binary_entry);
    qjs.JS_FreeValue(ctx, binary_entries);
    qjs.JS_FreeValue(ctx, binary_page);

    const binary_delete = try eval(ctx, "collection.delete(new Uint8Array([0,255,7]))");
    waitForPromise(ctx, &poster, binary_delete);
    const binary_deleted = qjs.JS_PromiseResult(ctx, binary_delete);
    try std.testing.expect(qjs.JS_IsBool(binary_deleted) and qjs.JS_ToBool(ctx, binary_deleted) == 1);
    qjs.JS_FreeValue(ctx, binary_deleted);
    qjs.JS_FreeValue(ctx, binary_delete);

    const page = try eval(ctx, "collection.scan('p.', 10)");
    waitForPromise(ctx, &poster, page);
    const entries = qjs.JS_PromiseResult(ctx, page);
    var entry_count: i64 = 0;
    try std.testing.expect(qjs.JS_GetLength(ctx, entries, &entry_count) >= 0);
    try std.testing.expectEqual(@as(i64, 2), entry_count);
    const entry = qjs.JS_GetPropertyUint32(ctx, entries, 0);
    const entry_key = qjs.JS_GetPropertyStr(ctx, entry, "key");
    var entry_key_len: usize = 0;
    const entry_key_ptr = qjs.JS_GetUint8Array(ctx, &entry_key_len, entry_key) orelse return error.InvalidValue;
    try std.testing.expect(entry_key_len != 0);
    _ = entry_key_ptr;
    qjs.JS_FreeValue(ctx, entry_key);
    qjs.JS_FreeValue(ctx, entry);
    qjs.JS_FreeValue(ctx, entries);
    qjs.JS_FreeValue(ctx, page);

    const removed = try eval(ctx, "collection.delete('p.one')");
    waitForPromise(ctx, &poster, removed);
    const removed_value = qjs.JS_PromiseResult(ctx, removed);
    try std.testing.expect(qjs.JS_IsBool(removed_value) and qjs.JS_ToBool(ctx, removed_value) == 1);
    qjs.JS_FreeValue(ctx, removed_value);
    qjs.JS_FreeValue(ctx, removed);

    try std.testing.expect(evalIsException(ctx, "collection.put('fn', function(){})"));
    try std.testing.expect(evalIsException(ctx, "const x={}; x.self=x; collection.put('cycle',x)"));
    try std.testing.expect(evalIsException(ctx, "collection.put.call({}, 'wrong', 1)"));

    const malformed = try eval(ctx, "collection.scan('')");
    waitForPromise(ctx, &poster, malformed);
    try std.testing.expectEqual(@as(c_uint, qjs.JS_PROMISE_REJECTED), qjs.JS_PromiseState(ctx, malformed));
    qjs.JS_FreeValue(ctx, malformed);

    const cleanup = qjs.JS_GetGlobalObject(ctx);
    _ = qjs.JS_SetPropertyStr(ctx, cleanup, "collection", undefinedValue());
    qjs.JS_FreeValue(ctx, cleanup);
    qjs.JS_RunGC(runtime);
    binding.deinit();
    qjs.JS_FreeContext(ctx);
    qjs.JS_FreeRuntime(runtime);
}

test "quickjs failed host post rejects on owner thread" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = TestPoster{ .allocator = std.testing.allocator, .reject_posts = true };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, TestPoster.post, &poster, 2);
    defer store.deinit();
    const runtime = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    const ctx = qjs.JS_NewContext(runtime) orelse return error.OutOfMemory;
    var binding = try Runtime.init(std.testing.allocator, ctx, store, try Capability.init("opaque", "fail"));
    const object = binding.collection();
    const global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, global, "collection", object) >= 0);
    qjs.JS_FreeValue(ctx, global);
    const promise = try eval(ctx, "collection.put('x', 1)");
    while (true) {
        while (!store.mutex.tryLock()) std.atomic.spinLoopHint();
        const dropped = store.dropped_count != 0;
        store.mutex.unlock();
        if (dropped) break;
        std.Thread.yield() catch {};
    }
    try std.testing.expectEqual(@as(c_uint, qjs.JS_PROMISE_PENDING), qjs.JS_PromiseState(ctx, promise));
    store.drainDropped();
    waitForPromise(ctx, &poster, promise);
    try std.testing.expectEqual(@as(c_uint, qjs.JS_PROMISE_REJECTED), qjs.JS_PromiseState(ctx, promise));
    qjs.JS_FreeValue(ctx, promise);
    const cleanup = qjs.JS_GetGlobalObject(ctx);
    _ = qjs.JS_SetPropertyStr(ctx, cleanup, "collection", undefinedValue());
    qjs.JS_FreeValue(ctx, cleanup);
    qjs.JS_RunGC(runtime);
    binding.deinit();
    qjs.JS_FreeContext(ctx);
    qjs.JS_FreeRuntime(runtime);
}

test "quickjs owner cancels posted completion and keeps deinit idempotent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = TestPoster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, TestPoster.post, &poster, 2);
    defer store.deinit();
    const runtime = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    const ctx = qjs.JS_NewContext(runtime) orelse return error.OutOfMemory;
    var binding = try Runtime.init(std.testing.allocator, ctx, store, try Capability.init("opaque", "cancel"));
    const object = binding.collection();
    const global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, global, "collection", object) >= 0);
    qjs.JS_FreeValue(ctx, global);

    const promise = try eval(ctx, "collection.put('x', 1)");
    while (true) {
        while (!poster.mutex.tryLock()) std.atomic.spinLoopHint();
        const ready = poster.completions.items.len != 0;
        poster.mutex.unlock();
        if (ready) break;
        std.Thread.yield() catch {};
    }
    try std.testing.expectEqual(@as(c_uint, qjs.JS_PROMISE_PENDING), qjs.JS_PromiseState(ctx, promise));
    binding.close();
    while (!poster.mutex.tryLock()) std.atomic.spinLoopHint();
    var completion_item = poster.completions.orderedRemove(0);
    poster.mutex.unlock();
    binding.cancelCompletion(&completion_item);
    try std.testing.expectEqual(@as(c_uint, qjs.JS_PROMISE_REJECTED), qjs.JS_PromiseState(ctx, promise));
    qjs.JS_FreeValue(ctx, promise);

    binding.deinit();
    binding.deinit();
    const cleanup = qjs.JS_GetGlobalObject(ctx);
    _ = qjs.JS_SetPropertyStr(ctx, cleanup, "collection", undefinedValue());
    qjs.JS_FreeValue(ctx, cleanup);
    qjs.JS_RunGC(runtime);
    binding.deinit();
    qjs.JS_FreeContext(ctx);
    qjs.JS_FreeRuntime(runtime);
}
