//! Scalar entries in the depth-first flattening of a wire value.
//!
//! Port of lib/wiretype/leaf.ml.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Schema = @import("schema.zig");
const Decimal = @import("decimal.zig");
const Value = @import("value.zig").Value;
const EncodeError = @import("encode_error.zig");
const encode = @import("encode.zig");
const Result = @import("../result.zig").Result;

pub const Raw = union(enum) { int: i64, bool: bool, bytes: []const u8 };

pub const Normalization = struct {
    decimal: []const u8,
    double: f64,
    unit: ?[]const u8,
    symbol: ?[]const u8,
};

const Leaf = @This();

path: []const u8,
raw: Raw,
normalization: ?Normalization,

/// Appends a validated field name to a canonical path.
pub fn fieldPath(arena: Allocator, parent: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (parent.len == 0) return name;
    return std.mem.concat(arena, u8, &.{ parent, ".", name });
}

/// Appends a zero-based array index to a canonical path.
pub fn indexPath(arena: Allocator, parent: []const u8, index: usize) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}[{d}]", .{ parent, index });
}

/// Builds an integer leaf. Without metadata the scale is one and the offset
/// is zero, as for an integer array element.
pub fn integer(arena: Allocator, path: []const u8, metadata: ?*const Schema.NumericMetadata, raw: i64) Allocator.Error!Result(Leaf, Decimal.NormalizeError) {
    var scale = Decimal.one;
    var offset = Decimal.zero;
    var unit: ?[]const u8 = null;
    var symbol: ?[]const u8 = null;
    if (metadata) |m| {
        scale = m.scale;
        offset = m.offset;
        unit = m.unit;
        for (m.symbols) |s| if (s.value == raw) {
            symbol = s.name;
            break;
        };
    }
    return switch (try Decimal.normalize(arena, raw, scale, offset)) {
        .ok => |n| .{ .ok = .{ .path = path, .raw = .{ .int = raw }, .normalization = .{ .decimal = n.decimal, .double = n.double, .unit = unit, .symbol = symbol } } },
        .err => |e| .{ .err = e },
    };
}

/// Builds a boolean leaf.
pub fn boolean(path: []const u8, raw: bool) Leaf {
    return .{ .path = path, .raw = .{ .bool = raw }, .normalization = null };
}

/// Builds a bytes leaf, including for an empty string.
pub fn bytes(path: []const u8, raw: []const u8) Leaf {
    return .{ .path = path, .raw = .{ .bytes = raw }, .normalization = null };
}

/// Caller-supplied raw scalar at a canonical path.
pub const Input = struct { path: []const u8, raw: Raw };

fn rawValue(raw: Raw) Value {
    return switch (raw) {
        .int => |n| .{ .int = n },
        .bool => |b| .{ .bool = b },
        .bytes => |s| .{ .bytes = s },
    };
}

/// Reconstructs a complete value in declaration order, inserting constants
/// and derived lengths or counts. Requires canonical, unique paths. After
/// checking syntax, schema membership and duplication, rejects the first
/// distinct input beyond `Schema.max_leaves` with `out_of_range` at that path.
pub fn toValue(arena: Allocator, schema: *const Schema, inputs: []const Input) Allocator.Error!Result(Value, EncodeError) {
    const entries = try arena.alloc(encode.LeafInput, inputs.len);
    for (inputs, entries) |i, *e| e.* = .{ .path = i.path, .value = rawValue(i.raw) };
    return encode.leaves(arena, schema, entries);
}

// PORT STATUS
// source: lib/wiretype/leaf.ml (+ .mli)
// status: complete
// divergences: `t` is not private (Zig has no private fields); paths and
//   normalizations live in a caller arena; to_value's `(string * input)
//   list` → `[]const Input`.
