//! Pure W3C Trace Context (Level 1) values and codecs for `traceparent` and
//! `tracestate`.
//!
//! A value identifies one span of one trace: a 16-byte trace ID, an 8-byte
//! span (parent) ID, the sampled flag and an opaque, validated `tracestate`.
//! Values are immutable and carried explicitly across fibers and service
//! boundaries. Decoders handle untrusted input and never fail untyped.
//!
//! Port of lib/observability/trace_context.ml. `tracestate` borrows the
//! decoder's input.

const std = @import("std");
const Result = @import("../result.zig").Result;

const TraceContext = @This();

trace_id: [32]u8,
span_id: [16]u8,
sampled: bool,
tracestate: ?[]const u8,

pub const Error = enum {
    /// Wrong length, separators or non-lowercase-hex fields.
    malformed,
    /// Version ff, which the specification forbids.
    unsupported_version,
    zero_trace_id,
    zero_span_id,

    pub fn toString(self: Error) []const u8 {
        return switch (self) {
            .malformed => "malformed traceparent",
            .unsupported_version => "unsupported traceparent version",
            .zero_trace_id => "all-zero trace ID",
            .zero_span_id => "all-zero parent ID",
        };
    }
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
pub fn decode(s: []const u8, tracestate: ?[]const u8) Result(TraceContext, Error) {
    const version = hexField(s, 0, 2) orelse return .{ .err = .malformed };
    if (std.mem.eql(u8, version, "ff")) return .{ .err = .unsupported_version };
    const dash = struct {
        fn f(str: []const u8, pos: usize) bool {
            return str.len > pos and str[pos] == '-';
        }
    }.f;
    const shape_ok = dash(s, 2) and dash(s, 35) and dash(s, 52) and
        if (std.mem.eql(u8, version, "00")) s.len == 55 else s.len == 55 or (s.len > 55 and s[55] == '-');
    if (!shape_ok) return .{ .err = .malformed };
    const trace_id = hexField(s, 3, 32) orelse return .{ .err = .malformed };
    const span_id = hexField(s, 36, 16) orelse return .{ .err = .malformed };
    const flags = hexField(s, 53, 2) orelse return .{ .err = .malformed };
    if (allZero(trace_id)) return .{ .err = .zero_trace_id };
    if (allZero(span_id)) return .{ .err = .zero_span_id };
    return .{ .ok = .{
        .trace_id = trace_id[0..32].*,
        .span_id = span_id[0..16].*,
        .sampled = hexValue(flags[1]) & 1 == 1,
        .tracestate = if (tracestate) |t| validateTracestate(t) else null,
    } };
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
