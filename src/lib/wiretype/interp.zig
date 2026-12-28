//! Pure wiretype/1 interpreter.
//!
//! Port of lib/wiretype/interp.ml.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Schema = @import("schema.zig");
const Reader = @import("reader.zig");
const Leaf = @import("leaf.zig");
const Value = @import("value.zig").Value;
const DecodeError = @import("decode_error.zig");
const EncodeError = @import("encode_error.zig");
const encode_ = @import("encode.zig");
const Result = @import("compat").Result;

/// The raw value tree, scalar leaves in traversal order, and the length of
/// the decoded prefix.
pub const Decoded = struct { value: Value, leaves: []const Leaf, consumed_bytes: usize };

/// Declaration slots include absent fields; separate from the public
/// record, which omits them.
const Slot = union(enum) { empty, scalar: Schema.Literal, fields: []Slot };

const Scope = struct {
    schema_scope: *const Schema.Scope,
    slots: []Slot,
    parent: ?*const Scope,
};

const Fail = error{Decode} || Allocator.Error;

const State = struct {
    arena: Allocator,
    schema: *const Schema,
    reader: Reader,
    leaves: std.ArrayList(Leaf) = .empty,
    failure: DecodeError = undefined,

    fn fail(s: *State, kind: DecodeError.Kind, at: DecodeError.Location) Fail {
        s.failure = .{ .kind = kind, .location = at };
        return error.Decode;
    }
};

fn location(path: []const u8, p: Reader.Position) DecodeError.Location {
    return .{ .path = path, .byte_offset = p.byte_offset, .bit_offset = p.bit_offset };
}

fn read(s: *State, path: []const u8, r: anytype) Fail!@TypeOf(r.ok) {
    return switch (r) {
        .ok => |v| v,
        .err => |e| switch (e) {
            .truncated => |at| s.fail(.truncated, location(path, at)),
            // Widths and layouts are validated; extents are checked first.
            .invalid_width, .invalid_layout, .invalid_length => unreachable,
        },
    };
}

/// Validated targets refer only to completed, unconditional scalars.
fn resolve(scope: *const Scope, reference: *const Schema.Reference) Schema.Literal {
    const target = Schema.referenceTarget(scope.schema_scope, reference).?;
    var owner = scope;
    for (0..target.enclosing_records) |_| owner = owner.parent.?;
    var slot: Slot = .{ .fields = owner.slots };
    for (target.field_indices) |i| slot = slot.fields[i];
    return slot.scalar;
}

fn present(scope: *const Scope, field: *const Schema.Field) bool {
    const c = field.condition orelse return true;
    return switch (c) {
        .equals => |*e| resolve(scope, &e.reference).eql(e.value),
        .in => |*in_| blk: {
            const actual = resolve(scope, &in_.reference);
            for (in_.values) |v| if (actual.eql(v)) break :blk true;
            break :blk false;
        },
    };
}

fn checkConstant(s: *State, at: DecodeError.Location, field: ?*const Schema.Field, actual: Schema.Literal) Fail!void {
    const f = field orelse return;
    if (f.constant) |expected| if (!actual.eql(expected)) return s.fail(.invalid_constant, at);
}

const Decoded1 = struct { value: Value, slot: Slot };

fn emit(s: *State, at: DecodeError.Location, leaf: Leaf, value: Value, slot: Slot) Fail!Decoded1 {
    if (s.leaves.items.len >= Schema.max_leaves) return s.fail(.limit_exceeded, at);
    try s.leaves.append(s.arena, leaf);
    return .{ .value = value, .slot = slot };
}

fn integer(s: *State, at: DecodeError.Location, field: ?*const Schema.Field, raw: i64) Fail!Decoded1 {
    try checkConstant(s, at, field, .{ .integer = raw });
    const metadata: ?*const Schema.NumericMetadata = if (field) |f| (if (f.numeric) |*m| m else null) else null;
    if (metadata) |m| if (raw < m.min or raw > m.max) return s.fail(.out_of_range, at);
    if (s.leaves.items.len >= Schema.max_leaves) return s.fail(.limit_exceeded, at);
    // Wire values fit 48 bits; normalization size is bounded by the descriptor.
    const leaf = Leaf.integer(s.arena, at.path, metadata, raw) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.RawOutOfRange, error.ResultTooLong => unreachable,
    };
    return emit(s, at, leaf, .{ .int = raw }, .{ .scalar = .{ .integer = raw } });
}

fn boolean(s: *State, at: DecodeError.Location, field: ?*const Schema.Field, raw: bool) Fail!Decoded1 {
    try checkConstant(s, at, field, .{ .boolean = raw });
    return emit(s, at, Leaf.boolean(at.path, raw), .{ .bool = raw }, .{ .scalar = .{ .boolean = raw } });
}

fn extent(s: *State, scope: *const Scope, e: *const Schema.Extent) i64 {
    return switch (e.*) {
        .fixed => |n| @intCast(n),
        .remaining => @intCast(s.reader.remaining()),
        .referenced => |*r| resolve(scope, r).integer,
    };
}

fn record(s: *State, schema_scope: *const Schema.Scope, parent: ?*const Scope, path: []const u8, fields: []const Schema.Field) Fail!Decoded1 {
    const slots = try s.arena.alloc(Slot, fields.len);
    @memset(slots, .empty);
    const scope: Scope = .{ .schema_scope = schema_scope, .slots = slots, .parent = parent };
    var values: std.ArrayList(Value.Member) = .empty;
    for (fields, 0..) |*field, index| {
        if (!present(&scope, field)) continue;
        const child_path = try Leaf.fieldPath(s.arena, path, field.name);
        const d = try decodeType(s, &scope, child_path, field, &field.typ);
        slots[index] = d.slot;
        try values.append(s.arena, .{ .name = field.name, .value = d.value });
    }
    return .{ .value = .{ .record = values.items }, .slot = .{ .fields = slots } };
}

