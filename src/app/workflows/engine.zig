//! What one workflow transition does (ADR-0016 Execution), without I/O:
//! the data flow through `inputPath`, `resultPath` and `outputPath`, and
//! where each state type sends the run. The tenant runtime invokes the
//! functions and commits the outcome.

const std = @import("std");

const definition = @import("definition.zig");
const runs = @import("../repository/impl/workflow_runs_repository.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Limits = struct {
    max_data_bytes: usize = 256 * 1024,
    max_transitions: i64 = 1000,
    max_duration_ms: i64 = 30 * 24 * 60 * 60 * 1000,
};

/// Error codes a run fails with when the workflow itself is at fault.
pub const codes = struct {
    /// `inputPath`, `outputPath` or `untilPath` names nothing in the data.
    pub const invalid_path = "invalid-path";
    /// `resultPath` goes through a value that is not an object, or past the
    /// end of a list.
    pub const invalid_result_path = "invalid-result-path";
    pub const resource_exhausted = "resource-exhausted";
    pub const function_not_found = "function-not-found";
    pub const invalid_definition = "invalid-definition";
    pub const unsupported_state = "unsupported-state";
};

pub const Outcome = runs.Transition.Outcome;

pub const Plan = union(enum) {
    /// Invoke `function` with `input` (JSON), then call `afterTask`.
    invoke: struct { function: []const u8, input: []const u8 },
    outcome: Outcome,
};

/// What the state at `state_index` does with the run's `data`.
pub fn plan(arena: Allocator, machine: definition.Machine, state_index: usize, data: Value, limits: Limits) !Plan {
    const state = machine.states[state_index];
    const input = state.input_path.select(data) orelse return fail(arena, codes.invalid_path, "{s} of state \"{s}\" names nothing in the input", .{ state.input_path.text, state.name });
    return switch (state.kind) {
        .task => |task| .{ .invoke = .{ .function = task.function, .input = try std.json.Stringify.valueAlloc(arena, input, .{}) } },
        .pass => |pass| .{ .outcome = try advance(arena, machine, state, pass.result_path, pass.next, data, pass.result orelse input, limits) },
        .succeed => .{ .outcome = blk: {
            const output = state.output_path.select(input) orelse break :blk try failOutcome(arena, codes.invalid_path, "{s} of state \"{s}\" names nothing", .{ state.output_path.text, state.name });
            const json = try std.json.Stringify.valueAlloc(arena, output, .{});
            if (json.len > limits.max_data_bytes) break :blk try failOutcome(arena, codes.resource_exhausted, "the output of state \"{s}\" is larger than {d} KiB", .{ state.name, limits.max_data_bytes / 1024 });
            break :blk .{ .succeeded = .{ .output = json } };
        } },
        .fail => |f| .{ .outcome = .{ .failed = .{ .@"error" = f.@"error", .cause = f.cause } } },
        .choice, .wait, .parallel => fail(arena, codes.unsupported_state, "state \"{s}\": {s} states are not supported yet", .{ state.name, @tagName(state.kind) }),
    };
}

/// After a task's function returned `result` (JSON).
pub fn afterTask(arena: Allocator, machine: definition.Machine, state_index: usize, data: Value, result_json: []const u8, limits: Limits) !Outcome {
    const state = machine.states[state_index];
    const task = state.kind.task;
    const result = std.json.parseFromSliceLeaky(Value, arena, result_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failOutcome(arena, "invalid-result", "the function of state \"{s}\" returned invalid JSON", .{state.name}),
    };
    return advance(arena, machine, state, task.result_path, task.next, data, result, limits);
}

/// The error code for a function that failed: its `e.code`, or the kind
/// of failure with dashes (`timeout`, `invalid-input`, ...).
pub fn failureCode(arena: Allocator, error_code: ?[]const u8, kind_name: []const u8) ![]const u8 {
    if (error_code) |code| return code;
    const code = try arena.dupe(u8, kind_name);
    std.mem.replaceScalar(u8, code, '_', '-');
    return code;
}

/// The first line of a failure's message, at most 512 bytes.
pub fn causeOf(message: []const u8) []const u8 {
    const line = message[0 .. std.mem.findScalar(u8, message, '\n') orelse message.len];
    return line[0..@min(line.len, 512)];
}

/// Whether a run may take its next transition; a failure when not.
pub fn checkLimits(arena: Allocator, transition: i64, started_at_ms: i64, now_ms: i64, limits: Limits) !?Outcome {
    if (transition > limits.max_transitions) return try failOutcome(arena, codes.resource_exhausted, "the run took more than {d} transitions", .{limits.max_transitions});
    if (now_ms - started_at_ms > limits.max_duration_ms) return try failOutcome(arena, codes.resource_exhausted, "the run ran longer than {d} days", .{@divTrunc(limits.max_duration_ms, 24 * 60 * 60 * 1000)});
    return null;
}

