//! Pure W3C Trace Context (Level 1) values and codecs for `traceparent` and
//! `tracestate`.
//!
//! A value identifies one span of one trace: a 16-byte trace ID, an 8-byte
//! span (parent) ID, the sampled flag and an opaque, validated `tracestate`.
//! Values are immutable and carried explicitly across fibers and service
//! boundaries. Decoders handle untrusted input.
//!
//! Port of lib/observability/trace_context.ml. `tracestate` borrows the
//! decoder's input.

const std = @import("std");

const TraceContext = @This();

trace_id: [32]u8,
span_id: [16]u8,
sampled: bool,
tracestate: ?[]const u8,

pub const Error = error{
    /// Wrong length, separators or non-lowercase-hex fields.
    Malformed,
    /// Version ff, which the specification forbids.
    UnsupportedVersion,
    ZeroTraceId,
    ZeroSpanId,
};

fn isLowerHex(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
}

fn allZero(s: []const u8) bool {
    for (s) |c| if (c != '0') return false;
    return true;
}

fn hexField(s: []const u8, pos: usize, len: usize) ?[]const u8 {
    if (s.len < pos + len) return null;
    const field = s[pos..][0..len];
    for (field) |c| if (!isLowerHex(c)) return null;
    return field;
}

fn hexValue(c: u8) u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        else => 0,
    };
}

// tracestate grammar, W3C Trace Context Level 1 §3.3.1.
fn isLcalpha(c: u8) bool {
    return c >= 'a' and c <= 'z';
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isKeyChar(c: u8) bool {
    return isLcalpha(c) or isDigit(c) or c == '_' or c == '-' or c == '*' or c == '/';
}

fn isTenantFirst(c: u8) bool {
    return isLcalpha(c) or isDigit(c);
}

fn restOk(s: []const u8, comptime first: fn (u8) bool, max: usize) bool {
    if (s.len < 1 or s.len > max or !first(s[0])) return false;
    for (s[1..]) |c| if (!isKeyChar(c)) return false;
    return true;
}

fn validKey(key: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, key, '@') orelse return restOk(key, isLcalpha, 256);
    return restOk(key[0..at], isTenantFirst, 241) and restOk(key[at + 1 ..], isLcalpha, 14);
}

fn isNblkChr(c: u8) bool {
    return (c >= 0x21 and c <= 0x2b) or (c >= 0x2d and c <= 0x3c) or (c >= 0x3e and c <= 0x7e);
}

fn validValue(value: []const u8) bool {
    if (value.len < 1 or value.len > 256 or !isNblkChr(value[value.len - 1])) return false;
    for (value) |c| if (!(c == ' ' or isNblkChr(c))) return false;
    return true;
}

fn validateTracestate(value: []const u8) ?[]const u8 {
    if (value.len > 512) return null;
    // At most 512 bytes, so at most 257 members; keys checked pairwise.
    var keys: [257][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |raw| {
        const member = std.mem.trim(u8, raw, " \t");
        if (member.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, member, '=') orelse return null;
        const key = member[0..eq];
        if (!(validKey(key) and validValue(member[eq + 1 ..]))) return null;
        for (keys[0..count]) |k| if (std.mem.eql(u8, k, key)) return null;
        keys[count] = key;
        count += 1;
    }
    return if (count >= 1 and count <= 32) value else null;
}

/// Decodes a `traceparent` header value. Version 00 must be exactly 55
/// characters. Higher versions are accepted when their first four fields
/// have the version-00 shape and any extra data follows a '-'. Only the
/// sampled flag of trace-flags is kept. An invalid `tracestate` (longer than
/// 512 bytes, more than 32 members or duplicate keys) is discarded rather
/// than failing the decode.
pub fn decode(s: []const u8, tracestate: ?[]const u8) Error!TraceContext {
    const version = hexField(s, 0, 2) orelse return error.Malformed;
    if (std.mem.eql(u8, version, "ff")) return error.UnsupportedVersion;
    const dash = struct {
        fn f(str: []const u8, pos: usize) bool {
            return str.len > pos and str[pos] == '-';
        }
    }.f;
    const shape_ok = dash(s, 2) and dash(s, 35) and dash(s, 52) and
        if (std.mem.eql(u8, version, "00")) s.len == 55 else s.len == 55 or (s.len > 55 and s[55] == '-');
    if (!shape_ok) return error.Malformed;
    const trace_id = hexField(s, 3, 32) orelse return error.Malformed;
    const span_id = hexField(s, 36, 16) orelse return error.Malformed;
    const flags = hexField(s, 53, 2) orelse return error.Malformed;
    if (allZero(trace_id)) return error.ZeroTraceId;
    if (allZero(span_id)) return error.ZeroSpanId;
    return .{
        .trace_id = trace_id[0..32].*,
        .span_id = span_id[0..16].*,
        .sampled = hexValue(flags[1]) & 1 == 1,
        .tracestate = if (tracestate) |t| validateTracestate(t) else null,
    };
}

/// Version-00 encoding, e.g.
/// 00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01.
pub fn traceparent(t: *const TraceContext) [55]u8 {
    var out: [55]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "00-{s}-{s}-{s}", .{ &t.trace_id, &t.span_id, if (t.sampled) "01" else "00" }) catch unreachable;
    return out;
}

