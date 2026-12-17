//! JSON lines exchanged between the JVM and the launcher. The discriminator
//! is `type`. Spawn's `argv` excludes argv[0], and `env` is an object
//! mapping environment variable names to strings. Notify uses `ready`,
//! `status` (a string), or `stopping`. Exited uses exactly one of `code` or
//! `signal` (a positive OS signal number). An unassociated error has a null
//! `id`.
//!
//! Port of lib/lns_launcher/protocol.ml. Decoded values borrow the line or
//! the caller's arena.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../../../lib/compat/yojson.zig");
const Result = @import("../../../lib/result.zig").Result;

pub const Signal = enum { term, kill };

pub const EnvVar = struct { name: []const u8, value: []const u8 };

pub const Spawn = struct {
    id: []const u8,
    program: []const u8,
    argv: []const []const u8,
    env: []const EnvVar,
    socket: bool,
};

pub const Command = union(enum) {
    spawn: Spawn,
    signal: struct { id: []const u8, signal: Signal },
    shutdown,
};

pub const Notification = union(enum) { ready, status: []const u8, stopping };

/// `Code n` is an exit status in [0, 255]; `Signaled n` a positive signal.
pub const Outcome = union(enum) { code: i64, signaled: i64 };

pub const Event = union(enum) {
    listening: []const u8,
    spawned: struct { id: []const u8, pid: i64 },
    notify: struct { id: []const u8, notification: Notification },
    exited: struct { id: []const u8, outcome: Outcome },
    error_event: struct { id: ?[]const u8, message: []const u8 },
};

pub const Error = enum {
    line_too_long,
    too_many_arguments,
    malformed,

    pub fn message(self: Error) []const u8 {
        return switch (self) {
            .line_too_long => "line exceeds 64 KiB",
            .too_many_arguments => "argv exceeds 64 arguments",
            .malformed => "malformed launcher message",
        };
    }
};

/// Maximum encoded line size, excluding the newline delimiter.
pub const max_line_bytes = 64 * 1024;
pub const max_arguments = 64;

fn execString(s: []const u8) bool {
    return std.mem.indexOfScalar(u8, s, 0) == null;
}

fn envName(s: []const u8) bool {
    return s.len != 0 and std.mem.indexOfScalar(u8, s, '=') == null and execString(s);
}

fn uniqueKeys(arena: Allocator, keys: anytype) Allocator.Error!bool {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (keys) |k| {
        const name = if (@TypeOf(k) == json.Value.Member) k.key else k;
        if (try seen.fetchPut(arena, name, {})) |_| return false;
    }
    return true;
}

/// Yojson accepts extensions such as comments and unquoted object keys.
/// Check the lexical constraints of a JSON line before parsing its fields.
fn validLine(line: []const u8) bool {
    if (!std.unicode.utf8ValidateSlice(line)) return false;
    var previous: u8 = ' ';
    var i: usize = 0;
    var inside = false;
    while (i < line.len) {
        const c = line[i];
        if (inside) {
            if (c == '"') {
                inside = false;
                previous = '"';
                i += 1;
            } else if (c == '\\') {
                if (i + 1 < line.len and line[i + 1] >= ' ') i += 2 else return false;
            } else if (c < ' ') {
                return false;
            } else i += 1;
            continue;
        }
        switch (c) {
            '"' => inside = true,
            '/', '\n' => return false,
            ':' => if (previous != '"') return false else {
                previous = c;
            },
            '}', ']' => if (previous == ',') return false else {
                previous = c;
            },
            ' ', '\t', '\r' => {},
            else => previous = c,
        }
        i += 1;
    }
    return !inside;
}

fn lessThan(_: void, a: json.Value.Member, b: json.Value.Member) bool {
    return std.mem.order(u8, a.key, b.key) == .lt;
}

/// The object's fields sorted by key, or null when `line` is not a single
/// JSON object with unique keys.
fn fieldsOf(arena: Allocator, line: []const u8) Allocator.Error!Result([]json.Value.Member, Error) {
    if (line.len > max_line_bytes) return .{ .err = .line_too_long };
    if (!validLine(line)) return .{ .err = .malformed };
    const value = json.fromString(arena, line) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SyntaxError => return .{ .err = .malformed },
    };
    if (value != .assoc or !try uniqueKeys(arena, value.assoc)) return .{ .err = .malformed };
    const fields = try arena.dupe(json.Value.Member, value.assoc);
    std.mem.sort(json.Value.Member, fields, {}, lessThan);
    return .{ .ok = fields };
}

