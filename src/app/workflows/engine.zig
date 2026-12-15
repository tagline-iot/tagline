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
    /// No `choice` rule held and the state has no `default`.
    pub const no_choice = "no-choice";
    /// `untilPath` names a value that is not a timestamp.
    pub const invalid_timestamp = "invalid-timestamp";
};

pub const Outcome = runs.Transition.Outcome;
pub const Failure = runs.Transition.Failure;

/// An outcome, with the failure the state recovered from, if any.
pub const Resolved = struct {
    outcome: Outcome,
    failure: ?Failure = null,
};

const day_ms: i64 = 24 * 60 * 60 * 1000;

pub const Plan = union(enum) {
    /// Invoke `function` with `input` (JSON), then call `afterTask`.
    invoke: struct { function: []const u8, input: []const u8 },
    /// Start a run of each branch with `input` (JSON); when they have
    /// ended, call `afterParallel` or `recover`.
    fork: struct { input: []const u8 },
    outcome: Outcome,
};

/// What the state at `state_index` does with the run's `data`, on its
/// `attempt` (a `wait` with `"end": true` takes two: the wait, then the
/// end).
pub fn plan(arena: Allocator, machine: definition.Machine, state_index: usize, data: Value, attempt: i64, now_ms: i64, limits: Limits) !Plan {
    const state = machine.states[state_index];
    const input = state.input_path.select(data) orelse return fail(arena, codes.invalid_path, "{s} of state \"{s}\" names nothing in the input", .{ state.input_path.text, state.name });
    return switch (state.kind) {
        .task => |task| .{ .invoke = .{ .function = task.function, .input = try std.json.Stringify.valueAlloc(arena, input, .{}) } },
        .pass => |pass| .{ .outcome = try advance(arena, machine, state, pass.result_path, pass.next, data, pass.result orelse input, limits) },
        .succeed => .{ .outcome = try finish(arena, state, input, limits) },
        .fail => |f| .{ .outcome = .{ .failed = .{ .@"error" = f.@"error", .cause = f.cause } } },
        .choice => |choice| .{ .outcome = try choose(arena, machine, state, choice, input) },
        .wait => |wait| .{ .outcome = try waitFor(arena, machine, state, wait, data, input, attempt, now_ms, limits) },
        .parallel => .{ .fork = .{ .input = try std.json.Stringify.valueAlloc(arena, input, .{}) } },
    };
}

fn choose(arena: Allocator, machine: definition.Machine, state: definition.State, choice: definition.Choice, input: Value) !Outcome {
    const target = for (choice.choices) |branch| {
        if (holds(branch.rule, input)) break branch.next;
    } else choice.default orelse return failOutcome(arena, codes.no_choice, "no rule of state \"{s}\" held, and it has no default", .{state.name});
    const output = state.output_path.select(input) orelse return failOutcome(arena, codes.invalid_path, "{s} of state \"{s}\" names nothing", .{ state.output_path.text, state.name });
    return .{ .next = .{ .state = machine.states[target].name, .data = try std.json.Stringify.valueAlloc(arena, output, .{}) } };
}

/// The next step is queued for later. A `wait` that ends the run waits on
/// attempt 1 by coming back to itself, then ends on attempt 2.
fn waitFor(arena: Allocator, machine: definition.Machine, state: definition.State, wait: definition.Wait, data: Value, input: Value, attempt: i64, now_ms: i64, limits: Limits) !Outcome {
    if (wait.next == .end and attempt > 1) return finish(arena, state, input, limits);
    const delay_ms: i64 = switch (wait.delay) {
        .seconds => |seconds| @as(i64, seconds) * 1000,
        .until_path => |path| blk: {
            const at = path.select(input) orelse return failOutcome(arena, codes.invalid_path, "{s} of state \"{s}\" names nothing", .{ path.text, state.name });
            const at_ms = timestampMs(at) orelse return failOutcome(arena, codes.invalid_timestamp, "{s} of state \"{s}\" is not a timestamp (milliseconds since the epoch, or RFC 3339)", .{ path.text, state.name });
            break :blk @max(0, at_ms - now_ms);
        },
    };
    if (delay_ms > 30 * day_ms) return failOutcome(arena, codes.resource_exhausted, "state \"{s}\" would wait more than 30 days", .{state.name});
    return switch (wait.next) {
        .end => .{ .next = .{ .state = state.name, .data = try std.json.Stringify.valueAlloc(arena, data, .{}), .delay_ms = delay_ms, .attempt = 2 } },
        .state => |index| blk: {
            const output = state.output_path.select(input) orelse break :blk failOutcome(arena, codes.invalid_path, "{s} of state \"{s}\" names nothing", .{ state.output_path.text, state.name });
            break :blk .{ .next = .{ .state = machine.states[index].name, .data = try std.json.Stringify.valueAlloc(arena, output, .{}), .delay_ms = delay_ms } };
        },
    };
}

