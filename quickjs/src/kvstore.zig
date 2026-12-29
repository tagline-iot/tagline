//! Capability-scoped QuickJS collection bindings.
//!
//! JavaScript receives only a host-created collection object. The binding
//! submits copied payloads to AsyncStore and settles rooted Promise functions
//! on the host thread; it never exposes SQL, SQLite, or a Store handle.

const std = @import("std");
const async_kvstore = @import("kvstore_async");
const kvstore = @import("kvstore");
const quickjs = @import("quickjs");
const qjs = quickjs.c_api;

/// Compatibility export for existing hosts; the translated API is owned by
/// the standalone `quickjs` module.
pub const c_api = quickjs.c_api;

pub const Error = error{ InvalidCapability, InvalidCollection, InvalidValue, Closed, QueueFull, QuotaExceeded, OutOfMemory, Storage };
pub const max_collection_name = 128;
pub const max_tenant_name = 128;

pub const QuotaPolicy = struct {
    max_key_bytes: usize = 1024,
    max_value_bytes: usize = 64 * 1024,
    max_request_bytes: usize = 65 * 1024,
    max_queued_bytes: usize = 65 * 1024,
};

/// Host-selected limits for the synchronous transactional outbox bridge.
/// `destination` is copied by `TransactionRuntime.init` and is never supplied
/// by JavaScript, so a script cannot turn its capability into a destination
/// selector.
pub const TransactionPolicy = struct {
    destination: []const u8,
    max_event_id_bytes: usize = 128,
    max_event_type_bytes: usize = 128,
    max_aggregate_id_bytes: usize = 128,
    max_payload_bytes: usize = 64 * 1024,
    max_events: usize = 16,
    max_event_bytes: usize = 256 * 1024,
};

