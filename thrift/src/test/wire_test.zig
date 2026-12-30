//! Tests of the wire format against bytes from the Thrift specification.

const std = @import("std");
const testing = std.testing;
const equal = @import("equal.zig").eql;
const W = @import("../wire.zig");
const Value = W.Value;
const Buffer = W.Buffer;

fn bytes(comptime text: []const u8) *const [(text.len + 1) / 3]u8 {
    const out = comptime blk: {
        var digits: [text.len]u8 = undefined;
        var n: usize = 0;
        for (text) |c| if (c != ' ') {
            digits[n] = c;
            n += 1;
        };
        var result: [(text.len + 1) / 3]u8 = undefined;
        _ = std.fmt.hexToBytes(&result, digits[0..n]) catch unreachable;
        break :blk result;
    };
    return &out;
}

fn reader(data: []const u8) W.Reader {
    return W.reader(W.default_limits, data).ok;
}

fn expectFailure(expected: W.Error, r: *const W.Reader, result: anytype) !void {
    if (result) |_| return error.TestExpectedError else |e| switch (@as(anyerror, e)) {
        error.Decode => {
            if (!equal(expected, r.failure.?)) {
                std.debug.print("expected {any}, got {any}\n", .{ expected, r.failure.? });
                return error.TestUnexpectedResult;
            }
        },
        else => return e,
    }
}

const Vector = struct { label: []const u8, value: Value, golden: []const u8 };

// Golden bytes are derived from Apache Thrift's
// doc/specs/thrift-binary-protocol.md and doc/specs/thrift-rpc.md.
// Each label identifies the originating section.
const vectors = [_]Vector{
    .{ .label = "Binary spec / Boolean encoding, false", .value = .{ .bool = false }, .golden = bytes("00") },
    .{ .label = "Binary spec / Boolean encoding, true", .value = .{ .bool = true }, .golden = bytes("01") },
    .{ .label = "Binary spec / Integer encoding, int8", .value = .{ .byte = -128 }, .golden = bytes("80") },
    .{ .label = "Binary spec / Integer encoding, int16", .value = .{ .i16 = -2 }, .golden = bytes("ff fe") },
    .{ .label = "Binary spec / Integer encoding, int32", .value = .{ .i32 = 0x01020304 }, .golden = bytes("01 02 03 04") },
    .{ .label = "Binary spec / Integer encoding, int64", .value = .{ .i64 = @bitCast(@as(u64, 0xf102030405060708)) }, .golden = bytes("f1 02 03 04 05 06 07 08") },
    .{ .label = "Binary spec / Double encoding, -2.5", .value = .{ .double = -2.5 }, .golden = bytes("c0 04 00 00 00 00 00 00") },
    .{ .label = "Binary spec / Binary encoding, raw bytes", .value = .{ .string = "\x00\xffA" }, .golden = bytes("00 00 00 03 00 ff 41") },
    .{
        .label = "Binary spec / Struct encoding, signed field IDs and type tags",
        .value = .{ .@"struct" = &.{
            .{ .id = -1, .value = .{ .bool = true } },
            .{ .id = 2, .value = .{ .byte = -1 } },
            .{ .id = 3, .value = .{ .double = 1.0 } },
            .{ .id = 4, .value = .{ .i16 = 0 } },
            .{ .id = 5, .value = .{ .i32 = 0 } },
            .{ .id = 6, .value = .{ .i64 = 0 } },
            .{ .id = 7, .value = .{ .string = "" } },
            .{ .id = 8, .value = .{ .@"struct" = &.{} } },
        } },
        .golden = bytes("02 ff ff 01 03 00 02 ff 04 00 03 3f f0 00 00 00 00 00 00 06 00 04 00 00 " ++
            "08 00 05 00 00 00 00 0a 00 06 00 00 00 00 00 00 00 00 0b 00 07 00 00 00 " ++
            "00 0c 00 08 00 00"),
    },
    .{
        .label = "Binary spec / Map, List and Set, nested in Struct",
        .value = .{ .@"struct" = &.{
            .{ .id = 1, .value = .{ .map = .{ .key = .string, .value = .list, .pairs = &.{
                .{ .key = .{ .string = "k" }, .value = .{ .list = .{ .element = .set, .items = &.{
                    .{ .set = .{ .element = .i16, .items = &.{ .{ .i16 = 258 }, .{ .i16 = -1 } } } },
                    .{ .set = .{ .element = .i16, .items = &.{} } },
                } } } },
            } } } },
            .{ .id = 2, .value = .{ .list = .{ .element = .@"struct", .items = &.{} } } },
            .{ .id = 3, .value = .{ .set = .{ .element = .i64, .items = &.{} } } },
        } },
        .golden = bytes("0d 00 01 0b 0f 00 00 00 01 00 00 00 01 6b 0e 00 00 00 02 06 00 00 00 02 " ++
            "01 02 ff ff 06 00 00 00 00 0f 00 02 0c 00 00 00 00 0e 00 03 0a 00 00 00 " ++
            "00 00"),
    },
    .{ .label = "Binary spec / Map, empty with typed header", .value = .{ .map = .{ .key = .byte, .value = .bool, .pairs = &.{} } }, .golden = bytes("03 02 00 00 00 00") },
};