fn advance(arena: Allocator, machine: definition.Machine, state: definition.State, result_path: definition.ResultPath, next: definition.Next, data: Value, result: Value, limits: Limits) !Outcome {
    const combined = switch (result_path) {
        .discard => data,
        .path => |path| setPath(arena, data, path.segments, result) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidResultPath => return failOutcome(arena, codes.invalid_result_path, "{s} of state \"{s}\" cannot be set in the input", .{ path.text, state.name }),
        },
    };
    const output = state.output_path.select(combined) orelse return failOutcome(arena, codes.invalid_path, "{s} of state \"{s}\" names nothing", .{ state.output_path.text, state.name });
    const json = try std.json.Stringify.valueAlloc(arena, output, .{});
    if (json.len > limits.max_data_bytes) return failOutcome(arena, codes.resource_exhausted, "the output of state \"{s}\" is larger than {d} KiB", .{ state.name, limits.max_data_bytes / 1024 });
    return switch (next) {
        .end => .{ .succeeded = .{ .output = json } },
        .state => |index| .{ .next = .{ .state = machine.states[index].name, .data = json } },
    };
}

/// `root` with the value at `segments` replaced by `value`; objects on the
/// way that are missing are created. The values along the path are copied,
/// the rest shared.
pub fn setPath(arena: Allocator, root: Value, segments: []const definition.Path.Segment, value: Value) error{ OutOfMemory, InvalidResultPath }!Value {
    if (segments.len == 0) return value;
    switch (segments[0]) {
        .key => |key| {
            var object: std.json.ObjectMap = switch (root) {
                .object => |existing| try existing.clone(arena),
                .null => .empty,
                else => return error.InvalidResultPath,
            };
            const child = object.get(key) orelse .null;
            try object.put(arena, key, try setPath(arena, child, segments[1..], value));
            return .{ .object = object };
        },
        .index => |index| {
            const items = switch (root) {
                .array => |array| array.items,
                else => return error.InvalidResultPath,
            };
            if (index >= items.len) return error.InvalidResultPath;
            var copy: std.json.Array = .init(arena);
            try copy.appendSlice(items);
            copy.items[index] = try setPath(arena, items[index], segments[1..], value);
            return .{ .array = copy };
        },
    }
}

fn fail(arena: Allocator, code: []const u8, comptime format: []const u8, args: anytype) !Plan {
    return .{ .outcome = try failOutcome(arena, code, format, args) };
}

fn failOutcome(arena: Allocator, code: []const u8, comptime format: []const u8, args: anytype) !Outcome {
    return .{ .failed = .{ .@"error" = code, .cause = try std.fmt.allocPrint(arena, format, args) } };
}

// --- tests ---

const testing = std.testing;

fn parseDefinition(json: []const u8) !definition.Definition {
    var diagnostic: definition.Diagnostic = .{};
    return definition.parse(testing.allocator, json, .{}, &diagnostic) catch |err| {
        std.debug.print("{s}\n", .{diagnostic.message()});
        return err;
    };
}

fn jsonValue(arena: Allocator, json: []const u8) !Value {
    return std.json.parseFromSliceLeaky(Value, arena, json, .{});
}

test "data flow: inputPath selects, resultPath places, outputPath selects" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var flow = try parseDefinition(
        \\{"start": "price", "states": {
        \\  "price": {"type": "task", "function": "price", "inputPath": "$.order", "resultPath": "$.order.total", "outputPath": "$.order", "next": "keep"},
        \\  "keep": {"type": "task", "function": "audit", "resultPath": null, "next": "stamp"},
        \\  "stamp": {"type": "pass", "result": {"by": "flow"}, "resultPath": "$.meta.stamp", "next": "whole"},
        \\  "whole": {"type": "pass", "result": 7, "end": true}}}
    );
    defer flow.deinit();
    const m = flow.root;
    const data = try jsonValue(a, "{\"order\":{\"items\":[1,2]},\"user\":\"ann\"}");

    const first = try plan(a, m, 0, data, .{});
    try testing.expectEqualStrings("price", first.invoke.function);
    try testing.expectEqualStrings("{\"items\":[1,2]}", first.invoke.input);
    const priced = try afterTask(a, m, 0, data, "{\"sum\":3}", .{});
    try testing.expectEqualStrings("keep", priced.next.state);
    try testing.expectEqualStrings("{\"items\":[1,2],\"total\":{\"sum\":3}}", priced.next.data);
    // The input was not changed in place.
    try testing.expect(data.object.get("order").?.object.get("total") == null);

    const kept = try afterTask(a, m, 1, try jsonValue(a, priced.next.data), "\"ignored\"", .{});
    try testing.expectEqualStrings(priced.next.data, kept.next.data);

    const stamped = (try plan(a, m, 2, try jsonValue(a, kept.next.data), .{})).outcome;
    try testing.expectEqualStrings("{\"items\":[1,2],\"total\":{\"sum\":3},\"meta\":{\"stamp\":{\"by\":\"flow\"}}}", stamped.next.data);

    const last = (try plan(a, m, 3, try jsonValue(a, stamped.next.data), .{})).outcome;
    try testing.expectEqualStrings("7", last.succeeded.output);
}

