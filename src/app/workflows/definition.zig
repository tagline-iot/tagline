//! Workflow definitions (ADR-0016 Definitions): parse and validate the JSON
//! language, a subset of the Amazon States Language with our own names.
//!
//!     {"start": "a", "states": {"a": {"type": "task", "function": "f", "end": true}}}
//!
//! `parse` either returns a typed `Definition`, with every `next` resolved
//! to a state index, or fails with `error.InvalidDefinition` and a message
//! in the `Diagnostic` naming the state at fault. Whether each task's
//! function is deployed is the caller's check: `Definition.tasks` lists
//! them with their states.

const std = @import("std");
const functions = @import("functions");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const Limits = struct {
    max_definition_bytes: usize = 256 * 1024,
    /// States in the whole definition, branches included.
    max_states: usize = 100,
    max_branches: usize = 10,
    /// The top level is depth 1; each `parallel` adds one.
    max_depth: usize = 3,
    max_name_bytes: usize = 64,
    max_path_bytes: usize = 256,
    max_path_segments: usize = 32,
    max_retry_rules: usize = 16,
    max_catch_rules: usize = 16,
    max_errors_per_rule: usize = 32,
    max_error_bytes: usize = 128,
    max_attempts: u32 = 100,
    max_backoff_ms: u32 = 24 * 60 * 60 * 1000,
    max_backoff_rate: f64 = 10,
    max_choices: usize = 64,
    /// Nesting of `and`, `or` and `not` in one choice rule.
    max_rule_depth: usize = 8,
    max_in_values: usize = 100,
    max_wait_seconds: u32 = 30 * 24 * 60 * 60,
    max_comment_bytes: usize = 1024,
};

/// Where `parse` explains a refusal.
pub const Diagnostic = struct {
    buffer: [512]u8 = undefined,
    len: usize = 0,

    pub fn message(self: *const Diagnostic) []const u8 {
        return self.buffer[0..self.len];
    }

    pub fn set(self: *Diagnostic, comptime format: []const u8, args: anytype) void {
        const text = std.fmt.bufPrint(&self.buffer, format, args) catch blk: {
            const ellipsis = "...";
            @memcpy(self.buffer[self.buffer.len - ellipsis.len ..], ellipsis);
            break :blk self.buffer[0..];
        };
        self.len = text.len;
    }
};

pub const Error = error{ InvalidDefinition, OutOfMemory };

/// `$`, then `.key` and `[index]` segments: `$.order.items[0]`.
pub const Path = struct {
    text: []const u8,
    segments: []const Segment,

    pub const Segment = union(enum) {
        key: []const u8,
        index: u32,
    };

    pub const root: Path = .{ .text = "$", .segments = &.{} };

    /// The value at the path, or null when a key or index is missing or
    /// the value there has the wrong type to go further.
    pub fn select(self: Path, value: Value) ?Value {
        var current = value;
        for (self.segments) |segment| switch (segment) {
            .key => |key| current = switch (current) {
                .object => |object| object.get(key) orelse return null,
                else => return null,
            },
            .index => |index| current = switch (current) {
                .array => |array| if (index < array.items.len) array.items[index] else return null,
                else => return null,
            },
        };
        return current;
    }
};

pub const ResultPath = union(enum) {
    /// `"resultPath": null`: the result is discarded and the input passes on.
    discard,
    path: Path,
};

/// Where a state goes next: a state index in its machine, or the end.
pub const Next = union(enum) {
    state: usize,
    end,
};

pub const Retry = struct {
    /// Error codes, or `"*"` for any.
    errors: []const []const u8,
    max_attempts: u32,
    /// The first delay; each later one is multiplied by `backoff_rate`.
    backoff_ms: u32,
    backoff_rate: f64,
};

pub const Catch = struct {
    errors: []const []const u8,
    next: usize,
    result_path: ResultPath,
};

pub const Task = struct {
    function: []const u8,
    next: Next,
    result_path: ResultPath,
    retry: []const Retry,
    catches: []const Catch,
};

pub const Operator = enum { eq, ne, lt, le, gt, ge, isNull, in };

pub const Rule = union(enum) {
    compare: Compare,
    all: []const Rule,
    any: []const Rule,
    not: *const Rule,

    pub const Compare = struct {
        path: Path,
        operator: Operator,
        value: Value,
    };
};

pub const Choice = struct {
    choices: []const Branch,
    default: ?usize,

    pub const Branch = struct {
        rule: Rule,
        next: usize,
    };
};

pub const Wait = struct {
    delay: union(enum) {
        seconds: u32,
        /// A path to a timestamp: milliseconds since the epoch, or an
        /// RFC 3339 string.
        until_path: Path,
    },
    next: Next,
};

pub const Parallel = struct {
    branches: []const Machine,
    next: Next,
    result_path: ResultPath,
    retry: []const Retry,
    catches: []const Catch,
};

pub const Pass = struct {
    /// A fixed result; null passes the input through.
    result: ?Value,
    result_path: ResultPath,
    next: Next,
};

pub const Fail = struct {
    @"error": []const u8,
    cause: ?[]const u8,
};

pub const State = struct {
    name: []const u8,
    input_path: Path,
    output_path: Path,
    kind: Kind,

    pub const Kind = union(enum) {
        task: Task,
        choice: Choice,
        wait: Wait,
        parallel: Parallel,
        pass: Pass,
        succeed,
        fail: Fail,
    };
};

pub const Machine = struct {
    start: usize,
    states: []const State,

    pub fn index(self: Machine, name: []const u8) ?usize {
        for (self.states, 0..) |state, i| {
            if (std.mem.eql(u8, state.name, name)) return i;
        }
        return null;
    }
};

/// A task state and the function it invokes, for the caller's check.
pub const TaskRef = struct {
    /// `state "validate"`, or in a branch `"price" branch 1, state "tax"`.
    location: []const u8,
    function: []const u8,
};

pub const Definition = struct {
    arena: std.heap.ArenaAllocator,
    root: Machine,
    tasks: []const TaskRef,
    /// The definition as compact JSON, for storage.
    canonical: []const u8,

    pub fn deinit(self: *Definition) void {
        self.arena.deinit();
    }
};

