//! Structural equality: the port's replacement for OCaml polymorphic `=`
//! (semantic-gotchas.md: `==` on slices compares pointers).
//!
//! Compares slice and array contents, optionals, tagged unions and structs
//! field by field. Single-item pointers are compared by pointee. Types that
//! declare `pub fn eql(a, b) bool` use it instead.

const std = @import("std");

pub fn eql(a: anytype, b: @TypeOf(a)) bool {
    const T = @TypeOf(a);
    switch (@typeInfo(T)) {
        .@"struct", .@"union", .@"enum" => if (@hasDecl(T, "eql")) return T.eql(a, b),
        else => {},
    }
    switch (@typeInfo(T)) {
        .void, .null => return true,
        .bool, .int, .comptime_int, .float, .comptime_float, .@"enum", .error_set, .type => return a == b,
        .pointer => |p| switch (p.size) {
            .slice => {
                if (a.len != b.len) return false;
                if (comptime isBytes(p.child)) return std.mem.eql(p.child, a, b);
                for (a, b) |x, y| if (!eql(x, y)) return false;
                return true;
            },
            .one => return a == b or eql(a.*, b.*),
            else => @compileError("structural equality on many/c pointer " ++ @typeName(T)),
        },
        .array => {
            for (a, b) |x, y| if (!eql(x, y)) return false;
            return true;
        },
        .optional => {
            if (a) |x| return if (b) |y| eql(x, y) else false;
            return b == null;
        },
        .@"struct" => |info| {
            inline for (info.field_names) |name| {
                if (!eql(@field(a, name), @field(b, name))) return false;
            }
            return true;
        },
        .@"union" => |info| {
            if (info.tag_type == null) @compileError("structural equality on untagged union " ++ @typeName(T));
            const Tag = std.meta.Tag(T);
            if (@as(Tag, a) != @as(Tag, b)) return false;
            switch (a) {
                inline else => |x, tag| return eql(x, @field(b, @tagName(tag))),
            }
        },
        .error_union => {
            if (a) |x| {
                return if (b) |y| eql(x, y) else |_| false;
            } else |ea| {
                return if (b) |_| false else |eb| ea == eb;
            }
        },
        else => @compileError("structural equality on " ++ @typeName(T)),
    }
}

fn isBytes(comptime C: type) bool {
    return switch (@typeInfo(C)) {
        .int, .bool => true,
        else => false,
    };
}

test "structural equality compares contents, not addresses" {
    const S = struct { name: []const u8, port: ?u8, tags: [2]u8 };
    const U = union(enum) { a: S, b: u32 };
    var buf = "abc".*;
    const x: U = .{ .a = .{ .name = "abc", .port = 1, .tags = .{ 1, 2 } } };
    const y: U = .{ .a = .{ .name = &buf, .port = 1, .tags = .{ 1, 2 } } };
    try std.testing.expect(eql(x, y));
    buf[0] = 'z';
    try std.testing.expect(!eql(x, y));
    try std.testing.expect(!eql(x, U{ .b = 1 }));
    try std.testing.expect(!eql(@as(?u8, null), @as(?u8, 0)));
}
