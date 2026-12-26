//! Checks that an RPC call state outlives the callback finishing its request,
//! and is then freed once.

const std = @import("std");
const testing = std.testing;
const ApiError = @import("../api_error.zig").ApiError;
const Result = @import("../../../../lib/result.zig").Result;

/// A connection whose peer has gone, so that nothing is sent.
pub const Call = struct {
    generation: u64 = 1,
    cancel: struct { canceled: bool = false } = .{},
    done: bool = true,
    connection_context: ?*anyopaque = null,
    arena: std.mem.Allocator = testing.allocator,

    pub fn replyFor(_: *Call, _: u64, _: []const u8) void {}
    pub fn failFor(_: *Call, _: u64, _: anyerror) void {}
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
    const Operation = @FieldType(State, "operation");
    const Service = @typeInfo(@FieldType(State, "service")).pointer.child;
    const Probe = struct {
        var tracker: testing.FailingAllocator = undefined;
        var freed_early: bool = false;

        /// What `Request.Operation` does with a handler's result.
        fn handlerDone(operation: *Operation, _: anyerror!Result(Response, ApiError)) void {
            const state: *State = @alignCast(@fieldParentPtr("operation", operation));
            operation.finished = true;
            requestDone(state, .{ .failed = "id" });
            // The callback goes on using the state after this returns.
            freed_early = tracker.deallocations != 0;
        }
    };
    Probe.tracker = .init(testing.allocator, .{});
    Probe.freed_early = false;
    var service: Service = undefined;
    service.allocator = Probe.tracker.allocator();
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
    try testing.expect(!Probe.freed_early);
    try testing.expectEqual(Probe.tracker.allocations, Probe.tracker.deallocations);
}