pub const Capability = struct {
    tenant: [max_tenant_name]u8 = undefined,
    tenant_len: usize = 0,
    token: []const u8,
    collection: [max_collection_name]u8 = undefined,
    collection_len: usize = 0,

    pub fn init(tenant: []const u8, token: []const u8, collection: []const u8) Error!Capability {
        if (tenant.len == 0 or tenant.len > max_tenant_name or std.mem.findScalar(u8, tenant, 0) != null) return error.InvalidCapability;
        if (token.len == 0) return error.InvalidCapability;
        if (collection.len == 0 or collection.len > max_collection_name or std.mem.findScalar(u8, collection, 0) != null) {
            return error.InvalidCollection;
        }
        var capability = Capability{ .token = token };
        @memcpy(capability.tenant[0..tenant.len], tenant);
        capability.tenant_len = tenant.len;
        @memcpy(capability.collection[0..collection.len], collection);
        capability.collection_len = collection.len;
        return capability;
    }

    fn tenantBytes(self: *const Capability) []const u8 {
        return self.tenant[0..self.tenant_len];
    }

    fn collectionBytes(self: *const Capability) []const u8 {
        return self.collection[0..self.collection_len];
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
    policy: QuotaPolicy,
    queued_budget: async_kvstore.QueueBudget,
    pending: std.AutoHashMapUnmanaged(*Pending, void) = .empty,
    class_id: qjs.JSClassID = 0,
    closed: bool = false,
    deinit_requested: bool = false,
    destroyed: bool = false,
    collection_refs: usize = 0,

    fn init(allocator: std.mem.Allocator, ctx: *qjs.JSContext, store: *async_kvstore.AsyncStore, capability: Capability, policy: QuotaPolicy) Error!*State {
        const self = allocator.create(State) catch return error.OutOfMemory;
        errdefer allocator.destroy(self);
        const tenant = capability.tenantBytes();
        const collection_name = capability.collectionBytes();
        const prefix_len = 8 + tenant.len + collection_name.len;
        const prefix = allocator.alloc(u8, prefix_len) catch return error.OutOfMemory;
        writeU32(prefix[0..4], @intCast(tenant.len));
        @memcpy(prefix[4 .. 4 + tenant.len], tenant);
        const collection_offset = 4 + tenant.len;
        writeU32(prefix[collection_offset .. collection_offset + 4], @intCast(collection_name.len));
        @memcpy(prefix[collection_offset + 4 ..], collection_name);
        errdefer allocator.free(prefix);
        self.* = .{ .allocator = allocator, .ctx = ctx, .store = store, .prefix = prefix, .policy = policy, .queued_budget = .init(policy.max_queued_bytes) };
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
                return quickjs.exceptionValue();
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
        return initWithPolicy(allocator, ctx, store, capability, .{});
    }

    pub fn initWithPolicy(allocator: std.mem.Allocator, ctx: *qjs.JSContext, store: *async_kvstore.AsyncStore, capability: Capability, policy: QuotaPolicy) Error!Runtime {
        return .{ .state = try State.init(allocator, ctx, store, capability, policy) };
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

const TransactionState = struct {
    allocator: std.mem.Allocator,
    ctx: *qjs.JSContext,
    store: *kvstore.Store,
    prefix: []u8,
    /// Copied from the capability; every enqueued event belongs to this tenant.
    tenant: []u8,
    destination: []u8,
    policy: TransactionPolicy,
    class_id: qjs.JSClassID,
    tx: ?kvstore.Transaction = null,
    event_count: usize = 0,
    event_bytes: usize = 0,
    object_refs: usize = 0,
    closed: bool = false,
    deinit_requested: bool = false,
    destroyed: bool = false,

    fn maybeDestroy(self: *TransactionState) void {
        if (self.destroyed or !self.deinit_requested or self.object_refs != 0 or self.tx != null) return;
        self.allocator.free(self.prefix);
        self.allocator.free(self.tenant);
        self.allocator.free(self.destination);
        self.destroyed = true;
        self.allocator.destroy(self);
    }

    fn close(self: *TransactionState) void {
        if (self.closed) return;
        self.closed = true;
        if (self.tx) |*tx| {
            tx.discard();
            self.tx = null;
        }
        self.maybeDestroy();
    }

    fn deinit(self: *TransactionState) void {
        if (self.destroyed) return;
        self.deinit_requested = true;
        self.close();
        self.maybeDestroy();
    }
};

/// Synchronous, capability-bound QuickJS transactions. This is deliberately
/// separate from `Runtime`, whose collection methods use `AsyncStore`.
pub const TransactionRuntime = struct {
    state: ?*TransactionState,

    pub fn init(allocator: std.mem.Allocator, ctx: *qjs.JSContext, store: *kvstore.Store, capability: Capability, policy: TransactionPolicy) Error!TransactionRuntime {
        if (policy.destination.len == 0 or policy.destination.len > 128 or std.mem.findScalar(u8, policy.destination, 0) != null) return error.InvalidCapability;
        const self = allocator.create(TransactionState) catch return error.OutOfMemory;
        errdefer allocator.destroy(self);
        const tenant = capability.tenantBytes();
        const collection = capability.collectionBytes();
        const prefix_len = 8 + tenant.len + collection.len;
        const prefix = allocator.alloc(u8, prefix_len) catch return error.OutOfMemory;
        errdefer allocator.free(prefix);
        writeU32(prefix[0..4], @intCast(tenant.len));
        @memcpy(prefix[4 .. 4 + tenant.len], tenant);
        const collection_offset = 4 + tenant.len;
        writeU32(prefix[collection_offset .. collection_offset + 4], @intCast(collection.len));
        @memcpy(prefix[collection_offset + 4 ..], collection);
        const owned_tenant = allocator.dupe(u8, tenant) catch return error.OutOfMemory;
        errdefer allocator.free(owned_tenant);
        const destination = allocator.dupe(u8, policy.destination) catch return error.OutOfMemory;
        errdefer allocator.free(destination);
        self.* = .{ .allocator = allocator, .ctx = ctx, .store = store, .prefix = prefix, .tenant = owned_tenant, .destination = destination, .policy = policy, .class_id = 0 };
        const runtime = qjs.JS_GetRuntime(ctx);
        _ = qjs.JS_NewClassID(runtime, &self.class_id);
        if (qjs.JS_NewClass(runtime, self.class_id, &transaction_class_def) < 0) return error.Storage;
        return .{ .state = self };
    }

    pub fn transaction(self: *TransactionRuntime) qjs.JSValue {
        const state = self.state orelse return quickjs.exceptionValue();
        if (state.closed or state.tx != null) return qjs.JS_ThrowTypeError(state.ctx, "transaction is closed or already active");
        state.tx = state.store.beginTransaction() catch |err| return transactionError(state.ctx, err);
        state.event_count = 0;
        state.event_bytes = 0;
        const object = qjs.JS_NewObjectClass(state.ctx, state.class_id);
        if (qjs.JS_IsException(object)) {
            if (state.tx) |*tx| tx.discard();
            state.tx = null;
            return object;
        }
        state.object_refs += 1;
        _ = qjs.JS_SetOpaque(object, state);
        const methods = [_]struct { name: [*:0]const u8, function: *const fn (?*qjs.JSContext, qjs.JSValue, c_int, [*c]qjs.JSValue) callconv(.c) qjs.JSValue }{
            .{ .name = "put", .function = &transactionPut },
            .{ .name = "delete", .function = &transactionDelete },
            .{ .name = "enqueue", .function = &transactionEnqueue },
            .{ .name = "commit", .function = &transactionCommit },
            .{ .name = "rollback", .function = &transactionRollback },
        };
        for (methods) |method| {
            const function = qjs.JS_NewCFunction(state.ctx, method.function, method.name, 4);
            if (qjs.JS_IsException(function) or qjs.JS_SetPropertyStr(state.ctx, object, method.name, function) < 0) {
                qjs.JS_FreeValue(state.ctx, object);
                state.close();
                return quickjs.exceptionValue();
            }
        }
        return object;
    }

    pub fn close(self: *TransactionRuntime) void {
        if (self.state) |state| state.close();
    }

    pub fn deinit(self: *TransactionRuntime) void {
        const state = self.state orelse return;
        self.state = null;
        state.deinit();
    }
};

fn transactionFromThis(this_val: qjs.JSValueConst) ?*TransactionState {
    var class_id: qjs.JSClassID = 0;
    const pointer = qjs.JS_GetAnyOpaque(this_val, &class_id) orelse return null;
    const state: *TransactionState = @ptrCast(@alignCast(pointer));
    return if (class_id == state.class_id) state else null;
}

fn transactionFinalizer(_: ?*qjs.JSRuntime, value: qjs.JSValueConst) callconv(.c) void {
    var class_id: qjs.JSClassID = 0;
    const pointer = qjs.JS_GetAnyOpaque(value, &class_id) orelse return;
    const state: *TransactionState = @ptrCast(@alignCast(pointer));
    if (state.tx) |*tx| tx.discard();
    state.tx = null;
    if (state.object_refs != 0) state.object_refs -= 1;
    state.maybeDestroy();
}

const transaction_class_def = qjs.JSClassDef{ .class_name = "KvTransaction", .finalizer = transactionFinalizer, .gc_mark = null, .call = null, .exotic = null };

fn transactionError(ctx: *qjs.JSContext, err: anyerror) qjs.JSValue {
    return switch (err) {
        error.TransactionActive, error.TransactionClosed => qjs.JS_ThrowTypeError(ctx, "transaction is closed or already active"),
        error.Constraint => qjs.JS_ThrowTypeError(ctx, "transaction operation failed"),
        else => qjs.JS_ThrowInternalError(ctx, "transaction storage failure"),
    };
}

fn transactionBytes(ctx: *qjs.JSContext, allocator: std.mem.Allocator, value: qjs.JSValueConst) ![]u8 {
    var array_length: usize = 0;
    if (qjs.JS_GetUint8Array(ctx, &array_length, value) != null) return keyBytes(ctx, allocator, value);
    clearException(ctx);
    if (!qjs.JS_IsString(value)) return error.InvalidValue;
    return keyBytes(ctx, allocator, value);
}

fn transactionText(ctx: *qjs.JSContext, allocator: std.mem.Allocator, value: qjs.JSValueConst) ![]u8 {
    if (!qjs.JS_IsString(value)) return error.InvalidValue;
    return keyBytes(ctx, allocator, value);
}

fn validText(bytes: []const u8, max: usize) bool {
    return bytes.len != 0 and bytes.len <= max and std.mem.findScalar(u8, bytes, 0) == null;
}

/// Every rejection after a transaction has been opened consumes that
/// transaction. This keeps the adapter's optional handle in sync with the
/// core transaction, whose operation failures are terminal as well.
fn transactionFailure(state: *TransactionState) void {
    if (state.tx) |*tx| tx.discard();
    state.tx = null;
}

fn transactionException(state: *TransactionState, value: qjs.JSValue) qjs.JSValue {
    transactionFailure(state);
    return value;
}

fn transactionPut(maybe_ctx: ?*qjs.JSContext, this_val: qjs.JSValue, argc: c_int, argv: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
    const ctx = maybe_ctx.?;
    const state = transactionFromThis(this_val) orelse return qjs.JS_ThrowTypeError(ctx, "invalid transaction");
    if (argc != 2 or state.closed or state.tx == null) return qjs.JS_ThrowTypeError(ctx, "transaction is closed");
    const key = keyBytes(ctx, state.allocator, argv[0]) catch return transactionException(state, qjs.JS_ThrowTypeError(ctx, "key must be string-like"));
    defer state.allocator.free(key);
    const value = transactionBytes(ctx, state.allocator, argv[1]) catch return transactionException(state, qjs.JS_ThrowTypeError(ctx, "value must be string or Uint8Array"));
    defer state.allocator.free(value);
    if (key.len > 1024 or value.len > 64 * 1024 or state.prefix.len + key.len + value.len > 65 * 1024) return transactionException(state, qjs.JS_ThrowRangeError(ctx, "storage quota exceeded"));
    const scoped = scopedTransactionKey(state, key) catch return transactionException(state, qjs.JS_ThrowOutOfMemory(ctx));
    defer state.allocator.free(scoped);
    state.tx.?.putRaw(scoped, value) catch |err| {
        state.tx = null;
        return transactionError(ctx, err);
    };
    return quickjs.undefinedValue();
}

fn transactionDelete(maybe_ctx: ?*qjs.JSContext, this_val: qjs.JSValue, argc: c_int, argv: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
    const ctx = maybe_ctx.?;
    const state = transactionFromThis(this_val) orelse return qjs.JS_ThrowTypeError(ctx, "invalid transaction");
    if (argc != 1 or state.closed or state.tx == null) return qjs.JS_ThrowTypeError(ctx, "transaction is closed");
    const key = keyBytes(ctx, state.allocator, argv[0]) catch return transactionException(state, qjs.JS_ThrowTypeError(ctx, "key must be string-like"));
    defer state.allocator.free(key);
    if (key.len > 1024 or state.prefix.len + key.len > 65 * 1024) return transactionException(state, qjs.JS_ThrowRangeError(ctx, "storage quota exceeded"));
    const scoped = scopedTransactionKey(state, key) catch return transactionException(state, qjs.JS_ThrowOutOfMemory(ctx));
    defer state.allocator.free(scoped);
    _ = state.tx.?.deleteRaw(scoped) catch |err| {
        state.tx = null;
        return transactionError(ctx, err);
    };
    return quickjs.undefinedValue();
}

fn transactionEnqueue(maybe_ctx: ?*qjs.JSContext, this_val: qjs.JSValue, argc: c_int, argv: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
    const ctx = maybe_ctx.?;
    const state = transactionFromThis(this_val) orelse return qjs.JS_ThrowTypeError(ctx, "invalid transaction");
    if (argc != 4 or state.closed or state.tx == null) return qjs.JS_ThrowTypeError(ctx, "transaction is closed");
    const event_id = transactionText(ctx, state.allocator, argv[0]) catch return transactionException(state, qjs.JS_ThrowTypeError(ctx, "event id must be string"));
    defer state.allocator.free(event_id);
    const event_type = transactionText(ctx, state.allocator, argv[1]) catch return transactionException(state, qjs.JS_ThrowTypeError(ctx, "event type must be string"));
    defer state.allocator.free(event_type);
    const aggregate = transactionText(ctx, state.allocator, argv[2]) catch return transactionException(state, qjs.JS_ThrowTypeError(ctx, "aggregate id must be string"));
    defer state.allocator.free(aggregate);
    const payload = transactionBytes(ctx, state.allocator, argv[3]) catch return transactionException(state, qjs.JS_ThrowTypeError(ctx, "payload must be string or Uint8Array"));
    defer state.allocator.free(payload);
    if (!validText(event_id, state.policy.max_event_id_bytes) or !validText(event_type, state.policy.max_event_type_bytes) or !validText(aggregate, state.policy.max_aggregate_id_bytes) or payload.len > state.policy.max_payload_bytes) return transactionException(state, qjs.JS_ThrowRangeError(ctx, "invalid or oversized outbox event"));
    const base_event_bytes = std.math.add(usize, event_id.len, event_type.len) catch return transactionException(state, qjs.JS_ThrowRangeError(ctx, "outbox quota exceeded"));
    const event_bytes_with_aggregate = std.math.add(usize, base_event_bytes, aggregate.len) catch return transactionException(state, qjs.JS_ThrowRangeError(ctx, "outbox quota exceeded"));
    const event_bytes = std.math.add(usize, event_bytes_with_aggregate, payload.len) catch return transactionException(state, qjs.JS_ThrowRangeError(ctx, "outbox quota exceeded"));
    if (state.event_count >= state.policy.max_events or event_bytes > state.policy.max_event_bytes or state.event_bytes > state.policy.max_event_bytes - event_bytes) return transactionException(state, qjs.JS_ThrowRangeError(ctx, "outbox quota exceeded"));
    state.tx.?.enqueue(.{ .tenant_id = state.tenant, .event_id = event_id, .destination = state.destination, .event_type = event_type, .aggregate_id = aggregate, .payload = payload }) catch |err| {
        state.tx = null;
        return transactionError(ctx, err);
    };
    state.event_count += 1;
    state.event_bytes += event_bytes;
    return quickjs.undefinedValue();
}

fn transactionCommit(maybe_ctx: ?*qjs.JSContext, this_val: qjs.JSValue, argc: c_int, _: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
    const ctx = maybe_ctx.?;
    const state = transactionFromThis(this_val) orelse return qjs.JS_ThrowTypeError(ctx, "invalid transaction");
    if (argc != 0 or state.closed or state.tx == null) return qjs.JS_ThrowTypeError(ctx, "transaction is closed");
    state.tx.?.commit() catch |err| {
        state.tx = null;
        return transactionError(ctx, err);
    };
    state.tx = null;
    return quickjs.undefinedValue();
}

fn transactionRollback(maybe_ctx: ?*qjs.JSContext, this_val: qjs.JSValue, argc: c_int, _: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
    const ctx = maybe_ctx.?;
    const state = transactionFromThis(this_val) orelse return qjs.JS_ThrowTypeError(ctx, "invalid transaction");
    if (argc != 0 or state.closed or state.tx == null) return qjs.JS_ThrowTypeError(ctx, "transaction is closed");
    state.tx.?.rollback() catch |err| {
        state.tx = null;
        return transactionError(ctx, err);
    };
    state.tx = null;
    return quickjs.undefinedValue();
}

fn scopedTransactionKey(state: *TransactionState, key: []const u8) ![]u8 {
    const result = try state.allocator.alloc(u8, state.prefix.len + key.len);
    @memcpy(result[0..state.prefix.len], state.prefix);
    @memcpy(result[state.prefix.len..], key);
    return result;
}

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

fn keyBytes(ctx: *qjs.JSContext, allocator: std.mem.Allocator, value: qjs.JSValueConst) ![]u8 {
    var array_length: usize = 0;
    const array_ptr = qjs.JS_GetUint8Array(ctx, &array_length, value);
    if (array_ptr != null) {
        const result = allocator.alloc(u8, array_length) catch return error.OutOfMemory;
        if (array_length != 0) quickjs.copyBytes(result.ptr, array_ptr.?, array_length);
        return result;
    }
    clearException(ctx);

    var length: usize = 0;
    const text = qjs.JS_ToCStringLen2(ctx, &length, value, false) orelse return error.InvalidValue;
    qjs.JS_FreeCString(ctx, text);
    const result = allocator.alloc(u8, length) catch return error.OutOfMemory;
    if (quickjs.toBytes(ctx, value, result.ptr, length) != length) {
        allocator.free(result);
        return error.InvalidValue;
    }
    return result;
}

fn encodedValue(ctx: *qjs.JSContext, allocator: std.mem.Allocator, value: qjs.JSValueConst) ![]u8 {
    var array_length: usize = 0;
    const array_ptr = qjs.JS_GetUint8Array(ctx, &array_length, value);
    if (array_ptr != null) {
        const result = try allocator.alloc(u8, array_length + 1);
        result[0] = 2;
        quickjs.copyBytes(result.ptr + 1, array_ptr.?, array_length);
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
    if (quickjs.toBytes(ctx, json, result.ptr + 1, length) != length) {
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
        error.QueuedBytesFull, error.QuotaExceeded => qjs.JS_ThrowRangeError(self.ctx, "storage quota exceeded"),
        else => qjs.JS_ThrowInternalError(self.ctx, "storage submission failed"),
    };
}

fn checkQuota(self: *State, key_len: usize, value_len: usize) Error!void {
    if (key_len > self.policy.max_key_bytes or value_len > self.policy.max_value_bytes) return error.QuotaExceeded;
    if (self.prefix.len + key_len + value_len > self.policy.max_request_bytes) return error.QuotaExceeded;
}

fn put(maybe_ctx: ?*qjs.JSContext, this_val: qjs.JSValueConst, argc: c_int, argv: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
    const ctx = maybe_ctx.?;
    if (argc != 2) return qjs.JS_ThrowTypeError(ctx, "put expects key and value");
    const self = collectionFromThis(this_val) orelse return qjs.JS_ThrowTypeError(ctx, "invalid collection");
    if (self.closed) return qjs.JS_ThrowTypeError(ctx, "storage is closed");
    const key = keyBytes(ctx, self.allocator, argv[0]) catch return qjs.JS_ThrowTypeError(ctx, "key must be string-like");
    defer self.allocator.free(key);
    const value = encodedValue(ctx, self.allocator, argv[1]) catch return qjs.JS_ThrowTypeError(ctx, "value must be JSON-compatible or Uint8Array");
    defer self.allocator.free(value);
    checkQuota(self, key.len, value.len) catch return qjs.JS_ThrowRangeError(ctx, "storage quota exceeded");
    const scoped = scopedKey(self, key) catch return qjs.JS_ThrowOutOfMemory(ctx);
    defer self.allocator.free(scoped);
    const pending = newPending(self) catch return qjs.JS_ThrowOutOfMemory(ctx);
    self.store.submitPutWithBudget(scoped, value, completion, pending, &self.queued_budget) catch |err| return submitError(self, pending, err);
    return qjs.JS_DupValue(ctx, pending.promise);
}

fn get(maybe_ctx: ?*qjs.JSContext, this_val: qjs.JSValueConst, argc: c_int, argv: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
    const ctx = maybe_ctx.?;
    if (argc != 1) return qjs.JS_ThrowTypeError(ctx, "get expects a key");
    const self = collectionFromThis(this_val) orelse return qjs.JS_ThrowTypeError(ctx, "invalid collection");
    if (self.closed) return qjs.JS_ThrowTypeError(ctx, "storage is closed");
    const key = keyBytes(ctx, self.allocator, argv[0]) catch return qjs.JS_ThrowTypeError(ctx, "key must be string-like");
    defer self.allocator.free(key);
    checkQuota(self, key.len, 0) catch return qjs.JS_ThrowRangeError(ctx, "storage quota exceeded");
    const scoped = scopedKey(self, key) catch return qjs.JS_ThrowOutOfMemory(ctx);
    defer self.allocator.free(scoped);
    const pending = newPending(self) catch return qjs.JS_ThrowOutOfMemory(ctx);
    self.store.submitGetWithBudget(scoped, completion, pending, &self.queued_budget) catch |err| return submitError(self, pending, err);
    return qjs.JS_DupValue(ctx, pending.promise);
}

fn delete(maybe_ctx: ?*qjs.JSContext, this_val: qjs.JSValueConst, argc: c_int, argv: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
    const ctx = maybe_ctx.?;
    if (argc != 1) return qjs.JS_ThrowTypeError(ctx, "delete expects a key");
    const self = collectionFromThis(this_val) orelse return qjs.JS_ThrowTypeError(ctx, "invalid collection");
    if (self.closed) return qjs.JS_ThrowTypeError(ctx, "storage is closed");
    const key = keyBytes(ctx, self.allocator, argv[0]) catch return qjs.JS_ThrowTypeError(ctx, "key must be string-like");
    defer self.allocator.free(key);
    checkQuota(self, key.len, 0) catch return qjs.JS_ThrowRangeError(ctx, "storage quota exceeded");
    const scoped = scopedKey(self, key) catch return qjs.JS_ThrowOutOfMemory(ctx);
    defer self.allocator.free(scoped);
    const pending = newPending(self) catch return qjs.JS_ThrowOutOfMemory(ctx);
    self.store.submitDeleteWithBudget(scoped, completion, pending, &self.queued_budget) catch |err| return submitError(self, pending, err);
    return qjs.JS_DupValue(ctx, pending.promise);
}

fn scan(maybe_ctx: ?*qjs.JSContext, this_val: qjs.JSValueConst, argc: c_int, argv: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
    const ctx = maybe_ctx.?;
    if (argc < 1 or argc > 2) return qjs.JS_ThrowTypeError(ctx, "scan expects prefix and optional limit");
    const self = collectionFromThis(this_val) orelse return qjs.JS_ThrowTypeError(ctx, "invalid collection");
    if (self.closed) return qjs.JS_ThrowTypeError(ctx, "storage is closed");
    const prefix = keyBytes(ctx, self.allocator, argv[0]) catch return qjs.JS_ThrowTypeError(ctx, "prefix must be string-like");
    defer self.allocator.free(prefix);
    checkQuota(self, prefix.len, 0) catch return qjs.JS_ThrowRangeError(ctx, "storage quota exceeded");
    var limit: usize = 128;
    if (argc == 2) {
        var number: i32 = 0;
        if (qjs.JS_ToInt32(ctx, &number, argv[1]) < 0 or number <= 0) return qjs.JS_ThrowRangeError(ctx, "limit must be positive");
        limit = @intCast(number);
    }
    const scoped = scopedKey(self, prefix) catch return qjs.JS_ThrowOutOfMemory(ctx);
    defer self.allocator.free(scoped);
    const pending = newPending(self) catch return qjs.JS_ThrowOutOfMemory(ctx);
    self.store.submitScanWithBudget(scoped, null, limit, 0, completion, pending, &self.queued_budget) catch |err| return submitError(self, pending, err);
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
    return quickjs.undefinedValue();
}

fn writeU32(dst: []u8, value: u32) void {
    dst[0] = @intCast(value >> 24);
    dst[1] = @intCast(value >> 16);
    dst[2] = @intCast(value >> 8);
    dst[3] = @intCast(value);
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
        } else resolvePending(pending, quickjs.nullValue()),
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
    try std.testing.expectError(error.InvalidCapability, Capability.init("", "opaque", "c"));
    try std.testing.expectError(error.InvalidCollection, Capability.init("tenant", "opaque", ""));
    try std.testing.expectError(error.InvalidCollection, Capability.init("tenant", "opaque", "a\x00"));
}

test "transaction runtime commits an authorized KV and outbox command" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp);
    defer std.testing.allocator.free(path);
    var store = try kvstore.Store.open(std.testing.allocator, path, &.{});

    const runtime_ptr = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    defer qjs.JS_FreeRuntime(runtime_ptr);
    const ctx = qjs.JS_NewContext(runtime_ptr) orelse return error.OutOfMemory;
    defer qjs.JS_FreeContext(ctx);
    const capability = try Capability.init("tenant", "opaque", "collection");
    var destination = [_]u8{ 'm', 'q', 't', 't' };
    var binding = try TransactionRuntime.init(std.testing.allocator, ctx, &store, capability, .{ .destination = &destination });
    defer binding.deinit();
    @memset(&destination, 'x');
    const object = binding.transaction();
    try std.testing.expect(!qjs.JS_IsException(object));
    const global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, global, "tx", object) >= 0);
    qjs.JS_FreeValue(ctx, global);
    const source = "tx.put('key', new Uint8Array([1, 2])); var binary = new Uint8Array([0, 255]); tx.enqueue('event', 'changed', 'key', binary); binary[0] = 42; var text = 'copied'; tx.enqueue('text-event', 'changed-text', 'text-key', text); tx.enqueue('empty-event', 'changed-empty', 'empty-key', new Uint8Array()); tx.commit();";
    const result = qjs.JS_Eval(ctx, source.ptr, source.len, "transaction.js", qjs.JS_EVAL_TYPE_GLOBAL);
    try std.testing.expect(!qjs.JS_IsException(result));
    qjs.JS_FreeValue(ctx, result);
    var scoped: [8 + 6 + 10 + 3]u8 = undefined;
    writeU32(scoped[0..4], 6);
    @memcpy(scoped[4..10], "tenant");
    writeU32(scoped[10..14], 10);
    @memcpy(scoped[14..24], "collection");
    @memcpy(scoped[24..], "key");
    const stored = (try store.getRaw(std.testing.allocator, &scoped)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(stored);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 1, 2 }, stored);

    store.close();
    var reopened = try kvstore.Store.open(std.testing.allocator, path, &.{});
    defer reopened.close();
    var event = (try reopened.getOutboxEvent(std.testing.allocator, "event")) orelse return error.TestUnexpectedResult;
    defer event.deinit();
    try std.testing.expectEqualStrings("event", event.event_id);
    try std.testing.expectEqualStrings("mqtt", event.destination);
    try std.testing.expectEqualStrings("changed", event.event_type);
    try std.testing.expectEqualStrings("key", event.aggregate_id);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 255 }, event.payload);
    var text_event = (try reopened.getOutboxEvent(std.testing.allocator, "text-event")) orelse return error.TestUnexpectedResult;
    defer text_event.deinit();
    try std.testing.expectEqualStrings("mqtt", text_event.destination);
    try std.testing.expectEqualStrings("changed-text", text_event.event_type);
    try std.testing.expectEqualStrings("text-key", text_event.aggregate_id);
    try std.testing.expectEqualSlices(u8, "copied", text_event.payload);
    var empty_event = (try reopened.getOutboxEvent(std.testing.allocator, "empty-event")) orelse return error.TestUnexpectedResult;
    defer empty_event.deinit();
    try std.testing.expectEqualStrings("mqtt", empty_event.destination);
    try std.testing.expectEqualStrings("changed-empty", empty_event.event_type);
    try std.testing.expectEqualStrings("empty-key", empty_event.aggregate_id);
    try std.testing.expectEqual(@as(usize, 0), empty_event.payload.len);
}

