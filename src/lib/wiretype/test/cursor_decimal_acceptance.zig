//! Port of test/wiretype/cursor_decimal_acceptance.ml.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const W = @import("../../wiretype.zig");
const V = @import("vectors.zig");
const Buffer = @import("../../compat/buffer.zig");
const Reader = W.Reader;
const Writer = W.Writer;
const Decimal = W.Decimal;
const eql = @import("../../compat/equal.zig").eql;

fn pos(byte: usize, bit: ?usize) Reader.Position {
    return .{ .byte_offset = byte, .bit_offset = bit };
}

test "wiretype cursor integers" {
    const gpa = testing.allocator;
    for ([_]usize{ 8, 16, 24, 32, 40, 48 }) |bits| {
        const bytes = bits / 8;
        const limit = @as(i64, 1) << @intCast(bits - 1);
        var zeros: [6]u8 = @splat(0);
        var ones: [6]u8 = @splat(0xff);
        const Case = struct { signed: bool, raw: i64, big: [6]u8 };
        var cases: [5]Case = undefined;
        // big-endian images of the five values, built from the prefix bytes
        inline for (.{ .{ false, 0, 0x00, false }, .{ false, -2, 0xff, false }, .{ true, 0, 0x80, true }, .{ true, 1, 0x7f, true }, .{ true, -1, 0xff, false } }, 0..) |spec, k| {
            var img: [6]u8 = undefined;
            if (spec[3]) {
                img[0] = spec[2];
                @memcpy(img[1..bytes], (if (spec[2] == 0x80) zeros else ones)[0 .. bytes - 1]);
            } else {
                @memcpy(img[0 .. bytes - 1], (if (spec[2] == 0) zeros else ones)[0 .. bytes - 1]);
                img[bytes - 1] = spec[2];
            }
            const raw: i64 = switch (k) {
                0 => 0,
                1 => (@as(i64, 1) << @intCast(bits)) - 1,
                2 => -limit,
                3 => limit - 1,
                else => -1,
            };
            cases[k] = .{ .signed = spec[0], .raw = raw, .big = img };
        }
        for ([_]W.Schema.ByteOrder{ .big, .little }) |endian| {
            for (cases) |c| {
                var expected: [7]u8 = undefined;
                expected[0] = '#';
                for (0..bytes) |i| expected[1 + i] = if (endian == .big) c.big[i] else c.big[bytes - 1 - i];
                var buffer = Buffer.init(gpa);
                defer buffer.deinit();
                var writer = Writer.init(&buffer);
                _ = (try writer.writeBytes("#")).ok;
                _ = (try writer.writeInt(endian, bits, c.signed, c.raw)).ok;
                try testing.expectEqualSlices(u8, expected[0 .. bytes + 1], buffer.contents());
                var reader = Reader.init(buffer.contents());
                try testing.expectEqualStrings("#", reader.readBytes(1).ok);
                try testing.expectEqual(c.raw, reader.readInt(endian, bits, c.signed).ok);
                try testing.expectEqual(@as(usize, 0), reader.remaining());
                try testing.expect(eql(reader.position(), pos(bytes + 1, null)));
                try testing.expect(eql(writer.position(), pos(bytes + 1, null)));
                const out_of_range: i64 = if (c.signed) limit else -1;
                try testing.expect(eql(try writer.writeInt(endian, bits, c.signed, out_of_range), W.Result(void, Writer.Error){ .err = .{ .out_of_range = pos(bytes + 1, null) } }));
                try testing.expectEqualSlices(u8, expected[0 .. bytes + 1], buffer.contents());
                try testing.expect(eql(reader.readInt(endian, bits, c.signed), W.Result(i64, Reader.Error){ .err = .{ .truncated = pos(bytes + 1, null) } }));
                try testing.expect(eql(reader.position(), pos(bytes + 1, null)));
            }
        }
    }
}