/// The run's output from a state that ends it without a result.
fn finish(arena: Allocator, state: definition.State, input: Value, limits: Limits) !Outcome {
    const output = state.output_path.select(input) orelse return failOutcome(arena, codes.invalid_path, "{s} of state \"{s}\" names nothing", .{ state.output_path.text, state.name });
    const json = try std.json.Stringify.valueAlloc(arena, output, .{});
    if (json.len > limits.max_data_bytes) return failOutcome(arena, codes.resource_exhausted, "the output of state \"{s}\" is larger than {d} KiB", .{ state.name, limits.max_data_bytes / 1024 });
    return .{ .succeeded = .{ .output = json } };
}

/// A task or a `parallel` state failed on `attempt`: the first `retry`
/// rule matching the error runs the state again after its backoff while
/// it has retries left (`maxAttempts` counts retries, as in the Amazon
/// States Language); else the first matching `catch` rule goes on to its
/// state with `{"error", "cause"}` at its `resultPath`; else the run fails.
pub fn recover(arena: Allocator, machine: definition.Machine, state_index: usize, data: Value, attempt: i64, failure: Failure, limits: Limits) !Resolved {
    const state = machine.states[state_index];
    const retry: []const definition.Retry, const catches: []const definition.Catch = switch (state.kind) {
        .task => |task| .{ task.retry, task.catches },
        .parallel => |parallel| .{ parallel.retry, parallel.catches },
        else => .{ &.{}, &.{} },
    };
    for (retry) |rule| {
        if (!matches(rule.errors, failure.@"error")) continue;
        if (attempt - 1 < rule.max_attempts) return .{
            .outcome = .{ .next = .{
                .state = state.name,
                .data = try std.json.Stringify.valueAlloc(arena, data, .{}),
                .delay_ms = backoffMs(rule, attempt),
                .attempt = attempt + 1,
            } },
            .failure = failure,
        };
        // The first matching rule decides; its retries are used up.
        break;
    }
    for (catches) |rule| {
        if (!matches(rule.errors, failure.@"error")) continue;
        var error_object: std.json.ObjectMap = .empty;
        try error_object.put(arena, "error", .{ .string = failure.@"error" });
        try error_object.put(arena, "cause", if (failure.cause) |cause| .{ .string = cause } else .null);
        const combined = switch (rule.result_path) {
            .discard => data,
            .path => |path| setPath(arena, data, path.segments, .{ .object = error_object }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidResultPath => return .{ .outcome = try failOutcome(arena, codes.invalid_result_path, "{s} of a catch rule of state \"{s}\" cannot be set in the input", .{ path.text, state.name }) },
            },
        };
        const json = try std.json.Stringify.valueAlloc(arena, combined, .{});
        if (json.len > limits.max_data_bytes) return .{ .outcome = try failOutcome(arena, codes.resource_exhausted, "the input caught by state \"{s}\" is larger than {d} KiB", .{ state.name, limits.max_data_bytes / 1024 }) };
        return .{ .outcome = .{ .next = .{ .state = machine.states[rule.next].name, .data = json } }, .failure = failure };
    }
    return .{ .outcome = .{ .failed = failure } };
}

fn matches(errors: []const []const u8, code: []const u8) bool {
    for (errors) |candidate| {
        if (std.mem.eql(u8, candidate, "*") or std.mem.eql(u8, candidate, code)) return true;
    }
    return false;
}