test "transaction rejection consumes the native transaction" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp);
    defer std.testing.allocator.free(path);
    var store = try kvstore.Store.open(std.testing.allocator, path, &.{});
    defer store.close();

    const runtime_ptr = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    defer qjs.JS_FreeRuntime(runtime_ptr);
    const ctx = qjs.JS_NewContext(runtime_ptr) orelse return error.OutOfMemory;
    defer qjs.JS_FreeContext(ctx);
    var binding = try TransactionRuntime.init(
        std.testing.allocator,
        ctx,
        &store,
        try Capability.init("tenant", "opaque", "collection"),
        .{ .destination = "mqtt" },
    );
    defer binding.deinit();
    const object = binding.transaction();
    try std.testing.expect(!qjs.JS_IsException(object));
    const global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, global, "runtime", object) >= 0);
    qjs.JS_FreeValue(ctx, global);
    const source =
        "var first = runtime; first.put('discarded', 'value'); " ++
        "try { first.enqueue('', 'changed', 'key', new Uint8Array()); } catch (_) {} " ++
        "";
    const result = qjs.JS_Eval(ctx, source.ptr, source.len, "transaction-rejection.js", qjs.JS_EVAL_TYPE_GLOBAL);
    try std.testing.expect(!qjs.JS_IsException(result));
    qjs.JS_FreeValue(ctx, result);
    const second = binding.transaction();
    try std.testing.expect(!qjs.JS_IsException(second));
    const second_global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, second_global, "second", second) >= 0);
    qjs.JS_FreeValue(ctx, second_global);
    const second_source = "second.put('survives', 'value'); second.commit();";
    const second_result = qjs.JS_Eval(ctx, second_source.ptr, second_source.len, "transaction-rejection-followup.js", qjs.JS_EVAL_TYPE_GLOBAL);
    try std.testing.expect(!qjs.JS_IsException(second_result));
    qjs.JS_FreeValue(ctx, second_result);

    var prefix: [8 + 6 + 10]u8 = undefined;
    writeU32(prefix[0..4], 6);
    @memcpy(prefix[4..10], "tenant");
    writeU32(prefix[10..14], 10);
    @memcpy(prefix[14..24], "collection");
    var discarded_key: [prefix.len + 9]u8 = undefined;
    @memcpy(discarded_key[0..prefix.len], &prefix);
    @memcpy(discarded_key[prefix.len..], "discarded");
    try std.testing.expect((try store.getRaw(std.testing.allocator, &discarded_key)) == null);
    var surviving_key: [prefix.len + 8]u8 = undefined;
    @memcpy(surviving_key[0..prefix.len], &prefix);
    @memcpy(surviving_key[prefix.len..], "survives");
    const stored = (try store.getRaw(std.testing.allocator, &surviving_key)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(stored);
    try std.testing.expectEqualSlices(u8, "value", stored);
}

