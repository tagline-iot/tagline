//! `[@@deriving wiretype]` for Zig: comptime derivation of wiretype
//! descriptors and typed codecs from annotated structs. It replaces the
//! ppxlib rewriter `ppx_wiretype` (PORTING.md D8) together with its runtime
//! support `ppx_wiretype_runtime` (descriptor assembly).
//!
//! A derived struct declares its deriver arguments and per-field attributes:
//!
//!     const Golden = struct {
//!         x: i64,
//!         y: bool,
//!         pub const wiretype: derive.Options = .{ .id = "golden", .version = 1, .byte_order = .big };
//!         pub const wiretype_fields = .{
//!             .x = derive.Attr{ .uint = 8, .constant = 1 },
//!             .y = derive.Attr{ .bool = true },
//!         };
//!     };
//!
//! Field types: `i64` (`.uint`/`.int` N), `bool` (`.bool`), `[]const u8`
//! (`.bytes` N, `.length_field` or `.rest`), `[]const E` (`.count`,
//! `.count_field` or `.until_end`, plus `.max_count`), a derived struct
//! (nested record, or an inline bit group when it sets `Options.bits`), and
//! `?X` with `.when`. Element attributes go in `.element`; without it the
//! field's own scalar attributes apply to the element, as in OCaml. Misuse
//! is a compile error, as the ppx's located errors are.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const yojson = @import("../compat/yojson.zig");
const Schema = @import("schema.zig");
const Value = @import("value.zig").Value;
const Interp = @import("interp.zig");
const DecodeError = @import("decode_error.zig");
const EncodeError = @import("encode_error.zig");
const DescriptorError = @import("descriptor_error.zig");
const Result = @import("../result.zig").Result;

pub const Endian = enum { big, little };
pub const Order = enum { msb_first, lsb_first };
pub const Trailing = enum { reject, allow };
pub const Literal = union(enum) { int: i64, bool: bool };
pub const When = struct { field: []const u8, equals: Literal };

/// The `[@wiretype.*]` attributes of one field (or list element).
pub const Attr = struct {
    uint: ?u8 = null,
    int: ?u8 = null,
    bool: bool = false,
    endian: ?Endian = null,
    min: ?i64 = null,
    max: ?i64 = null,
    constant: ?i64 = null,
    scale: ?[]const u8 = null,
    offset: ?[]const u8 = null,
    unit: ?[]const u8 = null,
    bytes: ?u64 = null,
    length_field: ?[]const u8 = null,
    rest: bool = false,
    max_length: ?u64 = null,
    count: ?u64 = null,
    count_field: ?[]const u8 = null,
    until_end: bool = false,
    max_count: ?u64 = null,
    when: ?When = null,
    /// Attributes of a list's element type.
    element: ?*const Attr = null,
};

/// `[@@wiretype.bits N] [@@wiretype.order ...] [@@wiretype.endian ...]`.
pub const Bits = struct { width: u8, order: Order, endian: ?Endian = null };

/// The deriver arguments.
pub const Options = struct {
    id: []const u8,
    version: i64,
    byte_order: Endian,
    trailing: Trailing = .reject,
    max_length: u64 = 1024,
    bits: ?Bits = null,
    /// The OCaml type path that names this record's descriptor type
    /// (e.g. "Header.t"); default: the Zig type's own name.
    name: ?[]const u8 = null,
};

// --- comptime classification -------------------------------------------------

const FieldInfo = struct { name: [:0]const u8, type: type };

/// `name`/`type` pairs of a struct's fields (Zig 0.17 `Type.Struct` keeps
/// them in parallel arrays).
fn structFields(comptime T: type) []const FieldInfo {
    comptime {
        const s = @typeInfo(T).@"struct";
        var out: [s.field_names.len]FieldInfo = undefined;
        for (&out, s.field_names, s.field_types) |*o, n, t| o.* = .{ .name = n, .type = t };
        const final = out;
        return &final;
    }
}

pub fn isDerived(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, "wiretype");
}

