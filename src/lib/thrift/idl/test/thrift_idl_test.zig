//! Port of test/thrift_idl/thrift_idl_test.ml. Fixtures are copied verbatim
//! from test/thrift_idl/fixtures and embedded.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const idl = @import("../../idl.zig");
const Ast = idl.Ast;
const Parser = idl.Parser;
const Validate = idl.Validate;
const Result = @import("../../../result.zig").Result;

const fixture_names = [_][]const u8{
    "annotation",            "common",                "const",                 "cpp_include",
    "cpp_type",              "cyclic_include",        "cyclic_typedef",        "default",
    "detail",                "duplicate_argument_id", "duplicate_definition",  "duplicate_enum_member",
    "duplicate_field_id",    "duplicate_field",       "duplicate_include",     "duplicate_method",
    "duplicate_namespace",   "duplicate_throws_id",   "extends",               "implicit_enum",
    "implicit_id",           "invalid_escape",        "large_enum",            "large_id",
    "negative_enum",         "negative_id",           "oneway",                "senum",
    "service_type",          "union",                 "unknown_include",       "unknown_member",
    "unknown_type",          "unqualified_import",    "unterminated_comment",  "unterminated_string",
    "uuid",                  "valid",                 "void",                  "wrong_map_key",
    "wrong_throws",          "xsd",                   "zero_id",
};

fn fixture(file: []const u8) []const u8 {
    inline for (fixture_names) |n| {
        if (std.mem.eql(u8, file, n ++ ".thrift")) return @embedFile("fixtures/" ++ n ++ ".thrift");
    }
    std.debug.panic("missing fixture {s}", .{file});
}

fn parse(arena: Allocator, file: []const u8, input: []const u8) !Result(Ast.Document, idl.Diagnostic) {
    return Parser.parse(arena, Parser.default_limits, file, input);
}

fn requireOk(arena: Allocator, result: anytype) !@TypeOf(result.ok) {
    return switch (result) {
        .ok => |v| v,
        .err => |d| {
            std.debug.print("unexpected diagnostic: {s}\n", .{try d.toString(arena)});
            return error.TestUnexpectedResult;
        },
    };
}

/// The OCaml test resolver: parses the fixture afresh on each call.
const FixtureResolver = struct {
    arena: Allocator,

    fn resolveFn(ctx: *const anyopaque, from: []const u8, path: []const u8) ?*const Ast.Document {
        const self: *const FixtureResolver = @ptrCast(@alignCast(ctx));
        const known = std.mem.eql(u8, path, "common.thrift") or
            (std.mem.eql(u8, from, "cyclic_include.thrift") and std.mem.eql(u8, path, "cyclic_include.thrift")) or
            (std.mem.eql(u8, from, "common.thrift") and std.mem.eql(u8, path, "detail.thrift"));
        if (!known) return null;
        const doc = self.arena.create(Ast.Document) catch @panic("OOM");
        doc.* = switch (Parser.parse(self.arena, Parser.default_limits, path, fixture(path)) catch @panic("OOM")) {
            .ok => |d| d,
            .err => @panic("fixture failed to parse"),
        };
        return doc;
    }

    fn resolver(self: *const FixtureResolver) Validate.Resolver {
        return .{ .ctx = self, .resolveFn = resolveFn };
    }
};

fn expectError(arena: Allocator, expected: []const u8, result: Result(void, idl.Diagnostic)) !void {
    switch (result) {
        .ok => {
            std.debug.print("unexpected success, expected {s}\n", .{expected});
            return error.TestUnexpectedResult;
        },
        .err => |d| try testing.expectEqualStrings(expected, try d.toString(arena)),
    }
}

fn parseAndCheck(arena: Allocator, file: []const u8, input: []const u8) !Result(void, idl.Diagnostic) {
    const resolver: FixtureResolver = .{ .arena = arena };
    return switch (try parse(arena, file, input)) {
        .err => |d| .{ .err = d },
        .ok => |doc| blk: {
            const ptr = try arena.create(Ast.Document);
            ptr.* = doc;
            break :blk try Validate.check(arena, resolver.resolver(), ptr);
        },
    };
}

