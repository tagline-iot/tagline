//! Port of test/wiretype/hardening_acceptance.ml.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const W = @import("../../wiretype.zig");
const V = @import("vectors.zig");

fn errorCodes(a: Allocator, kind: []const u8) !std.StringArrayHashMapUnmanaged(void) {
    var codes: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (V.files) |file| for (try V.cases(a, file.bytes)) |case| {
        if (!std.mem.eql(u8, V.str(case, "kind"), kind)) continue;
        const err = V.member(V.member(case, "expect"), "error");
        if (err != .null) try codes.put(a, V.str(err, "code"), {});
    };
    return codes;
}

fn checkCoverage(a: Allocator, kind: []const u8, comptime E: type) !void {
    var actual = try errorCodes(a, kind);
    const names = std.meta.fieldNames(E);
    try testing.expectEqual(names.len, actual.count());
    for (names) |n| if (!actual.contains(n)) {
        std.debug.print("{s} vector errors: missing {s}\n", .{ kind, n });
        return error.TestUnexpectedResult;
    };
}

test "wiretype hardening coverage" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try checkCoverage(a, "descriptor", W.DescriptorError.Kind);
    try checkCoverage(a, "decode", W.DecodeError.Kind);
    try checkCoverage(a, "encode", W.EncodeError.Kind);
}

test "wiretype hardening hostile inputs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const depth = 100_000;
    const nested = try std.mem.concat(a, u8, &.{ &@as([depth]u8, @splat('[')), "null", &@as([depth]u8, @splat(']')) });
    const e = (try W.Schema.ofString(a, nested)).err;
    try testing.expectEqual(W.DescriptorError.Kind.invalid_value, e.kind);
    try testing.expectEqualStrings("", e.pointer);
    const literal = try std.mem.concat(a, u8, &.{ "0.", &@as([60_000]u8, @splat('0')), "1" });
    const scale = W.Decimal.ofString(literal).ok;
    const n = (try W.Decimal.normalize(a, -1, scale, W.Decimal.zero)).ok;
    try testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ "-", literal }), n.decimal);
    try testing.expectEqual(@as(u64, 1) << 63, @as(u64, @bitCast(n.double)));
}

test "wiretype hardening repeated leaf input" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const schema = (try W.Schema.ofString(a,
        \\{"format":"wiretype/1","id":"hardening","version":1,"byte_order":"big","max_length":1,"fields":[{"name":"x","type":{"kind":"bool"}}]}
    )).ok;
    // OCaml used a cyclic list; any repetition reaches the same check.
    const inputs: [3]W.Leaf.Input = @splat(.{ .path = "x", .raw = .{ .bool = true } });
    const e = (try W.Leaf.toValue(a, &schema, &inputs)).err;
    try testing.expectEqual(W.EncodeError.Kind.duplicate_path, e.kind);
    try testing.expectEqualStrings("x", e.path);
}

test "wiretype hardening aggregate inputs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const schema = (try W.Schema.ofString(a,
        \\{"format":"wiretype/1","id":"aggregates","version":1,"byte_order":"big",
        \\ "max_length":1024,"fields":[
        \\   {"name":"rows","type":{"kind":"array","until_end":true,"max_count":4,
        \\     "of":{"kind":"bool"}}}]}
    )).ok;
    const max = W.Schema.max_leaves;
    const entries = try a.alloc(W.Leaf.Input, max + 1);
    for (entries[0..max], 0..) |*e, i| e.* = .{ .path = try std.fmt.allocPrint(a, "rows[{d}]", .{i}), .raw = .{ .bool = true } };
    const surplus = try std.fmt.allocPrint(a, "rows[{d}]", .{max});
    for ([_][3][]const u8{
        .{ surplus, "out_of_range", surplus },
        .{ "rows[0]", "duplicate_path", "rows[0]" },
        .{ "rows[00]", "unknown_path", "rows[00]" },
    }) |c| {
        entries[max] = .{ .path = c[0], .raw = .{ .bool = true } };
        const e = (try W.Leaf.toValue(a, &schema, entries)).err;
        try testing.expectEqualStrings(c[1], e.code());
        try testing.expectEqualStrings(c[2], e.path);
    }
    // OCaml used a cyclic list; counting stops past max_count either way.
    const values: [16]W.Value = @splat(.{ .bool = true });
    const e = (try W.Interp.encode(a, &schema, .{ .record = &.{.{ .name = "rows", .value = .{ .array = &values } }} })).err;
    try testing.expectEqual(W.EncodeError.Kind.out_of_range, e.kind);
    try testing.expectEqualStrings("rows", e.path);
}

fn boolFields(a: Allocator, count: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..count) |i| {
        if (i != 0) try out.append(a, ',');
        try out.print(a, "{{\"name\":\"b{d}\",\"type\":{{\"kind\":\"bool\"}}}}", .{i});
    }
    return out.items;
}

test "wiretype hardening expanded node boundary" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const S = struct {
        fn of(aa: Allocator, padding: usize) !W.Result(W.Schema, W.DescriptorError) {
            return W.Schema.ofString(aa, try std.fmt.allocPrint(aa,
                \\{{"format":"wiretype/1","id":"node-budget","version":1,"byte_order":"big",
                \\ "max_length":1024,"types":{{"row":{{"fields":[{s}]}}}},"fields":[
                \\ {{"name":"rows","type":{{"kind":"array","count":255,"max_count":255,
                \\ "of":{{"kind":"record","ref":"row"}}}}}},{s}]}}
            , .{ try boolFields(aa, 31), try boolFields(aa, padding) }));
        }
    };
    try testing.expect((try S.of(a, 31)) == .ok);
    const e = (try S.of(a, 32)).err;
    try testing.expectEqual(W.DescriptorError.Kind.limit_exceeded, e.kind);
    try testing.expectEqualStrings("/fields/32/type", e.pointer);
}
