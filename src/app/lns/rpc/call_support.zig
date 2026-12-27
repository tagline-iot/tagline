//! The lifecycle every management RPC call shares: owning the request copy,
//! running one storage job, finishing the request once, replying, and freeing
//! the call state when nothing can call back into it.
//!
//! A service's `CallState` keeps its own fields and steps, and aliases the
//! functions it needs from `Lifecycle` (`const finishApi = Support.finishApi;`),
//! so they read as ordinary methods.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");
const ApiError = @import("api_error.zig").ApiError;
const Common = @import("common.zig").Common;
const Request = @import("request.zig");
const StoreCallModule = @import("store_call.zig");
const StoreCall = StoreCallModule.StoreCall;
const Result = @import("../../../lib/result.zig").Result;

/// Create the state of a call. It keeps the call until `maybeDestroy`.
pub fn allocate(comptime State: type, service: anytype, responder: anytype, method: anytype) Allocator.Error!*State {
    const state = try service.allocator.create(State);
    state.* = .{ .service = service, .responder = responder, .method = method, .arena_state = std.heap.ArenaAllocator.init(service.allocator) };
    // Authentication and storage call back after the peer may have gone.
    responder.call.retain();
    return state;
}

pub const Spec = struct {
    Response: type,
    /// The exceptions the service can declare; each tag names the field of
    /// the generated `*_exception` unions.
    Declared: type,
    /// The generated service, e.g. `Network.AreaService`.
    Rpc: type,
    /// Its `AsyncDispatcher` for this handler and call type.
    Dispatcher: type,
};