test "duplicate outbox identity consumes the native transaction" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp);
    defer std.testing.allocator.free(path);
    var store = try kvstore.Store.open(std.testing.allocator, path, &.{});
    defer store.close();

    const runtime_ptr = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    defer qjs.JS_FreeRuntime(runtime_ptr);
    const ctx = qjs.JS_NewContext(runtime_ptr) orelse return error.OutOfMemory;
    defer qjs.JS_FreeContext(ctx);
    var binding = try TransactionRuntime.init(
        std.testing.allocator,
        ctx,
        &store,
        try Capability.init("tenant", "opaque", "collection"),
        .{ .destination = "mqtt" },
    );
    defer binding.deinit();
    const object = binding.transaction();
    try std.testing.expect(!qjs.JS_IsException(object));
    const global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, global, "runtime", object) >= 0);
    qjs.JS_FreeValue(ctx, global);
    const source =
        "var first = runtime; first.enqueue('same', 'changed', 'key', 'one'); " ++
        "try { first.enqueue('same', 'changed', 'key', 'two'); } catch (_) {} " ++
        "";
    const result = qjs.JS_Eval(ctx, source.ptr, source.len, "duplicate-event.js", qjs.JS_EVAL_TYPE_GLOBAL);
    try std.testing.expect(!qjs.JS_IsException(result));
    qjs.JS_FreeValue(ctx, result);
    const second = binding.transaction();
    try std.testing.expect(!qjs.JS_IsException(second));
    const second_global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, second_global, "second", second) >= 0);
    qjs.JS_FreeValue(ctx, second_global);
    const second_source = "second.put('after-error', 'value'); second.commit();";
    const second_result = qjs.JS_Eval(ctx, second_source.ptr, second_source.len, "duplicate-event-followup.js", qjs.JS_EVAL_TYPE_GLOBAL);
    try std.testing.expect(!qjs.JS_IsException(second_result));
    qjs.JS_FreeValue(ctx, second_result);
}