pub fn parse(allocator: Allocator, json: []const u8, limits: Limits, diagnostic: *Diagnostic) Error!Definition {
    if (json.len > limits.max_definition_bytes) {
        diagnostic.set("the definition is larger than {d} KiB", .{limits.max_definition_bytes / 1024});
        return error.InvalidDefinition;
    }
    var definition: Definition = .{ .arena = .init(allocator), .root = undefined, .tasks = &.{}, .canonical = "" };
    errdefer definition.arena.deinit();
    const arena = definition.arena.allocator();

    const value = std.json.parseFromSliceLeaky(Value, arena, json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            diagnostic.set("the definition is not valid JSON", .{});
            return error.InvalidDefinition;
        },
    };
    var parser: Parser = .{ .arena = arena, .limits = limits, .diagnostic = diagnostic };
    definition.root = try parser.machine(value, "", 1);
    definition.tasks = try parser.tasks.toOwnedSlice(arena);
    definition.canonical = try std.json.Stringify.valueAlloc(arena, value, .{});
    return definition;
}

const Parser = struct {
    arena: Allocator,
    limits: Limits,
    diagnostic: *Diagnostic,
    state_count: usize = 0,
    tasks: std.ArrayList(TaskRef) = .empty,

    /// Context for messages about one state: `state "a"`, or inside a
    /// branch `"p" branch 1, state "a"`.
    const Where = struct {
        prefix: []const u8,
        name: []const u8,

        pub fn format(self: Where, writer: *std.Io.Writer) std.Io.Writer.Error!void {
            try writer.print("{s}state \"{s}\"", .{ self.prefix, self.name });
        }
    };

    fn fail(self: *Parser, comptime format: []const u8, args: anytype) error{InvalidDefinition} {
        self.diagnostic.set(format, args);
        return error.InvalidDefinition;
    }

    /// `prefix` is "" at the top level, or `"p" branch 1, ` in a branch.
    fn machine(self: *Parser, value: Value, prefix: []const u8, depth: usize) Error!Machine {
        const where = if (prefix.len == 0) "the definition" else prefix[0 .. prefix.len - 2];
        const object = switch (value) {
            .object => |object| object,
            else => return self.fail("{s} must be an object with \"start\" and \"states\"", .{where}),
        };
        try self.onlyKeys(object, &.{ "start", "states", "comment" }, where);
        try self.comment(object, where);
        const start_name = switch (object.get("start") orelse return self.fail("{s} has no \"start\"", .{where})) {
            .string => |text| text,
            else => return self.fail("{s}: \"start\" must be a state name", .{where}),
        };
        const states_object = switch (object.get("states") orelse return self.fail("{s} has no \"states\"", .{where})) {
            .object => |states| states,
            else => return self.fail("{s}: \"states\" must be an object of states by name", .{where}),
        };
        if (states_object.count() == 0) return self.fail("{s} has no states", .{where});
        self.state_count += states_object.count();
        if (self.state_count > self.limits.max_states) return self.fail("the definition has more than {d} states", .{self.limits.max_states});

        const names = states_object.keys();
        for (names) |name| {
            if (!self.validStateName(name)) return self.fail("{s}state name \"{s}\" must be 1-{d} letters, digits, '-' or '_'", .{ prefix, name, self.limits.max_name_bytes });
        }
        const start = indexOf(names, start_name) orelse return self.fail("{s}: \"start\" names no state: \"{s}\"", .{ where, start_name });

        const states = try self.arena.alloc(State, names.len);
        for (names, states_object.values(), states) |name, state_value, *out| {
            out.* = try self.state(.{ .prefix = prefix, .name = name }, names, state_value, depth);
        }
        const result: Machine = .{ .start = start, .states = states };
        try self.checkGraph(result, prefix);
        return result;
    }

    fn state(self: *Parser, where: Where, names: []const []const u8, value: Value, depth: usize) Error!State {
        const object = switch (value) {
            .object => |object| object,
            else => return self.fail("{f} must be an object", .{where}),
        };
        const type_name = switch (object.get("type") orelse return self.fail("{f} has no \"type\"", .{where})) {
            .string => |text| text,
            else => return self.fail("{f}: \"type\" must be a string", .{where}),
        };
        const kind_tag = std.meta.stringToEnum(std.meta.Tag(State.Kind), type_name) orelse
            return self.fail("{f}: unknown type \"{s}\"; the types are task, choice, wait, parallel, pass, succeed and fail", .{ where, type_name });
        const common = [_][]const u8{ "type", "comment", "inputPath", "outputPath" };
        const allowed: []const []const u8 = switch (kind_tag) {
            .task => &(common ++ [_][]const u8{ "function", "next", "end", "resultPath", "retry", "catch" }),
            .choice => &(common ++ [_][]const u8{ "choices", "default" }),
            .wait => &(common ++ [_][]const u8{ "seconds", "untilPath", "next", "end" }),
            .parallel => &(common ++ [_][]const u8{ "branches", "next", "end", "resultPath", "retry", "catch" }),
            .pass => &(common ++ [_][]const u8{ "result", "next", "end", "resultPath" }),
            .succeed => &common,
            .fail => &[_][]const u8{ "type", "comment", "error", "cause" },
        };
        try self.onlyKeysAt(object, allowed, where);
        try self.comment(object, where);

        const kind: State.Kind = switch (kind_tag) {
            .task => .{ .task = .{
                .function = blk: {
                    const function = try self.string(object, "function", where) orelse return self.fail("{f} has no \"function\"", .{where});
                    if (!functions.manifest.validName(function)) return self.fail("{f}: \"function\" must be a function name, not \"{s}\"", .{ where, function });
                    try self.tasks.append(self.arena, .{ .location = try std.fmt.allocPrint(self.arena, "{f}", .{where}), .function = function });
                    break :blk function;
                },
                .next = try self.next(object, where, names),
                .result_path = try self.resultPath(object, where),
                .retry = try self.retries(object, where),
                .catches = try self.catches(object, where, names),
            } },
            .choice => .{ .choice = try self.choice(object, where, names) },
            .wait => .{ .wait = .{
                .delay = blk: {
                    const seconds = object.get("seconds");
                    const until = object.get("untilPath");
                    if ((seconds == null) == (until == null)) return self.fail("{f} needs exactly one of \"seconds\" and \"untilPath\"", .{where});
                    if (seconds) |given| {
                        const n = integer(given) orelse return self.fail("{f}: \"seconds\" must be a whole number", .{where});
                        if (n < 0 or n > self.limits.max_wait_seconds) return self.fail("{f}: \"seconds\" must be 0 to {d} (30 days)", .{ where, self.limits.max_wait_seconds });
                        break :blk .{ .seconds = @intCast(n) };
                    }
                    break :blk .{ .until_path = try self.path(until.?, where, "untilPath") };
                },
                .next = try self.next(object, where, names),
            } },
            .parallel => .{ .parallel = .{
                .branches = try self.branches(object, where, depth),
                .next = try self.next(object, where, names),
                .result_path = try self.resultPath(object, where),
                .retry = try self.retries(object, where),
                .catches = try self.catches(object, where, names),
            } },
            .pass => .{ .pass = .{
                .result = object.get("result"),
                .result_path = try self.resultPath(object, where),
                .next = try self.next(object, where, names),
            } },
            .succeed => .succeed,
            .fail => .{ .fail = .{
                .@"error" = blk: {
                    const code = try self.string(object, "error", where) orelse return self.fail("{f} has no \"error\"", .{where});
                    if (code.len == 0 or code.len > self.limits.max_error_bytes) return self.fail("{f}: \"error\" must be 1-{d} bytes", .{ where, self.limits.max_error_bytes });
                    break :blk code;
                },
                .cause = blk: {
                    const cause = try self.string(object, "cause", where) orelse break :blk null;
                    if (cause.len > self.limits.max_comment_bytes) return self.fail("{f}: \"cause\" is longer than {d} bytes", .{ where, self.limits.max_comment_bytes });
                    break :blk cause;
                },
            } },
        };
        return .{
            .name = where.name,
            .input_path = if (object.get("inputPath")) |given| try self.path(given, where, "inputPath") else Path.root,
            .output_path = if (object.get("outputPath")) |given| try self.path(given, where, "outputPath") else Path.root,
            .kind = kind,
        };
    }

    fn next(self: *Parser, object: std.json.ObjectMap, where: Where, names: []const []const u8) Error!Next {
        const given = object.get("next");
        const end = object.get("end");
        if (end) |value| switch (value) {
            .bool => |flag| if (!flag) return self.fail("{f}: \"end\" can only be true; to go on, use \"next\"", .{where}),
            else => return self.fail("{f}: \"end\" must be true", .{where}),
        };
        if ((given == null) == (end == null)) return self.fail("{f} needs exactly one of \"next\" and \"end\": true", .{where});
        if (end != null) return .end;
        return .{ .state = try self.target(given.?, where, "next", names) };
    }

    fn target(self: *Parser, value: Value, where: Where, field: []const u8, names: []const []const u8) Error!usize {
        const name = switch (value) {
            .string => |text| text,
            else => return self.fail("{f}: \"{s}\" must be a state name", .{ where, field }),
        };
        return indexOf(names, name) orelse self.fail("{f}: \"{s}\" names no state: \"{s}\"", .{ where, field, name });
    }

    fn resultPath(self: *Parser, object: std.json.ObjectMap, where: Where) Error!ResultPath {
        const value = object.get("resultPath") orelse return .{ .path = Path.root };
        if (value == .null) return .discard;
        return .{ .path = try self.path(value, where, "resultPath") };
    }

    fn path(self: *Parser, value: Value, where: Where, field: []const u8) Error!Path {
        const text = switch (value) {
            .string => |text| text,
            else => return self.fail("{f}: \"{s}\" must be a path such as \"$.a.b[0]\"", .{ where, field }),
        };
        return parsePath(self.arena, text, self.limits) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidPath => self.fail("{f}: \"{s}\" is not a valid path: \"{s}\"; use \"$\", \".key\" and \"[index]\"", .{ where, field, text }),
        };
    }

    fn retries(self: *Parser, object: std.json.ObjectMap, where: Where) Error![]const Retry {
        const items = try self.list(object, "retry", where, self.limits.max_retry_rules) orelse return &.{};
        const rules = try self.arena.alloc(Retry, items.len);
        for (items, rules, 1..) |item, *out, number| {
            const rule_object = switch (item) {
                .object => |rule_object| rule_object,
                else => return self.fail("{f}: retry rule {d} must be an object", .{ where, number }),
            };
            const unknown = firstUnknown(rule_object, &.{ "errors", "maxAttempts", "backoffMs", "backoffRate" });
            if (unknown) |key| return self.fail("{f}: retry rule {d} has an unknown field \"{s}\"", .{ where, number, key });
            out.* = .{
                .errors = try self.errorList(rule_object, where, "retry", number),
                .max_attempts = blk: {
                    const value = rule_object.get("maxAttempts") orelse break :blk 3;
                    const n = integer(value) orelse return self.fail("{f}: retry rule {d}: \"maxAttempts\" must be a whole number", .{ where, number });
                    if (n < 1 or n > self.limits.max_attempts) return self.fail("{f}: retry rule {d}: \"maxAttempts\" must be 1 to {d}", .{ where, number, self.limits.max_attempts });
                    break :blk @intCast(n);
                },
                .backoff_ms = blk: {
                    const value = rule_object.get("backoffMs") orelse break :blk 1000;
                    const n = integer(value) orelse return self.fail("{f}: retry rule {d}: \"backoffMs\" must be a whole number", .{ where, number });
                    if (n < 0 or n > self.limits.max_backoff_ms) return self.fail("{f}: retry rule {d}: \"backoffMs\" must be 0 to {d}", .{ where, number, self.limits.max_backoff_ms });
                    break :blk @intCast(n);
                },
                .backoff_rate = blk: {
                    const value = rule_object.get("backoffRate") orelse break :blk 2;
                    const rate: f64 = switch (value) {
                        .integer => |n| @floatFromInt(n),
                        .float => |f| f,
                        else => return self.fail("{f}: retry rule {d}: \"backoffRate\" must be a number", .{ where, number }),
                    };
                    if (!(rate >= 1 and rate <= self.limits.max_backoff_rate)) return self.fail("{f}: retry rule {d}: \"backoffRate\" must be 1 to {d}", .{ where, number, self.limits.max_backoff_rate });
                    break :blk rate;
                },
            };
        }
        return rules;
    }

    fn catches(self: *Parser, object: std.json.ObjectMap, where: Where, names: []const []const u8) Error![]const Catch {
        const items = try self.list(object, "catch", where, self.limits.max_catch_rules) orelse return &.{};
        const rules = try self.arena.alloc(Catch, items.len);
        for (items, rules, 1..) |item, *out, number| {
            const rule_object = switch (item) {
                .object => |rule_object| rule_object,
                else => return self.fail("{f}: catch rule {d} must be an object", .{ where, number }),
            };
            const unknown = firstUnknown(rule_object, &.{ "errors", "next", "resultPath" });
            if (unknown) |key| return self.fail("{f}: catch rule {d} has an unknown field \"{s}\"", .{ where, number, key });
            out.* = .{
                .errors = try self.errorList(rule_object, where, "catch", number),
                .next = try self.target(rule_object.get("next") orelse return self.fail("{f}: catch rule {d} has no \"next\"", .{ where, number }), where, "next", names),
                .result_path = try self.resultPath(rule_object, where),
            };
        }
        return rules;
    }

    fn errorList(self: *Parser, object: std.json.ObjectMap, where: Where, kind: []const u8, number: usize) Error![]const []const u8 {
        const items = switch (object.get("errors") orelse return self.fail("{f}: {s} rule {d} has no \"errors\"", .{ where, kind, number })) {
            .array => |array| array.items,
            else => return self.fail("{f}: {s} rule {d}: \"errors\" must be a list of error codes", .{ where, kind, number }),
        };
        if (items.len == 0 or items.len > self.limits.max_errors_per_rule) return self.fail("{f}: {s} rule {d}: \"errors\" must list 1 to {d} codes", .{ where, kind, number, self.limits.max_errors_per_rule });
        const codes = try self.arena.alloc([]const u8, items.len);
        for (items, codes) |item, *code| code.* = switch (item) {
            .string => |text| if (text.len == 0 or text.len > self.limits.max_error_bytes)
                return self.fail("{f}: {s} rule {d}: an error code must be 1-{d} bytes", .{ where, kind, number, self.limits.max_error_bytes })
            else
                text,
            else => return self.fail("{f}: {s} rule {d}: \"errors\" must be a list of error codes", .{ where, kind, number }),
        };
        return codes;
    }

    fn choice(self: *Parser, object: std.json.ObjectMap, where: Where, names: []const []const u8) Error!Choice {
        const items = try self.list(object, "choices", where, self.limits.max_choices) orelse return self.fail("{f} has no \"choices\"", .{where});
        if (items.len == 0) return self.fail("{f}: \"choices\" is empty", .{where});
        const branches_out = try self.arena.alloc(Choice.Branch, items.len);
        for (items, branches_out, 1..) |item, *branch, number| {
            const branch_object = switch (item) {
                .object => |branch_object| branch_object,
                else => return self.fail("{f}: choice {d} must be an object", .{ where, number }),
            };
            const next_value = branch_object.get("next") orelse return self.fail("{f}: choice {d} has no \"next\"", .{ where, number });
            branch.* = .{
                .rule = try self.rule(branch_object, where, number, 1, true),
                .next = try self.target(next_value, where, "next", names),
            };
        }
        return .{
            .choices = branches_out,
            .default = if (object.get("default")) |value| try self.target(value, where, "default", names) else null,
        };
    }

    /// A comparison `{path, <operator>: value}`, or `{and: [...]}`,
    /// `{or: [...]}`, `{not: {...}}`. The top rule of a choice also has
    /// `next`.
    fn rule(self: *Parser, object: std.json.ObjectMap, where: Where, number: usize, depth: usize, top: bool) Error!Rule {
        if (depth > self.limits.max_rule_depth) return self.fail("{f}: choice {d} nests \"and\", \"or\" and \"not\" deeper than {d}", .{ where, number, self.limits.max_rule_depth });
        var operator: ?[]const u8 = null;
        var has_path = false;
        for (object.keys()) |key| {
            if (std.mem.eql(u8, key, "path")) {
                has_path = true;
            } else if (top and std.mem.eql(u8, key, "next")) {
                continue;
            } else if (std.mem.eql(u8, key, "and") or std.mem.eql(u8, key, "or") or std.mem.eql(u8, key, "not") or std.meta.stringToEnum(Operator, key) != null) {
                if (operator) |first| return self.fail("{f}: choice {d} has both \"{s}\" and \"{s}\"; combine them with \"and\" or \"or\"", .{ where, number, first, key });
                operator = key;
            } else {
                return self.fail("{f}: choice {d} has an unknown field \"{s}\"", .{ where, number, key });
            }
        }
        const name = operator orelse return self.fail("{f}: choice {d} has no comparison: use eq, ne, lt, le, gt, ge, isNull, in, and, or or not", .{ where, number });
        const value = object.get(name).?;
        if (std.mem.eql(u8, name, "and") or std.mem.eql(u8, name, "or")) {
            if (has_path) return self.fail("{f}: choice {d}: \"{s}\" takes no \"path\"", .{ where, number, name });
            const items = switch (value) {
                .array => |array| array.items,
                else => return self.fail("{f}: choice {d}: \"{s}\" must be a list of rules", .{ where, number, name }),
            };
            if (items.len == 0 or items.len > self.limits.max_choices) return self.fail("{f}: choice {d}: \"{s}\" must list 1 to {d} rules", .{ where, number, name, self.limits.max_choices });
            const rules = try self.arena.alloc(Rule, items.len);
            for (items, rules) |item, *out| out.* = try self.rule(try self.ruleObject(item, where, number), where, number, depth + 1, false);
            return if (name[0] == 'a') .{ .all = rules } else .{ .any = rules };
        }
        if (std.mem.eql(u8, name, "not")) {
            if (has_path) return self.fail("{f}: choice {d}: \"not\" takes no \"path\"", .{ where, number });
            const inner = try self.arena.create(Rule);
            inner.* = try self.rule(try self.ruleObject(value, where, number), where, number, depth + 1, false);
            return .{ .not = inner };
        }
        const op = std.meta.stringToEnum(Operator, name).?;
        if (!has_path) return self.fail("{f}: choice {d}: \"{s}\" needs a \"path\"", .{ where, number, name });
        switch (op) {
            .eq, .ne => {},
            .lt, .le, .gt, .ge => switch (value) {
                .integer, .float, .string => {},
                else => return self.fail("{f}: choice {d}: \"{s}\" compares with a number or a string", .{ where, number, name }),
            },
            .isNull => if (value != .bool) return self.fail("{f}: choice {d}: \"isNull\" must be true or false", .{ where, number }),
            .in => switch (value) {
                .array => |array| if (array.items.len > self.limits.max_in_values) return self.fail("{f}: choice {d}: \"in\" lists more than {d} values", .{ where, number, self.limits.max_in_values }),
                else => return self.fail("{f}: choice {d}: \"in\" must be a list of values", .{ where, number }),
            },
        }
        return .{ .compare = .{ .path = try self.path(object.get("path").?, where, "path"), .operator = op, .value = value } };
    }

    fn ruleObject(self: *Parser, value: Value, where: Where, number: usize) Error!std.json.ObjectMap {
        return switch (value) {
            .object => |object| object,
            else => self.fail("{f}: choice {d}: a rule must be an object", .{ where, number }),
        };
    }

    fn branches(self: *Parser, object: std.json.ObjectMap, where: Where, depth: usize) Error![]const Machine {
        const items = try self.list(object, "branches", where, self.limits.max_branches) orelse return self.fail("{f} has no \"branches\"", .{where});
        if (items.len == 0) return self.fail("{f}: \"branches\" is empty", .{where});
        if (depth + 1 > self.limits.max_depth) return self.fail("{f}: parallel states nest deeper than {d} levels", .{ where, self.limits.max_depth });
        const machines = try self.arena.alloc(Machine, items.len);
        for (items, machines, 1..) |item, *out, number| {
            const prefix = try std.fmt.allocPrint(self.arena, "{s}\"{s}\" branch {d}, ", .{ where.prefix, where.name, number });
            out.* = try self.machine(item, prefix, depth + 1);
        }
        return machines;
    }

    /// Every state is reachable from `start`, and from every state an end
    /// can be reached: a `succeed` or `fail`, or `"end": true`.
    fn checkGraph(self: *Parser, m: Machine, prefix: []const u8) Error!void {
        const count = m.states.len;
        const reached = try self.arena.alloc(bool, count);
        @memset(reached, false);
        var stack: std.ArrayList(usize) = .empty;
        try stack.append(self.arena, m.start);
        reached[m.start] = true;
        var successors: std.ArrayList(usize) = .empty;
        while (stack.pop()) |current| {
            successors.clearRetainingCapacity();
            try collectSuccessors(self.arena, m.states[current], &successors);
            for (successors.items) |successor| {
                if (reached[successor]) continue;
                reached[successor] = true;
                try stack.append(self.arena, successor);
            }
        }
        for (m.states, reached) |s, ok| {
            if (!ok) return self.fail("{f} is unreachable from \"start\"", .{Where{ .prefix = prefix, .name = s.name }});
        }

        const ends = try self.arena.alloc(bool, count);
        for (m.states, ends) |s, *ends_here| ends_here.* = isEnd(s);
        var changed = true;
        while (changed) {
            changed = false;
            for (m.states, ends) |s, *ends_here| {
                if (ends_here.*) continue;
                successors.clearRetainingCapacity();
                try collectSuccessors(self.arena, s, &successors);
                for (successors.items) |successor| {
                    if (ends[successor]) {
                        ends_here.* = true;
                        changed = true;
                        break;
                    }
                }
            }
        }
        for (m.states, ends) |s, ok| {
            if (!ok) return self.fail("{f} never reaches an end: every path from it loops; add a succeed or fail state, or \"end\": true", .{Where{ .prefix = prefix, .name = s.name }});
        }
    }

    fn list(self: *Parser, object: std.json.ObjectMap, field: []const u8, where: Where, max: usize) Error!?[]const Value {
        const value = object.get(field) orelse return null;
        const items = switch (value) {
            .array => |array| array.items,
            else => return self.fail("{f}: \"{s}\" must be a list", .{ where, field }),
        };
        if (items.len > max) return self.fail("{f}: \"{s}\" has more than {d} entries", .{ where, field, max });
        return items;
    }

    fn string(self: *Parser, object: std.json.ObjectMap, field: []const u8, where: Where) Error!?[]const u8 {
        const value = object.get(field) orelse return null;
        return switch (value) {
            .string => |text| text,
            else => self.fail("{f}: \"{s}\" must be a string", .{ where, field }),
        };
    }

    fn comment(self: *Parser, object: std.json.ObjectMap, where: anytype) Error!void {
        const value = object.get("comment") orelse return;
        switch (value) {
            .string => |text| if (text.len > self.limits.max_comment_bytes) return self.fail("{f}: \"comment\" is longer than {d} bytes", .{ asWhere(where), self.limits.max_comment_bytes }),
            else => return self.fail("{f}: \"comment\" must be a string", .{asWhere(where)}),
        }
    }

    fn onlyKeys(self: *Parser, object: std.json.ObjectMap, allowed: []const []const u8, where: []const u8) Error!void {
        if (firstUnknown(object, allowed)) |key| return self.fail("{s} has an unknown field \"{s}\"", .{ where, key });
    }

    fn onlyKeysAt(self: *Parser, object: std.json.ObjectMap, allowed: []const []const u8, where: Where) Error!void {
        if (firstUnknown(object, allowed)) |key| return self.fail("{f} has an unknown field \"{s}\" for its type", .{ where, key });
    }

    fn validStateName(self: *Parser, name: []const u8) bool {
        if (name.len == 0 or name.len > self.limits.max_name_bytes) return false;
        for (name) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
        }
        return true;
    }
};

