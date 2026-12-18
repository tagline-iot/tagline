//! JSON arrays of strings, the stored form of `api_keys.scopes_json` and
//! `users.roles_json`, byte-identical to `Yojson.Safe.to_string`. Pure.
//! OCaml `lib/lns_rpc/string_list_json.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const yojson = @import("../../../lib/compat/yojson.zig");

pub fn encode(arena: Allocator, values: []const []const u8) Allocator.Error![]const u8 {
    const items = try arena.alloc(yojson.Value, values.len);
    for (values, items) |v, *item| item.* = .{ .string = v };
    return yojson.toString(arena, .{ .list = items }) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        // Strings only: no floats to reject.
        error.NonStandardFloat => unreachable,
    };
}

/// Null unless the text is a JSON array of strings (Yojson's language).
pub fn decode(arena: Allocator, text: []const u8) Allocator.Error!?[]const []const u8 {
    const value = yojson.fromString(arena, text) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (value != .list) return null;
    const out = try arena.alloc([]const u8, value.list.len);
    for (value.list, out) |item, *o| {
        if (item != .string) return null;
        o.* = item.string;
    }
    return out;
}

// PORT STATUS
// source: lib/lns_rpc/string_list_json.ml (+ .mli)
// todos: 0    confidence: high