fn isBitGroup(comptime T: type) bool {
    return isDerived(T) and T.wiretype.bits != null;
}

const Kind = enum { integer, boolean, octets, array, record, group };

fn kindOf(comptime F: type) Kind {
    if (F == i64) return .integer;
    if (F == bool) return .boolean;
    if (F == []const u8) return .octets;
    if (isDerived(F)) return if (isBitGroup(F)) .group else .record;
    switch (@typeInfo(F)) {
        .pointer => |p| if (p.size == .slice and F == []const p.child) return .array,
        else => {},
    }
    @compileError("wiretype: unsupported field type " ++ @typeName(F));
}

fn Element(comptime F: type) type {
    return @typeInfo(F).pointer.child;
}

fn fieldAttr(comptime T: type, comptime name: []const u8) Attr {
    if (!@hasDecl(T, "wiretype_fields")) return .{};
    if (!@hasField(@TypeOf(T.wiretype_fields), name)) return .{};
    return @field(T.wiretype_fields, name);
}

fn elementAttr(comptime a: Attr) Attr {
    if (a.element) |e| return e.*;
    var e = a;
    e.count = null;
    e.count_field = null;
    e.until_end = false;
    e.max_count = null;
    e.when = null;
    return e;
}

fn fieldIndex(comptime T: type, comptime name: []const u8) ?usize {
    inline for (comptime structFields(T), 0..) |f, i| if (comptime std.mem.eql(u8, f.name, name)) return i;
    return null;
}

/// The ppx's forward-reference check: a reference's head must name an
/// earlier field when it names a field of this record at all.
fn checkReference(comptime T: type, comptime index: usize, comptime ref: []const u8) void {
    const head = comptime if (std.mem.indexOfScalar(u8, ref, '.')) |i| ref[0..i] else ref;
    if (comptime fieldIndex(T, head)) |j| if (j >= index) @compileError("wiretype: forward reference to " ++ ref);
}

fn count(comptime bools: anytype) usize {
    var n: usize = 0;
    inline for (bools) |b| if (b) {
        n += 1;
    };
    return n;
}

/// Compile-time validation of one record (the ppx's located errors).
fn validate(comptime T: type) void {
    comptime {
        const fields = structFields(T);
        const group = T.wiretype.bits;
        var sum: usize = 0;
        for (fields, 0..) |f, i| {
            const a = fieldAttr(T, f.name);
            var F = f.type;
            if (@typeInfo(F) == .optional) {
                if (group != null) @compileError("wiretype: bit group members cannot be optional");
                if (a.when == null) @compileError("wiretype: missing wiretype.when_ attribute on " ++ f.name);
                checkReference(T, i, a.when.?.field);
                F = @typeInfo(F).optional.child;
            } else if (a.when != null) @compileError("wiretype: wiretype.when_ on a non-option field " ++ f.name);
            validateType(T, i, F, a, group != null);
            if (group != null) sum += if (F == bool) 1 else (a.uint orelse a.int.?);
        }
        if (group) |g| {
            if (g.width != 8 and g.width != 16 and g.width != 24 and g.width != 32) @compileError("wiretype: bit group width must be 8, 16, 24 or 32");
            if (sum != g.width) @compileError(std.fmt.comptimePrint("wiretype: bit group member widths sum to {d}, expected {d}", .{ sum, g.width }));
        }
    }
}

