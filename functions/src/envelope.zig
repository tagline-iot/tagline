//! The outbox payload of an asynchronous invocation.
//!
//! An invocation is an outbox event whose destination is `function:<name>`
//! and whose event ID is the invocation ID. The payload pins the function
//! version resolved at enqueue time and carries the trigger event as JSON:
//!
//!     {"version":3,"trigger":"schedule","event":{...},"traceId":"...","parentId":"..."}
//!
//! `traceId` and `parentId` (ADR-0012 Traces) are optional: an envelope
//! without them, or with invalid ones, starts a new trace when delivered.

const std = @import("std");
const trace_mod = @import("trace.zig");

pub const max_trigger_bytes = 32;

pub const Envelope = struct {
    arena: std.heap.ArenaAllocator,
    version: i64,
    trigger: []const u8,
    /// The trigger event as JSON text.
    event_json: []const u8,
    trace: trace_mod.Trace = .{},

    pub fn deinit(self: *Envelope) void {
        self.arena.deinit();
    }
};

pub const Error = error{ InvalidEnvelope, OutOfMemory };

/// `event_json` must already be valid JSON; it is embedded verbatim.
pub fn encode(allocator: std.mem.Allocator, version: i64, trigger: []const u8, event_json: []const u8, trace: trace_mod.Trace) Error![]u8 {
    if (version <= 0 or trigger.len == 0 or trigger.len > max_trigger_bytes) return error.InvalidEnvelope;
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    w.print("{{\"version\":{d},\"trigger\":", .{version}) catch return error.OutOfMemory;
    std.json.Stringify.value(trigger, .{}, w) catch return error.OutOfMemory;
    w.writeAll(",\"event\":") catch return error.OutOfMemory;
    w.writeAll(event_json) catch return error.OutOfMemory;
    if (trace.trace_id) |id| if (trace_mod.validTraceId(id)) {
        w.print(",\"traceId\":\"{s}\"", .{id}) catch return error.OutOfMemory;
        if (trace.parent_id) |parent| if (trace_mod.validParentId(parent)) {
            w.print(",\"parentId\":\"{s}\"", .{parent}) catch return error.OutOfMemory;
        };
    };
    w.writeByte('}') catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

pub fn decode(allocator: std.mem.Allocator, payload: []const u8) Error!Envelope {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const Raw = struct { version: i64, trigger: []const u8, event: std.json.Value, traceId: ?[]const u8 = null, parentId: ?[]const u8 = null };
    const raw = std.json.parseFromSliceLeaky(Raw, a, payload, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidEnvelope,
    };
    if (raw.version <= 0 or raw.trigger.len == 0 or raw.trigger.len > max_trigger_bytes) return error.InvalidEnvelope;
    const event_json = std.json.Stringify.valueAlloc(a, raw.event, .{}) catch return error.OutOfMemory;
    var trace: trace_mod.Trace = .{};
    if (raw.traceId) |id| if (trace_mod.validTraceId(id)) {
        trace.trace_id = id;
        if (raw.parentId) |parent| if (trace_mod.validParentId(parent)) {
            trace.parent_id = parent;
        };
    };
    return .{ .arena = arena, .version = raw.version, .trigger = raw.trigger, .event_json = event_json, .trace = trace };
}

test "envelopes round-trip the version, trigger, and event" {
    const payload = try encode(std.testing.allocator, 7, "schedule", "{\"slot\":12}", .{});
    defer std.testing.allocator.free(payload);
    var envelope = try decode(std.testing.allocator, payload);
    defer envelope.deinit();
    try std.testing.expectEqual(@as(i64, 7), envelope.version);
    try std.testing.expectEqualStrings("schedule", envelope.trigger);
    try std.testing.expectEqualStrings("{\"slot\":12}", envelope.event_json);
    try std.testing.expect(envelope.trace.trace_id == null);
}

test "envelopes carry a valid trace and drop an invalid one" {
    const trace_id = "4bf92f3577b34da6a3ce929d0e0e4736";
    const payload = try encode(std.testing.allocator, 1, "event", "{}", .{ .trace_id = trace_id, .parent_id = "a3e43a47f7ea28d3" });
    defer std.testing.allocator.free(payload);
    try std.testing.expectEqualStrings("{\"version\":1,\"trigger\":\"event\",\"event\":{},\"traceId\":\"4bf92f3577b34da6a3ce929d0e0e4736\",\"parentId\":\"a3e43a47f7ea28d3\"}", payload);
    var envelope = try decode(std.testing.allocator, payload);
    defer envelope.deinit();
    try std.testing.expectEqualStrings(trace_id, envelope.trace.trace_id.?);
    try std.testing.expectEqualStrings("a3e43a47f7ea28d3", envelope.trace.parent_id.?);

    var forged = try decode(std.testing.allocator, "{\"version\":1,\"trigger\":\"event\",\"event\":{},\"traceId\":\"nope\",\"parentId\":\"x\"}");
    defer forged.deinit();
    try std.testing.expect(forged.trace.trace_id == null and forged.trace.parent_id == null);
}

test "malformed envelopes are rejected" {
    try std.testing.expectError(error.InvalidEnvelope, decode(std.testing.allocator, "{}"));
    try std.testing.expectError(error.InvalidEnvelope, decode(std.testing.allocator, "{\"version\":0,\"trigger\":\"x\",\"event\":null}"));
    try std.testing.expectError(error.InvalidEnvelope, encode(std.testing.allocator, 1, "", "null", .{}));
}