fn decodeType(s: *State, scope: *const Scope, path: []const u8, field: ?*const Schema.Field, typ: *const Schema.FieldType) Fail!Decoded1 {
    const at = location(path, s.reader.position());
    switch (typ.*) {
        .int => |i| return integer(s, at, field, try read(s, path, s.reader.readInt(i.endian, i.bits, i.signed))),
        .bool => {
            const raw = try read(s, path, s.reader.readInt(.big, 8, false));
            return switch (raw) {
                0 => boolean(s, at, field, false),
                1 => boolean(s, at, field, true),
                else => s.fail(.invalid_bool, at),
            };
        },
        .bytes => |*b| {
            const length = extent(s, scope, &b.length);
            if (length > b.max_length) return s.fail(.length_exceeds_max, at);
            const raw = try read(s, path, s.reader.readBytes(length));
            return emit(s, at, Leaf.bytes(path, raw), .{ .bytes = raw }, .empty);
        },
        .bits => |b| return group(s, path, b.bits, b.endian, b.order, b.fields),
        .record => |*r| {
            const schema_scope = Schema.recordScope(scope.schema_scope, r).?;
            return record(s, schema_scope, scope, path, s.schema.namedType(r.type_name).?);
        },
        .array => |*a| return array(s, scope, path, at, a.element, &a.count, a.max_count),
        .@"switch" => |*sw| {
            const actual = resolve(scope, &sw.selector);
            for (sw.cases) |*c| if (actual.eql(c.value)) return decodeType(s, scope, path, null, &c.typ);
            if (sw.default) |d| return decodeType(s, scope, path, null, d);
            return s.fail(.unknown_case, at);
        },
    }
}

fn group(s: *State, path: []const u8, bits: usize, endian: Schema.ByteOrder, order: Schema.BitOrder, fields: []const Schema.Field) Fail!Decoded1 {
    var layout: [32]Reader.BitField = undefined;
    for (fields, 0..) |f, i| layout[i] = switch (f.typ) {
        .int => |n| .{ .bits = n.bits, .signed = n.signed },
        .bool => .{ .bits = 1, .signed = false },
        else => unreachable,
    };
    var members_buf: [32]Reader.Member = undefined;
    const members = try read(s, path, s.reader.readGroup(endian, order, bits, layout[0..fields.len], &members_buf));
    const slots = try s.arena.alloc(Slot, fields.len);
    const values = try s.arena.alloc(Value.Member, fields.len);
    for (fields, members, 0..) |*field, m, index| {
        const at = location(try Leaf.fieldPath(s.arena, path, field.name), m.position);
        const d = switch (field.typ) {
            .int => try integer(s, at, field, m.value),
            .bool => try boolean(s, at, field, m.value == 1),
            else => unreachable,
        };
        slots[index] = d.slot;
        values[index] = .{ .name = field.name, .value = d.value };
    }
    return .{ .value = .{ .record = values }, .slot = .{ .fields = slots } };
}

fn array(s: *State, scope: *const Scope, path: []const u8, at: DecodeError.Location, element: *const Schema.FieldType, count_extent: *const Schema.Extent, max_count: usize) Fail!Decoded1 {
    const until_end = count_extent.* == .remaining;
    var count: usize = max_count;
    if (!until_end) {
        const n = extent(s, scope, count_extent);
        if (n > max_count) return s.fail(.count_exceeds_max, at);
        count = @intCast(n);
    }
    var values: std.ArrayList(Value) = .empty;
    var index: usize = 0;
    while (true) : (index += 1) {
        const finished = if (until_end) s.reader.remaining() == 0 else index == count;
        if (finished) return .{ .value = .{ .array = values.items }, .slot = .empty };
        if (index == count) return s.fail(.count_exceeds_max, location(path, s.reader.position()));
        const element_path = try Leaf.indexPath(s.arena, path, index);
        try values.append(s.arena, (try decodeType(s, scope, element_path, null, element)).value);
    }
}

/// Decodes a payload in one forward traversal, stopping at the first error.
/// Results live in `arena` and borrow `payload`.
pub fn decode(arena: Allocator, schema: *const Schema, payload: []const u8) Allocator.Error!Result(Decoded, DecodeError) {
    var s: State = .{ .arena = arena, .schema = schema, .reader = .init(payload) };
    if (payload.len > schema.document.max_length) return .{ .err = .{ .kind = .too_long, .location = location("", s.reader.position()) } };
    const d = record(&s, schema.rootScope(), null, "", schema.document.fields) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Decode => return .{ .err = s.failure },
    };
    const at = location("", s.reader.position());
    if (schema.document.trailing == .reject and s.reader.remaining() > 0) return .{ .err = .{ .kind = .trailing_bytes, .location = at } };
    return .{ .ok = .{ .value = d.value, .leaves = s.leaves.items, .consumed_bytes = at.byte_offset } };
}

/// Encodes the active fields. Constants and referenced lengths or counts
/// may be omitted from the tree and are checked when supplied.
pub fn encode(arena: Allocator, schema: *const Schema, value: Value) Allocator.Error!Result([]const u8, EncodeError) {
    return encode_.tree(arena, schema, value);
}

// PORT STATUS
// source: lib/wiretype/interp.ml (+ .mli)
// status: complete
// divergences: results in a caller arena (byte leaves borrow the payload);
//   the leaf is built before `emit` checks the cap only to share code —
//   the cap is checked first, as in OCaml, so no leaf escapes.