fn validateType(comptime T: type, comptime index: usize, comptime F: type, comptime a: Attr, comptime bit_member: bool) void {
    comptime {
        const kind = kindOf(F);
        if (bit_member and kind != .integer and kind != .boolean) @compileError("wiretype: bit group members must be int or bool");
        switch (kind) {
            .integer => {
                if (count(.{ a.uint != null, a.int != null }) != 1) @compileError("wiretype: exactly one of wiretype.uint or wiretype.int required");
                const bits = a.uint orelse a.int.?;
                const minimum: u8 = if (a.int != null) 2 else 1;
                if (bit_member) {
                    if (bits < minimum or bits > 32) @compileError("wiretype: invalid bit group member width");
                } else if (bits % 8 != 0 or bits < 8 or bits > 48) @compileError("wiretype: integer width must be 8, 16, 24, 32, 40 or 48");
            },
            .boolean => if (!a.bool) @compileError("wiretype: missing field type attribute (wiretype.bool)"),
            .octets => {
                if (count(.{ a.bytes != null, a.length_field != null, a.rest }) != 1) @compileError("wiretype: exactly one of wiretype.bytes, wiretype.length_field or wiretype.rest required");
                if (a.length_field) |r| checkReference(T, index, r);
            },
            .array => {
                if (count(.{ a.count != null, a.count_field != null, a.until_end }) != 1) @compileError("wiretype: exactly one of wiretype.count, wiretype.count_field or wiretype.until_end required");
                if (a.max_count == null) @compileError("wiretype: missing wiretype.max_count attribute");
                if (a.count_field) |r| checkReference(T, index, r);
                validateType(T, index, Element(F), elementAttr(a), false);
            },
            .record, .group => {},
        }
    }
}

// --- descriptor (ppx JSON + runtime assembly) --------------------------------

const Assigned = struct { type_name: []const u8, name: []const u8 };

const Builder = struct {
    arena: Allocator,
    assigned: std.ArrayList(Assigned) = .empty,
    /// `(name, {"fields": [...]})` definitions.
    definitions: std.ArrayList(struct { name: []const u8, json: []const u8 }) = .empty,

    fn used(self: *const Builder, name: []const u8) bool {
        for (self.assigned.items) |a| if (std.mem.eql(u8, a.name, name)) return true;
        return false;
    }

    /// `fresh_name`: the base, else base_2, base_3, ... within 64 bytes.
    fn freshName(self: *Builder, base: []const u8) Allocator.Error![]const u8 {
        var name = base;
        var index: usize = 2;
        while (self.used(name)) : (index += 1) {
            var suffix_buf: [24]u8 = undefined;
            const suffix = std.fmt.bufPrint(&suffix_buf, "_{d}", .{index}) catch unreachable;
            const prefix = base[0..@min(64 - suffix.len, base.len)];
            name = try std.mem.concat(self.arena, u8, &.{ prefix, suffix });
        }
        return name;
    }

    /// `collect`: the descriptor name of record `R`, materializing it once.
    fn nameFor(self: *Builder, comptime R: type) (Allocator.Error || Writer.Error)![]const u8 {
        for (self.assigned.items) |a| if (a.type_name.ptr == @typeName(R).ptr) return a.name;
        const name = try self.freshName(try nameBase(self.arena, referenceName(R)));
        try self.assigned.append(self.arena, .{ .type_name = @typeName(R), .name = name });
        var out: Writer.Allocating = .init(self.arena);
        try out.writer.writeAll("{\"fields\":");
        try writeFields(R, &out.writer, self);
        try out.writer.writeByte('}');
        try self.definitions.append(self.arena, .{ .name = name, .json = out.written() });
        return name;
    }
};

/// The OCaml type path naming `R` (`reference_name`).
fn referenceName(comptime R: type) []const u8 {
    if (R.wiretype.name) |n| return n;
    const full = @typeName(R);
    const i = std.mem.lastIndexOfScalar(u8, full, '.');
    return if (i) |k| full[k + 1 ..] else full;
}

/// `name_base`: lowercase, `[a-z0-9_]` only, starting with a letter, at
/// most 64 bytes.
pub fn nameBase(arena: Allocator, key: []const u8) Allocator.Error![]const u8 {
    var name = try arena.alloc(u8, key.len);
    for (key, 0..) |c, i| {
        const l = std.ascii.toLower(c);
        name[i] = if ((l >= 'a' and l <= 'z') or (l >= '0' and l <= '9') or l == '_') l else '_';
    }
    if (name.len == 0 or !(name[0] >= 'a' and name[0] <= 'z')) name = try std.mem.concat(arena, u8, &.{ "record_", name });
    return name[0..@min(64, name.len)];
}

fn str(w: *Writer, s: []const u8) Writer.Error!void {
    try yojson.writeString(w, s);
}

