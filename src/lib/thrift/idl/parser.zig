//! Pure parsing of a single IDL source. See `validate.zig` for semantic checks.
//!
//! Field IDs and enum values must be explicit. A missing field qualifier is
//! represented as `.default`. The subset allows `void` only as a method
//! return type and excludes `oneway` methods and uses the scalar types
//! supported by the project's Binary codec.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("../../result.zig").Result;
const ast = @import("ast.zig");
const Diagnostic = @import("diagnostic.zig");
const Lexer = @import("lexer.zig");
const Token = Lexer.Token;
const LocatedToken = Lexer.LocatedToken;
const Fail = Lexer.Fail;

pub const Limits = struct {
    max_source_bytes: usize,
    max_token_bytes: usize,
    max_items: usize,
    max_depth: usize,
};

/// Fails with `error.InvalidArgument` for nonpositive limits or a depth above 256.
pub fn limits(max_source_bytes: usize, max_token_bytes: usize, max_items: usize, max_depth: usize) error{InvalidArgument}!Limits {
    if (@min(@min(max_source_bytes, max_token_bytes), @min(max_items, max_depth)) < 1 or max_depth > 256)
        return error.InvalidArgument;
    return .{ .max_source_bytes = max_source_bytes, .max_token_bytes = max_token_bytes, .max_items = max_items, .max_depth = max_depth };
}

/// 1 MiB per source and token, 10,000 items per list, depth 32.
pub const default_limits: Limits = .{ .max_source_bytes = 1_048_576, .max_token_bytes = 1_048_576, .max_items = 10_000, .max_depth = 32 };

const State = struct {
    lexer: Lexer,
    limits: Limits,
    arena: Allocator,
    lookahead: ?LocatedToken = null,

    fn fail(state: *State, at: ast.Location, kind: Diagnostic.Kind) error{Diagnostic} {
        state.lexer.failure = .{ .at = at, .kind = kind };
        return error.Diagnostic;
    }

    fn unsupported(state: *State, at: ast.Location) error{Diagnostic} {
        return state.fail(at, .unsupported);
    }

    fn peek(state: *State) Fail!LocatedToken {
        if (state.lookahead) |token| return token;
        const token = try state.lexer.next();
        state.lookahead = token;
        return token;
    }

    fn take(state: *State) void {
        state.lookahead = null;
    }

    fn expected(state: *State, token: LocatedToken, comptime description: []const u8) error{Diagnostic} {
        if (excluded(token.value)) return state.unsupported(token.at);
        return state.fail(token.at, .{ .syntax = "expected " ++ description });
    }

    fn accept(state: *State, matches: anytype) Fail!bool {
        const token = try state.peek();
        const accepted = matches.test_(token.value);
        if (accepted) state.take();
        return accepted;
    }

    fn symbol(state: *State, comptime c: u8) Fail!void {
        const token = try state.peek();
        if (isSymbol(c, token.value)) return state.take();
        return state.expected(token, "'" ++ [_]u8{c} ++ "'");
    }
};

fn isOneOf(text: []const u8, comptime words: []const []const u8) bool {
    inline for (words) |w| if (std.mem.eql(u8, text, w)) return true;
    return false;
}

fn excluded(token: Token) bool {
    return switch (token) {
        .word => |w| isOneOf(w, &.{ "const", "union", "extends", "senum", "oneway", "uuid", "cpp_include", "cpp_type", "xsd_all", "xsd_optional", "xsd_nillable", "xsd_attrs", "async", "slist", "namespace_scope" }),
        .symbol => |c| c == '(' or c == '=' or c == '@' or c == '[',
        else => false,
    };
}

fn isSymbol(c: u8, token: Token) bool {
    return token == .symbol and token.symbol == c;
}

fn isWord(word: []const u8, token: Token) bool {
    return token == .word and std.mem.eql(u8, token.word, word);
}

fn WordMatcher(comptime word: []const u8) type {
    return struct {
        fn test_(token: Token) bool {
            return isWord(word, token);
        }
    };
}

const SeparatorMatcher = struct {
    fn test_(token: Token) bool {
        return token == .symbol and (token.symbol == ',' or token.symbol == ';');
    }
};

fn reserved(word: []const u8) bool {
    return isOneOf(word, &.{ "include", "namespace", "typedef", "enum", "struct", "exception", "service", "throws", "required", "optional", "list", "set", "map", "bool", "byte", "i8", "i16", "i32", "i64", "double", "string", "binary", "void" });
}

fn identifier(state: *State, qualified: bool, wildcard: bool) Fail!ast.Located([]const u8) {
    const token = try state.peek();
    switch (token.value) {
        .word => |text| if (!(excluded(token.value) or reserved(text))) {
            var invalid = !qualified and std.mem.indexOfScalar(u8, text, '.') != null;
            var segments = std.mem.splitScalar(u8, text, '.');
            while (segments.next()) |s| {
                if (s.len == 0 or (s[0] >= '0' and s[0] <= '9')) invalid = true;
            }
            if (invalid) return state.fail(token.at, .{ .syntax = "invalid identifier" });
            state.take();
            return .{ .at = token.at, .value = text };
        },
        .symbol => |c| if (c == '*' and wildcard) {
            state.take();
            return .{ .at = token.at, .value = "*" };
        },
        else => {},
    }
    return state.expected(token, "identifier");
}