test "succeed, fail, bad paths, limits and states of later slices" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var flow = try parseDefinition(
        \\{"start": "g", "states": {
        \\  "a": {"type": "pass", "inputPath": "$.missing", "next": "b"},
        \\  "b": {"type": "pass", "result": 1, "resultPath": "$.n.deeper", "next": "c"},
        \\  "c": {"type": "succeed", "inputPath": "$.x", "outputPath": "$[1]"},
        \\  "d": {"type": "fail", "error": "rejected", "cause": "no"},
        \\  "e": {"type": "wait", "seconds": 1, "next": "c"},
        \\  "f": {"type": "pass", "inputPath": "$.big", "end": true},
        \\  "g": {"type": "choice", "choices": [{"path": "$", "eq": 1, "next": "a"}, {"path": "$", "eq": 2, "next": "e"},
        \\                                      {"path": "$", "eq": 3, "next": "f"}, {"path": "$", "eq": 4, "next": "h"}], "default": "d"},
        \\  "h": {"type": "task", "function": "x", "end": true}}}
    );
    defer flow.deinit();
    const m = flow.root;
    const data = try jsonValue(a, "{\"n\":5,\"x\":[\"p\",\"q\"]}");

    const missing = (try plan(a, m, 0, data, .{})).outcome.failed;
    try testing.expectEqualStrings(codes.invalid_path, missing.@"error");
    try testing.expectEqualStrings("$.missing of state \"a\" names nothing in the input", missing.cause.?);
    try testing.expectEqualStrings(codes.invalid_result_path, (try plan(a, m, 1, data, .{})).outcome.failed.@"error");
    try testing.expectEqualStrings("\"q\"", (try plan(a, m, 2, data, .{})).outcome.succeeded.output);
    const failed = (try plan(a, m, 3, data, .{})).outcome.failed;
    try testing.expectEqualStrings("rejected", failed.@"error");
    try testing.expectEqualStrings("no", failed.cause.?);
    try testing.expectEqualStrings(codes.unsupported_state, (try plan(a, m, 4, data, .{})).outcome.failed.@"error");
    try testing.expectEqualStrings(codes.unsupported_state, (try plan(a, m, 6, data, .{})).outcome.failed.@"error");

    const big = try jsonValue(a, "{\"big\":\"0123456789\"}");
    try testing.expectEqualStrings(codes.resource_exhausted, (try plan(a, m, 5, big, .{ .max_data_bytes = 8 })).outcome.failed.@"error");
    try testing.expectEqualStrings("invalid-result", (try afterTask(a, m, 7, big, "{", .{})).failed.@"error");

    try testing.expect(try checkLimits(a, 1000, 0, 0, .{}) == null);
    try testing.expectEqualStrings(codes.resource_exhausted, (try checkLimits(a, 1001, 0, 0, .{})).?.failed.@"error");
    try testing.expectEqualStrings(codes.resource_exhausted, (try checkLimits(a, 1, 0, 31 * 24 * 60 * 60 * 1000, .{})).?.failed.@"error");

    try testing.expectEqualStrings("out-of-stock", try failureCode(a, "out-of-stock", "exception"));
    try testing.expectEqualStrings("invalid-input", try failureCode(a, null, "invalid_input"));
    try testing.expectEqualStrings("Error: boom", causeOf("Error: boom\n    at handler"));
}

test "setPath creates objects, replaces list items, refuses the rest" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const path = try definition.parsePath(a, "$.a[1].b", .{});
    const set = try setPath(a, try jsonValue(a, "{\"a\":[0,{\"c\":1}]}"), path.segments, .{ .integer = 2 });
    try testing.expectEqualStrings("{\"a\":[0,{\"c\":1,\"b\":2}]}", try std.json.Stringify.valueAlloc(a, set, .{}));
    try testing.expectError(error.InvalidResultPath, setPath(a, try jsonValue(a, "{\"a\":[0]}"), path.segments, .null));
    try testing.expectError(error.InvalidResultPath, setPath(a, try jsonValue(a, "[1]"), (try definition.parsePath(a, "$.k", .{})).segments, .null));
    const created = try setPath(a, try jsonValue(a, "{}"), (try definition.parsePath(a, "$.x.y", .{})).segments, .{ .bool = true });
    try testing.expectEqualStrings("{\"x\":{\"y\":true}}", try std.json.Stringify.valueAlloc(a, created, .{}));
}