/// Formats a machine-level `where` (a plain string) and a state's alike.
fn asWhere(where: anytype) AnyWhere {
    return if (@TypeOf(where) == Parser.Where) .{ .state = where } else .{ .text = where };
}

const AnyWhere = union(enum) {
    state: Parser.Where,
    text: []const u8,

    pub fn format(self: AnyWhere, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .state => |where| try where.format(writer),
            .text => |text| try writer.writeAll(text),
        }
    }
};

fn isEnd(s: State) bool {
    return switch (s.kind) {
        .succeed, .fail => true,
        .task => |t| t.next == .end,
        .wait => |w| w.next == .end,
        .parallel => |p| p.next == .end,
        .pass => |p| p.next == .end,
        .choice => false,
    };
}

fn collectSuccessors(allocator: Allocator, s: State, out: *std.ArrayList(usize)) !void {
    switch (s.kind) {
        .task => |t| {
            if (t.next == .state) try out.append(allocator, t.next.state);
            for (t.catches) |c| try out.append(allocator, c.next);
        },
        .parallel => |p| {
            if (p.next == .state) try out.append(allocator, p.next.state);
            for (p.catches) |c| try out.append(allocator, c.next);
        },
        .wait => |w| if (w.next == .state) try out.append(allocator, w.next.state),
        .pass => |p| if (p.next == .state) try out.append(allocator, p.next.state),
        .choice => |c| {
            for (c.choices) |branch| try out.append(allocator, branch.next);
            if (c.default) |default| try out.append(allocator, default);
        },
        .succeed, .fail => {},
    }
}