fn encodeValue(value: Value) ![]u8 {
    var b = Buffer.init(testing.allocator);
    errdefer b.deinit();
    try testing.expect((try W.writeValue(&b, value)).isOk());
    return b.toOwnedSlice();
}

/// Every proper prefix of `data` must fail with `truncated`.
fn truncationsRead(arena: std.mem.Allocator, data: []const u8, ty: W.WireType) !void {
    for (0..data.len) |length| {
        var r = reader(data[0..length]);
        if (r.readValue(arena, ty)) |_| return error.ExpectedTruncation else |e| {
            try testing.expectEqual(error.Decode, e);
            try testing.expect(r.failure.? == .truncated);
        }
        var s = reader(data[0..length]);
        if (s.skip(ty)) |_| return error.ExpectedTruncation else |_| try testing.expect(s.failure.? == .truncated);
    }
}

test "test_values" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (vectors) |v| {
        errdefer std.debug.print("vector: {s}\n", .{v.label});
        const ty = v.value.wireType();
        const encoded = try encodeValue(v.value);
        defer testing.allocator.free(encoded);
        try testing.expectEqualSlices(u8, v.golden, encoded);
        var r = reader(v.golden);
        try testing.expect(equal(try r.readValue(arena, ty), v.value));
        try testing.expectEqual(@as(usize, 0), r.remaining());
        var s = reader(v.golden);
        try s.skip(ty);
        try testing.expectEqual(@as(usize, 0), s.remaining());
        try truncationsRead(arena, v.golden, ty);
    }
    // Binary spec / IEEE 754 NaN payload bits
    const nan = bytes("7f f8 00 00 00 00 00 42");
    var r = reader(nan);
    var b = Buffer.init(testing.allocator);
    defer b.deinit();
    try W.writeDouble(&b, try r.readDouble());
    try testing.expectEqualSlices(u8, nan, b.contents());

    b.clear();
    try b.addSlice("prefix");
    const mismatch = try W.writeValue(&b, .{ .list = .{ .element = .i32, .items = &.{ .{ .i32 = 1 }, .{ .byte = 2 } } } });
    try testing.expect(equal(mismatch, .{ .err = .{ .type_mismatch = .{ .expected = .i32, .actual = .byte } } }));
    const bad_id = try W.writeValue(&b, .{ .@"struct" = &.{ .{ .id = 1, .value = .{ .bool = true } }, .{ .id = 32768, .value = .{ .bool = false } } } });
    try testing.expect(equal(bad_id, .{ .err = .{ .invalid_integer = 32768 } }));
    try testing.expectEqualStrings("prefix", b.contents());
}