fn endianName(e: Endian) []const u8 {
    return @tagName(e);
}

fn writeLiteral(w: *Writer, l: Literal) Writer.Error!void {
    switch (l) {
        .int => |n| try w.print("{d}", .{n}),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
    }
}

/// The record's member list (`fields` JSON with nested records named).
fn writeFields(comptime T: type, w: *Writer, b: *Builder) (Allocator.Error || Writer.Error)!void {
    comptime validate(T);
    const opts = T.wiretype;
    try w.writeByte('[');
    inline for (comptime structFields(T), 0..) |f, i| {
        if (i > 0) try w.writeByte(',');
        const a = comptime fieldAttr(T, f.name);
        const F = comptime if (@typeInfo(f.type) == .optional) @typeInfo(f.type).optional.child else f.type;
        try w.writeAll("{\"name\":");
        try str(w, f.name);
        try w.writeAll(",\"type\":");
        try writeType(F, a, opts.bits != null, opts, w, b);
        if (comptime kindOf(F) == .integer) {
            if (a.min) |n| try w.print(",\"min\":{d}", .{n});
            if (a.max) |n| try w.print(",\"max\":{d}", .{n});
            if (a.constant) |n| try w.print(",\"constant\":{d}", .{n});
            if (a.scale) |s| {
                try w.writeAll(",\"scale\":");
                try str(w, s);
            }
            if (a.offset) |s| {
                try w.writeAll(",\"offset\":");
                try str(w, s);
            }
            if (a.unit) |s| {
                try w.writeAll(",\"unit\":");
                try str(w, s);
            }
        }
        if (a.when) |c| {
            try w.writeAll(",\"when\":{\"field\":");
            try str(w, c.field);
            try w.writeAll(",\"equals\":");
            try writeLiteral(w, c.equals);
            try w.writeByte('}');
        }
        try w.writeByte('}');
    }
    try w.writeByte(']');
}

fn writeType(comptime F: type, comptime a: Attr, comptime bit_member: bool, comptime opts: Options, w: *Writer, b: *Builder) (Allocator.Error || Writer.Error)!void {
    switch (comptime kindOf(F)) {
        .integer => {
            try w.print("{{\"kind\":\"{s}\",\"bits\":{d}", .{ if (a.uint != null) "uint" else "int", a.uint orelse a.int.? });
            if (!bit_member) try w.print(",\"endian\":\"{s}\"", .{endianName(a.endian orelse opts.byte_order)});
            try w.writeByte('}');
        },
        .boolean => try w.writeAll("{\"kind\":\"bool\"}"),
        .octets => {
            try w.writeAll("{\"kind\":\"bytes\"");
            if (a.bytes) |n| {
                try w.print(",\"length\":{d}", .{n});
            } else {
                if (a.length_field) |r| {
                    try w.writeAll(",\"length_field\":");
                    try str(w, r);
                } else try w.writeAll(",\"rest\":true");
                try w.print(",\"max_length\":{d}", .{a.max_length orelse opts.max_length});
            }
            try w.writeByte('}');
        },
        .array => {
            try w.writeAll("{\"kind\":\"array\"");
            if (a.count) |n| {
                try w.print(",\"count\":{d}", .{n});
            } else if (a.count_field) |r| {
                try w.writeAll(",\"count_field\":");
                try str(w, r);
            } else try w.writeAll(",\"until_end\":true");
            try w.print(",\"max_count\":{d},\"of\":", .{a.max_count.?});
            try writeType(Element(F), comptime elementAttr(a), false, opts, w, b);
            try w.writeByte('}');
        },
        .record => {
            try w.writeAll("{\"kind\":\"record\",\"ref\":");
            try str(w, try b.nameFor(F));
            try w.writeByte('}');
        },
        .group => try writeGroup(F, w, b),
    }
}

