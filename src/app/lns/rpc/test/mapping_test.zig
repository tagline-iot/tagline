//! Port of `test/lns_rpc/mapping_test.ml`: pure tables from `lns_store`
//! errors to API errors and from API errors to the IDL exceptions of
//! ADR-0006 §10.2. The RequestContext, authorization, scope and config
//! sections land with their modules.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const rpc = @import("../../rpc.zig");
const ApiError = rpc.ApiError;
const Common = rpc.Common;
const store = @import("../../store.zig");
const domain = @import("../../domain.zig");

var failures: usize = 0;

fn check(label: []const u8, passed: bool) void {
    if (!passed) {
        failures += 1;
        std.debug.print("FAIL: {s}\n", .{label});
    }
}

fn finish() !void {
    defer failures = 0;
    if (failures > 0) return error.TestFailures;
}

/// Every IDL exception, as received by a method that declares all of them.
const Wire = union(enum) {
    unauthenticated: Common.Unauthenticated,
    denied: Common.PermissionDenied,
    invalid: Common.InvalidArgument,
    not_found: Common.NotFound,
    conflict: Common.Conflict,
    in_use: Common.ResourceInUse,
    overloaded: Common.Overloaded,
    unavailable: Common.Unavailable,
};

/// A method that declares nothing (OCaml `Api_error.undeclared`).
const Undeclared = union(enum) { none: void };

fn showWire(arena: Allocator, wire: ?Wire) ![]const u8 {
    const w = wire orelse return "INTERNAL_ERROR";
    return switch (w) {
        .unauthenticated => |e| std.fmt.allocPrint(arena, "Unauthenticated {s}", .{e.reason}),
        .denied => |e| std.fmt.allocPrint(arena, "PermissionDenied {s}", .{e.required_scope}),
        .invalid => |e| std.fmt.allocPrint(arena, "InvalidArgument {s} {s}", .{ e.field, e.reason }),
        .not_found => |e| std.fmt.allocPrint(arena, "NotFound {s} {s}", .{ e.resource, e.id }),
        .conflict => |e| if (e.current_revision) |r|
            std.fmt.allocPrint(arena, "Conflict {s} {d}", .{ e.reason, r })
        else
            std.fmt.allocPrint(arena, "Conflict {s} -", .{e.reason}),
        .in_use => |e| blk: {
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(arena, "ResourceInUse ");
            for (e.dependents, 0..) |r, i| {
                if (i > 0) try out.append(arena, ',');
                try out.print(arena, "{s}/{s}", .{ r.resource, r.id });
            }
            break :blk out.items;
        },
        .overloaded => |e| std.fmt.allocPrint(arena, "Overloaded {d}", .{e.retry_after_ms}),
        .unavailable => |e| std.fmt.allocPrint(arena, "Unavailable {s}", .{e.reason}),
    };
}

fn expect(arena: Allocator, label: []const u8, e: ApiError.ApiError, expected: []const u8) !void {
    const actual = try showWire(arena, try ApiError.toDeclared(Wire, arena, e));
    if (!std.mem.eql(u8, actual, expected)) std.debug.print("{s}: expected \"{s}\", got \"{s}\"\n", .{ label, expected, actual });
    check(label, std.mem.eql(u8, actual, expected));
}

const subject: ApiError.Subject = .{ .resource = "device", .id = "0011223344556677", .field = "device.dev_eui" };

fn revision(n: i64) domain.Revision {
    return domain.Revision.ofInt64(n) catch unreachable;
}

test "lns_rpc mapping: store errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { []const u8, store.Error, []const u8 };
    for ([_]Case{
        .{ "Not_found", .not_found, "NotFound device 0011223344556677" },
        .{ "Conflict", .{ .conflict = .{ .current_revision = revision(7) } }, "Conflict revision_mismatch 7" },
        .{ "Resource_in_use", .resource_in_use, "ResourceInUse " },
        .{ "Invalid_transition", .invalid_transition, "Conflict invalid_state -" },
        .{ "Unavailable", .unavailable, "Unavailable storage_unavailable" },
        .{ "Stale_activation", .stale_activation, "INTERNAL_ERROR" },
        .{ "Candidate_limit", .candidate_limit, "INTERNAL_ERROR" },
        .{ "Invalid_frame", .invalid_frame, "INTERNAL_ERROR" },
        .{ "Counter_exhausted", .counter_exhausted, "INTERNAL_ERROR" },
        .{ "Deadline_passed", .deadline_passed, "INTERNAL_ERROR" },
    }) |case| try expect(arena, case[0], ApiError.ofStore(subject, case[1]), case[2]);
    try finish();
}