test "transaction bridge enforces event boundaries and fixed destination" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp);
    defer std.testing.allocator.free(path);
    var store = try kvstore.Store.open(std.testing.allocator, path, &.{});
    defer store.close();

    const runtime_ptr = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    defer qjs.JS_FreeRuntime(runtime_ptr);
    const ctx = qjs.JS_NewContext(runtime_ptr) orelse return error.OutOfMemory;
    defer qjs.JS_FreeContext(ctx);
    var binding = try TransactionRuntime.init(
        std.testing.allocator,
        ctx,
        &store,
        try Capability.init("tenant", "opaque", "collection"),
        .{
            .destination = "host-destination",
            .max_event_id_bytes = 3,
            .max_event_type_bytes = 3,
            .max_aggregate_id_bytes = 3,
            .max_payload_bytes = 2,
            .max_events = 1,
            .max_event_bytes = 10,
        },
    );
    defer binding.deinit();

    // 2 + 3 + 3 + 2 is the exact aggregate byte boundary.
    try setTransactionGlobal(ctx, &binding, "tx");
    try std.testing.expect(!evalIsException(ctx, "tx.enqueue('id', 'typ', 'agg', new Uint8Array([0, 255])); tx.commit();"));

    // Every rejected call consumes the transaction, permitting the next case.
    try setTransactionGlobal(ctx, &binding, "tx");
    try std.testing.expect(evalIsException(ctx, "tx.enqueue('', 'typ', 'agg', new Uint8Array([]));"));
    try setTransactionGlobal(ctx, &binding, "tx");
    try std.testing.expect(evalIsException(ctx, "tx.enqueue('abcd', 'typ', 'agg', new Uint8Array([]));"));
    try setTransactionGlobal(ctx, &binding, "tx");
    try std.testing.expect(evalIsException(ctx, "tx.enqueue('id', 'type', 'agg', new Uint8Array([]));"));
    try setTransactionGlobal(ctx, &binding, "tx");
    try std.testing.expect(evalIsException(ctx, "tx.enqueue('id', 'typ', 'aggg', new Uint8Array([]));"));
    try setTransactionGlobal(ctx, &binding, "tx");
    try std.testing.expect(evalIsException(ctx, "tx.enqueue('id', 'typ', 'agg', new Uint8Array([1, 2, 3]));"));
    try setTransactionGlobal(ctx, &binding, "tx");
    try std.testing.expect(evalIsException(ctx, "tx.enqueue('id', 'typ', 'agg', {});"));
    try setTransactionGlobal(ctx, &binding, "tx");
    try std.testing.expect(evalIsException(ctx, "tx.enqueue('id', 'typ', 'agg', new Uint8Array([0])); tx.enqueue('two', 'typ', 'agg', new Uint8Array([]));"));
    try setTransactionGlobal(ctx, &binding, "tx");
    try std.testing.expect(evalIsException(ctx, "tx.enqueue('id', 'typ', 'agg', new Uint8Array([0])); tx.enqueue('id2', 'typ', 'agg', new Uint8Array([]));"));
    try setTransactionGlobal(ctx, &binding, "tx");
    try std.testing.expect(evalIsException(ctx, "tx.enqueue('a\\u0000', 'typ', 'agg', new Uint8Array([]));"));

    // Binary payloads, including NUL, are accepted and copied before return.
    try setTransactionGlobal(ctx, &binding, "tx");
    try std.testing.expect(!evalIsException(ctx, "var p = new Uint8Array([0, 255]); tx.enqueue('ok', 'typ', 'agg', p); p[0] = 42; tx.commit();"));
}

