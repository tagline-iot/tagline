//! Shared access to the vendored wiretype/1 conformance vectors
//! (vendor/tagline-idl/wiretype/vectors, copied under vectors/).

const std = @import("std");
const Allocator = std.mem.Allocator;
pub const json = @import("../../compat/yojson.zig");

pub const files = [_]struct { name: []const u8, bytes: []const u8 }{
    .{ .name = "descriptors.json", .bytes = @embedFile("vectors/descriptors.json") },
    .{ .name = "edges.json", .bytes = @embedFile("vectors/edges.json") },
    .{ .name = "errors.json", .bytes = @embedFile("vectors/errors.json") },
    .{ .name = "limits.json", .bytes = @embedFile("vectors/limits.json") },
    .{ .name = "references.json", .bytes = @embedFile("vectors/references.json") },
    .{ .name = "scalars.json", .bytes = @embedFile("vectors/scalars.json") },
    .{ .name = "structures.json", .bytes = @embedFile("vectors/structures.json") },
};

pub fn cases(arena: Allocator, bytes: []const u8) ![]const json.Value {
    const doc = try json.fromString(arena, bytes);
    return doc.member("cases").?.list;
}

pub fn str(v: json.Value, key: []const u8) []const u8 {
    return v.member(key).?.string;
}

pub fn member(v: json.Value, key: []const u8) json.Value {
    return v.member(key) orelse .null;
}

pub fn unhex(arena: Allocator, hex: []const u8) ![]u8 {
    const out = try arena.alloc(u8, hex.len / 2);
    return std.fmt.hexToBytes(out, hex);
}

pub fn toJson(arena: Allocator, v: json.Value) ![]const u8 {
    return json.toString(arena, v);
}

/// `ordered_json` then `Yojson.Safe.to_string`.
pub fn render(arena: Allocator, v: json.Value) ![]const u8 {
    return json.toString(arena, try ordered(arena, v));
}

fn keyLess(_: void, a: json.Value.Member, b: json.Value.Member) bool {
    return std.mem.order(u8, a.key, b.key) == .lt;
}

fn ordered(arena: Allocator, v: json.Value) Allocator.Error!json.Value {
    switch (v) {
        .assoc => |members| {
            const out = try arena.alloc(json.Value.Member, members.len);
            for (members, out) |m, *o| o.* = .{ .key = m.key, .value = try ordered(arena, m.value) };
            std.mem.sort(json.Value.Member, out, {}, keyLess);
            return .{ .assoc = out };
        },
        .list => |items| {
            const out = try arena.alloc(json.Value, items.len);
            for (items, out) |i, *o| o.* = try ordered(arena, i);
            return .{ .list = out };
        },
        else => return v,
    }
}