/// `fields` has exactly the keys `names` (sorted), and `type` (if named) is
/// the string `kind`.
fn shape(fields: []const json.Value.Member, names: []const []const u8, kind: []const u8) bool {
    if (fields.len != names.len) return false;
    for (fields, names) |f, n| {
        if (!std.mem.eql(u8, f.key, n)) return false;
        if (std.mem.eql(u8, n, "type") and !(f.value == .string and std.mem.eql(u8, f.value.string, kind))) return false;
    }
    return true;
}

fn str(v: json.Value) ?[]const u8 {
    return if (v == .string) v.string else null;
}

/// Decode one line and validate argv and environment strings for exec.
pub fn decodeCommand(arena: Allocator, line: []const u8) Allocator.Error!Result(Command, Error) {
    const fields = switch (try fieldsOf(arena, line)) {
        .ok => |f| f,
        .err => |e| return .{ .err = e },
    };
    const malformed: Result(Command, Error) = .{ .err = .malformed };
    if (shape(fields, &.{"type"}, "shutdown")) return .{ .ok = .shutdown };
    if (shape(fields, &.{ "id", "signal", "type" }, "signal")) {
        const id = str(fields[0].value) orelse return malformed;
        const name = str(fields[1].value) orelse return malformed;
        const signal: Signal = if (std.mem.eql(u8, name, "TERM")) .term else if (std.mem.eql(u8, name, "KILL")) .kill else return malformed;
        return .{ .ok = .{ .signal = .{ .id = id, .signal = signal } } };
    }
    if (shape(fields, &.{ "argv", "env", "id", "program", "socket", "type" }, "spawn")) {
        if (fields[0].value != .list or fields[1].value != .assoc or fields[4].value != .bool) return malformed;
        const id = str(fields[2].value) orelse return malformed;
        const program = str(fields[3].value) orelse return malformed;
        const items = fields[0].value.list;
        const vars = fields[1].value.assoc;
        if (items.len > max_arguments) return .{ .err = .too_many_arguments };
        if (!(execString(program) and try uniqueKeys(arena, vars))) return malformed;
        const argv = try arena.alloc([]const u8, items.len);
        for (items, argv) |item, *slot| {
            const s = str(item) orelse return malformed;
            if (!execString(s)) return malformed;
            slot.* = s;
        }
        const env = try arena.alloc(EnvVar, vars.len);
        for (vars, env) |v, *slot| {
            const value = str(v.value) orelse return malformed;
            if (!(envName(v.key) and execString(value))) return malformed;
            slot.* = .{ .name = v.key, .value = value };
        }
        return .{ .ok = .{ .spawn = .{ .id = id, .program = program, .argv = argv, .env = env, .socket = fields[4].value.bool } } };
    }
    return malformed;
}

/// Decode one line and validate its event fields.
pub fn decodeEvent(arena: Allocator, line: []const u8) Allocator.Error!Result(Event, Error) {
    const fields = switch (try fieldsOf(arena, line)) {
        .ok => |f| f,
        .err => |e| return .{ .err = e },
    };
    const malformed: Result(Event, Error) = .{ .err = .malformed };
    if (shape(fields, &.{ "address", "type" }, "listening")) {
        return .{ .ok = .{ .listening = str(fields[0].value) orelse return malformed } };
    }
    if (shape(fields, &.{ "id", "pid", "type" }, "spawned")) {
        const id = str(fields[0].value) orelse return malformed;
        if (fields[1].value != .int or fields[1].value.int <= 0) return malformed;
        return .{ .ok = .{ .spawned = .{ .id = id, .pid = fields[1].value.int } } };
    }
    if (shape(fields, &.{ "id", "ready", "type" }, "notify") or shape(fields, &.{ "id", "stopping", "type" }, "notify")) {
        const id = str(fields[0].value) orelse return malformed;
        if (!(fields[1].value == .bool and fields[1].value.bool)) return malformed;
        const n: Notification = if (fields[1].key[0] == 'r') .ready else .stopping;
        return .{ .ok = .{ .notify = .{ .id = id, .notification = n } } };
    }
    if (shape(fields, &.{ "id", "status", "type" }, "notify")) {
        const id = str(fields[0].value) orelse return malformed;
        const status = str(fields[1].value) orelse return malformed;
        return .{ .ok = .{ .notify = .{ .id = id, .notification = .{ .status = status } } } };
    }
    if (shape(fields, &.{ "code", "id", "type" }, "exited")) {
        const id = str(fields[1].value) orelse return malformed;
        if (fields[0].value != .int) return malformed;
        const code = fields[0].value.int;
        if (code < 0 or code > 255) return malformed;
        return .{ .ok = .{ .exited = .{ .id = id, .outcome = .{ .code = code } } } };
    }
    if (shape(fields, &.{ "id", "signal", "type" }, "exited")) {
        const id = str(fields[0].value) orelse return malformed;
        if (fields[1].value != .int or fields[1].value.int <= 0) return malformed;
        return .{ .ok = .{ .exited = .{ .id = id, .outcome = .{ .signaled = fields[1].value.int } } } };
    }
    if (shape(fields, &.{ "id", "message", "type" }, "error")) {
        const message = str(fields[1].value) orelse return malformed;
        const id: ?[]const u8 = switch (fields[0].value) {
            .string => |s| s,
            .null => null,
            else => return malformed,
        };
        return .{ .ok = .{ .error_event = .{ .id = id, .message = message } } };
    }
    return malformed;
}