/// `bit_group`: the inline `{"kind":"bits", ...}` descriptor of `G`.
fn writeGroup(comptime G: type, w: *Writer, b: *Builder) (Allocator.Error || Writer.Error)!void {
    const g = G.wiretype.bits.?;
    try w.print("{{\"fields\":", .{});
    try writeFields(G, w, b);
    try w.print(",\"kind\":\"bits\",\"bits\":{d},\"order\":\"{s}\",\"endian\":\"{s}\"}}", .{ g.width, @tagName(g.order), endianName(g.endian orelse G.wiretype.byte_order) });
}

/// The complete descriptor JSON of `T` (`Ppx_wiretype_runtime.schema`'s
/// input), in `arena`.
pub fn descriptorJson(comptime T: type, arena: Allocator) Allocator.Error![]const u8 {
    return descriptorJsonInner(T, arena) catch |e| switch (e) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
}

fn descriptorJsonInner(comptime T: type, arena: Allocator) (Allocator.Error || Writer.Error)![]const u8 {
    comptime validate(T);
    var b: Builder = .{ .arena = arena };
    var root: Writer.Allocating = .init(arena);
    if (comptime isBitGroup(T)) {
        try root.writer.writeAll("[{\"name\":\"group\",\"type\":");
        try writeGroup(T, &root.writer, &b);
        try root.writer.writeAll("}]");
    } else try writeFields(T, &root.writer, &b);
    const opts = T.wiretype;
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.writeAll("{\"format\":\"wiretype/1\",\"fields\":");
    try w.writeAll(root.written());
    try w.writeAll(",\"types\":{");
    // Newest definition first, as the OCaml list is built.
    var i = b.definitions.items.len;
    while (i > 0) {
        i -= 1;
        const d = b.definitions.items[i];
        try str(w, d.name);
        try w.writeByte(':');
        try w.writeAll(d.json);
        if (i > 0) try w.writeByte(',');
    }
    try w.writeAll("},\"id\":");
    try str(w, opts.id);
    try w.print(",\"version\":{d},\"byte_order\":\"{s}\",\"trailing\":\"{s}\",\"max_length\":{d}}}", .{ opts.version, endianName(opts.byte_order), @tagName(opts.trailing), opts.max_length });
    return out.written();
}

/// `schema`: the validated schema of `T`, or the descriptor error (an
/// invalid descriptor is a programming error; OCaml raises
/// `Invalid_argument "wiretype: <code> at <pointer>"`).
pub fn schema(comptime T: type, arena: Allocator) Allocator.Error!Result(Schema, DescriptorError) {
    return Schema.ofString(arena, try descriptorJson(T, arena));
}

// --- values ------------------------------------------------------------------

/// `wiretype_<type>_to_value`. A bit group gives its member record (the
/// group's own schema wraps it in the root field `group`).
pub fn toValue(comptime T: type, arena: Allocator, v: T) Allocator.Error!Value {
    const fields = comptime structFields(T);
    var members = try arena.alloc(Value.Member, fields.len);
    var n: usize = 0;
    inline for (fields) |f| {
        const raw = @field(v, f.name);
        if (@typeInfo(f.type) == .optional) {
            if (raw) |x| {
                members[n] = .{ .name = f.name, .value = try typeValue(@typeInfo(f.type).optional.child, arena, x) };
                n += 1;
            }
        } else {
            members[n] = .{ .name = f.name, .value = try typeValue(f.type, arena, raw) };
            n += 1;
        }
    }
    return .{ .record = members[0..n] };
}

fn typeValue(comptime F: type, arena: Allocator, x: F) Allocator.Error!Value {
    return switch (comptime kindOf(F)) {
        .integer => .{ .int = x },
        .boolean => .{ .bool = x },
        .octets => .{ .bytes = x },
        .array => blk: {
            const items = try arena.alloc(Value, x.len);
            for (x, 0..) |e, i| items[i] = try typeValue(Element(F), arena, e);
            break :blk .{ .array = items };
        },
        .record, .group => try toValue(F, arena, x),
    };
}

pub const ValueError = error{ValueMismatch} || Allocator.Error;