fn checkFixture(arena: Allocator, name: []const u8, line: u32, column: u32, message: []const u8) !void {
    const file = try std.fmt.allocPrint(arena, "{s}.thrift", .{name});
    const expected = try std.fmt.allocPrint(arena, "{s}:{d}:{d}: {s}", .{ file, line, column, message });
    errdefer std.debug.print("fixture {s}\n", .{name});
    try expectError(arena, expected, try parseAndCheck(arena, file, fixture(file)));
}

test "void_returns" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const doc = try requireOk(arena_state.allocator(), try parse(arena_state.allocator(), "void_ok.thrift", "service S { void ping() i32 next() }"));
    try testing.expectEqual(@as(usize, 1), doc.definitions.len);
    const methods = doc.definitions[0].kind.service;
    try testing.expectEqual(@as(usize, 2), methods.len);
    try testing.expect(methods[0].returns == null);
    try testing.expectEqualStrings("ping", methods[0].name.value);
    try testing.expect(methods[1].returns.?.value.base == .i32);
    try testing.expectEqualStrings("next", methods[1].name.value);
}

test "acceptance" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const file = "valid.thrift";
    const doc = try requireOk(arena, try parse(arena, file, fixture(file)));
    const resolver: FixtureResolver = .{ .arena = arena };
    _ = try requireOk(arena, try Validate.check(arena, resolver.resolver(), &doc));

    try testing.expectEqual(@as(usize, 2), doc.namespaces.len);
    try testing.expectEqualStrings("*", doc.namespaces[0].scope.value);
    try testing.expectEqualStrings("py", doc.namespaces[1].scope.value);
    try testing.expectEqual(@as(usize, 1), doc.includes.len);
    try testing.expectEqualStrings("common.thrift", doc.includes[0].value);
    const defs = doc.definitions;
    try testing.expectEqual(@as(usize, 5), defs.len);
    const index = defs[0].kind.typedef.value.map;
    try testing.expectEqualStrings("common.StateKey", index.key.value.named);
    try testing.expectEqualStrings("Blob", index.value.value.list.value.set.value.named);
    try testing.expect(defs[1].kind.typedef.value.base == .binary);
    try testing.expectEqualStrings("common.Fault", defs[2].kind.typedef.value.named);
    const fields = defs[3].kind.@"struct";
    try testing.expect(fields.len >= 3);
    try testing.expectEqual(@as(i16, 1), fields[0].id.value);
    try testing.expectEqual(@as(u32, 10), fields[0].id.at.line);
    try testing.expectEqual(@as(u32, 3), fields[0].id.at.column);
    try testing.expect(fields[0].requiredness == .required and fields[0].typ.value.base == .bool);
    try testing.expect(fields[1].requiredness == .optional and fields[1].typ.value.base == .byte);
    try testing.expect(fields[2].requiredness == .default and fields[2].typ.value.base == .byte);
    const methods = defs[4].kind.service;
    try testing.expectEqual(@as(usize, 2), methods.len);
    try testing.expectEqualStrings("read", methods[0].name.value);
    try testing.expectEqual(@as(usize, 2), methods[0].arguments.len);
    try testing.expectEqual(@as(usize, 1), methods[0].throws.len);
    try testing.expectEqual(@as(i16, 1), methods[0].throws[0].id.value);
    try testing.expectEqualStrings("FaultAlias", methods[0].throws[0].typ.value.named);
    try testing.expectEqualStrings("status", methods[1].name.value);
    try testing.expectEqual(@as(usize, 0), methods[1].arguments.len);
    try testing.expectEqual(@as(usize, 0), methods[1].throws.len);

    const unsupported = [_]struct { []const u8, u32 }{
        .{ "const", 1 },      .{ "union", 1 },       .{ "default", 21 },     .{ "extends", 11 },
        .{ "annotation", 13 }, .{ "senum", 1 },      .{ "implicit_id", 12 }, .{ "implicit_enum", 16 },
        .{ "oneway", 13 },    .{ "void", 24 },       .{ "cpp_include", 1 },  .{ "cpp_type", 14 },
        .{ "uuid", 9 },       .{ "xsd", 10 },
    };
    for (unsupported) |c| try checkFixture(arena, c[0], 1, c[1], "unsupported in the Tagline IDL subset (ADR-0006 §9.2)");

    const errors = [_]struct { []const u8, u32, u32, []const u8 }{
        .{ "duplicate_definition", 2, 11, "duplicate definition name 'S'" },
        .{ "duplicate_namespace", 2, 11, "duplicate namespace scope name 'py'" },
        .{ "duplicate_include", 2, 9, "duplicate include name 'common'" },
        .{ "duplicate_field", 3, 10, "duplicate field name 'x'" },
        .{ "duplicate_field_id", 3, 3, "duplicate field ID 1" },
        .{ "duplicate_argument_id", 1, 32, "duplicate field ID 1" },
        .{ "duplicate_throws_id", 2, 40, "duplicate field ID 1" },
        .{ "duplicate_method", 3, 7, "duplicate method name 'send'" },
        .{ "duplicate_enum_member", 1, 17, "duplicate enum member name 'A'" },
        .{ "zero_id", 1, 12, "field ID must be positive" },
        .{ "negative_id", 1, 22, "field ID must be positive" },
        .{ "large_id", 1, 12, "field ID is outside the i16 range" },
        .{ "large_enum", 1, 18, "enum value must be a nonnegative i32" },
        .{ "negative_enum", 1, 21, "enum value must be a nonnegative i32" },
        .{ "unknown_type", 1, 20, "unknown type 'Missing'" },
        .{ "unknown_include", 1, 9, "cannot resolve include 'missing.thrift'" },
        .{ "unknown_member", 2, 15, "unknown type 'common.Missing'" },
        .{ "unqualified_import", 2, 15, "unknown type 'State'" },
        .{ "service_type", 2, 15, "service 'S' cannot be used as a type" },
        .{ "wrong_throws", 2, 35, "throws type must be an exception" },
        .{ "wrong_map_key", 3, 19, "map key must be a base type or enum" },
        .{ "cyclic_typedef", 2, 9, "cyclic typedef 'A'" },
        .{ "cyclic_include", 1, 9, "cyclic include of 'cyclic_include.thrift'" },
        .{ "unterminated_comment", 2, 1, "unterminated block comment" },
        .{ "unterminated_string", 1, 9, "unterminated string literal" },
        .{ "invalid_escape", 1, 11, "invalid string escape" },
    };
    for (errors) |c| try checkFixture(arena, c[0], c[1], c[2], c[3]);
}

