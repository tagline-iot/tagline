//! Strict JSON input for descriptor validation.
//!
//! Port of lib/wiretype/descriptor_json.ml. An explicit stack keeps syntax
//! checking independent of nesting depth.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../compat/yojson.zig");
const DescriptorError = @import("descriptor_error.zig");
const Result = @import("../result.zig").Result;

const Frame = union(enum) {
    array: std.ArrayList(json.Value),
    object: struct { key: []const u8, fields: std.ArrayList(json.Value.Member) },
};

const Syntax = error{Syntax} || Allocator.Error;

const Parser = struct {
    arena: Allocator,
    input: []const u8,
    stack: std.ArrayList(Frame) = .empty,

    fn at(p: *const Parser, i: usize) u8 {
        return if (i < p.input.len) p.input[i] else 0;
    }

    fn whitespace(p: *const Parser, start: usize) usize {
        var i = start;
        while (true) switch (p.at(i)) {
            ' ', '\r', '\n', '\t' => i += 1,
            else => return i,
        };
    }

    fn string(p: *Parser, i: usize) Syntax!struct { []const u8, usize } {
        var j = i + 1;
        while (true) {
            const c = p.at(j);
            if (c == '"') break;
            if (c == '\\' and j + 1 < p.input.len) {
                j += 2;
            } else if (c <= 31) {
                return error.Syntax;
            } else j += 1;
        }
        const next = j + 1;
        const v = json.fromString(p.arena, p.input[i..next]) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SyntaxError => return error.Syntax,
        };
        if (v != .string or !std.unicode.utf8ValidateSlice(v.string)) return error.Syntax;
        return .{ v.string, next };
    }

    fn digits(p: *const Parser, start: usize) usize {
        var i = start;
        while (std.ascii.isDigit(p.at(i))) i += 1;
        return i;
    }

    fn someDigits(p: *const Parser, i: usize) Syntax!usize {
        if (!std.ascii.isDigit(p.at(i))) return error.Syntax;
        return p.digits(i + 1);
    }

    fn number(p: *Parser, i: usize) Syntax!struct { json.Value, usize } {
        const start = if (p.at(i) == '-') i + 1 else i;
        const whole = if (p.at(start) == '0') start + 1 else try p.someDigits(start);
        const fraction = if (p.at(whole) == '.') try p.someDigits(whole + 1) else whole;
        const next = switch (p.at(fraction)) {
            'e', 'E' => blk: {
                var s = fraction + 1;
                if (p.at(s) == '+' or p.at(s) == '-') s += 1;
                break :blk try p.someDigits(s);
            },
            else => fraction,
        };
        // Fractional tokens are rejected as descriptor attributes; their
        // value is immaterial.
        if (next != whole) return .{ .{ .float = 0 }, next };
        const token = p.input[i..next];
        const n = std.fmt.parseInt(i64, token, 10) catch return .{ .{ .intlit = token }, next };
        if (n > json.max_int or n < json.min_int) return .{ .{ .intlit = token }, next };
        return .{ .{ .int = n }, next };
    }

    fn literal(p: *const Parser, i: usize, token: []const u8) Syntax!usize {
        for (token, 0..) |c, k| if (p.at(i + k) != c) return error.Syntax;
        return i + token.len;
    }

    /// The `value` / `member` / `finish` state machine of the OCaml.
    fn run(p: *Parser) Syntax!json.Value {
        const State = enum { value, member };
        var state: State = .value;
        var i: usize = 0;
        var result: json.Value = undefined;
        while (true) {
            // Produce one complete value into `result`, or push a frame.
            var next: usize = undefined;
            switch (state) {
                .member => {
                    if (p.at(i) != '"') return error.Syntax;
                    const key, const after = try p.string(i);
                    const colon = p.whitespace(after);
                    if (p.at(colon) != ':') return error.Syntax;
                    const top = &p.stack.items[p.stack.items.len - 1];
                    top.object.key = key;
                    state = .value;
                    i = colon + 1;
                    continue;
                },
                .value => {
                    i = p.whitespace(i);
                    switch (p.at(i)) {
                        '{' => {
                            const n = p.whitespace(i + 1);
                            if (p.at(n) == '}') {
                                result = .{ .assoc = &.{} };
                                next = n + 1;
                            } else {
                                try p.stack.append(p.arena, .{ .object = .{ .key = "", .fields = .empty } });
                                state = .member;
                                i = n;
                                continue;
                            }
                        },
                        '[' => {
                            const n = p.whitespace(i + 1);
                            if (p.at(n) == ']') {
                                result = .{ .list = &.{} };
                                next = n + 1;
                            } else {
                                try p.stack.append(p.arena, .{ .array = .empty });
                                i = n;
                                continue;
                            }
                        },
                        '"' => {
                            const text, next = try p.string(i);
                            result = .{ .string = text };
                        },
                        '-', '0'...'9' => {
                            result, next = try p.number(i);
                        },
                        't' => {
                            next = try p.literal(i, "true");
                            result = .{ .bool = true };
                        },
                        'f' => {
                            next = try p.literal(i, "false");
                            result = .{ .bool = false };
                        },
                        'n' => {
                            next = try p.literal(i, "null");
                            result = .null;
                        },
                        else => return error.Syntax,
                    }
                },
            }
            // finish: attach `result` to the enclosing frames.
            while (true) {
                next = p.whitespace(next);
                if (p.stack.items.len == 0) {
                    if (next == p.input.len) return result;
                    return error.Syntax;
                }
                const top = &p.stack.items[p.stack.items.len - 1];
                switch (top.*) {
                    .array => |*items| {
                        try items.append(p.arena, result);
                        switch (p.at(next)) {
                            ',' => {
                                i = next + 1;
                                state = .value;
                                break;
                            },
                            ']' => {
                                result = .{ .list = items.items };
                                _ = p.stack.pop();
                                next += 1;
                            },
                            else => return error.Syntax,
                        }
                    },
                    .object => |*o| {
                        try o.fields.append(p.arena, .{ .key = o.key, .value = result });
                        switch (p.at(next)) {
                            ',' => {
                                i = p.whitespace(next + 1);
                                state = .member;
                                break;
                            },
                            '}' => {
                                result = .{ .assoc = o.fields.items };
                                _ = p.stack.pop();
                                next += 1;
                            },
                            else => return error.Syntax,
                        }
                    },
                }
            }
        }
    }
};

/// Parses one UTF-8 JSON value and preserves duplicate keys and array
/// order. The tree lives in `arena` and may borrow `input`.
pub fn ofString(arena: Allocator, input: []const u8) Allocator.Error!Result(json.Value, DescriptorError) {
    const invalid: Result(json.Value, DescriptorError) = .{ .err = .{ .kind = .invalid_json, .pointer = "" } };
    if (!std.unicode.utf8ValidateSlice(input)) return invalid;
    var p: Parser = .{ .arena = arena, .input = input };
    const v = p.run() catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Syntax => return invalid,
    };
    return .{ .ok = v };
}

// PORT STATUS
// source: lib/wiretype/descriptor_json.ml (+ .mli)
// status: complete
// divergences: exceptions → error.Syntax; the recursive state machine is a
//   loop over the same explicit stack; values live in a caller arena.