test "lns_rpc mapping: management errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { []const u8, store.Management.Error, []const u8 };
    for ([_]Case{
        .{ "Not_found", .not_found, "NotFound device 0011223344556677" },
        .{ "Conflict", .{ .conflict = .{ .current_revision = revision(3) } }, "Conflict revision_mismatch 3" },
        .{ "Already_exists", .already_exists, "Conflict already_exists -" },
        .{ "Resource_in_use", .resource_in_use, "ResourceInUse " },
        .{ "Idempotency_key_reused", .idempotency_key_reused, "Conflict idempotency_key_reused -" },
        .{ "Invalid_input", .invalid_input, "InvalidArgument device.dev_eui invalid_input" },
        .{ "Unavailable", .unavailable, "Unavailable storage_unavailable" },
    }) |case| try expect(arena, case[0], ApiError.ofManagement(subject, case[1]), case[2]);
    try finish();
}

fn mapManagement(e: store.Management.Error) ApiError.ApiError {
    return ApiError.ofManagement(subject, e);
}

test "lns_rpc mapping: storage service errors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const E = store.Service.Error(store.Management.Error);
    const Case = struct { []const u8, E, []const u8 };
    for ([_]Case{
        .{ "Overloaded", .overloaded, "Overloaded 500" },
        .{ "Unavailable", .unavailable, "Unavailable storage_unavailable" },
        .{ "Job_error", .{ .job_error = .already_exists }, "Conflict already_exists -" },
    }) |case| try expect(arena, case[0], ApiError.ofService(500, store.Management.Error, mapManagement, case[1]), case[2]);
    try finish();
}

test "lns_rpc mapping: wire exceptions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var refs: std.ArrayList(ApiError.ResourceRef) = .empty;
    for (0..25) |i| try refs.append(arena, .{ .resource = "device", .id = try std.fmt.allocPrint(arena, "d{d:0>2}", .{24 - i}) });
    try refs.append(arena, .{ .resource = "application", .id = "app" });
    try refs.append(arena, .{ .resource = "device", .id = "d00" });
    var first_twenty: std.ArrayList(u8) = .empty;
    try first_twenty.appendSlice(arena, "ResourceInUse application/app");
    for (0..19) |i| try first_twenty.print(arena, ",device/d{d:0>2}", .{i});
    const Case = struct { []const u8, ApiError.ApiError, []const u8 };
    for ([_]Case{
        .{ "missing key", .{ .unauthenticated = .missing }, "Unauthenticated missing" },
        .{ "invalid key", .{ .unauthenticated = .invalid_key }, "Unauthenticated invalid" },
        .{ "scope", .{ .permission_denied = .devices_write }, "PermissionDenied devices:write" },
        .{ "operator", .{ .permission_denied = .operator }, "PermissionDenied operator" },
        .{ "invalid", ApiError.ApiError.invalidArg("page.limit", "out_of_range"), "InvalidArgument page.limit out_of_range" },
        .{ "dependents sorted, unique, at most 20", .{ .resource_in_use = refs.items }, first_twenty.items },
        .{ "retry clamp high", .{ .overloaded = .{ .retry_after_ms = 90_000 } }, "Overloaded 60000" },
        .{ "retry clamp low", .{ .overloaded = .{ .retry_after_ms = -1 } }, "Overloaded 0" },
        .{ "join down", .{ .unavailable = .join_service_unavailable }, "Unavailable join_service_unavailable" },
        .{ "internal", .internal, "INTERNAL_ERROR" },
    }) |case| try expect(arena, case[0], case[1], case[2]);
    check("undeclared exception is internal", try ApiError.toDeclared(Undeclared, arena, .{ .unauthenticated = .missing }) == null);
    try finish();
}

// PORT STATUS
// source: test/lns_rpc/mapping_test.ml
// todos: context_table, trace_metadata, trace_wire, authorize_table,
//        scope_table, config_validation (with request_context/request/server)
// confidence: medium