test "wiretype cursor groups" {
    const gpa = testing.allocator;
    const rows = [_]struct { usize, []const u8, []const u8, []const u8, []const u8 }{
        .{ 8, "be", "be", "f5", "f5" },
        .{ 16, "bffe", "febf", "fff5", "f5ff" },
        .{ 24, "bffffe", "feffbf", "fffff5", "f5ffff" },
        .{ 32, "bffffffe", "feffffbf", "fffffff5", "f5ffffff" },
    };
    for (rows) |row| {
        const bits = row[0];
        const first: Reader.BitField = .{ .bits = 3, .signed = false };
        const second: Reader.BitField = .{ .bits = bits - 3, .signed = true };
        const variants = [_]struct { W.Schema.ByteOrder, W.Schema.BitOrder, []const u8, usize, usize }{
            .{ .big, .msb_first, row[1], 0, 3 },
            .{ .little, .msb_first, row[2], 0, 3 },
            .{ .big, .lsb_first, row[3], bits - 3, 0 },
            .{ .little, .lsb_first, row[4], bits - 3, 0 },
        };
        for (variants) |vr| {
            const endian, const order, const expected, const first_bit, const second_bit = vr;
            var buffer = Buffer.init(gpa);
            defer buffer.deinit();
            try buffer.addByte('#');
            var writer = Writer.init(&buffer);
            _ = (try writer.writeGroup(endian, order, bits, &.{ .{ .field = first, .value = 5 }, .{ .field = second, .value = -2 } })).ok;
            const encoded = try gpa.dupe(u8, buffer.contents());
            defer gpa.free(encoded);
            var hex_buf: [10]u8 = undefined;
            const hex = std.fmt.bufPrint(&hex_buf, "{x}", .{encoded}) catch unreachable;
            var want_buf: [10]u8 = undefined;
            try testing.expectEqualStrings(std.fmt.bufPrint(&want_buf, "23{s}", .{expected}) catch unreachable, hex);
            var reader = Reader.init(encoded);
            _ = reader.readBytes(1).ok;
            var out: [2]Reader.Member = undefined;
            const members = reader.readGroup(endian, order, bits, &.{ first, second }, &out).ok;
            try testing.expect(eql(members[0], Reader.Member{ .value = 5, .position = pos(1, first_bit) }));
            try testing.expect(eql(members[1], Reader.Member{ .value = -2, .position = pos(1, second_bit) }));
            var truncated = Reader.init(encoded[0 .. encoded.len - 1]);
            _ = truncated.readBytes(1).ok;
            try testing.expect(eql(truncated.readGroup(endian, order, bits, &.{ first, second }, &out).err, Reader.Error{ .truncated = pos(1, null) }));
            try testing.expect(eql(truncated.position(), pos(1, null)));
            try testing.expect(eql(truncated.readGroup(endian, order, bits, &.{first}, &out).err, Reader.Error{ .invalid_layout = pos(1, null) }));
            const end = encoded.len;
            try testing.expect(eql((try writer.writeGroup(endian, order, bits, &.{ .{ .field = first, .value = 5 }, .{ .field = second, .value = std.math.maxInt(i64) } })).err, Writer.Error{ .out_of_range = pos(end, second_bit) }));
            try testing.expect(eql((try writer.writeGroup(endian, order, bits, &.{.{ .field = first, .value = 5 }})).err, Writer.Error{ .invalid_layout = pos(end, null) }));
            try testing.expectEqualSlices(u8, encoded, buffer.contents());
        }
    }
}

test "wiretype cursor invalid requests" {
    const start = pos(0, null);
    var reader = Reader.init("abc");
    try testing.expect(eql(reader.readBytes(std.math.minInt(i64)).err, Reader.Error{ .invalid_length = start }));
    try testing.expect(eql(reader.readBytes(std.math.maxInt(i64)).err, Reader.Error{ .truncated = start }));
    try testing.expect(eql(reader.readInt(.big, std.math.maxInt(usize), true).err, Reader.Error{ .invalid_width = start }));
    try testing.expect(eql(reader.position(), start));
    var buffer = Buffer.init(testing.allocator);
    defer buffer.deinit();
    var writer = Writer.init(&buffer);
    try testing.expect(eql((try writer.writeInt(.big, 0, false, 0)).err, Writer.Error{ .invalid_width = start }));
    try testing.expect(eql((try writer.writeGroup(.big, .msb_first, 48, &.{})).err, Writer.Error{ .invalid_width = start }));
    try testing.expectEqualStrings("", buffer.contents());
}

