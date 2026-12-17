//! Port of test/thrift_gen/thrift_gen_test.ml against the generated Zig
//! fixture (sample.thrift + common.thrift, generated at build time), plus an
//! in-process dispatcher/client exchange of the generated service.

const std = @import("std");
const testing = std.testing;
const wire = @import("../../../lib/thrift/wire.zig");
const F = @import("fixture_values.zig");
const common = F.common;
const sample = F.sample;
const Buffer = wire.Buffer;
const gpa = testing.allocator;

fn reader(lim: wire.Limits, bytes: []const u8) wire.Reader {
    return wire.Reader.init(lim, bytes).ok;
}


fn roundTrip(comptime T: type, encode: anytype, decode: anytype, value: T) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var b = Buffer.init(gpa);
    defer b.deinit();
    try encode(&b, value);
    var r = reader(wire.default_limits, b.contents());
    const decoded = try decode(&r, arena.allocator());
    try testing.expectEqualDeep(value, decoded);
    try testing.expectEqual(@as(usize, 0), r.remaining());
}

fn encoded(comptime T: type, encode: anytype, value: T) ![]u8 {
    var b = Buffer.init(gpa);
    errdefer b.deinit();
    try encode(&b, value);
    return b.toOwnedSlice();
}

test "thrift_gen round trips" {
    try roundTrip(common.Identifier, common.encode_Identifier, common.decode_Identifier, 0x123456789);
    try roundTrip(common.State, common.encode_State, common.decode_State, .Ready);
    try roundTrip(common.Empty, common.encode_Empty, common.decode_Empty, .{});
    try roundTrip(sample.Payloads, sample.encode_Payloads, sample.decode_Payloads, F.value.payloads);
    try roundTrip(sample.Mode, sample.encode_Mode, sample.decode_Mode, .Off);
    try roundTrip(sample.Level, sample.encode_Level, sample.decode_Level, .Low);
    try roundTrip(sample.Sample, sample.encode_Sample, sample.decode_Sample, F.value);
    var parent = F.value;
    parent.bytes = null;
    parent.level = .Low;
    try roundTrip(sample.Child, sample.encode_Child, sample.decode_Child, .{ .parent = &parent });
    try roundTrip(sample.Problem, sample.encode_Problem, sample.decode_Problem, .{ .message = "fixture", .code = 12 });
}

test "thrift_gen enums" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var b = Buffer.init(gpa);
    defer b.deinit();
    try wire.writeI32(&b, -12345);
    var r = reader(wire.default_limits, b.contents());
    try testing.expectEqual(@as(sample.Mode, @enumFromInt(-12345)), try sample.decode_Mode(&r, arena.allocator()));
    try roundTrip(sample.Mode, sample.encode_Mode, sample.decode_Mode, @enumFromInt(99));
    // Apache Thrift Binary protocol, Enum encoding: a big-endian signed i32.
    const on = try encoded(sample.Mode, sample.encode_Mode, .On);
    defer gpa.free(on);
    try testing.expectEqualSlices(u8, "\x00\x00\x00\x11", on);
}

test "thrift_gen mismatched map key" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var b = Buffer.init(gpa);
    defer b.deinit();
    try wire.writeMapHeader(&b, .i64, .list, 0);
    var r = reader(wire.default_limits, b.contents());
    try testing.expectError(error.Decode, sample.decode_Payloads(&r, arena.allocator()));
    try testing.expectEqualDeep(wire.Error{ .type_mismatch = .{ .expected = .i32, .actual = .i64 } }, r.failure.?);
}

test "thrift_gen decoder hardening" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try encoded(sample.Sample, sample.encode_Sample, F.value);
    defer gpa.free(bytes);

    // Fuzz: random and single-byte-mutated inputs never crash (fixed seed).
    var prng = std.Random.DefaultPrng.init(0x7453);
    const random = prng.random();
    var input: [256]u8 = undefined;
    for (0..2000) |trial| {
        const slice = if (trial % 2 == 0) blk: {
            const n = random.uintLessThan(usize, 129);
            random.bytes(input[0..n]);
            break :blk input[0..n];
        } else blk: {
            @memcpy(input[0..bytes.len], bytes);
            input[random.uintLessThan(usize, bytes.len)] = random.int(u8);
            break :blk input[0..bytes.len];
        };
        var r = reader(wire.default_limits, slice);
        _ = sample.decode_Sample(&r, a) catch |e| switch (e) {
            error.Decode => {},
            error.OutOfMemory => return e,
        };
    }

    // An unknown field is skipped and consumed.
    var extended = Buffer.init(gpa);
    defer extended.deinit();
    try extended.addSlice(bytes[0 .. bytes.len - 1]);
    try wire.writeFieldHeader(&extended, .{ .field = .{ .id = 99, .ty = .list } });
    try wire.writeListHeader(&extended, .@"struct", 1);
    try common.encode_Empty(&extended, .{});
    try wire.writeFieldHeader(&extended, .stop);
    var r = reader(wire.default_limits, extended.contents());
    try testing.expectEqualDeep(F.value, try sample.decode_Sample(&r, a));
    try testing.expectEqual(@as(usize, 0), r.remaining());

    // A missing required field is reported by ID.
    var missing = reader(wire.default_limits, "\x00");
    try testing.expectError(error.Decode, sample.decode_Sample(&missing, a));
    try testing.expectEqualDeep(wire.Error{ .missing_required_field = 1 }, missing.failure.?);

    // Every strict prefix is rejected.
    for (0..bytes.len) |len| {
        var p = reader(wire.default_limits, bytes[0..len]);
        try testing.expectError(error.Decode, sample.decode_Sample(&p, a));
    }

    var depth = reader(try wire.limits(1024, 1024, 100, 1), bytes);
    try testing.expectError(error.Decode, sample.decode_Sample(&depth, a));
    try testing.expect(depth.failure.? == .limit_exceeded and depth.failure.?.limit_exceeded.limit == .depth);
    var collection = reader(try wire.limits(1024, 1024, 1, 32), bytes);
    try testing.expectError(error.Decode, sample.decode_Sample(&collection, a));
    try testing.expect(collection.failure.? == .limit_exceeded and collection.failure.?.limit_exceeded.limit == .collection_length);
}