fn simpleName(state: *State) Fail!ast.Located([]const u8) {
    return identifier(state, false, false);
}

fn integer(state: *State) Fail!ast.Located(i64) {
    const token = try state.peek();
    switch (token.value) {
        .number => |text| {
            const n = std.fmt.parseInt(i64, text, 10) catch
                return state.fail(token.at, .{ .syntax = "invalid or out-of-range integer" });
            state.take();
            return .{ .at = token.at, .value = n };
        },
        else => return state.expected(token, "integer"),
    }
}

fn separator(state: *State) Fail!void {
    _ = try state.accept(SeparatorMatcher);
}

const Finished = union(enum) { symbol: u8, end };

fn finished(how: Finished, token: Token) bool {
    return switch (how) {
        .symbol => |c| isSymbol(c, token),
        .end => token == .end,
    };
}

fn items(comptime T: type, state: *State, how: Finished, parseItem: fn (*State) Fail!T) Fail![]const T {
    var list: std.ArrayList(T) = .empty;
    while (true) {
        const token = try state.peek();
        if (finished(how, token.value)) return list.items;
        if (list.items.len >= state.limits.max_items) return state.fail(token.at, .{ .limit = "item count exceeds limit" });
        const item = try parseItem(state);
        try separator(state);
        try list.append(state.arena, item);
    }
}

fn enclosed(comptime T: type, state: *State, comptime left: u8, comptime right: u8, parseItem: fn (*State) Fail!T) Fail![]const T {
    try state.symbol(left);
    const values = try items(T, state, .{ .symbol = right }, parseItem);
    try state.symbol(right);
    return values;
}

fn base(word: []const u8) ?ast.Base {
    const table = .{
        .{ "bool", ast.Base.bool },     .{ "byte", ast.Base.byte },     .{ "i8", ast.Base.byte },
        .{ "i16", ast.Base.i16 },       .{ "i32", ast.Base.i32 },       .{ "i64", ast.Base.i64 },
        .{ "double", ast.Base.double }, .{ "string", ast.Base.string }, .{ "binary", ast.Base.binary },
    };
    inline for (table) |entry| if (std.mem.eql(u8, word, entry[0])) return entry[1];
    return null;
}

fn boxed(state: *State, value: ast.Type) Allocator.Error!*const ast.Type {
    const ptr = try state.arena.create(ast.Type);
    ptr.* = value;
    return ptr;
}

fn typ(state: *State, depth: usize) Fail!ast.Type {
    const token = try state.peek();
    if (depth > state.limits.max_depth) return state.fail(token.at, .{ .limit = "type nesting exceeds limit" });
    switch (token.value) {
        .word => |word| {
            // `void` is only a method return type (see `method`).
            if (std.mem.eql(u8, word, "void")) return state.unsupported(token.at);
            if (isOneOf(word, &.{ "list", "set", "map" })) {
                state.take();
                try state.symbol('<');
                const first = try typ(state, depth + 1);
                const value: ast.TypeDesc = if (std.mem.eql(u8, word, "list"))
                    .{ .list = try boxed(state, first) }
                else if (std.mem.eql(u8, word, "set"))
                    .{ .set = try boxed(state, first) }
                else blk: {
                    try state.symbol(',');
                    const second = try typ(state, depth + 1);
                    break :blk .{ .map = .{ .key = try boxed(state, first), .value = try boxed(state, second) } };
                };
                try state.symbol('>');
                return .{ .at = token.at, .value = value };
            }
            if (base(word)) |b| {
                state.take();
                return .{ .at = token.at, .value = .{ .base = b } };
            }
            const named = try identifier(state, true, false);
            return .{ .at = token.at, .value = .{ .named = named.value } };
        },
        else => return state.expected(token, "type"),
    }
}

fn rejectSuffix(state: *State) Fail!void {
    const token = try state.peek();
    if (excluded(token.value)) return state.unsupported(token.at);
}

fn field(state: *State) Fail!ast.Field {
    const token = try state.peek();
    const id = switch (token.value) {
        .number => try integer(state),
        .word => return state.unsupported(token.at),
        else => return state.expected(token, "field ID"),
    };
    try state.symbol(':');
    const required = try state.accept(WordMatcher("required"));
    const optional = if (required) false else try state.accept(WordMatcher("optional"));
    const requiredness: ast.Requiredness = if (required) .required else if (optional) .optional else .default;
    const field_type = try typ(state, 1);
    const field_name = try simpleName(state);
    try rejectSuffix(state);
    if (id.value < -32768 or id.value > 32767) return state.fail(id.at, .{ .semantic = "field ID is outside the i16 range" });
    return .{ .id = .{ .at = id.at, .value = @intCast(id.value) }, .requiredness = requiredness, .typ = field_type, .name = field_name };
}