const BridgeCommitFault = struct {
    calls: usize = 0,

    fn inject(context: ?*anyopaque, point: kvstore.FaultPoint) kvstore.Error!void {
        if (point != .commit) return;
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        if (self.calls == 1) return error.FaultInjected;
    }
};

test "transaction bridge consumes commit failures and rolls back on close and GC" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp);
    defer std.testing.allocator.free(path);
    var fault = BridgeCommitFault{};
    var store = try kvstore.Store.openWithFaultHook(std.testing.allocator, path, &.{}, BridgeCommitFault.inject, &fault);
    defer store.close();

    const runtime_ptr = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    defer qjs.JS_FreeRuntime(runtime_ptr);
    const ctx = qjs.JS_NewContext(runtime_ptr) orelse return error.OutOfMemory;
    defer qjs.JS_FreeContext(ctx);
    var binding = try TransactionRuntime.init(std.testing.allocator, ctx, &store, try Capability.init("tenant", "opaque", "collection"), .{ .destination = "mqtt" });
    defer binding.deinit();

    try setTransactionGlobal(ctx, &binding, "tx");
    try std.testing.expect(evalIsException(ctx, "tx.put('faulted', 'value'); tx.enqueue('fault-event', 'changed', 'key', 'value'); tx.commit();"));
    try std.testing.expectEqual(@as(usize, 1), fault.calls);
    const faulted_key = try testScopedKey(std.testing.allocator, "tenant", "collection", "faulted");
    defer std.testing.allocator.free(faulted_key);
    try std.testing.expect(!(try store.exists(faulted_key)));
    try setTransactionGlobal(ctx, &binding, "tx");
    try std.testing.expect(!evalIsException(ctx, "tx.put('after-fault', 'value'); tx.commit();"));

    // close and deinit are idempotent and roll back a live native transaction.
    try setTransactionGlobal(ctx, &binding, "tx");
    try std.testing.expect(!evalIsException(ctx, "tx.put('closed', 'value');"));
    binding.close();
    binding.close();
    try std.testing.expect(evalIsException(ctx, "tx.commit();"));
    binding.deinit();
    binding.deinit();
    const closed_key = try testScopedKey(std.testing.allocator, "tenant", "collection", "closed");
    defer std.testing.allocator.free(closed_key);
    try std.testing.expect(!(try store.exists(closed_key)));

    // Finalization also rolls back, and state is retained until the object is gone.
    var gc_binding = try TransactionRuntime.init(std.testing.allocator, ctx, &store, try Capability.init("tenant", "opaque", "collection"), .{ .destination = "mqtt" });
    try setGlobal(ctx, "gcTx", gc_binding.transaction());
    try std.testing.expect(!evalIsException(ctx, "gcTx.put('gc-only', 'value');"));
    try setGlobal(ctx, "gcTx", undefinedValue());
    qjs.JS_RunGC(runtime_ptr);
    gc_binding.deinit();
    gc_binding.deinit();
    const gc_key = try testScopedKey(std.testing.allocator, "tenant", "collection", "gc-only");
    defer std.testing.allocator.free(gc_key);
    try std.testing.expect(!(try store.exists(gc_key)));
}