fn indexOf(names: []const []const u8, name: []const u8) ?usize {
    for (names, 0..) |candidate, i| {
        if (std.mem.eql(u8, candidate, name)) return i;
    }
    return null;
}

fn firstUnknown(object: std.json.ObjectMap, allowed: []const []const u8) ?[]const u8 {
    outer: for (object.keys()) |key| {
        for (allowed) |name| {
            if (std.mem.eql(u8, key, name)) continue :outer;
        }
        return key;
    }
    return null;
}

fn integer(value: Value) ?i64 {
    return switch (value) {
        .integer => |n| n,
        .float => |f| if (f == @trunc(f) and @abs(f) < 1e15) @as(i64, @intFromFloat(f)) else null,
        else => null,
    };
}

pub fn parsePath(allocator: Allocator, text: []const u8, limits: Limits) error{ InvalidPath, OutOfMemory }!Path {
    if (text.len == 0 or text.len > limits.max_path_bytes or text[0] != '$') return error.InvalidPath;
    var segments: std.ArrayList(Path.Segment) = .empty;
    errdefer segments.deinit(allocator);
    var i: usize = 1;
    while (i < text.len) {
        if (segments.items.len == limits.max_path_segments) return error.InvalidPath;
        switch (text[i]) {
            '.' => {
                const start = i + 1;
                i = start;
                while (i < text.len and keyByte(text[i])) i += 1;
                if (i == start) return error.InvalidPath;
                try segments.append(allocator, .{ .key = text[start..i] });
            },
            '[' => {
                const start = i + 1;
                i = start;
                while (i < text.len and std.ascii.isDigit(text[i])) i += 1;
                if (i == start or i >= text.len or text[i] != ']') return error.InvalidPath;
                const index = std.fmt.parseInt(u32, text[start..i], 10) catch return error.InvalidPath;
                i += 1;
                try segments.append(allocator, .{ .index = index });
            },
            else => return error.InvalidPath,
        }
    }
    return .{ .text = text, .segments = try segments.toOwnedSlice(allocator) };
}