fn member(state: *State) Fail!ast.EnumMember {
    const member_name = try simpleName(state);
    const token = try state.peek();
    if (!isSymbol('=', token.value)) return state.unsupported(token.at);
    state.take();
    const number = try integer(state);
    try rejectSuffix(state);
    if (number.value < 0 or number.value > 2147483647) return state.fail(number.at, .{ .semantic = "enum value must be a nonnegative i32" });
    return .{ .name = member_name, .number = .{ .at = number.at, .value = @intCast(number.value) } };
}

fn method(state: *State) Fail!ast.Method {
    const token = try state.peek();
    const returns: ?ast.Type = if (isWord("void", token.value)) blk: {
        state.take();
        break :blk null;
    } else try typ(state, 1);
    const method_name = try simpleName(state);
    const arguments = try enclosed(ast.Field, state, '(', ')', field);
    const has_throws = try state.accept(WordMatcher("throws"));
    const throws: []const ast.Field = if (has_throws) try enclosed(ast.Field, state, '(', ')', field) else &.{};
    try rejectSuffix(state);
    return .{ .name = method_name, .returns = returns, .arguments = arguments, .throws = throws };
}

fn definition(state: *State) Fail!ast.Definition {
    const token = try state.peek();
    switch (token.value) {
        .word => |keyword| {
            if (std.mem.eql(u8, keyword, "typedef")) {
                state.take();
                const target = try typ(state, 1);
                const def_name = try simpleName(state);
                try rejectSuffix(state);
                return .{ .name = def_name, .kind = .{ .typedef = target } };
            }
            if (isOneOf(keyword, &.{ "enum", "struct", "exception", "service" })) {
                state.take();
                const def_name = try simpleName(state);
                const kind: ast.Definition.Kind = if (std.mem.eql(u8, keyword, "enum"))
                    .{ .@"enum" = try enclosed(ast.EnumMember, state, '{', '}', member) }
                else if (std.mem.eql(u8, keyword, "struct"))
                    .{ .@"struct" = try enclosed(ast.Field, state, '{', '}', field) }
                else if (std.mem.eql(u8, keyword, "exception"))
                    .{ .exception = try enclosed(ast.Field, state, '{', '}', field) }
                else
                    .{ .service = try enclosed(ast.Method, state, '{', '}', method) };
                try rejectSuffix(state);
                return .{ .name = def_name, .kind = kind };
            }
            return state.unsupported(token.at);
        },
        .end => return state.expected(token, "definition"),
        else => return state.unsupported(token.at),
    }
}

fn document(state: *State, file: []const u8) Fail!ast.Document {
    var namespaces: std.ArrayList(ast.Namespace) = .empty;
    var includes: std.ArrayList(ast.Located([]const u8)) = .empty;
    var count: usize = 0;
    while (true) : (count += 1) {
        const token = try state.peek();
        const is_namespace = isWord("namespace", token.value);
        const is_include = isWord("include", token.value);
        if ((is_namespace or is_include) and count >= state.limits.max_items)
            return state.fail(token.at, .{ .limit = "header count exceeds limit" });
        if (is_namespace) {
            state.take();
            const scope = try identifier(state, true, true);
            const target = try identifier(state, true, false);
            try separator(state);
            try namespaces.append(state.arena, .{ .scope = scope, .target = target });
        } else if (is_include) {
            state.take();
            const literal = try state.peek();
            switch (literal.value) {
                .literal => |path| {
                    state.take();
                    try separator(state);
                    try includes.append(state.arena, .{ .at = literal.at, .value = path });
                },
                else => return state.expected(literal, "include string"),
            }
        } else break;
    }
    const definitions = try items(ast.Definition, state, .end, definition);
    return .{ .file = file, .namespaces = namespaces.items, .includes = includes.items, .definitions = definitions };
}

/// Parses one source. The AST lives in `arena` and borrows `file` and `source`.
pub fn parse(arena: Allocator, lim: Limits, file: []const u8, source: []const u8) Allocator.Error!Result(ast.Document, Diagnostic) {
    if (source.len > lim.max_source_bytes)
        return .{ .err = .{ .at = .{ .file = file, .line = 1, .column = 1 }, .kind = .{ .limit = "source exceeds byte limit" } } };
    var state: State = .{ .lexer = Lexer.create(arena, file, lim.max_token_bytes, source), .limits = lim, .arena = arena };
    const doc = document(&state, file) catch |e| switch (e) {
        error.Diagnostic => return .{ .err = state.lexer.failure.? },
        error.OutOfMemory => return error.OutOfMemory,
    };
    return .{ .ok = doc };
}

// PORT STATUS
// source: lib/thrift_idl/parser.ml (+ .mli)
// todos: 0    confidence: high
// note: diagnostic pattern (failure on the lexer); `accept` predicates → comptime matcher types
