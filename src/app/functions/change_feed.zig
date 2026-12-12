//! How a committed document change becomes a function event (ADR-0005,
//! ADR-0006 `document` trigger).
//!
//! Each function with a document trigger is a change-feed consumer with
//! the cursor `fn:<name>`. Its outbox event ID is `change:<name>:<seq>`,
//! so producing the same change twice (a crash between enqueueing and
//! advancing the cursor) enqueues it once.

const std = @import("std");
const functions = @import("functions");
const kv = @import("../../lib/db/kv.zig");

const Change = kv.documents.Change;

pub const trigger_name = "document";

pub fn cursorName(buffer: []u8, function_name: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buffer, "fn:{s}", .{function_name});
}

pub fn eventId(buffer: []u8, function_name: []const u8, seq: i64) ![]const u8 {
    return std.fmt.bufPrint(buffer, "change:{s}:{d}", .{ function_name, seq });
}

/// `{"collection","id","op","seq","version","data","committedAtMs"}`;
/// `data` is the document after the change, or null for a delete.
pub fn eventJson(allocator: std.mem.Allocator, change: Change) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"collection\":");
    try functions.host.appendJsonString(&out, allocator, change.collection);
    try out.appendSlice(allocator, ",\"id\":");
    try functions.host.appendJsonString(&out, allocator, change.id);
    try out.print(allocator, ",\"op\":\"{s}\",\"seq\":{d},\"version\":{d},\"data\":{s},\"committedAtMs\":{d}}}", .{
        @tagName(change.op),
        change.seq,
        change.version,
        change.data orelse "null",
        change.committed_at_ms,
    });
    return out.toOwnedSlice(allocator);
}

test "a change becomes an event" {
    var collection = "orders".*;
    var id = "o\"1".*;
    var data = "{\"total\":7}".*;
    const json = try eventJson(std.testing.allocator, .{ .seq = 9, .collection = &collection, .id = &id, .op = .update, .version = 2, .data = &data, .committed_at_ms = 5 });
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings("{\"collection\":\"orders\",\"id\":\"o\\\"1\",\"op\":\"update\",\"seq\":9,\"version\":2,\"data\":{\"total\":7},\"committedAtMs\":5}", json);
    var buffer: [64]u8 = undefined;
    try std.testing.expectEqualStrings("change:audit:9", try eventId(&buffer, "audit", 9));
}
