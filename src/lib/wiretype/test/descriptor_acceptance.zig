//! Port of test/wiretype/descriptor_acceptance.ml.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const W = @import("../../wiretype.zig");
const V = @import("vectors.zig");
const Schema = W.Schema;

fn schema(arena: Allocator, name: []const u8, input: []const u8) !Schema {
    return switch (try Schema.ofString(arena, input)) {
        .ok => |s| s,
        .err => |e| {
            std.debug.print("{s}: {f}\n", .{ name, e });
            return error.TestUnexpectedResult;
        },
    };
}

fn reject(arena: Allocator, name: []const u8, input: []const u8, code: []const u8, pointer: []const u8) !void {
    switch (try Schema.ofString(arena, input)) {
        .ok => |s| {
            std.debug.print("{s}: expected {s} at \"{s}\", accepted {s}\n", .{ name, code, pointer, s.canonical });
            return error.TestUnexpectedResult;
        },
        .err => |e| if (!std.mem.eql(u8, code, e.code()) or !std.mem.eql(u8, pointer, e.pointer)) {
            std.debug.print("{s}: expected {s} at \"{s}\", got {f}\n", .{ name, code, pointer, e });
            return error.TestUnexpectedResult;
        },
    }
}

fn checkCanonical(arena: Allocator, name: []const u8, parsed: *const Schema) !void {
    const bytes = W.Canonical.toString(parsed);
    const reparsed = try schema(arena, name, bytes);
    try testing.expectEqualStrings(bytes, W.Canonical.toString(&reparsed));
    try testing.expectEqualStrings(&W.Canonical.contentHash(parsed), &W.Canonical.contentHash(&reparsed));
}

fn descriptor(arena: Allocator, types: []const u8, fields: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"byte_order\":\"big\",\"fields\":{s},\"format\":\"wiretype/1\",\"id\":\"acceptance\",\"max_length\":1024,\"types\":{s},\"version\":1}}", .{ fields, types });
}

test "wiretype descriptor vectors and fuzz" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var descriptors: usize = 0;
    var seeds: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var hashes: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (V.files) |file| {
        for (try V.cases(arena, file.bytes)) |case| {
            const name = V.str(case, "name");
            const kind = V.str(case, "kind");
            if (!std.mem.eql(u8, kind, "descriptor")) continue;
            descriptors += 1;
            const input = V.str(case, "input");
            const expect = V.member(case, "expect");
            const err = V.member(expect, "error");
            if (err == .null) {
                const parsed = try schema(arena, name, input);
                const hash = try arena.dupe(u8, &W.Canonical.contentHash(&parsed));
                testing.expectEqualStrings(V.str(expect, "canonical"), W.Canonical.toString(&parsed)) catch |e| {
                    std.debug.print("{s}: canonical JSON\n", .{name});
                    return e;
                };
                try testing.expectEqualStrings(V.str(expect, "hash"), hash);
                try checkCanonical(arena, name, &parsed);
                if ((try seen.fetchPut(arena, input, {})) == null) try seeds.append(arena, input);
                try hashes.put(arena, name, hash);
            } else try reject(arena, name, input, V.str(err, "code"), V.str(err, "pointer"));
        }
    }
    try testing.expect(descriptors > 0);
    const hash = hashes.get("explicit-defaults").?;
    for ([_][]const u8{ "implicit-defaults", "json-escape" }) |n| try testing.expectEqualStrings(hash, hashes.get(n).?);
    // OCaml iterates Set.elements (sorted); order changes only the fuzz stream.
    std.mem.sort([]const u8, seeds.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    // Mutation fuzz: fixed seed (OCaml [|7; 2; 19|]; PORTING.md §10).
    var prng = std.Random.DefaultPrng.init(7_2_19);
    const random = prng.random();
    for (seeds.items) |source| {
        for (0..128) |_| {
            var round = std.heap.ArenaAllocator.init(testing.allocator);
            defer round.deinit();
            const ra = round.allocator();
            const position = random.uintLessThan(usize, source.len);
            const byte = [1]u8{random.int(u8)};
            const prefix = source[0..position];
            const rest = source[position..];
            const tail = source[position + 1 ..];
            const input = switch (random.uintLessThan(u8, 4)) {
                0 => try std.mem.concat(ra, u8, &.{ prefix, &byte, tail }),
                1 => try std.mem.concat(ra, u8, &.{ prefix, tail }),
                2 => try std.mem.concat(ra, u8, &.{ prefix, &byte, rest }),
                else => try std.mem.concat(ra, u8, &.{ prefix, rest, rest }),
            };
            switch (try Schema.ofString(ra, input)) {
                .err => {},
                .ok => |parsed| try checkCanonical(ra, "mutation", &parsed),
            }
        }
    }
}