fn encode(gpa: Allocator, kind: []const u8, fields: []const json.Value.Member) Allocator.Error![]u8 {
    var all: [8]json.Value.Member = undefined;
    all[0] = .{ .key = "type", .value = .{ .string = kind } };
    @memcpy(all[1..][0..fields.len], fields);
    return json.toString(gpa, .{ .assoc = all[0 .. fields.len + 1] }) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.NonStandardFloat => unreachable,
    };
}

/// Encode without a trailing newline. Callers must respect the size limits.
pub fn encodeCommand(gpa: Allocator, command: Command) Allocator.Error![]u8 {
    switch (command) {
        .shutdown => return encode(gpa, "shutdown", &.{}),
        .signal => |s| return encode(gpa, "signal", &.{
            .{ .key = "id", .value = .{ .string = s.id } },
            .{ .key = "signal", .value = .{ .string = if (s.signal == .term) "TERM" else "KILL" } },
        }),
        .spawn => |s| {
            var arena_state = std.heap.ArenaAllocator.init(gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();
            const argv = try arena.alloc(json.Value, s.argv.len);
            for (s.argv, argv) |a, *v| v.* = .{ .string = a };
            const env = try arena.alloc(json.Value.Member, s.env.len);
            for (s.env, env) |e, *m| m.* = .{ .key = e.name, .value = .{ .string = e.value } };
            return encode(gpa, "spawn", &.{
                .{ .key = "id", .value = .{ .string = s.id } },
                .{ .key = "program", .value = .{ .string = s.program } },
                .{ .key = "argv", .value = .{ .list = argv } },
                .{ .key = "env", .value = .{ .assoc = env } },
                .{ .key = "socket", .value = .{ .bool = s.socket } },
            });
        },
    }
}

/// Encode without a trailing newline. Callers must respect the size limit.
pub fn encodeEvent(gpa: Allocator, event: Event) Allocator.Error![]u8 {
    return switch (event) {
        .listening => |address| encode(gpa, "listening", &.{.{ .key = "address", .value = .{ .string = address } }}),
        .spawned => |s| encode(gpa, "spawned", &.{
            .{ .key = "id", .value = .{ .string = s.id } },
            .{ .key = "pid", .value = .{ .int = s.pid } },
        }),
        .notify => |n| encode(gpa, "notify", &.{
            .{ .key = "id", .value = .{ .string = n.id } },
            switch (n.notification) {
                .ready => .{ .key = "ready", .value = .{ .bool = true } },
                .status => |status| .{ .key = "status", .value = .{ .string = status } },
                .stopping => .{ .key = "stopping", .value = .{ .bool = true } },
            },
        }),
        .exited => |e| encode(gpa, "exited", &.{
            .{ .key = "id", .value = .{ .string = e.id } },
            switch (e.outcome) {
                .code => |n| .{ .key = "code", .value = .{ .int = n } },
                .signaled => |n| .{ .key = "signal", .value = .{ .int = n } },
            },
        }),
        .error_event => |e| encode(gpa, "error", &.{
            .{ .key = "id", .value = if (e.id) |id| .{ .string = id } else .null },
            .{ .key = "message", .value = .{ .string = e.message } },
        }),
    };
}

// PORT STATUS
// source: lib/lns_launcher/protocol.ml (+ .mli)
// status: complete
// divergences: decoders take an arena (lists, decoded strings); encoders
//   return caller-owned bytes; nesting beyond yojson.max_depth is Malformed
//   (OCaml caught Stack_overflow).