test "test_messages" {
    const cases = [_]struct { W.MessageType, []const u8 }{
        .{ .call, bytes("80 01 00 01 00 00 00 03 53 3a 6d ff ff ff fe") },
        .{ .reply, bytes("80 01 00 02 00 00 00 03 53 3a 6d ff ff ff fe") },
        .{ .exception, bytes("80 01 00 03 00 00 00 03 53 3a 6d ff ff ff fe") },
        .{ .oneway, bytes("80 01 00 04 00 00 00 03 53 3a 6d ff ff ff fe") },
    };
    for (cases) |c| {
        const header: W.MessageHeader = .{ .name = "S:m", .message_type = c[0], .seqid = -2 };
        var b = Buffer.init(testing.allocator);
        defer b.deinit();
        try W.writeMessageHeader(&b, header);
        try testing.expectEqualSlices(u8, c[1], b.contents());
        try b.addByte(0);
        var r = reader(b.contents());
        try testing.expect(equal(try W.readMessageHeader(&r), header));
        try testing.expect(equal(try r.readFieldHeader(), W.FieldHeader.stop));
        try testing.expectEqual(@as(usize, 0), r.remaining());
        for (0..c[1].len) |length| {
            var p = reader(c[1][0..length]);
            try testing.expectError(error.Decode, W.readMessageHeader(&p));
            try testing.expect(p.failure.? == .truncated);
        }
    }
    var r1 = reader(bytes("00 00 00 01 6d 01 00 00 00 00"));
    try expectFailure(.non_strict_message, &r1, W.readMessageHeader(&r1));
    var r2 = reader(bytes("80 02 00 01"));
    try expectFailure(.{ .unsupported_version = @bitCast(@as(u32, 0x80020000)) }, &r2, W.readMessageHeader(&r2));
    var r3 = reader(bytes("80 01 00 05"));
    try expectFailure(.{ .unknown_message_type = 5 }, &r3, W.readMessageHeader(&r3));
    var r4 = reader(bytes("80 01 7f 01 00 00 00 00 00 00 00 00"));
    try testing.expectEqual(W.MessageType.call, (try W.readMessageHeader(&r4)).message_type);
}

test "test_application_exception" {
    const AE = W.ApplicationException;
    const cases = [_]struct { AE.Code, []const u8 }{
        .{ .unknown, "00" },                 .{ .unknown_method, "01" },
        .{ .invalid_message_type, "02" },    .{ .wrong_method_name, "03" },
        .{ .bad_sequence_id, "04" },         .{ .missing_result, "05" },
        .{ .internal_error, "06" },          .{ .protocol_error, "07" },
        .{ .invalid_transform, "08" },       .{ .invalid_protocol, "09" },
        .{ .unsupported_client_type, "0a" }, .{ .{ .other = 42 }, "2a" },
    };
    for (cases) |c| {
        var data: [18]u8 = bytes("0b 00 01 00 00 00 03 62 61 64 08 00 02 00 00 00 00 00").*;
        _ = try std.fmt.hexToBytes(data[16..17], c[1]);
        const value: AE = .{ .message = "bad", .code = c[0] };
        var b = Buffer.init(testing.allocator);
        defer b.deinit();
        try AE.write(&b, value);
        try testing.expectEqualSlices(u8, &data, b.contents());
        var r = reader(&data);
        try testing.expect(equal(try AE.read(&r), value));
        try testing.expectEqual(@as(usize, 0), r.remaining());
        for (0..data.len) |length| {
            var p = reader(data[0..length]);
            try testing.expectError(error.Decode, AE.read(&p));
            try testing.expect(p.failure.? == .truncated);
        }
    }
    const defaults: AE = .{ .message = null, .code = .unknown };
    var r = reader(bytes("08 00 01 00 00 00 20 0c 00 09 00 00"));
    try testing.expect(equal(try AE.read(&r), defaults));
    var b = Buffer.init(testing.allocator);
    defer b.deinit();
    try AE.write(&b, defaults);
    try testing.expectEqualSlices(u8, bytes("08 00 02 00 00 00 00 00"), b.contents());
}

fn findI32Field(r: *W.Reader) W.DecodeError!?i32 {
    try r.enter();
    defer r.leave();
    var found: ?i32 = null;
    while (true) switch (try r.readFieldHeader()) {
        .stop => return found,
        .field => |f| if (f.id == 2 and f.ty == .i32) {
            found = try r.readI32();
        } else try r.skip(f.ty),
    };
}