// --- generated service, in process -------------------------------------------

const Example = sample.Example;

const Handler = struct {
    forgotten: i64 = 0,
    pub fn echo(_: *Handler, _: std.mem.Allocator, args: Example.echo_args) std.mem.Allocator.Error!wire.Result(sample.Sample, Example.echo_exception) {
        return .{ .ok = args.value };
    }
    pub fn get(_: *Handler, _: std.mem.Allocator, args: Example.get_args) std.mem.Allocator.Error!wire.Result(sample.Sample, Example.get_exception) {
        if (args.id == 7) return .{ .err = .{ .problem = .{ .message = "missing", .code = 404 } } };
        var v = F.value;
        v.id = args.id;
        v.child = null;
        return .{ .ok = v };
    }
    pub fn forget(self: *Handler, _: std.mem.Allocator, args: Example.forget_args) std.mem.Allocator.Error!wire.Result(void, Example.forget_exception) {
        if (args.id < 0) return .{ .err = .{ .problem = .{ .message = "negative" } } };
        self.forgotten = args.id;
        return .{ .ok = {} };
    }
    pub fn ping(_: *Handler, _: std.mem.Allocator, _: Example.ping_args) std.mem.Allocator.Error!wire.Result(void, Example.ping_exception) {
        return .{ .ok = {} };
    }
};

/// Calls the dispatcher in process; the reply lives in the client's arena.
const Loopback = struct {
    dispatch: wire.Rpc.Dispatch,
    pub fn call(self: Loopback, a: std.mem.Allocator, request: []const u8) std.mem.Allocator.Error!wire.Result([]const u8, void) {
        const env = wire.Rpc.envelope(wire.default_limits, request);
        const name = if (env == .ok) env.ok.header.name else "";
        const reply = self.dispatch.run(a, name, request) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => unreachable, // the fixture handlers do not fail
        };
        return .{ .ok = reply };
    }
};

test "thrift_gen service exchange" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var handler: Handler = .{};
    const D = Example.Dispatcher(Handler);
    const d: D = .{ .limits = wire.default_limits, .handler = &handler };
    const transport: Loopback = .{ .dispatch = d.dispatch() };
    const lim = wire.default_limits;
    const C = Example.Client;

    const echoed = try C.echo(void, a, lim, transport, true, 1, .{ .value = F.value });
    try testing.expectEqualDeep(F.value, echoed.ok);
    const got = try C.get(void, a, lim, transport, false, 2, .{ .id = 5 });
    try testing.expectEqual(@as(i64, 5), got.ok.id);
    const missing = try C.get(void, a, lim, transport, true, 3, .{ .id = 7 });
    try testing.expectEqualStrings("missing", missing.err.declared.problem.message);
    try testing.expectEqual(@as(?i32, 404), missing.err.declared.problem.code);
    try testing.expect((try C.forget(void, a, lim, transport, true, 4, .{ .id = 9 })) == .ok);
    try testing.expectEqual(@as(i64, 9), handler.forgotten);
    const refused = try C.forget(void, a, lim, transport, true, 5, .{ .id = -1 });
    try testing.expectEqualStrings("negative", refused.err.declared.problem.message);
    try testing.expect((try C.ping(void, a, lim, transport, true, 6, .{})) == .ok);

    // Another service's qualified name is an unknown method.
    var b = Buffer.init(a);
    try wire.writeMessageHeader(&b, .{ .name = "Other:ping", .seqid = 8, .message_type = .call });
    try Example.encode_ping_args(&b, .{});
    const reply = try d.dispatch().run(a, "Other:ping", b.contents());
    var env = wire.Rpc.envelope(lim, reply).ok;
    try testing.expectEqual(wire.MessageType.exception, env.header.message_type);
    const e = try wire.ApplicationException.read(&env.reader);
    try testing.expect(e.code == .unknown_method);
}