pub fn eql(a: TraceContext, b: TraceContext) bool {
    const ts_eq = if (a.tracestate) |x| (if (b.tracestate) |y| std.mem.eql(u8, x, y) else false) else b.tracestate == null;
    return std.mem.eql(u8, &a.trace_id, &b.trace_id) and std.mem.eql(u8, &a.span_id, &b.span_id) and a.sampled == b.sampled and ts_eq;
}

/// Lowercase hex of `bytes`; an all-zero ID gets its lowest bit set.
fn hex(comptime n: usize, bytes: [n]u8) [2 * n]u8 {
    var b = bytes;
    if (std.mem.allEqual(u8, &b, 0)) b[n - 1] = 1;
    return std.fmt.bytesToHex(b, .lower);
}

/// A sampled root from 16 and 8 random bytes.
pub fn root(trace_id: [16]u8, span_id: [8]u8) TraceContext {
    return .{ .trace_id = hex(16, trace_id), .span_id = hex(8, span_id), .sampled = true, .tracestate = null };
}

/// The same trace, sampled flag and tracestate with a new span ID.
pub fn child(t: TraceContext, span_id: [8]u8) TraceContext {
    var c = t;
    c.span_id = hex(8, span_id);
    return c;
}

// PORT STATUS
// source: lib/observability/trace_context.ml (+ .mli)
// status: complete
// divergences: IDs are fixed arrays ([32]u8/[16]u8 hex; root/child take
//   [16]u8/[8]u8, so the Invalid_argument length check is a type);
//   tracestate borrows the decode input; duplicate keys checked pairwise
//   (≤ 257 members by the 512-byte bound) instead of a Set.

// Port of test/observability/trace_context_test.ml.
const testing = std.testing;
const valid = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01";

fn expectErr(expected: Error, input: []const u8) !void {
    try testing.expectError(expected, decode(input, null));
}

test "trace context accepts" {
    const t = try decode(valid, "congo=t61rcWkgMzE,rojo=00f067aa0ba902b7");
    try testing.expectEqualStrings("4bf92f3577b34da6a3ce929d0e0e4736", &t.trace_id);
    try testing.expectEqualStrings("00f067aa0ba902b7", &t.span_id);
    try testing.expect(t.sampled);
    try testing.expectEqualStrings(valid, &t.traceparent());
    try testing.expectEqualStrings("congo=t61rcWkgMzE,rojo=00f067aa0ba902b7", t.tracestate.?);
}

test "trace context flags" {
    const cases = [_]struct { []const u8, bool }{ .{ "00", false }, .{ "03", true }, .{ "02", false } };
    inline for (cases) |c| try testing.expectEqual(c[1], (try decode(valid[0..53] ++ c[0], null)).sampled);
    // Encoding drops unknown flags.
    try testing.expectEqualStrings(valid, &(try decode(valid[0..53] ++ "ff", null)).traceparent());
}

test "trace context future version" {
    const future = "cc" ++ valid[2..55];
    _ = try decode(future, null);
    _ = try decode(future ++ "-extra", null);
    try expectErr(error.Malformed, future ++ "x");
    try expectErr(error.Malformed, valid ++ "-x");
}

test "trace context rejects" {
    var upper: [valid.len]u8 = undefined;
    _ = std.ascii.upperString(&upper, valid);
    try expectErr(error.Malformed, "");
    try expectErr(error.UnsupportedVersion, "ff" ++ valid[2..55]);
    try expectErr(error.Malformed, &upper);
    try expectErr(error.ZeroTraceId, "00-00000000000000000000000000000000-00f067aa0ba902b7-01");
    try expectErr(error.ZeroSpanId, "00-4bf92f3577b34da6a3ce929d0e0e4736-0000000000000000-01");
    try expectErr(error.Malformed, "00-4bf92f3577b34da6a3ce929d0e0e473-600f067aa0ba902b7-01");
    try expectErr(error.Malformed, "00_4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01");
    try expectErr(error.Malformed, "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-0g");
    try expectErr(error.Malformed, "0x-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01");
}

fn state(value: []const u8) !?[]const u8 {
    return (try decode(valid, value)).tracestate;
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
    const r = root(@splat(0), "\x01\x02\x03\x04\x05\x06\x07\x08".*);
    try testing.expectEqualStrings("00000000000000000000000000000001", &r.trace_id);
    try testing.expectEqualStrings("0102030405060708", &r.span_id);
    try testing.expect(r.sampled);
    const remote = try decode(valid[0..53] ++ "00", "a=1");
    const c = child(remote, @splat(0xff));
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
        const t = decode(input, tracestate) catch continue;
        const again = try decode(&t.traceparent(), t.tracestate);
        if (!eql(t, again)) {
            std.debug.print("round trip failed for {any}\n", .{input});
            return error.TestUnexpectedResult;
        }
    }
}