fn member(v: Value, name: []const u8) ?Value {
    if (v != .record) return null;
    for (v.record) |m| if (std.mem.eql(u8, m.name, name)) return m.value;
    return null;
}

/// `wiretype_<type>_of_value`: expects a successful interpreter result for
/// its record; anything else is `error.ValueMismatch`.
pub fn fromValue(comptime T: type, arena: Allocator, v: Value) ValueError!T {
    if (v != .record) return error.ValueMismatch;
    var out: T = undefined;
    inline for (comptime structFields(T)) |f| {
        const m = member(v, f.name);
        if (@typeInfo(f.type) == .optional) {
            @field(out, f.name) = if (m) |x| try typeOf(@typeInfo(f.type).optional.child, arena, x) else null;
        } else {
            @field(out, f.name) = try typeOf(f.type, arena, m orelse return error.ValueMismatch);
        }
    }
    return out;
}

fn typeOf(comptime F: type, arena: Allocator, v: Value) ValueError!F {
    switch (comptime kindOf(F)) {
        .integer => return if (v == .int) v.int else error.ValueMismatch,
        .boolean => return if (v == .bool) v.bool else error.ValueMismatch,
        .octets => return if (v == .bytes) v.bytes else error.ValueMismatch,
        .array => {
            if (v != .array) return error.ValueMismatch;
            const items = try arena.alloc(Element(F), v.array.len);
            for (v.array, 0..) |e, i| items[i] = try typeOf(Element(F), arena, e);
            return items;
        },
        .record, .group => return fromValue(F, arena, v),
    }
}

// --- typed codecs ------------------------------------------------------------

/// The derived `schema`, `encode` and `decode` of `T`.
pub fn Codec(comptime T: type) type {
    return struct {
        const Self = @This();
        schema: Schema,

        /// `error.InvalidDescriptor` when `schema(T)` fails validation.
        pub fn init(arena: Allocator) (Allocator.Error || error{InvalidDescriptor})!Self {
            return switch (try schema(T, arena)) {
                .ok => |s| .{ .schema = s },
                .err => error.InvalidDescriptor,
            };
        }

        /// The value `encode` hands the interpreter.
        pub fn wireValue(arena: Allocator, v: T) Allocator.Error!Value {
            const raw = try toValue(T, arena, v);
            if (comptime !isBitGroup(T)) return raw;
            const wrapped = try arena.alloc(Value.Member, 1);
            wrapped[0] = .{ .name = "group", .value = raw };
            return .{ .record = wrapped };
        }

        /// `encode`: the payload, or the interpreter's encode error.
        pub fn encode(self: *const Self, arena: Allocator, v: T) Allocator.Error!Result([]const u8, EncodeError) {
            return Interp.encode(arena, &self.schema, try wireValue(arena, v));
        }

        /// `decode`: the record, or the interpreter's decode error.
        pub fn decode(self: *const Self, arena: Allocator, payload: []const u8) Allocator.Error!Result(T, DecodeError) {
            const decoded = switch (try Interp.decode(arena, &self.schema, payload)) {
                .ok => |d| d,
                .err => |e| return .{ .err = e },
            };
            const raw = if (comptime isBitGroup(T)) member(decoded.value, "group").? else decoded.value;
            return .{
                .ok = fromValue(T, arena, raw) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // The interpreter's value always matches the derived schema.
                    error.ValueMismatch => unreachable,
                },
            };
        }
    };
}

// PORT STATUS
// source: lib/ppx_wiretype/ppx_wiretype_runtime.ml (+ the descriptor side of
//   lib/ppx_wiretype/ppx_wiretype.ml, which has no Zig counterpart: D8)
// status: complete
// deviations: attributes are `wiretype`/`wiretype_fields` declarations
//   checked at comptime; typed `encode`/`decode` go through the value
//   interpreter (`to_value` + `Interp`) instead of the generated
//   `Codec.Read`/`Codec.Write` fast path, so they agree with it by
//   construction (the OCaml acceptance test's differential property);
//   schemas are built explicitly into a caller arena (`Codec.init`), not at
//   module initialization; ppx diagnostics are compile errors.