test "capability copies tenant and collection identity before binding" {
    var tenant = [_]u8{ 't', 'e', 'n', 'a', 'n', 't' };
    var collection = [_]u8{ 'c', 'o', 'l', 'l', 'e', 'c', 't', 'i', 'o', 'n' };
    const capability = try Capability.init(&tenant, "opaque", &collection);
    @memset(&tenant, 'x');
    @memset(&collection, 'y');

    try std.testing.expectEqualStrings("tenant", capability.tenantBytes());
    try std.testing.expectEqualStrings("collection", capability.collectionBytes());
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
            yieldToWorker();
        }
    }

    fn waitEntered(self: *@This()) void {
        while (true) {
            while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
            const entered = self.entered;
            self.mutex.unlock();
            if (entered) return;
            yieldToWorker();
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

fn testScopedKey(allocator: std.mem.Allocator, tenant: []const u8, collection: []const u8, key: []const u8) ![]u8 {
    const result = try allocator.alloc(u8, 8 + tenant.len + collection.len + key.len);
    writeU32(result[0..4], @intCast(tenant.len));
    @memcpy(result[4 .. 4 + tenant.len], tenant);
    const collection_offset = 4 + tenant.len;
    writeU32(result[collection_offset .. collection_offset + 4], @intCast(collection.len));
    @memcpy(result[collection_offset + 4 .. collection_offset + 4 + collection.len], collection);
    @memcpy(result[collection_offset + 4 + collection.len ..], key);
    return result;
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

fn setGlobal(ctx: *qjs.JSContext, name: [:0]const u8, value: qjs.JSValue) !void {
    const global = qjs.JS_GetGlobalObject(ctx);
    defer qjs.JS_FreeValue(ctx, global);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, global, name, value) >= 0);
}

fn setTransactionGlobal(ctx: *qjs.JSContext, runtime: *TransactionRuntime, name: [:0]const u8) !void {
    // Explicitly clear the previous object before installing a new one. This
    // makes each test case exercise the newly returned transaction object
    // even when the old object remains reachable from QuickJS internals until
    // the next GC cycle.
    try setGlobal(ctx, name, undefinedValue());
    const value = runtime.transaction();
    if (qjs.JS_IsException(value)) {
        const exception = qjs.JS_GetException(ctx);
        const message = qjs.JS_ToCString(ctx, exception);
        if (message != null) std.debug.print("begin transaction error: {s}\n", .{std.mem.span(message.?)});
        if (message != null) qjs.JS_FreeCString(ctx, message.?);
        qjs.JS_FreeValue(ctx, exception);
        return error.TestUnexpectedResult;
    }
    try setGlobal(ctx, name, value);
}

fn installCollectionAfterOwnerScope(ctx: *qjs.JSContext, store: *async_kvstore.AsyncStore) !void {
    var binding = try Runtime.init(std.testing.allocator, ctx, store, try Capability.init("tenant", "opaque", "outlives-owner"));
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

/// Lets the store's worker thread run while a test waits for it. A failed
/// `sched_yield` only makes the wait spin once more.
fn yieldToWorker() void {
    std.Thread.yield() catch {};
}

fn waitForPromise(ctx: *qjs.JSContext, poster: *TestPoster, promise: qjs.JSValue) void {
    while (qjs.JS_PromiseState(ctx, promise) == qjs.JS_PROMISE_PENDING) {
        pump(ctx, poster);
        yieldToWorker();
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
    const capability = try Capability.init("tenant-a", "opaque", "alpha");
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
        yieldToWorker();
    }
    qjs.JS_FreeValue(ctx, put_promise);
    qjs.JS_FreeValue(ctx, bytes);

    const get_json = try eval(ctx, "collection.get('json')");
    const get_bytes = try eval(ctx, "collection.get('bytes')");
    while (qjs.JS_PromiseState(ctx, get_json) == qjs.JS_PROMISE_PENDING or qjs.JS_PromiseState(ctx, get_bytes) == qjs.JS_PROMISE_PENDING) {
        pump(ctx, &poster);
        yieldToWorker();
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
    var binding = try Runtime.init(std.testing.allocator, ctx, store, try Capability.init("tenant", "opaque", "one"));
    const object = binding.collection();
    const global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, global, "collection", object) >= 0);
    qjs.JS_FreeValue(ctx, global);
    const pending = try eval(ctx, "collection.put('x', new Uint8Array([1]))");
    qjs.JS_FreeValue(ctx, pending);
    qjs.JS_RunGC(runtime);
    binding.close();
    while (!poster.hasCompletions()) {
        yieldToWorker();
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
    var binding = try Runtime.init(std.testing.allocator, ctx, store, try Capability.init("tenant", "opaque", "shutdown"));
    const object = binding.collection();
    const global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, global, "collection", object) >= 0);
    qjs.JS_FreeValue(ctx, global);

    const in_flight = try eval(ctx, "collection.put('first', 1)");
    gate.waitEntered();
    const queued = try eval(ctx, "collection.put('second', 2)");
    try std.testing.expectEqual(@as(c_int, qjs.JS_PROMISE_PENDING), qjs.JS_PromiseState(ctx, in_flight));
    try std.testing.expectEqual(@as(c_int, qjs.JS_PROMISE_PENDING), qjs.JS_PromiseState(ctx, queued));

    binding.close();
    try std.testing.expectEqual(@as(c_int, qjs.JS_PROMISE_REJECTED), qjs.JS_PromiseState(ctx, in_flight));
    try std.testing.expectEqual(@as(c_int, qjs.JS_PROMISE_REJECTED), qjs.JS_PromiseState(ctx, queued));
    gate.release();
    while (true) {
        while (!poster.mutex.tryLock()) std.atomic.spinLoopHint();
        const count = poster.completions.items.len;
        poster.mutex.unlock();
        if (count == 2) break;
        yieldToWorker();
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
    const malformed_key = [_]u8{ 0, 0, 0, 6, 't', 'e', 'n', 'a', 'n', 't', 0, 0, 0, 5, 'a', 'l', 'p', 'h', 'a', 'z' };
    try seed.putRaw(&malformed_key, &.{9});
    seed.close();
    var poster = TestPoster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, TestPoster.post, &poster, 8);
    defer store.deinit();
    const runtime = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    const ctx = qjs.JS_NewContext(runtime) orelse return error.OutOfMemory;
    var binding = try Runtime.init(std.testing.allocator, ctx, store, try Capability.init("tenant", "opaque", "alpha"));
    const object = binding.collection();
    const global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, global, "collection", object) >= 0);
    qjs.JS_FreeValue(ctx, global);

    const first = try eval(ctx, "collection.put('p.one', {ok:true})");
    waitForPromise(ctx, &poster, first);
    try std.testing.expectEqual(@as(c_int, qjs.JS_PROMISE_FULFILLED), qjs.JS_PromiseState(ctx, first));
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
    try std.testing.expect(evalIsException(ctx, "collection.get.call({}, 'wrong')"));
    try std.testing.expect(evalIsException(ctx, "collection.delete.call({}, 'wrong')"));
    try std.testing.expect(evalIsException(ctx, "collection.scan.call({}, '')"));

    const malformed = try eval(ctx, "collection.scan('')");
    waitForPromise(ctx, &poster, malformed);
    try std.testing.expectEqual(@as(c_int, qjs.JS_PROMISE_REJECTED), qjs.JS_PromiseState(ctx, malformed));
    qjs.JS_FreeValue(ctx, malformed);

    const cleanup = qjs.JS_GetGlobalObject(ctx);
    _ = qjs.JS_SetPropertyStr(ctx, cleanup, "collection", undefinedValue());
    qjs.JS_FreeValue(ctx, cleanup);
    qjs.JS_RunGC(runtime);
    binding.deinit();
    qjs.JS_FreeContext(ctx);
    qjs.JS_FreeRuntime(runtime);
}