test "wiretype scalar decimal vectors" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var count: usize = 0;
    for (try V.cases(a, @embedFile("vectors/scalars.json"))) |case| {
        if (!std.mem.eql(u8, V.str(case, "kind"), "decode")) continue;
        const leaves = V.member(V.member(case, "expect"), "leaves");
        if (leaves == .null) continue;
        const schema = (try W.Schema.ofString(a, try V.toJson(a, V.member(case, "schema")))).ok;
        for (leaves.list) |leaf| {
            const path = V.str(leaf, "path");
            const field = for (schema.document.fields) |*f| {
                if (std.mem.eql(u8, f.name, path)) break f;
            } else null;
            const expected = V.member(leaf, "decimal");
            if (field == null or expected != .string) continue;
            const m = field.?.numeric.?;
            const raw: i64 = switch (V.member(leaf, "raw")) {
                .int => |n| n,
                .intlit => |s| try std.fmt.parseInt(i64, s, 10),
                else => return error.TestUnexpectedResult,
            };
            const n = (try Decimal.normalize(a, raw, m.scale, m.offset)).ok;
            try testing.expectEqualStrings(expected.string, n.decimal);
            try testing.expectEqualStrings(V.str(leaf, "double_bits"), try std.fmt.allocPrint(a, "{x:0>16}", .{@as(u64, @bitCast(n.double))}));
            count += 1;
        }
    }
    try testing.expect(count >= 7);
}

/// Slow reference: fixed-point int64 formatted with `places` places.
fn referenceDecimal(a: Allocator, places: usize, coefficient: i64) ![]const u8 {
    const factor: i64 = std.math.pow(i64, 10, @intCast(places));
    const magnitude: i64 = @intCast(@abs(coefficient));
    const integer = @divTrunc(magnitude, factor);
    const fraction = @rem(magnitude, factor);
    const sign = if (coefficient < 0) "-" else "";
    if (fraction == 0) return std.fmt.allocPrint(a, "{s}{d}", .{ sign, integer });
    var digits_buf: [8]u8 = undefined;
    const digits = std.fmt.bufPrint(&digits_buf, "{d:0>[1]}", .{ @as(u64, @intCast(fraction)), places }) catch unreachable;
    var length = places;
    while (digits[length - 1] == '0') length -= 1;
    return std.fmt.allocPrint(a, "{s}{d}.{s}", .{ sign, integer, digits[0..length] });
}

test "wiretype decimal property" {
    // Fixed seed (OCaml [|0x57495245; 3|]; PORTING.md §10).
    var prng = std.Random.DefaultPrng.init(0x57495245_3);
    const random = prng.random();
    for (0..5000) |_| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const raw: i64 = random.intRangeAtMost(i64, -256, 256);
        const scale_c: i64 = random.intRangeAtMost(i64, -1_000_000, 1_000_000);
        const offset_c: i64 = random.intRangeAtMost(i64, -1_000_000, 1_000_000);
        const scale_places = random.uintLessThan(usize, 7);
        const offset_places = random.uintLessThan(usize, 7);
        const places = @max(scale_places, offset_places);
        var increment = scale_c * std.math.pow(i64, 10, @intCast(places - scale_places));
        if (raw < 0) increment = -increment;
        var sum = offset_c * std.math.pow(i64, 10, @intCast(places - offset_places));
        for (0..@abs(raw)) |_| sum += increment;
        const scale = try referenceDecimal(a, scale_places, scale_c);
        const offset = try referenceDecimal(a, offset_places, offset_c);
        const expected = try referenceDecimal(a, places, sum);
        const n = (try Decimal.normalize(a, raw, Decimal.ofString(scale).ok, Decimal.ofString(offset).ok)).ok;
        try testing.expectEqualStrings(expected, n.decimal);
        try testing.expectEqual(@as(u64, @bitCast(try std.fmt.parseFloat(f64, expected))), @as(u64, @bitCast(n.double)));
    }
}

test "wiretype decimal wide" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const scale = Decimal.ofString("999999999999999999").ok;
    const offset = Decimal.ofString("0.000000000000000001").ok;
    try testing.expectEqualStrings("281474976710654999718525023289345.000000000000000001", (try Decimal.normalize(a, 0xffff_ffff_ffff, scale, offset)).ok.decimal);
    try testing.expectEqual(Decimal.NormalizeError.raw_out_of_range, (try Decimal.normalize(a, std.math.minInt(i64), scale, offset)).err);
}
