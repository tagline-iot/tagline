//! Port of test/wiretype/decode_acceptance.ml.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const W = @import("../../wiretype.zig");
const V = @import("vectors.zig");
const J = V.json.Value;

fn hexOf(a: Allocator, bytes: []const u8) ![]const u8 {
    const out = try a.alloc(u8, bytes.len * 2);
    for (bytes, 0..) |b, i| _ = std.fmt.bufPrint(out[2 * i ..][0..2], "{x:0>2}", .{b}) catch unreachable;
    return out;
}

fn rawJson(a: Allocator, raw: W.Leaf.Raw) !J {
    return switch (raw) {
        .int => |n| .{ .intlit = try std.fmt.allocPrint(a, "{d}", .{n}) },
        .bool => |b| .{ .bool = b },
        .bytes => |s| .{ .string = try hexOf(a, s) },
    };
}

fn leafJson(a: Allocator, leaf: W.Leaf) !J {
    var m: std.ArrayList(J.Member) = .empty;
    try m.append(a, .{ .key = "path", .value = .{ .string = leaf.path } });
    try m.append(a, .{ .key = "raw", .value = try rawJson(a, leaf.raw) });
    if (leaf.normalization) |n| {
        try m.append(a, .{ .key = "decimal", .value = .{ .string = n.decimal } });
        try m.append(a, .{ .key = "double_bits", .value = .{ .string = try std.fmt.allocPrint(a, "{x:0>16}", .{@as(u64, @bitCast(n.double))}) } });
        if (n.unit) |u| try m.append(a, .{ .key = "unit", .value = .{ .string = u } });
        if (n.symbol) |s| try m.append(a, .{ .key = "symbol", .value = .{ .string = s } });
    }
    return .{ .assoc = m.items };
}

fn resultJson(a: Allocator, r: anytype) !J {
    switch (r) {
        .ok => |d| {
            const leaves = try a.alloc(J, d.leaves.len);
            for (d.leaves, leaves) |l, *o| o.* = try leafJson(a, l);
            const m = try a.dupe(J.Member, &.{ .{ .key = "leaves", .value = .{ .list = leaves } }, .{ .key = "consumed_bytes", .value = .{ .int = @intCast(d.consumed_bytes) } } });
            return .{ .assoc = m };
        },
        .err => |e| {
            const loc = e.location;
            const inner = try a.dupe(J.Member, &.{
                .{ .key = "code", .value = .{ .string = e.code() } },
                .{ .key = "path", .value = .{ .string = loc.path } },
                .{ .key = "byte_offset", .value = .{ .int = @intCast(loc.byte_offset) } },
                .{ .key = "bit_offset", .value = if (loc.bit_offset) |b| .{ .int = @intCast(b) } else .null },
            });
            return .{ .assoc = try a.dupe(J.Member, &.{.{ .key = "error", .value = .{ .assoc = inner } }}) };
        },
    }
}

fn check(a: Allocator, name: []const u8, hex: []const u8, expected: J, actual: J) !void {
    const e = try V.render(a, expected);
    const g = try V.render(a, actual);
    if (!std.mem.eql(u8, e, g)) {
        std.debug.print("{s} input {s}\nexpected {s}\nactual   {s}\n", .{ name, hex, e, g });
        return error.TestUnexpectedResult;
    }
}

fn valueLeaves(a: Allocator, out: *std.ArrayList(J), path: []const u8, v: W.Value) !void {
    switch (v) {
        .int => |n| try out.append(a, try scalar(a, path, .{ .int = n })),
        .bool => |b| try out.append(a, try scalar(a, path, .{ .bool = b })),
        .bytes => |s| try out.append(a, try scalar(a, path, .{ .bytes = s })),
        .record => |fields| for (fields) |f| {
            const child = if (path.len == 0) f.name else try std.fmt.allocPrint(a, "{s}.{s}", .{ path, f.name });
            try valueLeaves(a, out, child, f.value);
        },
        .array => |items| for (items, 0..) |item, i| try valueLeaves(a, out, try std.fmt.allocPrint(a, "{s}[{d}]", .{ path, i }), item),
    }
}

fn scalar(a: Allocator, path: []const u8, raw: W.Leaf.Raw) !J {
    return .{ .assoc = try a.dupe(J.Member, &.{ .{ .key = "path", .value = .{ .string = path } }, .{ .key = "raw", .value = try rawJson(a, raw) } }) };
}

fn checkDecode(a: Allocator, name: []const u8, schema: *const W.Schema, input: []const u8) !@TypeOf(W.Interp.decode(undefined, undefined, undefined) catch unreachable) {
    const result = try W.Interp.decode(a, schema, input);
    switch (result) {
        .err => {},
        .ok => |d| {
            try testing.expect(d.leaves.len <= W.Schema.max_leaves);
            const raw = try a.alloc(J, d.leaves.len);
            for (d.leaves, raw) |l, *o| o.* = try scalar(a, l.path, l.raw);
            var from_value: std.ArrayList(J) = .empty;
            try valueLeaves(a, &from_value, "", d.value);
            try check(a, name, try hexOf(a, input), .{ .list = raw }, .{ .list = from_value.items });
        },
    }
    return result;
}

fn schemaOf(a: Allocator, name: []const u8, input: []const u8) !W.Schema {
    return switch (try W.Schema.ofString(a, input)) {
        .ok => |s| s,
        .err => |e| {
            std.debug.print("{s} descriptor: {f}\n", .{ name, e });
            return error.TestUnexpectedResult;
        },
    };
}

fn fuzz(a: Allocator, random: std.Random, name: []const u8, schema: *const W.Schema) !void {
    const max_length = schema.document.max_length;
    for (0..128) |sample| {
        var round = std.heap.ArenaAllocator.init(testing.allocator);
        defer round.deinit();
        const length = switch (sample) {
            0 => 0,
            1 => max_length,
            2 => max_length + 1,
            else => random.uintLessThan(usize, max_length + 1),
        };
        const input = try round.allocator().alloc(u8, length);
        random.bytes(input);
        _ = try checkDecode(round.allocator(), name, schema, input);
    }
    _ = a;
}

test "wiretype decode vectors and fuzz" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // Fixed seed (OCaml [|4; 19; 13|]; PORTING.md §10).
    var prng = std.Random.DefaultPrng.init(4_19_13);
    const random = prng.random();
    var decodes: usize = 0;
    for (V.files) |file| {
        for (try V.cases(a, file.bytes)) |case| {
            const name = V.str(case, "name");
            const kind = V.str(case, "kind");
            const expect = V.member(case, "expect");
            if (std.mem.eql(u8, kind, "decode")) {
                decodes += 1;
                const schema = try schemaOf(a, name, try V.toJson(a, V.member(case, "schema")));
                const hex = V.str(case, "hex");
                const actual = try resultJson(a, try checkDecode(a, name, &schema, try V.unhex(a, hex)));
                try check(a, name, hex, expect, actual);
                try fuzz(a, random, name, &schema);
            } else if (std.mem.eql(u8, kind, "encode")) {
                const schema = try schemaOf(a, name, try V.toJson(a, V.member(case, "schema")));
                try fuzz(a, random, name, &schema);
            } else if (std.mem.eql(u8, kind, "descriptor")) {
                if (V.member(expect, "canonical") != .null) {
                    const schema = try schemaOf(a, name, V.str(case, "input"));
                    try fuzz(a, random, name, &schema);
                }
            } else return error.TestUnexpectedResult;
        }
    }
    try testing.expect(decodes > 0);
}