/// `backoffMs` before the first retry, multiplied by `backoffRate` for each
/// one after, at most a day.
pub fn backoffMs(rule: definition.Retry, attempt: i64) i64 {
    const retries_before: f64 = @floatFromInt(@max(0, attempt - 1));
    const delay = @as(f64, @floatFromInt(rule.backoff_ms)) * std.math.pow(f64, rule.backoff_rate, retries_before);
    return @intFromFloat(@min(delay, @as(f64, @floatFromInt(day_ms))));
}

/// Whether a choice rule holds for `input`. A path that names nothing
/// counts as null for `isNull`, and makes every other comparison false.
pub fn holds(rule: definition.Rule, input: Value) bool {
    return switch (rule) {
        .all => |rules| for (rules) |inner| {
            if (!holds(inner, input)) break false;
        } else true,
        .any => |rules| for (rules) |inner| {
            if (holds(inner, input)) break true;
        } else false,
        .not => |inner| !holds(inner.*, input),
        .compare => |compare| blk: {
            const found = compare.path.select(input);
            if (compare.operator == .isNull) {
                const is_null = found == null or found.? == .null;
                break :blk is_null == compare.value.bool;
            }
            const actual = found orelse break :blk false;
            break :blk switch (compare.operator) {
                .eq => jsonEqual(actual, compare.value),
                .ne => !jsonEqual(actual, compare.value),
                .lt => (order(actual, compare.value) orelse break :blk false) == .lt,
                .le => (order(actual, compare.value) orelse break :blk false) != .gt,
                .gt => (order(actual, compare.value) orelse break :blk false) == .gt,
                .ge => (order(actual, compare.value) orelse break :blk false) != .lt,
                .in => for (compare.value.array.items) |candidate| {
                    if (jsonEqual(actual, candidate)) break true;
                } else false,
                .isNull => unreachable,
            };
        },
    };
}

fn number(v: Value) ?f64 {
    return switch (v) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

/// Numbers with numbers, strings with strings (by bytes); else null.
fn order(a: Value, b: Value) ?std.math.Order {
    if (number(a)) |x| {
        const y = number(b) orelse return null;
        return std.math.order(x, y);
    }
    if (a == .string and b == .string) return std.mem.order(u8, a.string, b.string);
    return null;
}

pub fn jsonEqual(a: Value, b: Value) bool {
    if (number(a)) |x| return if (number(b)) |y| x == y else false;
    return switch (a) {
        .null => b == .null,
        .bool => |x| b == .bool and b.bool == x,
        .string => |x| b == .string and std.mem.eql(u8, x, b.string),
        .array => |x| b == .array and x.items.len == b.array.items.len and for (x.items, b.array.items) |left, right| {
            if (!jsonEqual(left, right)) break false;
        } else true,
        .object => |x| b == .object and x.count() == b.object.count() and for (x.keys(), x.values()) |key, left| {
            const right = b.object.get(key) orelse break false;
            if (!jsonEqual(left, right)) break false;
        } else true,
        else => false,
    };
}

/// Milliseconds since the epoch, from a number of milliseconds or an
/// RFC 3339 string (`2026-12-15T09:30:00Z`, `...00.250+02:00`).
pub fn timestampMs(v: Value) ?i64 {
    return switch (v) {
        .integer => |n| n,
        .float => |f| if (std.math.isFinite(f) and @abs(f) < 1e15) @as(i64, @intFromFloat(f)) else null,
        .string => |text| parseRfc3339(text),
        else => null,
    };
}

fn parseRfc3339(text: []const u8) ?i64 {
    if (text.len < 20 or text[4] != '-' or text[7] != '-' or (text[10] != 'T' and text[10] != 't' and text[10] != ' ') or text[13] != ':' or text[16] != ':') return null;
    const year = digits(text[0..4]) orelse return null;
    const month = digits(text[5..7]) orelse return null;
    const day = digits(text[8..10]) orelse return null;
    const hour = digits(text[11..13]) orelse return null;
    const minute = digits(text[14..16]) orelse return null;
    const second = digits(text[17..19]) orelse return null;
    if (month < 1 or month > 12 or day < 1 or day > daysInMonth(year, month) or hour > 23 or minute > 59 or second > 60) return null;
    var i: usize = 19;
    var millis: i64 = 0;
    if (text[i] == '.') {
        i += 1;
        const start = i;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {
            if (i - start < 3) millis = millis * 10 + (text[i] - '0');
        }
        if (i == start) return null;
        var scale = i - start;
        while (scale < 3) : (scale += 1) millis *= 10;
    }
    if (i >= text.len) return null;
    var offset_minutes: i64 = 0;
    switch (text[i]) {
        'Z', 'z' => i += 1,
        '+', '-' => {
            if (text.len != i + 6 or text[i + 3] != ':') return null;
            const hours = digits(text[i + 1 .. i + 3]) orelse return null;
            const minutes = digits(text[i + 4 .. i + 6]) orelse return null;
            if (hours > 23 or minutes > 59) return null;
            offset_minutes = hours * 60 + minutes;
            if (text[i] == '-') offset_minutes = -offset_minutes;
            i += 6;
        },
        else => return null,
    }
    if (i != text.len) return null;
    const days = daysFromCivil(year, month, day);
    return ((days * 24 + hour) * 60 + minute - offset_minutes) * 60_000 + @min(second, 59) * 1000 + millis;
}

fn digits(text: []const u8) ?i64 {
    var n: i64 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = n * 10 + (c - '0');
    }
    return n;
}