test "limits" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lim = try Parser.limits(64, 8, 1, 2);
    const Case = struct { []const u8, []const u8 };
    const spaces: [65]u8 = @splat(' ');
    const cases = [_]Case{
        .{ "limits.thrift:1:1: source exceeds byte limit", &spaces },
        .{ "limits.thrift:1:9: string literal exceeds byte limit", "include '123456789'" },
        .{ "limits.thrift:1:8: token exceeds byte limit", "struct Long_Name {}" },
        .{ "limits.thrift:1:19: type nesting exceeds limit", "typedef list<list<i32>> T" },
        .{ "limits.thrift:2:1: item count exceeds limit", "struct S {}\r\nstruct T {}" },
    };
    for (cases) |c| {
        const result: Result(void, idl.Diagnostic) = switch (try Parser.parse(arena, lim, "limits.thrift", c[1])) {
            .ok => .{ .ok = {} },
            .err => |d| .{ .err = d },
        };
        try expectError(arena, c[0], result);
    }
}

test "fuzz" {
    // Property kept, generator differs from OCaml's Random (semantic-gotchas.md).
    const seed = 20261119;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var input: [256]u8 = undefined;
    for (1..2001) |_| {
        _ = arena_state.reset(.retain_capacity);
        const arena = arena_state.allocator();
        const len = rng.uintLessThan(usize, 256);
        rng.bytes(input[0..len]);
        switch (try parse(arena, "fuzz.thrift", input[0..len])) {
            .err => {},
            .ok => |doc| _ = try Validate.check(arena, Validate.Resolver.none, &doc),
        }
    }
}