test "wiretype descriptor edges" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const deep_open: [20000]u8 = @splat('[');
    const deep_close: [20000]u8 = @splat(']');
    for ([_][2][]const u8{
        .{ "comment", "{/* comment */}" },
        .{ "bare key", "{fields:[]}" },
        .{ "trailing comma", "{\"f\":[],}" },
        .{ "leading zero", "{\"f\":01}" },
        .{ "non-finite value", "{\"f\":NaN}" },
        .{ "raw invalid UTF-8", "{\"f\":\"\xff\"}" },
        .{ "bad escape", "{\"f\":\"\\x22\"}" },
        .{ "unpaired high surrogate", "{\"f\":\"\\uD800\"}" },
        .{ "unpaired low surrogate", "{\"f\":\"\\uDC00\"}" },
        .{ "truncated deep value", &deep_open },
    }) |c| try reject(a, c[0], c[1], "invalid_json", "");
    try reject(a, "deep unknown attribute", try std.mem.concat(a, u8, &.{ "{\"unknown\":", &deep_open, "0", &deep_close, "}" }), "unknown_attribute", "/unknown");
    try reject(a, "huge positive bound", "{\"format\":\"wiretype/1\",\"id\":\"limits\",\"byte_order\":\"big\",\"version\":1,\"max_length\":9999999999999999999999999,\"fields\":[]}", "limit_exceeded", "/max_length");
    try reject(a, "unknown type attribute before missing kind", try descriptor(a, "{}", "[{\"name\":\"x\",\"type\":{\"unexpected\":1}}]"), "unknown_attribute", "/fields/0/type/unexpected");
    try reject(a, "invalid condition literal", try descriptor(a, "{}", "[{\"name\":\"flag\",\"type\":{\"kind\":\"bool\"}},{\"name\":\"b\",\"type\":{\"kind\":\"bool\"},\"when\":{\"field\":\"flag\",\"equals\":1}}]"), "invalid_value", "/fields/1/when/equals");
    try reject(a, "later scope shadows earlier", try descriptor(a,
        \\{"inner":{"fields":[{"name":"out","type":{"kind":"bytes","length_field":"n","max_length":5}},{"name":"n","type":{"kind":"uint","bits":8}}]}}
    ,
        \\[{"name":"n","type":{"kind":"uint","bits":8}},{"name":"rec","type":{"kind":"record","ref":"inner"}}]
    ), "forward_reference", "/types/inner/fields/0/type/length_field");
    try reject(a, "dotted derived selector", try descriptor(a,
        \\{"inner":{"fields":[{"name":"n","type":{"kind":"uint","bits":8}},{"name":"data","type":{"kind":"bytes","length_field":"n","max_length":5}}]}}
    ,
        \\[{"name":"first","type":{"kind":"record","ref":"inner"}},{"name":"out","type":{"kind":"bool"},"when":{"field":"first.n","equals":1}}]
    ), "reference_type_mismatch", "/fields/1/when/field");
    _ = try schema(a, "separate record instances", try descriptor(a,
        \\{"inner":{"fields":[{"name":"n","type":{"kind":"uint","bits":8}}]}}
    ,
        \\[{"name":"first","type":{"kind":"record","ref":"inner"}},{"name":"second","type":{"kind":"record","ref":"inner"}},{"name":"data","type":{"kind":"bytes","length_field":"first.n","max_length":5}},{"name":"out","type":{"kind":"bool"},"when":{"field":"second.n","equals":1}}]
    ));
    try reject(a, "same definition with different enclosing bindings", try descriptor(a,
        \\{"inner":{"fields":[{"name":"out","type":{"kind":"bytes","length_field":"n","max_length":5}}]},"outer":{"fields":[{"name":"n","type":{"kind":"bool"}},{"name":"next","type":{"kind":"record","ref":"inner"}}]}}
    ,
        \\[{"name":"n","type":{"kind":"uint","bits":8}},{"name":"first","type":{"kind":"record","ref":"inner"}},{"name":"second","type":{"kind":"record","ref":"outer"}}]
    ), "reference_type_mismatch", "/types/inner/fields/0/type/length_field");
    try reject(a, "unused definition reference", try descriptor(a,
        \\{"inner":{"fields":[{"name":"x","type":{"kind":"bytes","length_field":"n","max_length":2}}]}}
    , "[]"), "unresolved_reference", "/types/inner/fields/0/type/length_field");
}

