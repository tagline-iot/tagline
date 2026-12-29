//! IDL tokenizer (private to the library, as in the OCaml dune stanza).

const std = @import("std");
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const Diagnostic = @import("diagnostic.zig");

pub const Token = union(enum) {
    word: []const u8,
    number: []const u8,
    literal: []const u8,
    symbol: u8,
    end,
};

pub const LocatedToken = ast.Located(Token);

pub const Fail = error{Diagnostic} || Allocator.Error;

const Lexer = @This();

file: []const u8,
source: []const u8,
max_literal_bytes: usize,
/// Decoded string literals.
arena: Allocator,
offset: usize = 0,
line: u32 = 1,
column: u32 = 1,
/// Set when a function returns `error.Diagnostic`.
failure: ?Diagnostic = null,

pub fn create(arena: Allocator, file: []const u8, max_literal_bytes: usize, source: []const u8) Lexer {
    return .{ .file = file, .source = source, .max_literal_bytes = max_literal_bytes, .arena = arena };
}

fn location(t: *const Lexer) ast.Location {
    return .{ .file = t.file, .line = t.line, .column = t.column };
}

fn fail(t: *Lexer, at: ast.Location, kind: Diagnostic.Kind) error{Diagnostic} {
    t.failure = .{ .at = at, .kind = kind };
    return error.Diagnostic;
}

fn peek(t: *const Lexer, delta: usize) ?u8 {
    const index = t.offset + delta;
    return if (index < t.source.len) t.source[index] else null;
}

fn advance(t: *Lexer, c: u8) void {
    t.offset += 1;
    switch (c) {
        '\r' => {
            t.line += 1;
            t.column = 1;
        },
        '\n' => {
            if (t.offset < 2 or t.source[t.offset - 2] != '\r') t.line += 1;
            t.column = 1;
        },
        else => t.column += 1,
    }
}

fn lineComment(t: *Lexer) void {
    while (t.peek(0)) |c| {
        if (c == '\r' or c == '\n') return;
        t.advance(c);
    }
}

fn blockComment(t: *Lexer, at: ast.Location) error{Diagnostic}!void {
    while (true) {
        const c = t.peek(0) orelse return t.fail(at, .{ .syntax = "unterminated block comment" });
        if (c == '*' and t.peek(1) == '/') {
            t.advance('*');
            t.advance('/');
            return;
        }
        t.advance(c);
    }
}

fn skip(t: *Lexer) error{Diagnostic}!void {
    while (true) {
        const c = t.peek(0) orelse return;
        const next_char = t.peek(1);
        switch (c) {
            ' ', '\t', '\r', '\n' => t.advance(c),
            '#' => t.lineComment(),
            '/' => if (next_char == '/') {
                t.lineComment();
            } else if (next_char == '*') {
                const at = t.location();
                t.advance('/');
                t.advance('*');
                try t.blockComment(at);
            } else return,
            else => return,
        }
    }
}

fn digit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn letter(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

fn wordChar(c: u8) bool {
    return letter(c) or digit(c) or c == '.';
}

fn scan(t: *Lexer, accepts: fn (u8) bool) void {
    while (t.peek(0)) |c| {
        if (!accepts(c)) return;
        t.advance(c);
    }
}

fn quoted(t: *Lexer, at: ast.Location, quote: u8) Fail!LocatedToken {
    var buffer: std.ArrayList(u8) = .empty;
    while (true) {
        const c = t.peek(0) orelse return t.fail(at, .{ .syntax = "unterminated string literal" });
        if (c == quote) {
            t.advance(c);
            return .{ .at = at, .value = .{ .literal = buffer.items } };
        }
        if (c == '\r' or c == '\n') return t.fail(at, .{ .syntax = "unterminated string literal" });
        const position = t.location();
        t.advance(c);
        var decoded = c;
        if (c == '\\') {
            const escaped = t.peek(0) orelse return t.fail(position, .{ .syntax = "invalid string escape" });
            decoded = switch (escaped) {
                '"', '\'', '\\' => escaped,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                else => return t.fail(position, .{ .syntax = "invalid string escape" }),
            };
            t.advance(escaped);
        }
        if (buffer.items.len >= t.max_literal_bytes) return t.fail(at, .{ .limit = "string literal exceeds byte limit" });
        try buffer.append(t.arena, decoded);
    }
}

fn scanned(t: *Lexer, at: ast.Location, start: usize, c: u8, accepts: fn (u8) bool, comptime tag: std.meta.Tag(Token)) error{Diagnostic}!LocatedToken {
    t.advance(c);
    t.scan(accepts);
    const length = t.offset - start;
    if (length > t.max_literal_bytes) return t.fail(at, .{ .limit = "token exceeds byte limit" });
    return .{ .at = at, .value = @unionInit(Token, @tagName(tag), t.source[start..][0..length]) };
}

pub fn next(t: *Lexer) Fail!LocatedToken {
    try t.skip();
    const at = t.location();
    const start = t.offset;
    const c = t.peek(0) orelse return .{ .at = at, .value = .end };
    if (c == '"' or c == '\'') {
        t.advance(c);
        return t.quoted(at, c);
    }
    if (letter(c)) return t.scanned(at, start, c, wordChar, .word);
    if (digit(c) or c == '+' or c == '-') return t.scanned(at, start, c, digit, .number);
    t.advance(c);
    return .{ .at = at, .value = .{ .symbol = c } };
}

// PORT STATUS
// source: lib/thrift_idl/lexer.ml (+ .mli)
// todos: 0    confidence: high
// note: diagnostic pattern (Lexer.failure); literals decoded into the parse arena
