//! The outbox payload of an asynchronous invocation.
//!
//! An invocation is an outbox event whose destination is `function:<name>`
//! and whose event ID is the invocation ID. The payload pins the function
//! version resolved at enqueue time and carries the trigger event as JSON:
//!
//!     {"version":3,"trigger":"schedule","event":{...}}

const std = @import("std");

pub const max_trigger_bytes = 32;

pub const Envelope = struct {
    arena: std.heap.ArenaAllocator,
    version: i64,
    trigger: []const u8,
    /// The trigger event as JSON text.
    event_json: []const u8,

    pub fn deinit(self: *Envelope) void {
        self.arena.deinit();
    }
};

pub const Error = error{ InvalidEnvelope, OutOfMemory };

/// `event_json` must already be valid JSON; it is embedded verbatim.
pub fn encode(allocator: std.mem.Allocator, version: i64, trigger: []const u8, event_json: []const u8) Error![]u8 {
    if (version <= 0 or trigger.len == 0 or trigger.len > max_trigger_bytes) return error.InvalidEnvelope;
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    w.print("{{\"version\":{d},\"trigger\":", .{version}) catch return error.OutOfMemory;
    std.json.Stringify.value(trigger, .{}, w) catch return error.OutOfMemory;
    w.writeAll(",\"event\":") catch return error.OutOfMemory;
    w.writeAll(event_json) catch return error.OutOfMemory;
    w.writeByte('}') catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

pub fn decode(allocator: std.mem.Allocator, payload: []const u8) Error!Envelope {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const Raw = struct { version: i64, trigger: []const u8, event: std.json.Value };
    const raw = std.json.parseFromSliceLeaky(Raw, a, payload, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidEnvelope,
    };
    if (raw.version <= 0 or raw.trigger.len == 0 or raw.trigger.len > max_trigger_bytes) return error.InvalidEnvelope;
    const event_json = std.json.Stringify.valueAlloc(a, raw.event, .{}) catch return error.OutOfMemory;
    return .{ .arena = arena, .version = raw.version, .trigger = raw.trigger, .event_json = event_json };
}

test "envelopes round-trip the version, trigger, and event" {
    const payload = try encode(std.testing.allocator, 7, "schedule", "{\"slot\":12}");
    defer std.testing.allocator.free(payload);
    var envelope = try decode(std.testing.allocator, payload);
    defer envelope.deinit();
    try std.testing.expectEqual(@as(i64, 7), envelope.version);
    try std.testing.expectEqualStrings("schedule", envelope.trigger);
    try std.testing.expectEqualStrings("{\"slot\":12}", envelope.event_json);
}

test "malformed envelopes are rejected" {
    try std.testing.expectError(error.InvalidEnvelope, decode(std.testing.allocator, "{}"));
    try std.testing.expectError(error.InvalidEnvelope, decode(std.testing.allocator, "{\"version\":0,\"trigger\":\"x\",\"event\":null}"));
    try std.testing.expectError(error.InvalidEnvelope, encode(std.testing.allocator, 1, "", "null"));
}
