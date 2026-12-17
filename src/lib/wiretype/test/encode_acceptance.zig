//! Port of test/wiretype/encode_acceptance.ml.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const W = @import("../../wiretype.zig");
const V = @import("vectors.zig");
const J = V.json.Value;
const Value = W.Value;

fn hexOf(a: Allocator, bytes: []const u8) ![]const u8 {
    const out = try a.alloc(u8, bytes.len * 2);
    for (bytes, 0..) |b, i| _ = std.fmt.bufPrint(out[2 * i ..][0..2], "{x:0>2}", .{b}) catch unreachable;
    return out;
}

fn schemaOf(a: Allocator, input: []const u8) !W.Schema {
    return switch (try W.Schema.ofString(a, input)) {
        .ok => |s| s,
        .err => |e| {
            std.debug.print("{f}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
}

/// `result`: "hex …" or the printed encode error.
fn resultText(a: Allocator, r: anytype) ![]const u8 {
    return switch (r) {
        .ok => |bytes| std.fmt.allocPrint(a, "hex {s}", .{try hexOf(a, bytes)}),
        .err => |e| std.fmt.allocPrint(a, "{f}", .{e}),
    };
}

fn check(name: []const u8, expected: []const u8, actual: []const u8) !void {
    if (!std.mem.eql(u8, expected, actual)) {
        std.debug.print("{s}\nexpected {s}\nactual   {s}\n", .{ name, expected, actual });
        return error.TestUnexpectedResult;
    }
}

fn decode(a: Allocator, name: []const u8, schema: *const W.Schema, bytes: []const u8) !W.Interp.Decoded {
    return switch (try W.Interp.decode(a, schema, bytes)) {
        .ok => |d| d,
        .err => |e| {
            std.debug.print("{s} input {s}: {f}\n", .{ name, try hexOf(a, bytes), e });
            return error.TestUnexpectedResult;
        },
    };
}

fn valueJson(a: Allocator, v: Value) !J {
    return switch (v) {
        .int => |n| .{ .intlit = try std.fmt.allocPrint(a, "{d}", .{n}) },
        .bool => |b| .{ .bool = b },
        .bytes => |s| .{ .string = try hexOf(a, s) },
        .record => |fields| blk: {
            const out = try a.alloc(J.Member, fields.len);
            for (fields, out) |f, *o| o.* = .{ .key = f.name, .value = try valueJson(a, f.value) };
            break :blk .{ .assoc = out };
        },
        .array => |items| blk: {
            const out = try a.alloc(J, items.len);
            for (items, out) |i, *o| o.* = try valueJson(a, i);
            break :blk .{ .list = out };
        },
    };
}

fn renderValue(a: Allocator, v: Value) ![]const u8 {
    return V.json.toString(a, try valueJson(a, v));
}

fn checkBytes(a: Allocator, name: []const u8, schema: *const W.Schema, bytes: []const u8) !void {
    const decoded = try decode(a, name, schema, bytes);
    const expected = try std.fmt.allocPrint(a, "hex {s}", .{try hexOf(a, bytes[0..decoded.consumed_bytes])});
    try check(name, expected, try resultText(a, try W.Interp.encode(a, schema, decoded.value)));
}

fn checkValue(a: Allocator, name: []const u8, schema: *const W.Schema, value: Value) !W.Interp.Decoded {
    const bytes = switch (try W.Interp.encode(a, schema, value)) {
        .ok => |b| b,
        .err => |e| {
            std.debug.print("{s} input {s}: {f}\n", .{ name, try renderValue(a, value), e });
            return error.TestUnexpectedResult;
        },
    };
    const decoded = try decode(a, name, schema, bytes);
    try check(name, try renderValue(a, value), try renderValue(a, decoded.value));
    try checkBytes(a, name, schema, bytes);
    return decoded;
}

fn inputs(a: Allocator, case: J) ![]const W.Leaf.Input {
    const leaves = V.member(case, "leaves").list;
    const out = try a.alloc(W.Leaf.Input, leaves.len);
    for (leaves, out) |leaf, *o| {
        const raw: W.Leaf.Raw = switch (V.member(leaf, "raw")) {
            .int => |n| .{ .int = n },
            .intlit => |s| .{ .int = try std.fmt.parseInt(i64, s, 10) },
            .bool => |b| .{ .bool = b },
            .string => |hex| .{ .bytes = try V.unhex(a, hex) },
            else => return error.TestUnexpectedResult,
        };
        o.* = .{ .path = V.str(leaf, "path"), .raw = raw };
    }
    return out;
}

fn toValueThenEncode(a: Allocator, schema: *const W.Schema, leaves: []const W.Leaf.Input) !W.@"Result"([]const u8, W.EncodeError) {
    return switch (try W.Leaf.toValue(a, schema, leaves)) {
        .ok => |v| W.Interp.encode(a, schema, v),
        .err => |e| .{ .err = e },
    };
}

fn vector(a: Allocator, name: []const u8, schema: *const W.Schema, case: J) !void {
    const expect = V.member(case, "expect");
    const err = V.member(expect, "error");
    const expected = if (err == .null)
        try std.fmt.allocPrint(a, "hex {s}", .{V.str(expect, "hex")})
    else blk: {
        var buf: std.Io.Writer.Allocating = .init(a);
        try buf.writer.print("{s} at ", .{V.str(err, "code")});
        try @import("../../compat/ocaml_fmt.zig").writeEscapedString(&buf.writer, V.str(err, "path"));
        break :blk buf.written();
    };
    const leaves = try inputs(a, case);
    const actual = try toValueThenEncode(a, schema, leaves);
    const description = try std.fmt.allocPrint(a, "{s} input {s}", .{ name, try V.toJson(a, V.member(case, "leaves")) });
    try check(description, expected, try resultText(a, actual));
    switch (actual) {
        .err => {
            const leaf_only: W.@"Result"([]const u8, W.EncodeError) = switch (try W.Leaf.toValue(a, schema, leaves)) {
                .ok => .{ .ok = "" },
                .err => |e| .{ .err = e },
            };
            try check(description, expected, try resultText(a, leaf_only));
        },
        .ok => |bytes| {
            const decoded = try decode(a, name, schema, bytes);
            const value = (try W.Leaf.toValue(a, schema, leaves)).ok;
            try check(name, try renderValue(a, decoded.value), try renderValue(a, value));
            try checkBytes(a, name, schema, bytes);
        },
    }
}

test "wiretype encode vectors" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var count: usize = 0;
    for (V.files) |file| {
        for (try V.cases(a, file.bytes)) |case| {
            const name = V.str(case, "name");
            const kind = V.str(case, "kind");
            if (std.mem.eql(u8, kind, "encode")) {
                count += 1;
                const schema = try schemaOf(a, try V.toJson(a, V.member(case, "schema")));
                try vector(a, name, &schema, case);
            } else if (std.mem.eql(u8, kind, "decode") and V.member(V.member(case, "expect"), "error") == .null) {
                const schema = try schemaOf(a, try V.toJson(a, V.member(case, "schema")));
                try checkBytes(a, name, &schema, try V.unhex(a, V.str(case, "hex")));
            }
        }
    }
    try testing.expect(count > 0);
}

test "wiretype encode tree edges" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const schema = try schemaOf(a,
        \\{"format":"wiretype/1","id":"tree-edges","version":1,
        \\ "byte_order":"big","max_length":16,
        \\ "fields":[
        \\   {"name":"n","type":{"kind":"uint","bits":8},"constant":2},
        \\   {"name":"items","type":{"kind":"array","count_field":"n","max_count":3,
        \\     "of":{"kind":"record","ref":"item"}}},
        \\   {"name":"fixed","type":{"kind":"array","count":1,"max_count":1,
        \\     "of":{"kind":"bool"}}}],
        \\ "types":{"item":{"fields":[
        \\   {"name":"constant","type":{"kind":"uint","bits":8},"constant":171}]}}}
    );
    const item: Value = .{ .record = &.{} };
    const E = struct {
        fn encode(aa: Allocator, s: *const W.Schema, items: []const Value, fixed: []const Value) ![]const u8 {
            const v: Value = .{ .record = &.{ .{ .name = "items", .value = .{ .array = items } }, .{ .name = "fixed", .value = .{ .array = fixed } } } };
            return resultText(aa, try W.Interp.encode(aa, s, v));
        }
        fn leafOnly(aa: Allocator, s: *const W.Schema, leaves: []const W.Leaf.Input) ![]const u8 {
            return switch (try W.Leaf.toValue(aa, s, leaves)) {
                .ok => "hex ",
                .err => |e| std.fmt.allocPrint(aa, "{f}", .{e}),
            };
        }
    };
    const t: Value = .{ .bool = true };
    const f: Value = .{ .bool = false };
    try check("tree-only constant array elements", "hex 02abab01", try E.encode(a, &schema, &.{ item, item }, &.{t}));
    try check("constant derived target disagreement", "inconsistent_length at \"n\"", try E.encode(a, &schema, &.{item}, &.{t}));
    try check("surplus fixed tree elements", "inconsistent_length at \"fixed\"", try E.encode(a, &schema, &.{ item, item }, &.{ t, f }));
    try check("constant leaf with wrong kind", "unexpected_value at \"n\"", try E.leafOnly(a, &schema, &.{.{ .path = "n", .raw = .{ .bool = false } }}));
    try check("surplus fixed leaf index", "unexpected_value at \"fixed[12345678901234567890]\"", try E.leafOnly(a, &schema, &.{.{ .path = "fixed[12345678901234567890]", .raw = .{ .bool = false } }}));
}

test "wiretype encode generated round trips" {
    // Fixed seed (OCaml [|5; 31; 120|]; PORTING.md §10).
    var prng = std.Random.DefaultPrng.init(5_31_120);
    const random = prng.random();
    for (0..256) |sample| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const endian = if (random.boolean()) "big" else "little";
        const fixed = random.uintLessThan(usize, 5);
        const maximum = 1 + random.uintLessThan(usize, 8);
        const schema = try schemaOf(a, try std.fmt.allocPrint(a,
            \\{{"format":"wiretype/1","id":"round-trip","version":1,
            \\  "byte_order":"{s}","max_length":128,"trailing":"reject",
            \\  "fields":[
            \\    {{"name":"flag","type":{{"kind":"bool"}}}},
            \\    {{"name":"head","type":{{"kind":"bits","bits":8,"order":"lsb_first","fields":[
            \\      {{"name":"n","type":{{"kind":"uint","bits":4}}}},
            \\      {{"name":"reserved","type":{{"kind":"uint","bits":4}},"constant":0}}]}}}},
            \\    {{"name":"data","type":{{"kind":"bytes","length_field":"head.n","max_length":{d}}}}},
            \\    {{"name":"items","type":{{"kind":"array","count_field":"head.n","max_count":{d},
            \\      "of":{{"kind":"record","ref":"item"}}}}}},
            \\    {{"name":"optional","when":{{"field":"flag","equals":true}},
            \\      "type":{{"kind":"bytes","length":{d}}}}},
            \\    {{"name":"choice","type":{{"kind":"switch","on":"flag",
            \\      "cases":[{{"value":true,"type":{{"kind":"uint","bits":24}}}}],
            \\      "default":{{"kind":"bool"}}}}}},
            \\    {{"name":"tail","type":{{"kind":"array","until_end":true,"max_count":8,
            \\      "of":{{"kind":"int","bits":16}}}}}}],
            \\  "types":{{"item":{{"fields":[
            \\    {{"name":"length","type":{{"kind":"uint","bits":8}}}},
            \\    {{"name":"payload","type":{{"kind":"bytes","length_field":"length","max_length":4}}}},
            \\    {{"name":"signed","type":{{"kind":"int","bits":16}},"min":-250,"max":250}}]}}}}}}
        , .{ endian, maximum, maximum, fixed }));
        const G = struct {
            fn bytes(aa: Allocator, r: std.Random, n: usize) !Value {
                const s = try aa.alloc(u8, n);
                r.bytes(s);
                return .{ .bytes = s };
            }
            fn integer(r: std.Random, s: usize, lower: i64, upper: i64) Value {
                return .{ .int = switch (s % 7) {
                    0 => lower,
                    1 => upper,
                    else => r.intRangeAtMost(i64, lower, upper),
                } };
            }
        };
        const flag = sample % 2 == 0;
        const n: usize = if (sample % 4 == 0) 0 else random.uintLessThan(usize, maximum + 1);
        const items = try a.alloc(Value, n);
        for (items, 0..) |*it, index| {
            const length = (sample + index) % 5;
            const members = try a.dupe(Value.Member, &.{
                .{ .name = "length", .value = .{ .int = @intCast(length) } },
                .{ .name = "payload", .value = try G.bytes(a, random, length) },
                .{ .name = "signed", .value = G.integer(random, sample, -250, 250) },
            });
            it.* = .{ .record = members };
        }
        var fields: std.ArrayList(Value.Member) = .empty;
        try fields.append(a, .{ .name = "flag", .value = .{ .bool = flag } });
        try fields.append(a, .{ .name = "head", .value = .{ .record = try a.dupe(Value.Member, &.{ .{ .name = "n", .value = .{ .int = @intCast(n) } }, .{ .name = "reserved", .value = .{ .int = 0 } } }) } });
        try fields.append(a, .{ .name = "data", .value = try G.bytes(a, random, n) });
        try fields.append(a, .{ .name = "items", .value = .{ .array = items } });
        if (flag) try fields.append(a, .{ .name = "optional", .value = try G.bytes(a, random, fixed) });
        try fields.append(a, .{ .name = "choice", .value = if (flag) G.integer(random, sample, 0, 0xffffff) else .{ .bool = random.boolean() } });
        const tail = try a.alloc(Value, sample % 9);
        for (tail) |*t| t.* = G.integer(random, sample, -32768, 32767);
        try fields.append(a, .{ .name = "tail", .value = .{ .array = tail } });
        const value: Value = .{ .record = fields.items };
        const name = try std.fmt.allocPrint(a, "generated sample {d}", .{sample});
        const decoded = try checkValue(a, name, &schema, value);
        var leaves: std.ArrayList(W.Leaf.Input) = .empty;
        var i = decoded.leaves.len;
        while (i > 0) {
            i -= 1;
            const l = decoded.leaves[i];
            if (std.mem.startsWith(u8, l.path, "head.") or std.mem.endsWith(u8, l.path, ".length")) continue;
            try leaves.append(a, .{ .path = l.path, .raw = l.raw });
        }
        const actual = switch (try W.Leaf.toValue(a, &schema, leaves.items)) {
            .ok => |rebuilt| try renderValue(a, rebuilt),
            .err => |e| try std.fmt.allocPrint(a, "{f}", .{e}),
        };
        try check(name, try renderValue(a, value), actual);
    }
}