fn keyByte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-' or byte == '$';
}

// --- tests ---

const testing = std.testing;

fn expectRefusal(json: []const u8, expected: []const u8) !void {
    return expectRefusalWith(json, .{}, expected);
}

fn expectRefusalWith(json: []const u8, limits: Limits, expected: []const u8) !void {
    var diagnostic: Diagnostic = .{};
    if (parse(testing.allocator, json, limits, &diagnostic)) |ok| {
        var definition = ok;
        definition.deinit();
        std.debug.print("expected a refusal containing \"{s}\"\n", .{expected});
        return error.TestExpectedError;
    } else |err| {
        try testing.expectEqual(error.InvalidDefinition, err);
        if (std.mem.indexOf(u8, diagnostic.message(), expected) == null) {
            std.debug.print("message \"{s}\" lacks \"{s}\"\n", .{ diagnostic.message(), expected });
            return error.TestUnexpectedResult;
        }
    }
}

const full_example =
    \\{
    \\  "comment": "an order",
    \\  "start": "validate",
    \\  "states": {
    \\    "validate": {"type": "task", "function": "order-validate", "next": "route",
    \\                 "inputPath": "$.order", "resultPath": "$.validation", "outputPath": "$",
    \\                 "retry": [{"errors": ["timeout", "unavailable"], "maxAttempts": 3, "backoffMs": 1000}],
    \\                 "catch": [{"errors": ["invalid-argument"], "next": "rejected", "resultPath": "$.error"}]},
    \\    "route":    {"type": "choice",
    \\                 "choices": [{"path": "$.total", "gt": 1000, "next": "approve"},
    \\                             {"and": [{"path": "$.tags[0]", "in": ["vip", "staff"]},
    \\                                      {"not": {"path": "$.coupon", "isNull": true}}], "next": "shape"}],
    \\                 "default": "price"},
    \\    "approve":  {"type": "wait", "seconds": 3600, "next": "price"},
    \\    "shape":    {"type": "pass", "result": {"discount": 10}, "resultPath": "$.pricing", "next": "until"},
    \\    "until":    {"type": "wait", "untilPath": "$.notBefore", "next": "price"},
    \\    "price":    {"type": "parallel", "resultPath": "$.parts", "next": "done",
    \\                 "branches": [{"start": "tax", "states": {"tax": {"type": "task", "function": "tax", "end": true}}},
    \\                              {"start": "stock", "states": {"stock": {"type": "task", "function": "stock", "resultPath": null, "end": true}}}]},
    \\    "done":     {"type": "succeed", "outputPath": "$.parts"},
    \\    "rejected": {"type": "fail", "error": "rejected", "cause": "validation failed"}
    \\  }
    \\}