test "test_skip_fields" {
    var r = reader(bytes("0d 00 63 0b 0c 00 00 00 01 00 00 00 01 78 0f 00 01 03 00 00 00 01 80 00 " ++
        "08 00 02 01 02 03 04 00"));
    try testing.expectEqual(@as(?i32, 0x01020304), try findI32Field(&r));
    try testing.expectEqual(@as(usize, 0), r.remaining());
}

test "test_limits" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bound = try W.limits(32, 3, 2, 2);
    const zeros: [33]u8 = @splat(0);
    try testing.expect(equal(W.reader(bound, &zeros), .{ .err = .{ .limit_exceeded = .{ .limit = .frame, .maximum = 32, .actual = 33 } } }));
    const Case = struct { []const u8, W.WireType, []const u8, W.Error };
    const exceed = struct {
        fn f(limit: W.Limit, maximum: usize, actual: usize) W.Error {
            return .{ .limit_exceeded = .{ .limit = limit, .maximum = maximum, .actual = actual } };
        }
    }.f;
    const cases = [_]Case{
        .{ "string limit precedes truncation", .string, bytes("00 00 00 04"), exceed(.string_length, 3, 4) },
        .{ "negative string length", .string, bytes("ff ff ff ff"), .{ .negative_length = -1 } },
        .{ "list limit", .list, bytes("03 00 00 00 03"), exceed(.collection_length, 2, 3) },
        .{ "map limit", .map, bytes("03 03 00 00 00 03"), exceed(.collection_length, 2, 3) },
        .{ "negative set length", .set, bytes("03 80 00 00 00"), .{ .negative_length = std.math.minInt(i32) } },
        .{ "invalid element tag", .list, bytes("00 00 00 00 00"), .{ .unknown_type = 0 } },
        .{ "invalid field tag", .@"struct", bytes("ff"), .{ .unknown_type = 255 } },
        .{ "invalid bool", .bool, bytes("02"), .{ .invalid_bool = 2 } },
        .{ "nested depth", .@"struct", bytes("0c 00 01 0c 00 01 00 00 00"), exceed(.depth, 2, 3) },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c[0]});
        var r = W.reader(bound, c[2]).ok;
        try expectFailure(c[3], &r, r.readValue(arena, c[1]));
        var s = W.reader(bound, c[2]).ok;
        try expectFailure(c[3], &s, s.skip(c[1]));
    }
    var r = W.reader(bound, bytes("00")).ok;
    const nested = struct {
        fn run(x: *W.Reader) W.DecodeError!void {
            try x.enter();
            defer x.leave();
            try x.enter();
            defer x.leave();
            try x.skip(.@"struct");
        }
    }.run;
    try expectFailure(exceed(.depth, 2, 3), &r, nested(&r));
    try testing.expectEqual(@as(usize, 0), r.position());
    var e = W.reader(bound, bytes("0b 00 00 00 02 00 00 00 03 61 62 63 00 00 00 00")).ok;
    try testing.expect(equal(try e.readValue(arena, .list), Value{ .list = .{ .element = .string, .items = &.{ .{ .string = "abc" }, .{ .string = "" } } } }));
}

fn feedOk(t: *W.Frame.Decoder, input: []const u8, offset: usize) !W.Frame.Step {
    return (try t.feed(input, offset)).ok;
}

fn expectFrame(step: W.Frame.Step, payload: []const u8, next_offset: usize) !void {
    try testing.expect(step == .frame);
    try testing.expectEqualSlices(u8, payload, step.frame.payload);
    try testing.expectEqual(next_offset, step.frame.next_offset);
}