fn chain(a: Allocator, last: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '{');
    for (0..last + 1) |i| {
        if (i != 0) try out.append(a, ',');
        if (i == last) {
            try out.print(a, "\"t{d}\":{{\"fields\":[]}}", .{i});
        } else try out.print(a, "\"t{d}\":{{\"fields\":[{{\"name\":\"next\",\"type\":{{\"kind\":\"record\",\"ref\":\"t{d}\"}}}}]}}", .{ i, i + 1 });
    }
    try out.append(a, '}');
    return out.items;
}

test "wiretype expanded depth" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const root = "[{\"name\":\"next\",\"type\":{\"kind\":\"record\",\"ref\":\"t0\"}}]";
    _ = try schema(a, "expanded record depth at bound", try descriptor(a, try chain(a, 7), root));
    try reject(a, "expanded record depth above bound", try descriptor(a, try chain(a, 8), root), "limit_exceeded", "/types/t7/fields/0/type");
}

fn field(fields: []const Schema.Field, name: []const u8) *const Schema.Field {
    for (fields) |*f| if (std.mem.eql(u8, f.name, name)) return f;
    @panic("missing field");
}

fn recordScope(scope: *const Schema.Scope, fields: []const Schema.Field, name: []const u8) *const Schema.Scope {
    return Schema.recordScope(scope, &field(fields, name).typ.record).?;
}

fn expectTarget(scope: *const Schema.Scope, reference: *const Schema.Reference, distance: usize, slots: []const usize) !void {
    const t = Schema.referenceTarget(scope, reference).?;
    try testing.expectEqual(distance, t.enclosing_records);
    try testing.expectEqualSlices(usize, slots, t.field_indices);
}

test "wiretype resolved targets" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const parsed = try schema(a, "pre-resolved lexical targets", try descriptor(a,
        \\{"data":{"fields":[{"name":"bytes","type":{"kind":"bytes","length_field":"flags.len","max_length":15}}]},
        \\ "wrapper":{"fields":[{"name":"nested","type":{"kind":"record","ref":"data"}}]}}
    ,
        \\[{"name":"flags","type":{"kind":"bits","bits":8,"order":"lsb_first","fields":[
        \\   {"name":"ok","type":{"kind":"bool"}},{"name":"len","type":{"kind":"uint","bits":7}}]}},
        \\ {"name":"direct","type":{"kind":"record","ref":"data"}},
        \\ {"name":"wrapped","type":{"kind":"record","ref":"wrapper"}},
        \\ {"name":"conditional","type":{"kind":"bool"},"when":{"field":"flags.ok","equals":true}}]
    ));
    const root = parsed.rootScope();
    const fields = parsed.document.fields;
    const length = &field(parsed.namedType("data").?, "bytes").typ.bytes.length.referenced;
    try expectTarget(recordScope(root, fields, "direct"), length, 1, &.{ 0, 1 });
    const wrapped = recordScope(root, fields, "wrapped");
    try expectTarget(recordScope(wrapped, parsed.namedType("wrapper").?, "nested"), length, 2, &.{ 0, 1 });
    const cond = &field(fields, "conditional").condition.?;
    try testing.expect(cond.equals.value.eql(.{ .boolean = true }));
    try expectTarget(root, &cond.equals.reference, 0, &.{ 0, 0 });
}

test "wiretype decimal" {
    for ([_][]const u8{ "0", "-1", "-0.000000000000000000000000000001", "123456789012345678", "0.123456789012345678" }) |input| {
        try testing.expectEqualStrings(input, W.Decimal.ofString(input).ok);
    }
    for ([_][]const u8{ "", "-", "01", "+1", "-0", "0.0", "-0.00", "1.", ".1", "1e2", "1.20", " 1", "1_2" }) |input| {
        try testing.expectEqual(W.Decimal.Error.invalid_decimal, W.Decimal.ofString(input).err);
    }
    try testing.expectEqual(W.Decimal.Error.too_many_digits, W.Decimal.ofString("1000000000000000000").err);
}