;

test "parse: every state type, paths, retry, catch, choice rules and branches" {
    var diagnostic: Diagnostic = .{};
    var definition = parse(testing.allocator, full_example, .{}, &diagnostic) catch |err| {
        std.debug.print("{s}\n", .{diagnostic.message()});
        return err;
    };
    defer definition.deinit();
    const root = definition.root;
    try testing.expectEqual(@as(usize, 8), root.states.len);
    try testing.expectEqualStrings("validate", root.states[root.start].name);

    const validate = root.states[root.index("validate").?];
    try testing.expectEqualStrings("$.order", validate.input_path.text);
    try testing.expectEqualStrings("order", validate.input_path.segments[0].key);
    const task = validate.kind.task;
    try testing.expectEqualStrings("order-validate", task.function);
    try testing.expectEqual(root.index("route").?, task.next.state);
    try testing.expectEqualStrings("validation", task.result_path.path.segments[0].key);
    try testing.expectEqual(@as(u32, 3), task.retry[0].max_attempts);
    try testing.expectEqual(@as(f64, 2), task.retry[0].backoff_rate);
    try testing.expectEqualStrings("unavailable", task.retry[0].errors[1]);
    try testing.expectEqual(root.index("rejected").?, task.catches[0].next);

    const route = root.states[root.index("route").?].kind.choice;
    try testing.expectEqual(Operator.gt, route.choices[0].rule.compare.operator);
    try testing.expectEqual(@as(i64, 1000), route.choices[0].rule.compare.value.integer);
    const all = route.choices[1].rule.all;
    try testing.expectEqual(@as(u32, 0), all[0].compare.path.segments[1].index);
    try testing.expectEqual(Operator.isNull, all[1].not.compare.operator);
    try testing.expectEqual(root.index("price").?, route.default.?);

    try testing.expectEqual(@as(u32, 3600), root.states[root.index("approve").?].kind.wait.delay.seconds);
    try testing.expectEqualStrings("$.notBefore", root.states[root.index("until").?].kind.wait.delay.until_path.text);
    const shape = root.states[root.index("shape").?].kind.pass;
    try testing.expectEqual(@as(i64, 10), shape.result.?.object.get("discount").?.integer);

    const price = root.states[root.index("price").?].kind.parallel;
    try testing.expectEqual(@as(usize, 2), price.branches.len);
    try testing.expectEqual(ResultPath.discard, price.branches[1].states[0].kind.task.result_path);
    try testing.expectEqual(Next.end, price.branches[0].states[0].kind.task.next);
    try testing.expectEqualStrings("$.parts", root.states[root.index("done").?].output_path.text);
    try testing.expectEqualStrings("rejected", root.states[root.index("rejected").?].kind.fail.@"error");

    try testing.expectEqual(@as(usize, 3), definition.tasks.len);
    try testing.expectEqualStrings("state \"validate\"", definition.tasks[0].location);
    try testing.expectEqualStrings("\"price\" branch 1, state \"tax\"", definition.tasks[1].location);
    try testing.expectEqualStrings("stock", definition.tasks[2].function);

    // The canonical form is compact and parses to the same definition.
    try testing.expect(std.mem.indexOf(u8, definition.canonical, "\n") == null);
    var again = try parse(testing.allocator, definition.canonical, .{}, &diagnostic);
    defer again.deinit();
    try testing.expectEqualStrings(definition.canonical, again.canonical);
}