test "test_frames" {
    const gpa = testing.allocator;
    const lim = try W.limits(3, 3, 2, 2);
    const data = bytes("00 00 00 03 70 61 79");
    const framed = (try W.Frame.encode(gpa, lim, "pay")).ok;
    defer gpa.free(framed);
    try testing.expectEqualSlices(u8, data, framed);
    const empty = bytes("00 00 00 00");
    const framed_empty = (try W.Frame.encode(gpa, lim, "")).ok;
    defer gpa.free(framed_empty);
    try testing.expectEqualSlices(u8, empty, framed_empty);
    for (1..data.len) |split| {
        var t = W.Frame.create(gpa, lim);
        defer t.deinit();
        try testing.expect(try feedOk(&t, data[0..split], 0) == .need_more);
        const eof = t.finish();
        try testing.expect(eof == .err and eof.err == .truncated);
        try expectFrame(try feedOk(&t, data[split..], 0), "pay", data.len - split);
        try testing.expect(t.finish().isOk());
    }
    const multi = "x" ++ empty ++ data ++ empty;
    var t = W.Frame.create(gpa, lim);
    defer t.deinit();
    try expectFrame(try feedOk(&t, multi, 1), "", 5);
    try expectFrame(try feedOk(&t, multi, 5), "pay", 12);
    try expectFrame(try feedOk(&t, multi, 12), "", 16);
    try testing.expect(t.finish().isOk());
    const too_large: W.Error = .{ .limit_exceeded = .{ .limit = .frame, .maximum = 3, .actual = 4 } };
    try testing.expect(equal(try W.Frame.encode(gpa, lim, "long"), .{ .err = too_large }));
    var u = W.Frame.create(gpa, lim);
    defer u.deinit();
    try testing.expect(try feedOk(&u, bytes("00 00 00"), 0) == .need_more);
    try testing.expect(equal(try u.feed(bytes("04"), 0), .{ .err = too_large }));
    try testing.expect(equal(try u.feed(data, 0), .{ .err = too_large }));
    try testing.expect(equal(u.finish(), .{ .err = too_large }));
    var v = W.Frame.create(gpa, lim);
    defer v.deinit();
    try testing.expect(equal(try v.feed(bytes("ff ff ff ff"), 0), .{ .err = .{ .negative_length = -1 } }));
}

/// Runs every decoder over `data`, which may be any bytes: a decoder must
/// reject what it cannot read with `error.Decode`, never crash.
fn exercise(arena: std.mem.Allocator, data: []const u8) !void {
    for (vectors) |v| {
        var r = reader(data);
        _ = r.readValue(arena, v.value.wireType()) catch |e| if (e == error.OutOfMemory) return e;
        var s = reader(data);
        s.skip(v.value.wireType()) catch |err| switch (err) {
            error.Decode => {},
        };
    }
    var m = reader(data);
    _ = W.readMessageHeader(&m) catch |err| switch (err) {
        error.Decode => {},
    };
    var a = reader(data);
    _ = W.ApplicationException.read(&a) catch |err| switch (err) {
        error.Decode => {},
    };
    var t = W.Frame.create(testing.allocator, W.default_limits);
    defer t.deinit();
    var offset: usize = 0;
    while (true) switch (try t.feed(data, offset)) {
        .ok => |step| switch (step) {
            .frame => |f| if (f.next_offset < data.len) {
                offset = f.next_offset;
            } else break,
            .need_more => break,
        },
        .err => break,
    };
    _ = t.finish();
}

test "test_fuzz" {
    const seed = 0x54_48_52;
    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var buf: [128]u8 = undefined;
    for (0..5000) |iteration| {
        _ = arena_state.reset(.retain_capacity);
        const data: []const u8 = if (iteration % 2 == 0) blk: {
            const len = rng.uintLessThan(usize, 96);
            rng.bytes(buf[0..len]);
            break :blk buf[0..len];
        } else blk: {
            const golden = vectors[rng.uintLessThan(usize, vectors.len)].golden;
            @memcpy(buf[0..golden.len], golden);
            buf[rng.uintLessThan(usize, golden.len)] = rng.int(u8);
            break :blk buf[0..golden.len];
        };
        errdefer std.debug.print("fuzz seed=0x{x} iteration={d}\n", .{ seed, iteration });
        try exercise(arena_state.allocator(), data);
    }
}