fn daysInMonth(year: i64, month: i64) i64 {
    return switch (month) {
        2 => if (@mod(year, 4) == 0 and (@mod(year, 100) != 0 or @mod(year, 400) == 0)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

/// Days since 1970-01-01 (Howard Hinnant's algorithm).
fn daysFromCivil(year_in: i64, month: i64, day: i64) i64 {
    const year = if (month <= 2) year_in - 1 else year_in;
    const era = @divFloor(year, 400);
    const yoe = year - era * 400;
    const mp = @mod(month + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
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

/// After every branch of a `parallel` state succeeded: their outputs
/// (JSON), in branch order, are its result.
pub fn afterParallel(arena: Allocator, machine: definition.Machine, state_index: usize, data: Value, outputs: []const []const u8, limits: Limits) !Outcome {
    const state = machine.states[state_index];
    const parallel = state.kind.parallel;
    var result: std.json.Array = .init(arena);
    for (outputs) |json| try result.append(std.json.parseFromSliceLeaky(Value, arena, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failOutcome(arena, "internal", "a branch of state \"{s}\" left an output that is not JSON", .{state.name}),
    });
    return advance(arena, machine, state, parallel.result_path, parallel.next, data, .{ .array = result }, limits);
}

/// The states a run executes: the definition's, or for a branch's run
/// those of its branch, found by its path (`price:0/inner:1`).
pub fn machineAt(root: definition.Machine, branch_path: []const u8) ?definition.Machine {
    var machine = root;
    if (branch_path.len == 0) return machine;
    var parts = std.mem.splitScalar(u8, branch_path, '/');
    while (parts.next()) |part| {
        const colon = std.mem.findScalar(u8, part, ':') orelse return null;
        const index = machine.index(part[0..colon]) orelse return null;
        const branch = std.fmt.parseInt(usize, part[colon + 1 ..], 10) catch return null;
        const parallel = switch (machine.states[index].kind) {
            .parallel => |parallel| parallel,
            else => return null,
        };
        if (branch >= parallel.branches.len) return null;
        machine = parallel.branches[branch];
    }
    return machine;
}

/// The path of a branch of the `parallel` state `state` in the machine at
/// `parent_path`.
pub fn branchPath(arena: Allocator, parent_path: []const u8, state: []const u8, branch: usize) ![]const u8 {
    if (parent_path.len == 0) return std.fmt.allocPrint(arena, "{s}:{d}", .{ state, branch });
    return std.fmt.allocPrint(arena, "{s}/{s}:{d}", .{ parent_path, state, branch });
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

    const first = try plan(a, m, 0, data, 1, 0, .{});
    try testing.expectEqualStrings("price", first.invoke.function);
    try testing.expectEqualStrings("{\"items\":[1,2]}", first.invoke.input);
    const priced = try afterTask(a, m, 0, data, "{\"sum\":3}", .{});
    try testing.expectEqualStrings("keep", priced.next.state);
    try testing.expectEqualStrings("{\"items\":[1,2],\"total\":{\"sum\":3}}", priced.next.data);
    // The input was not changed in place.
    try testing.expect(data.object.get("order").?.object.get("total") == null);

    const kept = try afterTask(a, m, 1, try jsonValue(a, priced.next.data), "\"ignored\"", .{});
    try testing.expectEqualStrings(priced.next.data, kept.next.data);

    const stamped = (try plan(a, m, 2, try jsonValue(a, kept.next.data), 1, 0, .{})).outcome;
    try testing.expectEqualStrings("{\"items\":[1,2],\"total\":{\"sum\":3},\"meta\":{\"stamp\":{\"by\":\"flow\"}}}", stamped.next.data);

    const last = (try plan(a, m, 3, try jsonValue(a, stamped.next.data), 1, 0, .{})).outcome;
    try testing.expectEqualStrings("7", last.succeeded.output);
}

test "succeed, fail, bad paths and limits" {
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

    const missing = (try plan(a, m, 0, data, 1, 0, .{})).outcome.failed;
    try testing.expectEqualStrings(codes.invalid_path, missing.@"error");
    try testing.expectEqualStrings("$.missing of state \"a\" names nothing in the input", missing.cause.?);
    try testing.expectEqualStrings(codes.invalid_result_path, (try plan(a, m, 1, data, 1, 0, .{})).outcome.failed.@"error");
    try testing.expectEqualStrings("\"q\"", (try plan(a, m, 2, data, 1, 0, .{})).outcome.succeeded.output);
    const failed = (try plan(a, m, 3, data, 1, 0, .{})).outcome.failed;
    try testing.expectEqualStrings("rejected", failed.@"error");
    try testing.expectEqualStrings("no", failed.cause.?);
    const waited = (try plan(a, m, 4, data, 1, 0, .{})).outcome.next;
    try testing.expectEqualStrings("c", waited.state);
    try testing.expectEqual(@as(i64, 1000), waited.delay_ms);
    try testing.expectEqualStrings("d", (try plan(a, m, 6, data, 1, 0, .{})).outcome.next.state);

    const big = try jsonValue(a, "{\"big\":\"0123456789\"}");
    try testing.expectEqualStrings(codes.resource_exhausted, (try plan(a, m, 5, big, 1, 0, .{ .max_data_bytes = 8 })).outcome.failed.@"error");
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

test "choice: every comparison, and, or, not, default and no-choice" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var flow = try parseDefinition(
        \\{"start": "c", "states": {
        \\  "c": {"type": "choice", "outputPath": "$.order", "choices": [
        \\    {"path": "$.order.total", "gt": 1000, "next": "big"},
        \\    {"and": [{"path": "$.order.country", "in": ["LT", "LV"]}, {"not": {"path": "$.order.coupon", "isNull": true}}], "next": "baltic"},
        \\    {"or": [{"path": "$.order.status", "eq": "rush"}, {"path": "$.order.tags[0]", "eq": {"k": [1, 2.0]}}], "next": "rush"}],
        \\    "default": "plain"},
        \\  "strict": {"type": "choice", "choices": [{"path": "$.n", "ge": 10, "next": "plain"}]},
        \\  "big": {"type": "succeed"}, "baltic": {"type": "succeed"}, "rush": {"type": "succeed"},
        \\  "plain": {"type": "choice", "choices": [{"path": "$", "eq": 0, "next": "strict"}], "default": "big"}}}
    );
    defer flow.deinit();
    const m = flow.root;
    const Case = struct { input: []const u8, next: []const u8 };
    for ([_]Case{
        .{ .input = "{\"order\":{\"total\":1500}}", .next = "big" },
        .{ .input = "{\"order\":{\"total\":1000}}", .next = "plain" },
        .{ .input = "{\"order\":{\"total\":\"1500\"}}", .next = "plain" },
        .{ .input = "{\"order\":{\"country\":\"LT\",\"coupon\":\"X\"}}", .next = "baltic" },
        .{ .input = "{\"order\":{\"country\":\"LT\",\"coupon\":null}}", .next = "plain" },
        .{ .input = "{\"order\":{\"country\":\"LT\"}}", .next = "plain" },
        .{ .input = "{\"order\":{\"country\":\"EE\",\"coupon\":\"X\"}}", .next = "plain" },
        .{ .input = "{\"order\":{\"status\":\"rush\"}}", .next = "rush" },
        .{ .input = "{\"order\":{\"tags\":[{\"k\":[1.0,2]}]}}", .next = "rush" },
        .{ .input = "{\"order\":{\"tags\":[{\"k\":[1,2],\"x\":1}]}}", .next = "plain" },
    }) |case| {
        const outcome = (try plan(a, m, 0, try jsonValue(a, case.input), 1, 0, .{})).outcome;
        testing.expectEqualStrings(case.next, outcome.next.state) catch |err| {
            std.debug.print("{s}\n", .{case.input});
            return err;
        };
        // outputPath selects what the next state gets.
        try testing.expectEqualStrings(try std.json.Stringify.valueAlloc(a, (try jsonValue(a, case.input)).object.get("order").?, .{}), outcome.next.data);
    }
    // Strings order by bytes; numbers with numbers only.
    const n = struct {
        fn rule(arena: Allocator, json: []const u8) !definition.Rule {
            var diagnostic: definition.Diagnostic = .{};
            const text = try std.fmt.allocPrint(arena, "{{\"start\": \"c\", \"states\": {{\"c\": {{\"type\": \"choice\", \"choices\": [{s}], \"default\": \"e\"}}, \"e\": {{\"type\": \"succeed\"}}}}}}", .{json});
            const parsed = try definition.parse(arena, text, .{}, &diagnostic);
            return parsed.root.states[0].kind.choice.choices[0].rule;
        }
    };
    const data = try jsonValue(a, "{\"s\":\"b\",\"n\":5,\"f\":5.5,\"z\":null}");
    const Check = struct { rule: []const u8, holds: bool };
    for ([_]Check{
        .{ .rule = "{\"path\": \"$.s\", \"lt\": \"c\", \"next\": \"e\"}", .holds = true },
        .{ .rule = "{\"path\": \"$.s\", \"ge\": \"b\", \"next\": \"e\"}", .holds = true },
        .{ .rule = "{\"path\": \"$.s\", \"gt\": 1, \"next\": \"e\"}", .holds = false },
        .{ .rule = "{\"path\": \"$.n\", \"le\": 5, \"next\": \"e\"}", .holds = true },
        .{ .rule = "{\"path\": \"$.n\", \"lt\": 5.5, \"next\": \"e\"}", .holds = true },
        .{ .rule = "{\"path\": \"$.f\", \"eq\": 5.5, \"next\": \"e\"}", .holds = true },
        .{ .rule = "{\"path\": \"$.n\", \"ne\": 5, \"next\": \"e\"}", .holds = false },
        .{ .rule = "{\"path\": \"$.missing\", \"ne\": 5, \"next\": \"e\"}", .holds = false },
        .{ .rule = "{\"path\": \"$.missing\", \"isNull\": true, \"next\": \"e\"}", .holds = true },
        .{ .rule = "{\"path\": \"$.z\", \"isNull\": true, \"next\": \"e\"}", .holds = true },
        .{ .rule = "{\"path\": \"$.n\", \"isNull\": false, \"next\": \"e\"}", .holds = true },
        .{ .rule = "{\"path\": \"$.n\", \"in\": [], \"next\": \"e\"}", .holds = false },
    }) |check| {
        testing.expectEqual(check.holds, holds(try n.rule(a, check.rule), data)) catch |err| {
            std.debug.print("{s}\n", .{check.rule});
            return err;
        };
    }

    const none = (try plan(a, m, 1, try jsonValue(a, "{\"n\":3}"), 1, 0, .{})).outcome.failed;
    try testing.expectEqualStrings(codes.no_choice, none.@"error");
    try testing.expectEqualStrings("no rule of state \"strict\" held, and it has no default", none.cause.?);
}

test "wait: seconds, untilPath, the bound, and a wait that ends the run" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var flow = try parseDefinition(
        \\{"start": "s", "states": {
        \\  "s": {"type": "wait", "seconds": 90, "next": "u"},
        \\  "u": {"type": "wait", "untilPath": "$.at", "outputPath": "$.keep", "next": "e"},
        \\  "e": {"type": "wait", "seconds": 5, "inputPath": "$.keep", "end": true}}}
    );
    defer flow.deinit();
    const m = flow.root;
    const now: i64 = 1_797_000_000_000;
    const s = (try plan(a, m, 0, try jsonValue(a, "{}"), 1, now, .{})).outcome.next;
    try testing.expectEqual(@as(i64, 90_000), s.delay_ms);
    try testing.expectEqualStrings("u", s.state);

    const Case = struct { at: []const u8, delay: ?i64, code: ?[]const u8 = null };
    for ([_]Case{
        .{ .at = "1797000060000", .delay = 60_000 },
        .{ .at = "1796000000000", .delay = 0 },
        // 2026-12-11T14:40:00Z is 1797000000000.
        .{ .at = "\"2026-12-11T14:41:00Z\"", .delay = 60_000 },
        .{ .at = "\"2026-12-11T16:41:00.5+02:00\"", .delay = 60_500 },
        .{ .at = "\"2026-12-11T09:41:00-05:00\"", .delay = 60_000 },
        .{ .at = "\"2027-02-01T00:00:00Z\"", .delay = null, .code = codes.resource_exhausted },
        .{ .at = "\"2026-02-30T00:00:00Z\"", .delay = null, .code = codes.invalid_timestamp },
        .{ .at = "\"tomorrow\"", .delay = null, .code = codes.invalid_timestamp },
        .{ .at = "true", .delay = null, .code = codes.invalid_timestamp },
    }) |case| {
        const input = try std.fmt.allocPrint(a, "{{\"at\":{s},\"keep\":{{\"k\":1}}}}", .{case.at});
        const outcome = (try plan(a, m, 1, try jsonValue(a, input), 1, now, .{})).outcome;
        if (case.delay) |delay| {
            testing.expectEqual(delay, outcome.next.delay_ms) catch |err| {
                std.debug.print("{s}\n", .{case.at});
                return err;
            };
            try testing.expectEqualStrings("{\"k\":1}", outcome.next.data);
        } else {
            testing.expectEqualStrings(case.code.?, outcome.failed.@"error") catch |err| {
                std.debug.print("{s}\n", .{case.at});
                return err;
            };
        }
    }
    try testing.expectEqualStrings(codes.invalid_path, (try plan(a, m, 1, try jsonValue(a, "{}"), 1, now, .{})).outcome.failed.@"error");

    // Ending: first the wait, back to itself, then the end.
    const data = try jsonValue(a, "{\"keep\":{\"k\":1}}");
    const first = (try plan(a, m, 2, data, 1, now, .{})).outcome.next;
    try testing.expectEqualStrings("e", first.state);
    try testing.expectEqual(@as(i64, 2), first.attempt);
    try testing.expectEqual(@as(i64, 5000), first.delay_ms);
    try testing.expectEqualStrings("{\"keep\":{\"k\":1}}", first.data);
    try testing.expectEqualStrings("{\"k\":1}", (try plan(a, m, 2, data, 2, now, .{})).outcome.succeeded.output);
}

test "recover: retry with backoff while retries last, then catch, else fail" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var flow = try parseDefinition(
        \\{"start": "t", "states": {
        \\  "t": {"type": "task", "function": "f", "next": "ok",
        \\        "retry": [{"errors": ["timeout"], "maxAttempts": 2, "backoffMs": 100, "backoffRate": 3},
        \\                  {"errors": ["*"], "maxAttempts": 1, "backoffMs": 7}],
        \\        "catch": [{"errors": ["out-of-stock"], "next": "fix", "resultPath": "$.problem"},
        \\                  {"errors": ["timeout"], "next": "fix", "resultPath": null}]},
        \\  "bare": {"type": "task", "function": "f", "end": true},
        \\  "ok": {"type": "succeed"}, "fix": {"type": "pass", "next": "bare"}}}
    );
    defer flow.deinit();
    const m = flow.root;
    const data = try jsonValue(a, "{\"order\":1}");
    const timeout: Failure = .{ .@"error" = "timeout", .cause = "slow" };

    var resolved = try recover(a, m, 0, data, 1, timeout, .{});
    try testing.expectEqualStrings("t", resolved.outcome.next.state);
    try testing.expectEqual(@as(i64, 2), resolved.outcome.next.attempt);
    try testing.expectEqual(@as(i64, 100), resolved.outcome.next.delay_ms);
    try testing.expectEqualStrings("timeout", resolved.failure.?.@"error");
    resolved = try recover(a, m, 0, data, 2, timeout, .{});
    try testing.expectEqual(@as(i64, 300), resolved.outcome.next.delay_ms);
    // Two retries used: the first matching rule decides, so on to catch.
    resolved = try recover(a, m, 0, data, 3, timeout, .{});
    try testing.expectEqualStrings("fix", resolved.outcome.next.state);
    try testing.expectEqualStrings("{\"order\":1}", resolved.outcome.next.data);
    try testing.expectEqual(@as(i64, 1), resolved.outcome.next.attempt);

    // Any other error: one retry by the "*" rule, then the catch with the
    // error at its resultPath.
    const stock: Failure = .{ .@"error" = "out-of-stock", .cause = null };
    try testing.expectEqual(@as(i64, 7), (try recover(a, m, 0, data, 1, stock, .{})).outcome.next.delay_ms);
    resolved = try recover(a, m, 0, data, 2, stock, .{});
    try testing.expectEqualStrings("{\"order\":1,\"problem\":{\"error\":\"out-of-stock\",\"cause\":null}}", resolved.outcome.next.data);
    // No rule matches: the run fails with the error.
    const other: Failure = .{ .@"error" = "exception", .cause = "Error: x" };
    resolved = try recover(a, m, 0, data, 2, other, .{});
    try testing.expectEqualStrings("exception", resolved.outcome.failed.@"error");
    try testing.expectEqualStrings("exception", (try recover(a, m, 1, data, 1, other, .{})).outcome.failed.@"error");
    // Backoff is capped at a day.
    try testing.expectEqual(day_ms, backoffMs(.{ .errors = &.{}, .max_attempts = 100, .backoff_ms = 86_400_000, .backoff_rate = 10 }, 50));
}

test "parallel: fork input, the join's result in branch order, branch paths" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var flow = try parseDefinition(
        \\{"start": "p", "states": {
        \\  "p": {"type": "parallel", "inputPath": "$.order", "resultPath": "$.parts", "next": "done", "branches": [
        \\    {"start": "x", "states": {"x": {"type": "succeed"}}},
        \\    {"start": "q", "states": {"q": {"type": "parallel", "end": true, "branches": [
        \\      {"start": "y", "states": {"y": {"type": "succeed"}}}]}}}]},
        \\  "done": {"type": "succeed"}}}
    );
    defer flow.deinit();
    const m = flow.root;
    const data = try jsonValue(a, "{\"order\":{\"id\":7}}");
    try testing.expectEqualStrings("{\"id\":7}", (try plan(a, m, 0, data, 1, 0, .{})).fork.input);
    const joined = try afterParallel(a, m, 0, data, &.{ "\"tax\"", "{\"stock\":3}" }, .{});
    try testing.expectEqualStrings("{\"order\":{\"id\":7},\"parts\":[\"tax\",{\"stock\":3}]}", joined.next.data);
    try testing.expectEqualStrings("internal", (try afterParallel(a, m, 0, data, &.{"{"}, .{})).failed.@"error");

    const top = try branchPath(a, "", "p", 1);
    try testing.expectEqualStrings("p:1", top);
    const inner = try branchPath(a, top, "q", 0);
    try testing.expectEqualStrings("p:1/q:0", inner);
    try testing.expectEqualStrings("y", machineAt(m, inner).?.states[0].name);
    try testing.expectEqualStrings("x", machineAt(m, "p:0").?.states[0].name);
    try testing.expectEqualStrings("p", machineAt(m, "").?.states[0].name);
    for ([_][]const u8{ "p:2", "done:0", "nope:0", "p", "p:x", "p:1/q:1" }) |bad| try testing.expect(machineAt(m, bad) == null);
}