test "paths: parse and select" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try parsePath(a, "$.order.items[1].sku", .{});
    try testing.expectEqual(@as(usize, 4), path.segments.len);
    const value = try std.json.parseFromSliceLeaky(Value, a, "{\"order\":{\"items\":[{\"sku\":\"a\"},{\"sku\":\"b\"}]}}", .{});
    try testing.expectEqualStrings("b", path.select(value).?.string);
    try testing.expect((try parsePath(a, "$.order.items[2]", .{})).select(value) == null);
    try testing.expect((try parsePath(a, "$.order.items.sku", .{})).select(value) == null);
    try testing.expect(Path.root.select(value).? == .object);
    for ([_][]const u8{ "", "order", "$.", "$..a", "$[", "$[x]", "$[1", "$.a b", "$[99999999999]", "$a" }) |bad| {
        try testing.expectError(error.InvalidPath, parsePath(a, bad, .{}));
    }
    try testing.expectError(error.InvalidPath, parsePath(a, "$.a.b.c", .{ .max_path_segments = 2 }));
}

test "refusals name the state at fault" {
    try expectRefusal("[]", "the definition must be an object");
    try expectRefusal("{\"start\": \"a\"", "not valid JSON");
    try expectRefusal("{\"states\": {}}", "has no \"start\"");
    try expectRefusal("{\"start\": \"a\", \"states\": {}}", "has no states");
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"succeed\"}}, \"x\": 1}", "unknown field \"x\"");
    try expectRefusal("{\"start\": \"b\", \"states\": {\"a\": {\"type\": \"succeed\"}}}", "\"start\" names no state: \"b\"");
    try expectRefusal("{\"start\": \"a b\", \"states\": {\"a b\": {\"type\": \"succeed\"}}}", "state name \"a b\"");
    // An unknown next.
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"pass\", \"next\": \"nope\"}}}", "state \"a\": \"next\" names no state: \"nope\"");
    // An unreachable state.
    try expectRefusal(
        "{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"succeed\"}, \"b\": {\"type\": \"succeed\"}}}",
        "state \"b\" is unreachable",
    );
    // No end: a loop with no way out.
    try expectRefusal(
        "{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"pass\", \"next\": \"b\"}, \"b\": {\"type\": \"wait\", \"seconds\": 1, \"next\": \"a\"}}}",
        "state \"a\" never reaches an end",
    );
    // A loop with an exit is fine; a choice without default still needs an end.
    var diagnostic: Diagnostic = .{};
    var looping = try parse(testing.allocator,
        \\{"start": "poll", "states": {
        \\  "poll": {"type": "task", "function": "check", "next": "ready"},
        \\  "ready": {"type": "choice", "choices": [{"path": "$.done", "eq": true, "next": "ok"}], "default": "sleep"},
        \\  "sleep": {"type": "wait", "seconds": 60, "next": "poll"},
        \\  "ok": {"type": "succeed"}}}
    , .{}, &diagnostic);
    looping.deinit();
    try expectRefusal(
        "{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"choice\", \"choices\": [{\"path\": \"$\", \"eq\": 1, \"next\": \"a\"}]}}}",
        "state \"a\" never reaches an end",
    );

    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"loop\"}}}", "state \"a\": unknown type \"loop\"");
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"succeed\", \"next\": \"a\"}}}", "state \"a\" has an unknown field \"next\" for its type");
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"pass\"}}}", "state \"a\" needs exactly one of \"next\" and \"end\"");
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"pass\", \"end\": false}}}", "\"end\" can only be true");
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"task\", \"end\": true}}}", "state \"a\" has no \"function\"");
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"task\", \"function\": \"Bad\", \"end\": true}}}", "\"function\" must be a function name");
    // Bad paths.
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"pass\", \"inputPath\": \"order\", \"end\": true}}}", "state \"a\": \"inputPath\" is not a valid path: \"order\"");
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"pass\", \"outputPath\": null, \"end\": true}}}", "\"outputPath\" must be a path");
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"pass\", \"resultPath\": \"$.x[\", \"end\": true}}}", "\"resultPath\" is not a valid path");
    // Retry and catch.
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"task\", \"function\": \"f\", \"end\": true, \"retry\": [{\"maxAttempts\": 2}]}}}", "retry rule 1 has no \"errors\"");
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"task\", \"function\": \"f\", \"end\": true, \"retry\": [{\"errors\": [\"*\"], \"maxAttempts\": 0}]}}}", "\"maxAttempts\" must be 1 to 100");
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"task\", \"function\": \"f\", \"end\": true, \"retry\": [{\"errors\": [\"*\"], \"backoffRate\": 0.5}]}}}", "\"backoffRate\" must be 1 to 10");
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"task\", \"function\": \"f\", \"end\": true, \"catch\": [{\"errors\": [\"*\"], \"next\": \"z\"}]}}}", "state \"a\": \"next\" names no state: \"z\"");
    // Choice rules.
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"choice\", \"choices\": [{\"path\": \"$\", \"gt\": true, \"next\": \"b\"}]}, \"b\": {\"type\": \"succeed\"}}}", "choice 1: \"gt\" compares with a number or a string");
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"choice\", \"choices\": [{\"path\": \"$\", \"eq\": 1, \"ne\": 2, \"next\": \"b\"}]}, \"b\": {\"type\": \"succeed\"}}}", "has both \"eq\" and \"ne\"");
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"choice\", \"choices\": [{\"eq\": 1, \"next\": \"b\"}]}, \"b\": {\"type\": \"succeed\"}}}", "\"eq\" needs a \"path\"");
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"choice\", \"choices\": [{\"path\": \"$\", \"next\": \"b\"}]}, \"b\": {\"type\": \"succeed\"}}}", "choice 1 has no comparison");
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"choice\", \"choices\": [{\"and\": [{\"path\": \"$\", \"eq\": 1, \"next\": \"b\"}], \"next\": \"b\"}]}, \"b\": {\"type\": \"succeed\"}}}", "unknown field \"next\"");
    // Wait.
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"wait\", \"end\": true}}}", "exactly one of \"seconds\" and \"untilPath\"");
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"wait\", \"seconds\": 2592001, \"end\": true}}}", "\"seconds\" must be 0 to 2592000");
    // Fail.
    try expectRefusal("{\"start\": \"a\", \"states\": {\"a\": {\"type\": \"fail\"}}}", "state \"a\" has no \"error\"");
    // Inside a branch the message names the parallel state and the branch.
    try expectRefusal(
        "{\"start\": \"p\", \"states\": {\"p\": {\"type\": \"parallel\", \"end\": true, \"branches\": [" ++
            "{\"start\": \"x\", \"states\": {\"x\": {\"type\": \"succeed\"}}}," ++
            "{\"start\": \"x\", \"states\": {\"x\": {\"type\": \"pass\", \"next\": \"y\"}}}]}}}",
        "\"p\" branch 2, state \"x\": \"next\" names no state: \"y\"",
    );
}

