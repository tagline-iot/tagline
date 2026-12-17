//! Port of test/observability/trace_context_test.ml.

const std = @import("std");
const testing = std.testing;
const T = @import("../trace_context.zig");

const valid = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01";

fn ok(r: anytype) !T {
    return switch (r) {
        .ok => |t| t,
        .err => |e| {
            std.debug.print("{s}\n", .{e.toString()});
            return error.TestUnexpectedResult;
        },
    };
}

fn expectErr(expected: T.Error, input: []const u8) !void {
    switch (T.decode(input, null)) {
        .err => |e| if (e == expected) return,
        .ok => {},
    }
    std.debug.print("accepted or misclassified {s}\n", .{input});
    return error.TestUnexpectedResult;
}

test "trace context accepts" {
    const t = try ok(T.decode(valid, "congo=t61rcWkgMzE,rojo=00f067aa0ba902b7"));
    try testing.expectEqualStrings("4bf92f3577b34da6a3ce929d0e0e4736", &t.trace_id);
    try testing.expectEqualStrings("00f067aa0ba902b7", &t.span_id);
    try testing.expect(t.sampled);
    try testing.expectEqualStrings(valid, &t.traceparent());
    try testing.expectEqualStrings("congo=t61rcWkgMzE,rojo=00f067aa0ba902b7", t.tracestate.?);
}

test "trace context flags" {
    const cases = [_]struct { []const u8, bool }{ .{ "00", false }, .{ "03", true }, .{ "02", false } };
    inline for (cases) |c| try testing.expectEqual(c[1], (try ok(T.decode(valid[0..53] ++ c[0], null))).sampled);
    // Encoding drops unknown flags.
    try testing.expectEqualStrings(valid, &(try ok(T.decode(valid[0..53] ++ "ff", null))).traceparent());
}

test "trace context future version" {
    const future = "cc" ++ valid[2..55];
    _ = try ok(T.decode(future, null));
    _ = try ok(T.decode(future ++ "-extra", null));
    try expectErr(.malformed, future ++ "x");
    try expectErr(.malformed, valid ++ "-x");
}

test "trace context rejects" {
    var upper: [valid.len]u8 = undefined;
    _ = std.ascii.upperString(&upper, valid);
    try expectErr(.malformed, "");
    try expectErr(.unsupported_version, "ff" ++ valid[2..55]);
    try expectErr(.malformed, &upper);
    try expectErr(.zero_trace_id, "00-00000000000000000000000000000000-00f067aa0ba902b7-01");
    try expectErr(.zero_span_id, "00-4bf92f3577b34da6a3ce929d0e0e4736-0000000000000000-01");
    try expectErr(.malformed, "00-4bf92f3577b34da6a3ce929d0e0e473-600f067aa0ba902b7-01");
    try expectErr(.malformed, "00_4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01");
    try expectErr(.malformed, "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-0g");
    try expectErr(.malformed, "0x-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01");
}

fn state(value: []const u8) !?[]const u8 {
    return (try ok(T.decode(valid, value))).tracestate;
}

fn kept(value: []const u8) !void {
    const s = try state(value);
    if (s == null or !std.mem.eql(u8, s.?, value)) {
        std.debug.print("dropped tracestate {s}\n", .{value});
        return error.TestUnexpectedResult;
    }
}

fn dropped(value: []const u8) !void {
    if (try state(value) != null) {
        std.debug.print("kept invalid tracestate {s}\n", .{value});
        return error.TestUnexpectedResult;
    }
}

fn members(a: std.mem.Allocator, n: usize) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (0..n) |i| {
        if (i != 0) try out.append(a, ',');
        try out.print(a, "k{d}=v", .{i});
    }
    return out.items;
}

test "trace context tracestate" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try kept("a=1");
    try kept("tenant@vendor=v a l, b-_*/c=2");
    try kept(" a=1 ,\t, b=2");
    try dropped("");
    try dropped("A=1");
    try dropped("a=1,a=2");
    try dropped("a=");
    try kept("a=x ");
    try dropped("a=x\x7f");
    try dropped("a=b=c,");
    try dropped("a=b,c");
    try dropped("@vendor=x");
    try dropped("tenant@=x");
    try dropped(try members(a, 33));
    try dropped("a=" ++ @as([600]u8, @splat('x')));
    try kept(try members(a, 32));
}

test "trace context constructors" {
    const r = T.root(@splat(0), "\x01\x02\x03\x04\x05\x06\x07\x08".*);
    try testing.expectEqualStrings("00000000000000000000000000000001", &r.trace_id);
    try testing.expectEqualStrings("0102030405060708", &r.span_id);
    try testing.expect(r.sampled);
    const remote = try ok(T.decode(valid[0..53] ++ "00", "a=1"));
    const c = T.child(remote, @splat(0xff));
    try testing.expectEqualStrings(&remote.trace_id, &c.trace_id);
    try testing.expect(!c.sampled);
    try testing.expectEqualStrings("a=1", c.tracestate.?);
    try testing.expectEqualStrings("ffffffffffffffff", &c.span_id);
    // OCaml's "short trace ID accepted" case: lengths are array types here.
}

// Fixed-seed fuzzing: decoding never fails untyped, and every accepted
// value re-encodes to a version-00 header that decodes to the same value.
test "trace context properties" {
    var prng = std.Random.DefaultPrng.init(0x7ace);
    const random = prng.random();
    const alphabet = "0123456789abcdefABCDEF-xz@=, \t";
    const Mutate = struct {
        fn f(r: std.Random, out: []u8, s: []const u8) []u8 {
            @memcpy(out[0..s.len], s);
            for (0..r.uintLessThan(usize, 3) + 1) |_| out[r.uintLessThan(usize, s.len)] = alphabet[r.uintLessThan(usize, alphabet.len)];
            return out[0..s.len];
        }
    };
    var input_buf: [70]u8 = undefined;
    var ts_buf: [16]u8 = undefined;
    for (0..20_000) |_| {
        const input: []const u8 = switch (random.uintLessThan(u8, 3)) {
            0 => Mutate.f(random, &input_buf, valid),
            1 => Mutate.f(random, &input_buf, valid)[0..random.uintLessThan(usize, 56)],
            else => blk: {
                const s = input_buf[0..random.uintLessThan(usize, 70)];
                random.bytes(s);
                break :blk s;
            },
        };
        const tracestate = Mutate.f(random, &ts_buf, "a=1,b@c=2");
        switch (T.decode(input, tracestate)) {
            .err => {},
            .ok => |t| {
                const again = try ok(T.decode(&t.traceparent(), t.tracestate));
                if (!T.eql(t, again)) {
                    std.debug.print("round trip failed for {any}\n", .{input});
                    return error.TestUnexpectedResult;
                }
            },
        }
    }
}