/// `rpc_names` maps each `method` tag to its Thrift method, e.g.
/// `.{ .list = "listAreas" }`. `Self` must declare `pub fn sendResponse` and,
/// to use `startStore`, `pub` `storageRun`, `mapStoreError` and `storageDone`.
pub fn Lifecycle(comptime Self: type, comptime spec: Spec, comptime rpc_names: anytype) type {
    return struct {
        const Operation = Request.Operation(*Self, spec.Response, spec.Declared);
        const Method = @FieldType(Self, "method");
        const StoreResult = Result(spec.Response, ApiError);

        /// Work that will still call back into the state. A state declares
        /// the flags it uses.
        const pending_flags = .{ "auth_pending", "store_pending", "verifier_pending", "join_pending", "waiting" };

        pub fn arena(self: *Self) Allocator {
            return self.arena_state.allocator();
        }

        pub fn dupeOptional(self: *Self, text: ?[]const u8) Allocator.Error!?[]const u8 {
            return if (text) |value| try arena(self).dupe(u8, value) else null;
        }

        pub fn copyPage(self: *Self, page: ?*const Common.PageRequest) Allocator.Error!?Common.PageRequest {
            const source = page orelse return null;
            return .{ .limit = source.limit, .cursor = try dupeOptional(self, source.cursor) };
        }

        pub fn copyRequest(self: *Self, context: ?*const Common.RequestContext) Allocator.Error!void {
            const source = context orelse return;
            const copy = try arena(self).create(Common.RequestContext);
            copy.* = .{
                .api_key = try arena(self).dupe(u8, source.api_key),
                .request_id = try dupeOptional(self, source.request_id),
                .idempotency_key = try dupeOptional(self, source.idempotency_key),
                .acting_tenant_id = try dupeOptional(self, source.acting_tenant_id),
                .traceparent = try dupeOptional(self, source.traceparent),
                .tracestate = try dupeOptional(self, source.tracestate),
            };
            self.request_context = copy;
        }

        pub fn isActive(self: *Self) bool {
            const call = self.responder.call;
            return call.generation == self.responder.generation and !call.cancel.canceled and !call.done;
        }

        pub fn authRetired(raw: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.auth_pending = false;
            maybeDestroy(self);
        }

        /// Queue `Self.storageRun`; `Self.storageDone` receives its result.
        /// An error means that the job was rejected and neither will run.
        pub fn queueStore(self: *Self, mode: StoreCall.Mode) ?ApiError {
            self.storage = .{ .context = self, .operation = Self.storageRun, .map_job_error = Self.mapStoreError, .done = Self.storageDone };
            self.store_pending = true;
            const rejected = self.storage.start(&self.service.services.store, mode, self.authorized.?.trace);
            if (rejected != null) self.store_pending = false;
            return rejected;
        }

        /// `queueStore`, finishing the request if the job is rejected.
        pub fn startStore(self: *Self, mode: StoreCall.Mode) void {
            if (queueStore(self, mode)) |err| finishApi(self, err);
        }

        /// `startStore`, with fresh audit data for a write.
        pub fn startManagementStore(self: *Self, mode: StoreCall.Mode) void {
            if (mode == .write) self.management_context = StoreCallModule.managementContext(&self.authorized.?, self.service.services.clock.now(), self.service.services.random);
            startStore(self, mode);
        }

        /// Finish the request with the storage result. `store_pending` stays
        /// set until the request has finished: finishing can otherwise free
        /// `self` before this function is done with it.
        pub fn finishStore(self: *Self, result: anyerror!Result(StoreResult, ApiError)) void {
            if (result) |outcome| switch (outcome) {
                .err => |err| finishApi(self, err),
                .ok => |inner| switch (inner) {
                    .ok => |value| finishOk(self, value),
                    .err => |err| finishApi(self, err),
                },
            } else |_| self.handler_done.?(&self.operation, error.StorageFailed);
            self.store_pending = false;
            maybeDestroy(self);
        }

        pub fn finishApi(self: *Self, err: ApiError) void {
            if (!self.operation.finished) self.handler_done.?(&self.operation, .{ .err = err });
        }

        pub fn finishOk(self: *Self, value: spec.Response) void {
            if (!self.operation.finished) self.handler_done.?(&self.operation, .{ .ok = value });
        }

        pub fn requestDone(self: *Self, outcome: Request.Outcome(spec.Response, spec.Declared)) void {
            if (self.completed) return;
            self.completed = true;
            sendOutcome(self, outcome);
            maybeDestroy(self);
        }

        pub fn sendOutcome(self: *Self, outcome: Request.Outcome(spec.Response, spec.Declared)) void {
            if (!isActive(self)) return;
            switch (outcome) {
                .ok => |value| self.sendResponse(value),
                .declared => |failure| sendDeclared(self, failure),
                .failed => |request_id| self.responder.internalError(request_id),
            }
        }

        /// Reply to `method` with `value`; `{}` for a method without a result.
        pub fn sendOk(self: *Self, comptime method: Method, value: anytype) void {
            var reply: @field(spec.Dispatcher, rpcName(method) ++ "_reply") = .{ .responder = self.responder };
            if (@TypeOf(value) == void) reply.ok() else reply.ok(value);
        }

        fn sendDeclared(self: *Self, failure: spec.Declared) void {
            switch (self.method) {
                inline else => |method| {
                    const exception = translate(@field(spec.Rpc, rpcName(method) ++ "_exception"), failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: @field(spec.Dispatcher, rpcName(method) ++ "_reply") = .{ .responder = self.responder };
                    reply.declared(exception);
                },
            }
        }

        fn rpcName(comptime method: Method) []const u8 {
            return @field(rpc_names, @tagName(method));
        }

        /// Fail a call whose request could not start. Once its handler runs,
        /// the request must finish instead: that stops its deadline timer, and
        /// the authentication still to retire keeps the state alive.
        pub fn immediateFail(self: *Self, err: anyerror) void {
            if (@hasField(Self, "handler_done")) if (self.handler_done) |done| {
                if (!self.operation.finished) done(&self.operation, err);
                return;
            };
            self.auth_pending = false;
            if (!self.completed) {
                self.completed = true;
                if (isActive(self)) self.responder.fail(err);
            }
            maybeDestroy(self);
        }

        /// Keep the state alive while a callback uses it, whatever it finishes
        /// or starts. Pair with `defer release`; holds nest, as work that fails
        /// to start may call back at once.
        pub fn hold(self: *Self) void {
            self.holds += 1;
        }

        /// `self` may be gone when this returns.
        pub fn release(self: *Self) void {
            self.holds -= 1;
            maybeDestroy(self);
        }

        /// Free the state once the request is done and nothing is pending.
        /// `self` may be gone when this returns.
        pub fn maybeDestroy(self: *Self) void {
            if (!self.completed) return;
            if (@hasField(Self, "holds") and self.holds != 0) return;
            inline for (pending_flags) |flag| {
                if (@hasField(Self, flag) and @field(self, flag)) return;
            }
            const call = self.responder.call;
            self.arena_state.deinit();
            self.service.allocator.destroy(self);
            call.release();
        }
    };
}

/// The method's exception for `failure`, or null if it does not declare it.
fn translate(comptime Exc: type, failure: anytype) ?Exc {
    return switch (failure) {
        inline else => |value, tag| if (@hasField(Exc, @tagName(tag))) @unionInit(Exc, @tagName(tag), value) else null,
    };
}

test "finishing the storage job frees the call state exactly once" {
    const testing = std.testing;
    const Fake = struct {
        const Response = union(enum) { value: u8 };
        const Declared = union(enum) { unavailable: u8 };
        const Reply = struct {
            responder: Responder,
            fn ok(_: *Reply, _: u8) void {}
            fn declared(_: *Reply, _: Rpc.run_exception) void {}
        };
        const Rpc = struct {
            const run_exception = union(enum) { unavailable: u8 };
        };
        const Dispatcher = struct {
            const run_reply = Reply;
        };
        const Call = struct {
            generation: u32 = 1,
            cancel: struct { canceled: bool = false } = .{},
            done: bool = false,
            retained: usize = 0,
            fn retain(self: *@This()) void {
                self.retained += 1;
            }
            fn release(self: *@This()) void {
                self.retained -= 1;
            }
        };
        const Responder = struct {
            call: *Call,
            generation: u32 = 1,
            fn internalError(_: Responder, _: []const u8) void {}
            fn fail(_: Responder, _: anyerror) void {}
        };
        const Service = struct { allocator: Allocator, tracker: *testing.FailingAllocator, freed_early: bool = false };
        const State = struct {
            const Support = Lifecycle(State, .{ .Response = Response, .Declared = Declared, .Rpc = Rpc, .Dispatcher = Dispatcher }, .{ .run = "run" });
            const Operation = Request.Operation(*State, Response, Declared);

            service: *Service,
            responder: Responder,
            method: enum { run },
            arena_state: std.heap.ArenaAllocator,
            operation: Operation = undefined,
            handler_done: ?Operation.HandlerDone = handlerDone,
            auth_pending: bool = false,
            store_pending: bool = true,
            completed: bool = false,

            pub fn sendResponse(self: *State, value: Response) void {
                Support.sendOk(self, .run, value.value);
            }

            /// What `Request.Operation` does with a handler's result.
            fn handlerDone(operation: *Operation, result: anyerror!Result(Response, ApiError)) void {
                const self: *State = @fieldParentPtr("operation", operation);
                const service = self.service;
                operation.finished = true;
                Support.requestDone(self, if (result) |outcome| .{ .ok = outcome.ok } else |_| .{ .failed = "id" });
                // `finishStore` still uses the state after this returns. (A
                // late read of freed memory goes unnoticed in Debug builds.)
                service.freed_early = service.tracker.deallocations != 0;
            }
        };
    };
    var call: Fake.Call = .{};
    const results = [_]anyerror!Result(Result(Fake.Response, ApiError), ApiError){
        .{ .ok = .{ .ok = .{ .value = 1 } } },
        error.StorageFailed,
    };
    for (results) |result| {
        var tracker: testing.FailingAllocator = .init(testing.allocator, .{});
        var service: Fake.Service = .{ .allocator = tracker.allocator(), .tracker = &tracker };
        const state = try allocate(Fake.State, &service, Fake.Responder{ .call = &call }, .run);
        state.operation.finished = false;
        _ = try Fake.State.Support.arena(state).dupe(u8, "request");
        Fake.State.Support.finishStore(state, result);
        try testing.expect(!service.freed_early);
        try testing.expectEqual(0, call.retained);
        try testing.expectEqual(tracker.allocations, tracker.deallocations);
    }
}