test "limits: states, branches, depth" {
    // 101 states in a chain.
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "{\"start\": \"s0\", \"states\": {");
    for (0..101) |i| {
        if (i > 0) try text.appendSlice(testing.allocator, ",");
        if (i == 100) {
            try text.print(testing.allocator, "\"s{d}\": {{\"type\": \"succeed\"}}", .{i});
        } else {
            try text.print(testing.allocator, "\"s{d}\": {{\"type\": \"pass\", \"next\": \"s{d}\"}}", .{ i, i + 1 });
        }
    }
    try text.appendSlice(testing.allocator, "}}");
    try expectRefusal(text.items, "more than 100 states");
    try expectRefusalWith(text.items, .{ .max_definition_bytes = 100 }, "larger than");

    // 11 branches.
    var wide: std.ArrayList(u8) = .empty;
    defer wide.deinit(testing.allocator);
    try wide.appendSlice(testing.allocator, "{\"start\": \"p\", \"states\": {\"p\": {\"type\": \"parallel\", \"end\": true, \"branches\": [");
    for (0..11) |i| {
        if (i > 0) try wide.appendSlice(testing.allocator, ",");
        try wide.appendSlice(testing.allocator, "{\"start\": \"x\", \"states\": {\"x\": {\"type\": \"succeed\"}}}");
    }
    try wide.appendSlice(testing.allocator, "]}}}");
    try expectRefusal(wide.items, "state \"p\": \"branches\" has more than 10 entries");

    // Depth 3 is allowed, depth 4 is not.
    const leaf = "{\"start\": \"x\", \"states\": {\"x\": {\"type\": \"succeed\"}}}";
    const depth2 = "{\"start\": \"p\", \"states\": {\"p\": {\"type\": \"parallel\", \"end\": true, \"branches\": [" ++ leaf ++ "]}}}";
    const depth3 = "{\"start\": \"p\", \"states\": {\"p\": {\"type\": \"parallel\", \"end\": true, \"branches\": [" ++ depth2 ++ "]}}}";
    const depth4 = "{\"start\": \"p\", \"states\": {\"p\": {\"type\": \"parallel\", \"end\": true, \"branches\": [" ++ depth3 ++ "]}}}";
    var diagnostic: Diagnostic = .{};
    var ok = try parse(testing.allocator, depth3, .{}, &diagnostic);
    ok.deinit();
    try expectRefusal(depth4, "\"p\" branch 1, \"p\" branch 1, state \"p\": parallel states nest deeper than 3 levels");
}
