//! Trace context (ADR-0012 Traces): W3C `traceparent` headers and the IDs
//! that link invocations into a trace.
//!
//! A trace ID is 32 lowercase hex digits. An invocation's span ID in a
//! `traceparent` is the first 16 hex digits of its invocation ID.

const std = @import("std");
const os = @import("os");

pub const trace_id_len = 32;
/// Parent IDs are invocation IDs, which may be longer than 32 characters
/// (a schedule slot's ID names the function).
pub const max_parent_id_bytes = 160;

/// The trace an invocation belongs to and the invocation that started it.
pub const Trace = struct {
    trace_id: ?[]const u8 = null,
    parent_id: ?[]const u8 = null,
};

pub fn newTraceId() [trace_id_len]u8 {
    var bytes: [16]u8 = undefined;
    os.randomBytes(&bytes);
    // All zeros is invalid in W3C trace context.
    if (std.mem.allEqual(u8, &bytes, 0)) bytes[15] = 1;
    return std.fmt.bytesToHex(bytes, .lower);
}

fn isLowerHex(text: []const u8) bool {
    for (text) |byte| if (!std.ascii.isDigit(byte) and !(byte >= 'a' and byte <= 'f')) return false;
    return true;
}

/// 32 lowercase hex digits, not all zero.
pub fn validTraceId(text: []const u8) bool {
    return text.len == trace_id_len and isLowerHex(text) and !std.mem.allEqual(u8, text, '0');
}

/// 1-160 printable ASCII characters.
pub fn validParentId(text: []const u8) bool {
    if (text.len == 0 or text.len > max_parent_id_bytes) return false;
    for (text) |byte| if (byte <= ' ' or byte >= 0x7f or byte == '"' or byte == '\\') return false;
    return true;
}

/// The trace ID of a valid version-00 `traceparent`
/// (`00-<trace-id>-<parent-id>-<flags>`), or null. Unknown later versions
/// are read by the same prefix, as the specification asks.
pub fn parseTraceparent(header: []const u8) ?[trace_id_len]u8 {
    const value = std.mem.trim(u8, header, " \t");
    if (value.len < 55) return null;
    const version = value[0..2];
    if (!isLowerHex(version) or std.mem.eql(u8, version, "ff")) return null;
    if (std.mem.eql(u8, version, "00") and value.len != 55) return null;
    if (value.len > 55 and value[55] != '-') return null;
    if (value[2] != '-' or value[35] != '-' or value[52] != '-') return null;
    const trace_id = value[3..35];
    const span_id = value[36..52];
    if (!validTraceId(trace_id) or !isLowerHex(span_id) or std.mem.allEqual(u8, span_id, '0') or !isLowerHex(value[53..55])) return null;
    return trace_id.*;
}

/// `00-<trace-id>-<first 16 of invocation id>-01`. Invocation IDs that are
/// not hex (schedule slots) get a span ID derived from their hash.
pub fn formatTraceparent(trace_id: []const u8, invocation_id: []const u8) [55]u8 {
    var span: [16]u8 = undefined;
    if (invocation_id.len >= 16 and isLowerHex(invocation_id[0..16]) and !std.mem.allEqual(u8, invocation_id[0..16], '0')) {
        @memcpy(&span, invocation_id[0..16]);
    } else {
        const hash = std.hash.Wyhash.hash(0, invocation_id) | 1;
        span = std.fmt.hex(hash);
    }
    var out: [55]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "00-{s}-{s}-01", .{ trace_id[0..trace_id_len], span }) catch unreachable;
    return out;
}

const testing = std.testing;

test "traceparent headers are parsed and written" {
    const header = "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01";
    try testing.expectEqualStrings("4bf92f3577b34da6a3ce929d0e0e4736", &parseTraceparent(header).?);
    try testing.expect(parseTraceparent(" " ++ header ++ " ") != null);
    // A later version may append fields.
    try testing.expect(parseTraceparent("01-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01-extra") != null);
    const invalid = [_][]const u8{
        "",
        "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01-extra",
        "ff-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01",
        "00-00000000000000000000000000000000-00f067aa0ba902b7-01",
        "00-4bf92f3577b34da6a3ce929d0e0e4736-0000000000000000-01",
        "00-4BF92F3577B34DA6A3CE929D0E0E4736-00f067aa0ba902b7-01",
        "00_4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01",
    };
    for (invalid) |value| try testing.expect(parseTraceparent(value) == null);

    const written = formatTraceparent("4bf92f3577b34da6a3ce929d0e0e4736", "a3e43a47f7ea28d346a00e4e24967c1c");
    try testing.expectEqualStrings("00-4bf92f3577b34da6a3ce929d0e0e4736-a3e43a47f7ea28d3-01", &written);
    const slot = formatTraceparent("4bf92f3577b34da6a3ce929d0e0e4736", "schedule:tick:60:5");
    try testing.expect(parseTraceparent(&slot) != null);

    const fresh = newTraceId();
    try testing.expect(validTraceId(&fresh));
    try testing.expect(validParentId("schedule:tick:60:5"));
    try testing.expect(!validParentId("has space"));
}
