//! Checks that an RPC call state outlives the callback finishing its request,
//! and is then freed once.

const std = @import("std");
const time_mod = @import("../../../../lib/time.zig");
const testing = std.testing;
const ApiError = @import("../api_error.zig").ApiError;
const Db = @import("../../../../lib/db/lns_storage.zig").Db;
const JoinClient = @import("../../join_client.zig");
const RequestContext = @import("../request_context.zig");
const Result = @import("compat").Result;
const ServiceEnv = @import("../service_env.zig").ServiceEnv;
const Store = @import("../../store.zig");
const join_support = @import("../../join/test/support.zig");
const observability = @import("../../../../lib/observability.zig");
const schema_support = @import("../../store/test/schema_support.zig");
const store_support = @import("../../store/test/support.zig");
const uv = @import("uv");
const uv_runtime = @import("uv").runtime;

/// A connection whose peer has gone, so that nothing is sent.
pub const Call = struct {
    generation: u64 = 1,
    cancel: struct { canceled: bool = false } = .{},
    done: bool = true,
    connection_context: ?*anyopaque = null,
    arena: std.mem.Allocator = testing.allocator,

    pub fn retain(_: *Call) void {}
    pub fn release(_: *Call) void {}
    pub fn replyFor(_: *Call, _: u64, _: []const u8) void {}
    pub fn failFor(_: *Call, _: u64, _: anyerror) void {}
};

pub const tenant = store_support.tenant("alpha");

/// The store and join services over temporary databases. The store holds the
/// rows of `schema_support.fixture`.
pub const Backend = struct {
    loop_storage: uv.Loop.Storage = undefined,
    loop: uv.Loop = undefined,
    runtime: uv_runtime.Runtime = undefined,
    store_path: store_support.TempPath = .{},
    join_path: join_support.TempPath = .{},
    store: *Store.Service.Service = undefined,
    join_db: Db = undefined,
    join_client: *JoinClient.Client = undefined,
    services: ServiceEnv = undefined,

    pub fn init(self: *Backend) !void {
        self.loop = try uv.Loop.init(&self.loop_storage);
        try self.runtime.init(self.loop);
        try self.store_path.init();
        var db = try store_support.openDb(self.store_path.path);
        {
            defer db.close();
            try db.exec(schema_support.fixture);
        }
        self.store = try Store.Service.Service.start(testing.allocator, self.loop, .{
            .path = self.store_path.path,
            .deadline_capacity = 1,
            .normal_capacity = 1,
            .read_capacity = 1,
            .reader_count = 1,
        });
        try self.join_path.init();
        self.join_db = try join_support.openDb(self.join_path.path);
        self.join_client = try JoinClient.Client.inProcessForDevelopment(testing.allocator, self.runtime.clock(), std.time.ns_per_s, observability.noop, "rpc-test", .{ .context = null, .now_ms = nowMs }, &self.join_db);
        self.services = .{
            .store = .init(self.store, 100, observability.noop),
            .clock = .{ .context = self, .now_ms = wallMs },
            .random = .{ .context = self, .fill = fill },
            .derivation = undefined,
            .iterations = 1,
            .observer = observability.noop,
        };
    }

    pub fn deinit(self: *Backend) void {
        self.join_client.destroy();
        self.join_db.close();
        self.store.destroy();
        self.runtime.close(null);
        self.loop.run(.default);
        self.loop.close() catch @panic("rpc lifetime test: a handle is still open on the loop");
        self.join_path.deinit();
        self.store_path.deinit();
    }

    fn turn(self: *Backend) void {
        self.loop.run(.nowait);
        _ = self.runtime.queue.drain();
        time_mod.sleepNs(100 * std.time.ns_per_us);
    }

    fn settle(self: *Backend) void {
        for (0..50) |_| self.turn();
    }

    pub fn joinRows(self: *Backend, comptime table: []const u8) !i64 {
        return store_support.scalar(&self.join_db, "SELECT count(*) FROM " ++ table, &.{});
    }

    /// A caller with no idempotency key.
    pub fn authorized() RequestContext.Authorized {
        const key = store_support.resourceId("key");
        return .{ .request_id = "request-1", .idempotency_key = null, .principal = .{ .key_id = key, .tenant = tenant, .scopes = &.{} }, .tenant = tenant, .trace = .empty };
    }

    fn wallMs(_: *anyopaque) i64 {
        return 1_700_000_000_000;
    }
    fn nowMs(_: ?*const anyopaque) i64 {
        return 100;
    }
    fn fill(_: *anyopaque, bytes: []u8) void {
        @memset(bytes, 7);
    }
};

/// The state may use only what `prepare` sets and its own memory: the
/// service's other fields are undefined.
pub fn expectFreedOnce(
    comptime State: type,
    comptime Response: type,
    comptime requestDone: anytype,
    method: @FieldType(State, "method"),
    comptime prepare: fn (*State) void,
    comptime callback: fn (*State) void,
) !void {
    return expectFreedOnceWith(State, Response, requestDone, method, prepare, callback, null);
}

/// `expectFreedOnce` over the real store and join services of `backend`. It
/// returns once the work that `callback` started has freed the state.
pub fn expectFreedOnceWith(
    comptime State: type,
    comptime Response: type,
    comptime requestDone: anytype,
    method: @FieldType(State, "method"),
    comptime prepare: fn (*State) void,
    comptime callback: fn (*State) void,
    backend: ?*Backend,
) !void {
    const Operation = @FieldType(State, "operation");
    const Service = @typeInfo(@FieldType(State, "service")).pointer.child;
    const Probe = struct {
        var tracker: testing.FailingAllocator = undefined;
        var freed_early: bool = false;

        /// What `Request.Operation` does with a handler's result.
        fn handlerDone(operation: *Operation, _: anyerror!Result(Response, ApiError)) void {
            const state: *State = @alignCast(@fieldParentPtr("operation", operation));
            operation.finished = true;
            state.responder.call.done = true;
            requestDone(state, .{ .failed = "id" });
            // The callback goes on using the state after this returns.
            freed_early = tracker.deallocations != 0;
        }
    };
    Probe.tracker = .init(testing.allocator, .{});
    Probe.freed_early = false;
    var service: Service = undefined;
    service.allocator = Probe.tracker.allocator();
    if (@hasField(Service, "join_client")) if (backend) |b| {
        service.services = &b.services;
        service.join_client = b.join_client;
    };
    var call: Call = .{};
    const state = try service.allocator.create(State);
    state.* = .{
        .service = &service,
        .responder = undefined,
        .method = method,
        .arena_state = .init(service.allocator),
        .handler_done = Probe.handlerDone,
        .auth_pending = false,
    };
    state.responder.call = &call;
    state.responder.generation = 1;
    state.operation.finished = false;
    _ = try state.arena_state.allocator().dupe(u8, "request");
    prepare(state);
    callback(state);
    if (backend) |b| {
        var turns: usize = 0;
        while (Probe.tracker.allocations != Probe.tracker.deallocations) : (turns += 1) {
            if (turns > 20_000) return error.TestTimeout;
            b.turn();
        }
        b.settle();
    }
    try testing.expect(!Probe.freed_early);
    try testing.expectEqual(Probe.tracker.allocations, Probe.tracker.deallocations);
}