test "quickjs tenant and quota capabilities deny consistently before admission" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = TestPoster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.initWithLimits(std.testing.allocator, path, &.{}, TestPoster.post, &poster, 4, 64);
    defer store.deinit();
    const runtime = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    const ctx = qjs.JS_NewContext(runtime) orelse return error.OutOfMemory;
    var binding = try Runtime.initWithPolicy(std.testing.allocator, ctx, store, try Capability.init("tenant-a", "opaque", "alpha"), .{ .max_key_bytes = 6, .max_value_bytes = 4, .max_request_bytes = 64 });
    const object = binding.collection();
    const global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, global, "collection", object) >= 0);
    qjs.JS_FreeValue(ctx, global);

    try std.testing.expect(evalIsException(ctx, "collection.put('long-key', 1)"));
    try std.testing.expect(evalIsException(ctx, "collection.get('long-key')"));
    try std.testing.expect(evalIsException(ctx, "collection.delete('long-key')"));
    try std.testing.expect(evalIsException(ctx, "collection.scan('long-key')"));
    try std.testing.expect(evalIsException(ctx, "collection.put('ok', 'long-value')"));

    const accepted = try eval(ctx, "collection.put('ok', 1)");
    waitForPromise(ctx, &poster, accepted);
    qjs.JS_FreeValue(ctx, accepted);

    var same_tenant_other_collection = try Runtime.init(std.testing.allocator, ctx, store, try Capability.init("tenant-a", "opaque", "beta"));
    const beta_object = same_tenant_other_collection.collection();
    const beta_global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, beta_global, "beta", beta_object) >= 0);
    qjs.JS_FreeValue(ctx, beta_global);
    const beta_put = try eval(ctx, "beta.put('shared', 22)");
    waitForPromise(ctx, &poster, beta_put);
    qjs.JS_FreeValue(ctx, beta_put);
    const alpha_scan = try eval(ctx, "collection.scan('')");
    waitForPromise(ctx, &poster, alpha_scan);
    var alpha_entries: i64 = 0;
    const alpha_scan_result = qjs.JS_PromiseResult(ctx, alpha_scan);
    try std.testing.expect(qjs.JS_GetLength(ctx, alpha_scan_result, &alpha_entries) >= 0);
    try std.testing.expectEqual(@as(i64, 1), alpha_entries);
    qjs.JS_FreeValue(ctx, alpha_scan_result);
    qjs.JS_FreeValue(ctx, alpha_scan);
    const beta_scan = try eval(ctx, "beta.scan('')");
    waitForPromise(ctx, &poster, beta_scan);
    var beta_entries: i64 = 0;
    const beta_scan_result = qjs.JS_PromiseResult(ctx, beta_scan);
    try std.testing.expect(qjs.JS_GetLength(ctx, beta_scan_result, &beta_entries) >= 0);
    try std.testing.expectEqual(@as(i64, 1), beta_entries);
    qjs.JS_FreeValue(ctx, beta_scan_result);
    qjs.JS_FreeValue(ctx, beta_scan);
    const alpha_missing = try eval(ctx, "collection.get('shared')");
    waitForPromise(ctx, &poster, alpha_missing);
    const alpha_missing_result = qjs.JS_PromiseResult(ctx, alpha_missing);
    try std.testing.expect(qjs.JS_IsNull(alpha_missing_result));
    qjs.JS_FreeValue(ctx, alpha_missing_result);
    qjs.JS_FreeValue(ctx, alpha_missing);
    const alpha_delete = try eval(ctx, "collection.delete('shared')");
    waitForPromise(ctx, &poster, alpha_delete);
    const alpha_delete_result = qjs.JS_PromiseResult(ctx, alpha_delete);
    try std.testing.expect(qjs.JS_ToBool(ctx, alpha_delete_result) == 0);
    qjs.JS_FreeValue(ctx, alpha_delete_result);
    qjs.JS_FreeValue(ctx, alpha_delete);
    const beta_still_present = try eval(ctx, "beta.get('shared')");
    waitForPromise(ctx, &poster, beta_still_present);
    var beta_value: i32 = 0;
    const beta_value_result = qjs.JS_PromiseResult(ctx, beta_still_present);
    try std.testing.expect(qjs.JS_ToInt32(ctx, &beta_value, beta_value_result) >= 0 and beta_value == 22);
    qjs.JS_FreeValue(ctx, beta_value_result);
    qjs.JS_FreeValue(ctx, beta_still_present);
    const beta_cleanup = qjs.JS_GetGlobalObject(ctx);
    _ = qjs.JS_SetPropertyStr(ctx, beta_cleanup, "beta", undefinedValue());
    qjs.JS_FreeValue(ctx, beta_cleanup);
    qjs.JS_RunGC(runtime);

    var other_binding = try Runtime.init(std.testing.allocator, ctx, store, try Capability.init("tenant-b", "opaque", "alpha"));
    const other_object = other_binding.collection();
    const other_global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, other_global, "other", other_object) >= 0);
    qjs.JS_FreeValue(ctx, other_global);
    const cross_tenant = try eval(ctx, "other.get('ok')");
    waitForPromise(ctx, &poster, cross_tenant);
    const cross_value = qjs.JS_PromiseResult(ctx, cross_tenant);
    try std.testing.expect(qjs.JS_IsNull(cross_value));
    qjs.JS_FreeValue(ctx, cross_value);
    qjs.JS_FreeValue(ctx, cross_tenant);
    other_binding.close();
    const other_cleanup = qjs.JS_GetGlobalObject(ctx);
    _ = qjs.JS_SetPropertyStr(ctx, other_cleanup, "other", undefinedValue());
    qjs.JS_FreeValue(ctx, other_cleanup);
    qjs.JS_RunGC(runtime);
    other_binding.deinit();
    same_tenant_other_collection.deinit();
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
    var binding = try Runtime.init(std.testing.allocator, ctx, store, try Capability.init("tenant", "opaque", "fail"));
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
        yieldToWorker();
    }
    try std.testing.expectEqual(@as(c_int, qjs.JS_PROMISE_PENDING), qjs.JS_PromiseState(ctx, promise));
    store.drainDropped();
    waitForPromise(ctx, &poster, promise);
    try std.testing.expectEqual(@as(c_int, qjs.JS_PROMISE_REJECTED), qjs.JS_PromiseState(ctx, promise));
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
    var binding = try Runtime.init(std.testing.allocator, ctx, store, try Capability.init("tenant", "opaque", "cancel"));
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
        yieldToWorker();
    }
    try std.testing.expectEqual(@as(c_int, qjs.JS_PROMISE_PENDING), qjs.JS_PromiseState(ctx, promise));
    binding.close();
    while (!poster.mutex.tryLock()) std.atomic.spinLoopHint();
    var completion_item = poster.completions.orderedRemove(0);
    poster.mutex.unlock();
    binding.cancelCompletion(&completion_item);
    try std.testing.expectEqual(@as(c_int, qjs.JS_PROMISE_REJECTED), qjs.JS_PromiseState(ctx, promise));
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

test "quickjs final completion releases accounting before state destruction" {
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
    var binding = try Runtime.initWithPolicy(std.testing.allocator, ctx, store, try Capability.init("tenant", "opaque", "lifetime"), .{ .max_queued_bytes = 100 });
    const object = binding.collection();
    const global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, global, "collection", object) >= 0);
    qjs.JS_FreeValue(ctx, global);

    const promise = try eval(ctx, "collection.put('x', 1)");
    while (!poster.hasCompletions()) yieldToWorker();

    // Drop both owner references before delivering the final completion. The
    // callback removes the pending entry and may therefore destroy State.
    binding.deinit();
    const cleanup = qjs.JS_GetGlobalObject(ctx);
    _ = qjs.JS_SetPropertyStr(ctx, cleanup, "collection", undefinedValue());
    qjs.JS_FreeValue(ctx, cleanup);
    qjs.JS_RunGC(runtime);

    pump(ctx, &poster);
    try std.testing.expectEqual(@as(c_int, qjs.JS_PROMISE_REJECTED), qjs.JS_PromiseState(ctx, promise));
    qjs.JS_FreeValue(ctx, promise);
    qjs.JS_FreeContext(ctx);
    qjs.JS_FreeRuntime(runtime);
}
