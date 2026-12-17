//! Validated wiretype/1 descriptors and their immutable field declarations.
//!
//! Port of lib/wiretype/schema.ml. Validation order is part of the contract
//! (the conformance vectors check the first error), so every check runs in
//! the OCaml order. A schema and its errors live in the caller's arena.

const std = @import("std");
const Allocator = std.mem.Allocator;
const json = @import("../compat/yojson.zig");
const Decimal = @import("decimal.zig");
const DescriptorError = @import("descriptor_error.zig");
const descriptor_json = @import("descriptor_json.zig");
const Result = @import("../result.zig").Result;

pub const ByteOrder = enum { big, little };
pub const BitOrder = enum { msb_first, lsb_first };
pub const Trailing = enum { reject, allow };

pub const Literal = union(enum) {
    integer: i64,
    boolean: bool,

    pub fn eql(a: Literal, b: Literal) bool {
        return switch (a) {
            .integer => |x| b == .integer and b.integer == x,
            .boolean => |x| b == .boolean and b.boolean == x,
        };
    }
};

/// A validated dotted field path. `pointer` locates it in the descriptor
/// and identifies it within its scope.
pub const Reference = struct { path: []const []const u8, pointer: []const u8 };

/// An occurrence of a named record type at `site` (a JSON pointer).
pub const RecordReference = struct { type_name: []const u8, site: []const u8 };

/// Number of lexical scopes to ascend, then zero-based declaration indices
/// through records and bit groups.
pub const ReferenceTarget = struct { enclosing_records: usize, field_indices: []const usize };

/// A lexical record context from a validated schema.
pub const Scope = struct {
    /// Keyed by reference pointer.
    targets: std.StringHashMapUnmanaged(ReferenceTarget) = .empty,
    /// Keyed by record occurrence site.
    records: std.StringHashMapUnmanaged(*const Scope) = .empty,
};

pub const Condition = union(enum) {
    equals: struct { reference: Reference, value: Literal },
    in: struct { reference: Reference, values: []const Literal },

    pub fn reference(self: *const Condition) *const Reference {
        return switch (self.*) {
            inline else => |*c| &c.reference,
        };
    }
};

pub const Extent = union(enum) { fixed: usize, referenced: Reference, remaining };
pub const Integer = struct { signed: bool, bits: usize, endian: ByteOrder };

pub const Case = struct { value: Literal, typ: FieldType };

pub const FieldType = union(enum) {
    int: Integer,
    bool,
    bytes: struct { length: Extent, max_length: usize },
    bits: struct { bits: usize, endian: ByteOrder, order: BitOrder, fields: []const Field },
    record: RecordReference,
    array: struct { element: *const FieldType, count: Extent, max_count: usize },
    @"switch": struct { selector: Reference, cases: []const Case, default: ?*const FieldType },
};

pub const Symbol = struct { value: i64, name: []const u8 };

pub const NumericMetadata = struct {
    min: i64,
    max: i64,
    scale: Decimal.Decimal,
    offset: Decimal.Decimal,
    unit: ?[]const u8,
    symbols: []const Symbol,
};

/// A validated field declaration.
pub const Field = struct {
    /// Local to its containing record or bit group.
    name: []const u8,
    /// The wire type with defaults applied.
    typ: FieldType,
    pointer: []const u8,
    condition: ?Condition,
    constant: ?Literal,
    numeric: ?NumericMetadata,
    description: ?[]const u8,
};

pub const TypeDef = struct { name: []const u8, fields: []const Field };

pub const Document = struct {
    id: []const u8,
    version: i64,
    byte_order: ByteOrder,
    max_length: usize,
    trailing: Trailing,
    fields: []const Field,
    /// Sorted by name.
    types: []const TypeDef,
};

const Schema = @This();

document: Document,
scope: *const Scope,
canonical: []const u8,

/// The runtime cap on decoded scalar leaves.
pub const max_leaves = 1024;

pub fn namedType(self: *const Schema, name: []const u8) ?[]const Field {
    return findType(self.document.types, name);
}

fn findType(types: []const TypeDef, name: []const u8) ?[]const Field {
    var lo: usize = 0;
    var hi = types.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        switch (std.mem.order(u8, types[mid].name, name)) {
            .eq => return types[mid].fields,
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    return null;
}

/// The context entered at this named record occurrence in the given scope.
pub fn recordScope(scope: *const Scope, reference: *const RecordReference) ?*const Scope {
    return scope.records.get(reference.site);
}

/// The pre-resolved location of a reference occurring in this scope.
pub fn referenceTarget(scope: *const Scope, reference: *const Reference) ?ReferenceTarget {
    return scope.targets.get(reference.pointer);
}

// ------------------------------------------------------------ validation

const Fail = error{Validation} || Allocator.Error;

const V = struct {
    arena: Allocator,
    failure: DescriptorError = undefined,
    byte_order: ByteOrder = .big,
    declarations: usize = 0,

    fn fail(v: *V, kind: DescriptorError.Kind, pointer: []const u8) Fail {
        v.failure = .{ .kind = kind, .pointer = pointer };
        return error.Validation;
    }

    fn invalid(v: *V, pointer: []const u8) Fail {
        return v.fail(.invalid_value, pointer);
    }

    fn limit(v: *V, pointer: []const u8) Fail {
        return v.fail(.limit_exceeded, pointer);
    }

    fn child(v: *V, parent: []const u8, key: []const u8) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        try out.ensureTotalCapacity(v.arena, parent.len + 1 + key.len);
        out.appendSliceAssumeCapacity(parent);
        out.appendAssumeCapacity('/');
        for (key) |c| switch (c) {
            '/' => try out.appendSlice(v.arena, "~1"),
            '~' => try out.appendSlice(v.arena, "~0"),
            else => try out.append(v.arena, c),
        };
        return out.items;
    }

    fn index(v: *V, pointer: []const u8, i: usize) Allocator.Error![]const u8 {
        var buf: [24]u8 = undefined;
        return v.child(pointer, std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable);
    }
};

fn ascii(text: []const u8) bool {
    for (text) |c| if (c < ' ' or c > '~') return false;
    return true;
}

fn isLower(c: u8) bool {
    return c >= 'a' and c <= 'z';
}

fn isAlnum(c: u8) bool {
    return isLower(c) or std.ascii.isDigit(c);
}

fn validName(text: []const u8) bool {
    if (text.len == 0 or text.len > 64 or !isLower(text[0])) return false;
    for (text) |c| if (!(isAlnum(c) or c == '_')) return false;
    return true;
}

fn validId(text: []const u8) bool {
    if (text.len == 0 or text.len > 128 or !isAlnum(text[0])) return false;
    for (text) |c| if (!(isAlnum(c) or c == '.' or c == '_' or c == '-')) return false;
    return true;
}

fn textOf(v: *V, pointer: []const u8, value: json.Value) Fail![]const u8 {
    if (value == .string and ascii(value.string)) return value.string;
    return v.invalid(pointer);
}

fn checkedName(v: *V, comptime validator: fn ([]const u8) bool, pointer: []const u8, value: json.Value) Fail![]const u8 {
    const s = try textOf(v, pointer, value);
    if (!validator(s)) return v.fail(.invalid_name, pointer);
    return s;
}

fn parseReference(v: *V, pointer: []const u8, value: json.Value) Fail!Reference {
    const s = try textOf(v, pointer, value);
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, s, '.');
    while (it.next()) |p| try parts.append(v.arena, p);
    for (parts.items) |p| if (!validName(p)) return v.fail(.invalid_name, pointer);
    return .{ .path = parts.items, .pointer = pointer };
}

const Members = []const json.Value.Member;

fn keyLess(_: void, a: json.Value.Member, b: json.Value.Member) bool {
    return std.mem.order(u8, a.key, b.key) == .lt;
}

fn sortedObject(v: *V, pointer: []const u8, value: json.Value) Fail!Members {
    if (value != .assoc) return v.invalid(pointer);
    const fields = try v.arena.dupe(json.Value.Member, value.assoc);
    std.mem.sort(json.Value.Member, fields, {}, keyLess); // stable
    for (fields, 0..) |f, i| {
        if (!ascii(f.key)) return v.invalid(try v.child(pointer, f.key));
        if (i > 0 and std.mem.eql(u8, fields[i - 1].key, f.key)) return v.fail(.duplicate_name, try v.child(pointer, f.key));
    }
    return fields;
}

fn get(fields: Members, key: []const u8) ?json.Value {
    for (fields) |f| if (std.mem.eql(u8, f.key, key)) return f.value;
    return null;
}

fn has(fields: Members, key: []const u8) bool {
    return get(fields, key) != null;
}

fn contains(list: []const []const u8, key: []const u8) bool {
    for (list) |k| if (std.mem.eql(u8, k, key)) return true;
    return false;
}

fn strLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn shape(v: *V, pointer: []const u8, fields: Members, required: []const []const u8, optional: []const []const u8) Fail!void {
    for (fields) |f| {
        if (!(contains(required, f.key) or contains(optional, f.key))) return v.fail(.unknown_attribute, try v.child(pointer, f.key));
    }
    const sorted = try v.arena.dupe([]const u8, required);
    std.mem.sort([]const u8, sorted, {}, strLess);
    for (sorted) |key| if (!has(fields, key)) return v.fail(.missing_attribute, try v.child(pointer, key));
}

fn objectFields(v: *V, pointer: []const u8, value: json.Value, required: []const []const u8, optional: []const []const u8) Fail!Members {
    const fields = try sortedObject(v, pointer, value);
    try shape(v, pointer, fields, required, optional);
    return fields;
}

fn listOf(v: *V, pointer: []const u8, value: json.Value) Fail![]const json.Value {
    if (value == .list) return value.list;
    return v.invalid(pointer);
}

fn trueOnly(v: *V, pointer: []const u8, value: json.Value) Fail!void {
    if (!(value == .bool and value.bool)) return v.invalid(pointer);
}

fn int64(v: *V, pointer: []const u8, value: json.Value) Fail!i64 {
    return switch (value) {
        .int => |n| n,
        .intlit => |token| std.fmt.parseInt(i64, token, 10) catch v.invalid(pointer),
        else => v.invalid(pointer),
    };
}

fn size(v: *V, max: usize, pointer: []const u8, value: json.Value) Fail!usize {
    const n: i64 = switch (value) {
        .int => |n| n,
        .intlit => |token| std.fmt.parseInt(i64, token, 10) catch {
            return if (token[0] == '-') v.invalid(pointer) else v.limit(pointer);
        },
        else => return v.invalid(pointer),
    };
    if (n < 0) return v.invalid(pointer);
    if (n > max) return v.limit(pointer);
    return @intCast(n);
}

fn width(v: *V, supported: anytype, pointer: []const u8, value: json.Value) Fail!usize {
    return switch (value) {
        .int => |bits| if (supported.ok(bits)) @intCast(bits) else v.fail(.invalid_width, pointer),
        .intlit => v.fail(.invalid_width, pointer),
        else => v.invalid(pointer),
    };
}

fn byteWidth(bits: i64) bool {
    return switch (bits) {
        8, 16, 24, 32, 40, 48 => true,
        else => false,
    };
}

fn containerWidth(bits: i64) bool {
    return switch (bits) {
        8, 16, 24, 32 => true,
        else => false,
    };
}

fn endian(v: *V, pointer: []const u8, value: json.Value) Fail!ByteOrder {
    const s = try textOf(v, pointer, value);
    if (std.mem.eql(u8, s, "big")) return .big;
    if (std.mem.eql(u8, s, "little")) return .little;
    return v.invalid(pointer);
}

fn bitOrder(v: *V, pointer: []const u8, value: json.Value) Fail!BitOrder {
    const s = try textOf(v, pointer, value);
    if (std.mem.eql(u8, s, "msb_first")) return .msb_first;
    if (std.mem.eql(u8, s, "lsb_first")) return .lsb_first;
    return v.invalid(pointer);
}

fn trailingPolicy(v: *V, pointer: []const u8, value: json.Value) Fail!Trailing {
    const s = try textOf(v, pointer, value);
    if (std.mem.eql(u8, s, "reject")) return .reject;
    if (std.mem.eql(u8, s, "allow")) return .allow;
    return v.invalid(pointer);
}

const Bounds = struct { min: i64, max: i64 };

pub fn bounds(signed: bool, bits: usize) Bounds {
    const magnitude = @as(i64, 1) << @intCast(if (signed) bits - 1 else bits);
    return .{ .min = if (signed) -magnitude else 0, .max = magnitude - 1 };
}

fn inBounds(value: i64, b: Bounds) bool {
    return value >= b.min and value <= b.max;
}

fn boundedInteger(v: *V, pointer: []const u8, value: json.Value, b: Bounds) Fail!i64 {
    const n = try int64(v, pointer, value);
    if (!inBounds(n, b)) return v.invalid(pointer);
    return n;
}

fn literal(v: *V, pointer: []const u8, value: json.Value) Fail!Literal {
    if (value == .bool) return .{ .boolean = value.bool };
    return .{ .integer = try int64(v, pointer, value) };
}

const LiteralSet = std.AutoHashMapUnmanaged(Literal, void);

fn addLiteral(v: *V, pointer: []const u8, value: Literal, seen: *LiteralSet) Fail!void {
    if ((try seen.fetchPut(v.arena, value, {})) != null) return v.fail(.duplicate_value, pointer);
}

fn parseCondition(v: *V, pointer: []const u8, value: json.Value) Fail!Condition {
    const fields = try objectFields(v, pointer, value, &.{"field"}, &.{ "equals", "in" });
    const equals = get(fields, "equals");
    const in_ = get(fields, "in");
    if (equals != null and in_ == null) {
        const lit = try literal(v, try v.child(pointer, "equals"), equals.?);
        return .{ .equals = .{ .reference = try parseReference(v, try v.child(pointer, "field"), get(fields, "field").?), .value = lit } };
    }
    if (equals == null and in_ != null) {
        const target = try parseReference(v, try v.child(pointer, "field"), get(fields, "field").?);
        const in_pointer = try v.child(pointer, "in");
        var seen: LiteralSet = .empty;
        const items = try listOf(v, in_pointer, in_.?);
        const values = try v.arena.alloc(Literal, items.len);
        for (items, values, 0..) |item, *slot, i| {
            const p = try v.index(in_pointer, i);
            slot.* = try literal(v, p, item);
            try addLiteral(v, p, slot.*, &seen);
        }
        return .{ .in = .{ .reference = target, .values = values } };
    }
    if (equals == null) return v.fail(.missing_attribute, pointer);
    return v.invalid(pointer);
}

fn decimal(v: *V, nonzero: bool, pointer: []const u8, value: json.Value) Fail!Decimal.Decimal {
    return switch (Decimal.ofString(try textOf(v, pointer, value))) {
        .ok => |d| if (!nonzero or !Decimal.isZero(d)) d else v.fail(.invalid_decimal, pointer),
        .err => |e| switch (e) {
            .invalid_decimal => v.fail(.invalid_decimal, pointer),
            .too_many_digits => v.limit(pointer),
        },
    };
}

fn limitedText(v: *V, max: usize, pointer: []const u8, value: json.Value) Fail![]const u8 {
    const s = try textOf(v, pointer, value);
    if (s.len > max) return v.limit(pointer);
    return s;
}

fn parseSymbols(v: *V, pointer: []const u8, value: json.Value, b: Bounds) Fail![]const Symbol {
    var seen: LiteralSet = .empty;
    const items = try listOf(v, pointer, value);
    const out = try v.arena.alloc(Symbol, items.len);
    for (items, out, 0..) |item, *slot, i| {
        const p = try v.index(pointer, i);
        const fields = try objectFields(v, p, item, &.{ "name", "value" }, &.{});
        const name_pointer = try v.child(p, "name");
        const name = try textOf(v, name_pointer, get(fields, "name").?);
        if (name.len == 0) return v.invalid(name_pointer);
        const value_pointer = try v.child(p, "value");
        const n = try boundedInteger(v, value_pointer, get(fields, "value").?, b);
        try addLiteral(v, value_pointer, .{ .integer = n }, &seen);
        slot.* = .{ .value = n, .name = name };
    }
    return out;
}

const Placement = enum { root_tail, bit_member, nested };

fn supportedInteger(placement: Placement, signed: bool, bits: i64) bool {
    if (placement == .bit_member) return bits >= @as(i64, if (signed) 2 else 1) and bits <= 32;
    return byteWidth(bits);
}

const IntegerWidth = struct {
    placement: Placement,
    signed: bool,
    fn ok(self: IntegerWidth, bits: i64) bool {
        return supportedInteger(self.placement, self.signed, bits);
    }
};

const ContainerWidth = struct {
    fn ok(_: ContainerWidth, bits: i64) bool {
        return containerWidth(bits);
    }
};

const ScalarShape = union(enum) { bool, int: ?Bounds };

/// Attribute domains depend on the type. Inspect its raw kind and width
/// without changing which key reports a validation error first.
fn scalarShape(placement: Placement, value: json.Value) ?ScalarShape {
    if (value != .assoc) return null;
    const kind = get(value.assoc, "kind") orelse return null;
    if (kind != .string) return null;
    if (std.mem.eql(u8, kind.string, "bool")) return .bool;
    const signed = std.mem.eql(u8, kind.string, "int");
    if (!(signed or std.mem.eql(u8, kind.string, "uint"))) return null;
    if (get(value.assoc, "bits")) |b| if (b == .int and supportedInteger(placement, signed, b.int)) {
        return .{ .int = bounds(signed, @intCast(b.int)) };
    };
    return .{ .int = null };
}

fn choice(v: *V, pointer: []const u8, fields: Members, keys: []const []const u8) Fail![]const u8 {
    var found: ?[]const u8 = null;
    var count: usize = 0;
    for (keys) |k| if (has(fields, k)) {
        found = k;
        count += 1;
    };
    if (count == 1) return found.?;
    if (count == 0) return v.fail(.missing_attribute, pointer);
    return v.invalid(pointer);
}

fn parseFields(v: *V, depth: usize, root: bool, members: bool, pointer: []const u8, value: json.Value) Fail![]const Field {
    const items = try listOf(v, pointer, value);
    const out = try v.arena.alloc(Field, items.len);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (items, out, 0..) |item, *slot, i| {
        const p = try v.index(pointer, i);
        v.declarations += 1;
        if (v.declarations > 512) return v.limit(p);
        const placement: Placement = if (members) .bit_member else if (root and i == items.len - 1) .root_tail else .nested;
        slot.* = try parseField(v, depth, placement, &seen, p, item);
        try seen.put(v.arena, slot.name, {});
    }
    return out;
}

fn parseField(v: *V, depth: usize, placement: Placement, seen: *const std.StringHashMapUnmanaged(void), pointer: []const u8, value: json.Value) Fail!Field {
    const fields = try objectFields(v, pointer, value, &.{ "name", "type" }, &.{ "constant", "description", "max", "min", "offset", "scale", "symbols", "unit", "when" });
    const scalar = scalarShape(placement, get(fields, "type").?);
    const Helper = struct {
        fn integerBounds(vv: *V, s: ?ScalarShape, p: []const u8) Fail!Bounds {
            if (s) |sh| switch (sh) {
                .int => |b| return b orelse .{ .min = std.math.minInt(i64), .max = std.math.maxInt(i64) },
                .bool => {},
            };
            return vv.invalid(p);
        }
    };
    var name: []const u8 = "";
    var typ: FieldType = .bool;
    var condition: ?Condition = null;
    var constant: ?Literal = null;
    var minimum: ?i64 = null;
    var maximum: ?i64 = null;
    var scale: Decimal.Decimal = Decimal.one;
    var offset: Decimal.Decimal = Decimal.zero;
    var unit: ?[]const u8 = null;
    var symbols: []const Symbol = &.{};
    var description: ?[]const u8 = null;
    for (fields) |f| {
        const p = try v.child(pointer, f.key);
        const key = f.key;
        if (std.mem.eql(u8, key, "constant")) {
            const s = scalar orelse return v.invalid(p);
            constant = switch (s) {
                .bool => if (f.value == .bool) Literal{ .boolean = f.value.bool } else return v.invalid(p),
                .int => .{ .integer = try boundedInteger(v, p, f.value, try Helper.integerBounds(v, scalar, p)) },
            };
        } else if (std.mem.eql(u8, key, "description")) {
            description = try limitedText(v, 256, p, f.value);
        } else if (std.mem.eql(u8, key, "max") or std.mem.eql(u8, key, "min")) {
            const n = try boundedInteger(v, p, f.value, try Helper.integerBounds(v, scalar, p));
            if (std.mem.eql(u8, key, "min")) minimum = n else maximum = n;
        } else if (std.mem.eql(u8, key, "name")) {
            const n = try checkedName(v, validName, p, f.value);
            if (seen.contains(n)) return v.fail(.duplicate_name, p);
            name = n;
        } else if (std.mem.eql(u8, key, "offset")) {
            _ = try Helper.integerBounds(v, scalar, p);
            offset = try decimal(v, false, p, f.value);
        } else if (std.mem.eql(u8, key, "scale")) {
            _ = try Helper.integerBounds(v, scalar, p);
            scale = try decimal(v, true, p, f.value);
        } else if (std.mem.eql(u8, key, "symbols")) {
            symbols = try parseSymbols(v, p, f.value, try Helper.integerBounds(v, scalar, p));
        } else if (std.mem.eql(u8, key, "type")) {
            typ = try parseType(v, depth, placement, p, f.value);
        } else if (std.mem.eql(u8, key, "unit")) {
            _ = try Helper.integerBounds(v, scalar, p);
            unit = try limitedText(v, 32, p, f.value);
        } else if (std.mem.eql(u8, key, "when")) {
            if (placement == .bit_member) return v.invalid(p);
            condition = try parseCondition(v, p, f.value);
        } else unreachable;
    }
    var numeric: ?NumericMetadata = null;
    if (typ == .int) {
        const raw = bounds(typ.int.signed, typ.int.bits);
        const min = minimum orelse raw.min;
        const max = maximum orelse raw.max;
        if (min > max) return v.invalid(try v.child(pointer, "min"));
        if (constant) |c| if (c == .integer and !inBounds(c.integer, .{ .min = min, .max = max })) {
            return v.invalid(try v.child(pointer, "constant"));
        };
        numeric = .{ .min = min, .max = max, .scale = scale, .offset = offset, .unit = unit, .symbols = symbols };
    }
    return .{ .name = name, .typ = typ, .pointer = pointer, .condition = condition, .constant = constant, .numeric = numeric, .description = description };
}

const Attributes = struct { required: []const []const u8, optional: []const []const u8 };

fn attributes(kind: []const u8) ?Attributes {
    const table = .{
        .{ "uint", Attributes{ .required = &.{"bits"}, .optional = &.{"endian"} } },
        .{ "int", Attributes{ .required = &.{"bits"}, .optional = &.{"endian"} } },
        .{ "bool", Attributes{ .required = &.{}, .optional = &.{} } },
        .{ "bytes", Attributes{ .required = &.{}, .optional = &.{ "length", "length_field", "max_length", "rest" } } },
        .{ "bits", Attributes{ .required = &.{ "bits", "fields", "order" }, .optional = &.{"endian"} } },
        .{ "record", Attributes{ .required = &.{"ref"}, .optional = &.{} } },
        .{ "array", Attributes{ .required = &.{ "max_count", "of" }, .optional = &.{ "count", "count_field", "until_end" } } },
        .{ "switch", Attributes{ .required = &.{ "cases", "on" }, .optional = &.{"default"} } },
    };
    inline for (table) |row| if (std.mem.eql(u8, kind, row[0])) return row[1];
    return null;
}

/// Every attribute of uint, bool, bytes, bits, record, array and switch.
const all_type_keys = [_][]const u8{ "kind", "bits", "endian", "length", "length_field", "max_length", "rest", "bits", "fields", "order", "endian", "ref", "max_count", "of", "count", "count_field", "until_end", "cases", "on", "default" };

fn concat(v: *V, a: []const []const u8, b: []const []const u8) Allocator.Error![]const []const u8 {
    return std.mem.concat(v.arena, []const u8, &.{ a, b });
}

fn parseType(v: *V, depth: usize, placement: Placement, pointer: []const u8, value: json.Value) Fail!FieldType {
    const fields = try sortedObject(v, pointer, value);
    const kind_value = get(fields, "kind") orelse {
        try shape(v, pointer, fields, &.{}, &all_type_keys);
        return v.fail(.missing_attribute, try v.child(pointer, "kind"));
    };
    if (!(kind_value == .string and ascii(kind_value.string))) {
        try shape(v, pointer, fields, &.{}, &all_type_keys);
        return v.invalid(try v.child(pointer, "kind"));
    }
    const kind = kind_value.string;
    const attrs = attributes(kind) orelse {
        try shape(v, pointer, fields, &.{}, &all_type_keys);
        return v.fail(.unknown_type, try v.child(pointer, "kind"));
    };
    try shape(v, pointer, fields, try concat(v, &.{"kind"}, attrs.required), attrs.optional);
    const eq = std.mem.eql;
    const is_scalar = eq(u8, kind, "uint") or eq(u8, kind, "int") or eq(u8, kind, "bool");
    if (placement == .bit_member and !is_scalar) return v.invalid(try v.child(pointer, "kind"));
    const nested = struct {
        fn depthOf(vv: *V, d: usize, p: []const u8) Fail!usize {
            if (d >= 8) return vv.limit(p);
            return d + 1;
        }
        fn checkRemaining(vv: *V, pl: Placement, p: []const u8, mode: []const u8) Fail!void {
            switch (pl) {
                .root_tail => {},
                .nested, .bit_member => return vv.fail(.misplaced_rest, try vv.child(p, mode)),
            }
        }
    };
    if (eq(u8, kind, "uint") or eq(u8, kind, "int")) {
        const signed = eq(u8, kind, "int");
        const bits = try width(v, IntegerWidth{ .placement = placement, .signed = signed }, try v.child(pointer, "bits"), get(fields, "bits").?);
        if (placement == .bit_member and has(fields, "endian")) return v.invalid(try v.child(pointer, "endian"));
        const e = if (get(fields, "endian")) |j| try endian(v, try v.child(pointer, "endian"), j) else v.byte_order;
        return .{ .int = .{ .signed = signed, .bits = bits, .endian = e } };
    }
    if (eq(u8, kind, "bool")) return .bool;
    if (eq(u8, kind, "bytes")) {
        const mode = try choice(v, pointer, fields, &.{ "length", "length_field", "rest" });
        if (!eq(u8, mode, "length") and !has(fields, "max_length")) return v.fail(.missing_attribute, try v.child(pointer, "max_length"));
        const mode_pointer = try v.child(pointer, mode);
        const length: Extent = if (eq(u8, mode, "length"))
            .{ .fixed = try size(v, 1024, mode_pointer, get(fields, mode).?) }
        else if (eq(u8, mode, "length_field"))
            .{ .referenced = try parseReference(v, mode_pointer, get(fields, mode).?) }
        else
            .remaining;
        const default: usize = if (length == .fixed) length.fixed else 0;
        const max_length = if (get(fields, "max_length")) |j| try size(v, 1024, try v.child(pointer, "max_length"), j) else default;
        switch (length) {
            .fixed => |n| if (n > max_length) return v.invalid(try v.child(pointer, "length")),
            .referenced => {},
            .remaining => {
                try trueOnly(v, mode_pointer, get(fields, mode).?);
                try nested.checkRemaining(v, placement, pointer, mode);
            },
        }
        return .{ .bytes = .{ .length = length, .max_length = max_length } };
    }
    if (eq(u8, kind, "bits")) {
        const bits = try width(v, ContainerWidth{}, try v.child(pointer, "bits"), get(fields, "bits").?);
        const e = if (get(fields, "endian")) |j| try endian(v, try v.child(pointer, "endian"), j) else v.byte_order;
        const members = try parseFields(v, depth, false, true, try v.child(pointer, "fields"), get(fields, "fields").?);
        const order = try bitOrder(v, try v.child(pointer, "order"), get(fields, "order").?);
        var sum: usize = 0;
        for (members) |m| sum += switch (m.typ) {
            .int => |i| i.bits,
            .bool => 1,
            else => unreachable,
        };
        if (sum != bits) return v.fail(.bit_group_mismatch, try v.child(pointer, "fields"));
        return .{ .bits = .{ .bits = bits, .endian = e, .order = order, .fields = members } };
    }
    if (eq(u8, kind, "record")) {
        _ = try nested.depthOf(v, depth, pointer);
        return .{ .record = .{ .type_name = try checkedName(v, validName, try v.child(pointer, "ref"), get(fields, "ref").?), .site = pointer } };
    }
    if (eq(u8, kind, "array")) {
        const d = try nested.depthOf(v, depth, pointer);
        const mode = try choice(v, pointer, fields, &.{ "count", "count_field", "until_end" });
        const mode_pointer = try v.child(pointer, mode);
        const count: Extent = if (eq(u8, mode, "count"))
            .{ .fixed = try size(v, 256, mode_pointer, get(fields, mode).?) }
        else if (eq(u8, mode, "count_field"))
            .{ .referenced = try parseReference(v, mode_pointer, get(fields, mode).?) }
        else
            .remaining;
        const max_count = try size(v, 256, try v.child(pointer, "max_count"), get(fields, "max_count").?);
        const element = try v.arena.create(FieldType);
        element.* = try parseType(v, d, .nested, try v.child(pointer, "of"), get(fields, "of").?);
        switch (count) {
            .fixed => |n| if (n > max_count) return v.invalid(try v.child(pointer, "count")),
            .referenced => {},
            .remaining => {
                try trueOnly(v, mode_pointer, get(fields, mode).?);
                try nested.checkRemaining(v, placement, pointer, mode);
            },
        }
        return .{ .array = .{ .element = element, .count = count, .max_count = max_count } };
    }
    if (eq(u8, kind, "switch")) {
        const d = try nested.depthOf(v, depth, pointer);
        const case_pointer = try v.child(pointer, "cases");
        var seen: LiteralSet = .empty;
        const items = try listOf(v, case_pointer, get(fields, "cases").?);
        const cases = try v.arena.alloc(Case, items.len);
        for (items, cases, 0..) |item, *slot, i| {
            const p = try v.index(case_pointer, i);
            const cf = try objectFields(v, p, item, &.{ "type", "value" }, &.{});
            const typ = try parseType(v, d, .nested, try v.child(p, "type"), get(cf, "type").?);
            const value_pointer = try v.child(p, "value");
            const lit = try literal(v, value_pointer, get(cf, "value").?);
            try addLiteral(v, value_pointer, lit, &seen);
            slot.* = .{ .value = lit, .typ = typ };
        }
        var default: ?*const FieldType = null;
        if (get(fields, "default")) |j| {
            const t = try v.arena.create(FieldType);
            t.* = try parseType(v, d, .nested, try v.child(pointer, "default"), j);
            default = t;
        }
        const selector = try parseReference(v, try v.child(pointer, "on"), get(fields, "on").?);
        return .{ .@"switch" = .{ .selector = selector, .cases = cases, .default = default } };
    }
    unreachable;
}

fn parseDocument(v: *V, value: json.Value) Fail!Document {
    const members = try objectFields(v, "", value, &.{ "byte_order", "fields", "format", "id", "max_length", "version" }, &.{ "trailing", "types" });
    const byte_order = try endian(v, "/byte_order", get(members, "byte_order").?);
    v.byte_order = byte_order;
    v.declarations = 0;
    const fields = try parseFields(v, 0, true, false, "/fields", get(members, "fields").?);
    if (!std.mem.eql(u8, try textOf(v, "/format", get(members, "format").?), "wiretype/1")) return v.fail(.unsupported_format, "/format");
    const id = try checkedName(v, validId, "/id", get(members, "id").?);
    const max_length = try size(v, 1024, "/max_length", get(members, "max_length").?);
    const trailing: Trailing = if (get(members, "trailing")) |j| try trailingPolicy(v, "/trailing", j) else .reject;
    var types: []TypeDef = &.{};
    if (get(members, "types")) |j| {
        const definitions = try sortedObject(v, "/types", j);
        types = try v.arena.alloc(TypeDef, definitions.len);
        for (definitions, 0..) |d, i| {
            const p = try v.child("/types", d.key);
            if (i >= 32) return v.limit(p);
            _ = try checkedName(v, validName, p, .{ .string = d.key });
            const tf = try objectFields(v, p, d.value, &.{"fields"}, &.{});
            types[i] = .{ .name = d.key, .fields = try parseFields(v, 1, false, false, try v.child(p, "fields"), get(tf, "fields").?) };
        }
    }
    const version = try boundedInteger(v, "/version", get(members, "version").?, .{ .min = 1, .max = 2147483647 });
    return .{ .id = id, .version = version, .byte_order = byte_order, .max_length = max_length, .trailing = trailing, .fields = fields, .types = types };
}

fn typePointer(v: *V, field: *const Field) Allocator.Error![]const u8 {
    return v.child(field.pointer, "type");
}

/// Calls `visit.call(child_type, child_pointer)` for array elements and
/// switch branches, in declaration order.
fn iterChildren(v: *V, typ: *const FieldType, pointer: []const u8, visit: anytype) Fail!void {
    switch (typ.*) {
        .array => |a| try visit.call(a.element, try v.child(pointer, "of")),
        .@"switch" => |s| {
            const cases_pointer = try v.child(pointer, "cases");
            for (s.cases, 0..) |*c, i| try visit.call(&c.typ, try v.child(try v.index(cases_pointer, i), "type"));
            if (s.default) |d| try visit.call(d, try v.child(pointer, "default"));
        },
        .int, .bool, .bytes, .bits, .record => {},
    }
}

fn iterFieldTypes(v: *V, fields: []const Field, visit: anytype) Fail!void {
    for (fields) |*f| try visit.call(&f.typ, try typePointer(v, f));
}

const NameSet = std.StringHashMapUnmanaged(void);

const Graph = struct {
    v: *V,
    doc: *const Document,
    visited: NameSet = .empty,
    active: std.ArrayList([]const u8) = .empty,

    const Visit = struct {
        g: *Graph,
        fn call(self: Visit, typ: *const FieldType, pointer: []const u8) Fail!void {
            return self.g.visit(typ, pointer);
        }
    };

    fn visit(g: *Graph, typ: *const FieldType, pointer: []const u8) Fail!void {
        switch (typ.*) {
            .record => |r| {
                const edge = try g.v.child(pointer, "ref");
                if (contains(g.active.items, r.type_name)) return g.v.fail(.recursive_type, edge);
                const fields = findType(g.doc.types, r.type_name) orelse return g.v.fail(.unknown_type, edge);
                try g.visitFields(r.type_name, fields);
            },
            else => try iterChildren(g.v, typ, pointer, Visit{ .g = g }),
        }
    }

    fn visitFields(g: *Graph, name: []const u8, fields: []const Field) Fail!void {
        if (g.visited.contains(name)) return;
        try g.active.append(g.v.arena, name);
        defer _ = g.active.pop();
        try iterFieldTypes(g.v, fields, Visit{ .g = g });
        try g.visited.put(g.v.arena, name, {});
    }
};

fn namedGraph(v: *V, doc: *const Document) Fail!NameSet {
    var g: Graph = .{ .v = v, .doc = doc };
    try iterFieldTypes(v, doc.fields, Graph.Visit{ .g = &g });
    const reachable = try g.visited.clone(v.arena);
    for (doc.types) |t| try g.visitFields(t.name, t.fields);
    return reachable;
}

const DepthCheck = struct {
    v: *V,
    doc: *const Document,
    checked: std.StringHashMapUnmanaged(u16) = .empty,

    const Visit = struct {
        c: *DepthCheck,
        depth: usize,
        fn call(self: Visit, typ: *const FieldType, pointer: []const u8) Fail!void {
            return self.c.visit(self.depth, typ, pointer);
        }
    };

    fn visit(c: *DepthCheck, depth: usize, typ: *const FieldType, pointer: []const u8) Fail!void {
        switch (typ.*) {
            .record => |r| {
                if (depth == 8) return c.v.limit(pointer);
                try c.record(depth + 1, r.type_name, findType(c.doc.types, r.type_name).?);
            },
            .array, .@"switch" => {
                if (depth == 8) return c.v.limit(pointer);
                try iterChildren(c.v, typ, pointer, Visit{ .c = c, .depth = depth + 1 });
            },
            .int, .bool, .bytes, .bits => {},
        }
    }

    fn record(c: *DepthCheck, depth: usize, name: []const u8, fields: []const Field) Fail!void {
        const bit = @as(u16, 1) << @intCast(depth);
        if ((c.checked.get(name) orelse 0) & bit != 0) return;
        try iterFieldTypes(c.v, fields, Visit{ .c = c, .depth = depth });
        const depths = c.checked.get(name) orelse 0;
        try c.checked.put(c.v.arena, name, depths | bit);
    }
};

fn checkDepth(v: *V, doc: *const Document) Fail!void {
    var c: DepthCheck = .{ .v = v, .doc = doc };
    try iterFieldTypes(v, doc.fields, DepthCheck.Visit{ .c = &c, .depth = 0 });
    for (doc.types) |t| try c.record(1, t.name, t.fields);
}

const Elements = struct {
    v: *V,
    doc: *const Document,
    minima: std.StringHashMapUnmanaged(bool) = .empty,

    const AllPositive = struct {
        e: *Elements,
        all: *bool,
        fn call(self: AllPositive, typ: *const FieldType, pointer: []const u8) Fail!void {
            if (!try self.e.positive(typ, pointer)) self.all.* = false;
        }
    };

    const Ignore = struct {
        e: *Elements,
        fn call(self: Ignore, typ: *const FieldType, pointer: []const u8) Fail!void {
            _ = try self.e.positive(typ, pointer);
        }
    };

    /// Only zero versus positive matters.
    fn positive(e: *Elements, typ: *const FieldType, pointer: []const u8) Fail!bool {
        switch (typ.*) {
            .int, .bool, .bits => return true,
            .bytes => |b| return switch (b.length) {
                .fixed => |n| n > 0,
                .referenced, .remaining => false,
            },
            .array => |a| {
                const element_pointer = try e.v.child(pointer, "of");
                if (!try e.positive(a.element, element_pointer)) return e.v.fail(.zero_width_element, element_pointer);
                return switch (a.count) {
                    .fixed => |n| n > 0,
                    .referenced, .remaining => false,
                };
            },
            .@"switch" => |s| {
                var all = s.default != null or s.cases.len != 0;
                try iterChildren(e.v, typ, pointer, AllPositive{ .e = e, .all = &all });
                return all;
            },
            .record => |r| return e.record(r.type_name, findType(e.doc.types, r.type_name).?),
        }
    }

    fn record(e: *Elements, name: []const u8, fields: []const Field) Fail!bool {
        if (e.minima.get(name)) |p| return p;
        var result = false;
        for (fields) |*f| {
            if (try e.positive(&f.typ, try typePointer(e.v, f)) and f.condition == null) result = true;
        }
        try e.minima.put(e.v.arena, name, result);
        return result;
    }
};

fn checkElements(v: *V, doc: *const Document) Fail!void {
    var e: Elements = .{ .v = v, .doc = doc };
    try iterFieldTypes(v, doc.fields, Elements.Ignore{ .e = &e });
    for (doc.types) |t| _ = try e.record(t.name, t.fields);
}

const Expanded = struct {
    v: *V,
    doc: *const Document,
    sizes: std.StringHashMapUnmanaged(usize) = .empty,

    const maximum = 8192;

    fn add(x: *Expanded, total: usize, nodes: usize, pointer: []const u8) Fail!usize {
        if (nodes > maximum -| total or total > maximum) return x.v.limit(pointer);
        return total + nodes;
    }

    const Branches = struct {
        x: *Expanded,
        total: *usize,
        fn call(self: Branches, typ: *const FieldType, pointer: []const u8) Fail!void {
            self.total.* = try self.x.add(self.total.*, try self.x.size(typ, pointer), pointer);
        }
    };

    fn size(x: *Expanded, typ: *const FieldType, pointer: []const u8) Fail!usize {
        switch (typ.*) {
            .record => |r| return try x.recordSize(r.type_name) + 1,
            .array => |a| {
                const repetitions = switch (a.count) {
                    .fixed => |n| n,
                    .referenced, .remaining => a.max_count,
                };
                const element_nodes = try x.size(a.element, try x.v.child(pointer, "of"));
                return x.add(1, @max(1, repetitions) * element_nodes, pointer);
            },
            .@"switch" => {
                var total: usize = 1;
                try iterChildren(x.v, typ, pointer, Branches{ .x = x, .total = &total });
                return total;
            },
            .bits => |b| return 1 + b.fields.len,
            .int, .bool, .bytes => return 1,
        }
    }

    fn fieldsSize(x: *Expanded, initial: usize, fields: []const Field) Fail!usize {
        var total = initial;
        for (fields) |*f| {
            const p = try typePointer(x.v, f);
            total = try x.add(total, try x.size(&f.typ, p), p);
        }
        return total;
    }

    fn recordSize(x: *Expanded, name: []const u8) Fail!usize {
        if (x.sizes.get(name)) |n| return n;
        const nodes = try x.fieldsSize(1, findType(x.doc.types, name).?) - 1;
        try x.sizes.put(x.v.arena, name, nodes);
        return nodes;
    }
};

fn checkExpandedNodes(v: *V, doc: *const Document) Fail!void {
    var x: Expanded = .{ .v = v, .doc = doc };
    _ = try x.fieldsSize(0, doc.fields);
    for (doc.types) |t| _ = try x.recordSize(t.name);
}

// ------------------------------------------------------------ references

fn joinPath(arena: Allocator, path: []const []const u8) Allocator.Error![]const u8 {
    return std.mem.join(arena, ".", path);
}

fn typeReference(typ: *const FieldType) ?*const Reference {
    return switch (typ.*) {
        .bytes => |*b| if (b.length == .referenced) &b.length.referenced else null,
        .array => |*a| if (a.count == .referenced) &a.count.referenced else null,
        .@"switch" => |*s| &s.selector,
        .int, .bool, .bits, .record => null,
    };
}

/// For each named type, the first components of references its fields
/// leave unresolved; and every proper suffix path an enclosing record can
/// address through an instance name.
const Dependencies = struct {
    v: *V,
    doc: *const Document,
    free: std.StringHashMapUnmanaged(NameSet) = .empty,
    suffixes: NameSet = .empty,

    fn collect(d: *Dependencies, deps: *NameSet, r: *const Reference) Fail!void {
        var length = r.path.len;
        var tail = r.path;
        while (tail.len >= 2) {
            tail = tail[1..];
            length -= 1;
            if (length <= 10) try d.suffixes.put(d.v.arena, try joinPath(d.v.arena, tail), {});
        }
        try deps.put(d.v.arena, r.path[0], {});
    }

    const Visit = struct {
        d: *Dependencies,
        deps: *NameSet,
        fn call(self: Visit, typ: *const FieldType, pointer: []const u8) Fail!void {
            if (typeReference(typ)) |r| try self.d.collect(self.deps, r);
            switch (typ.*) {
                .record => |rec| {
                    const inner = try self.d.record(rec.type_name);
                    var it = inner.keyIterator();
                    while (it.next()) |k| try self.deps.put(self.d.v.arena, k.*, {});
                },
                else => try iterChildren(self.d.v, typ, pointer, self),
            }
        }
    };

    fn fields(d: *Dependencies, items: []const Field) Fail!NameSet {
        var deps: NameSet = .empty;
        for (items) |*f| {
            if (f.condition) |*c| try d.collect(&deps, c.reference());
            try (Visit{ .d = d, .deps = &deps }).call(&f.typ, try typePointer(d.v, f));
        }
        for (items) |f| _ = deps.remove(f.name);
        return deps;
    }

    fn record(d: *Dependencies, name: []const u8) Fail!NameSet {
        if (d.free.get(name)) |s| return s;
        const deps = try d.fields(findType(d.doc.types, name).?);
        try d.free.put(d.v.arena, name, deps);
        return deps;
    }
};

const Binding = struct { field: *const Field, slot: usize, distance: usize, completed: bool };
const Environment = std.StringHashMapUnmanaged(Binding);

const TargetKey = struct { distance: usize, path: []const []const u8 };

fn targetOrder(a: TargetKey, b: TargetKey) std.math.Order {
    const o = std.math.order(a.distance, b.distance);
    if (o != .eq) return o;
    const n = @min(a.path.len, b.path.len);
    for (a.path[0..n], b.path[0..n]) |x, y| {
        const c = std.mem.order(u8, x, y);
        if (c != .eq) return c;
    }
    return std.math.order(a.path.len, b.path.len);
}

const Selection = struct { order: usize, pointer: []const u8 };
const Uses = struct { derived: bool, selector: ?Selection };
const Effect = struct { key: TargetKey, uses: Uses };

/// A Targets map: sorted by key.
const Effects = std.ArrayList(Effect);

const Builder = struct {
    effects: Effects = .empty,
    next_selector: usize = 0,
    scope: *Scope,

    fn addUse(b: *Builder, arena: Allocator, key: TargetKey, derived: bool, selector_pointer: ?[]const u8) Allocator.Error!void {
        const selector: ?Selection = if (selector_pointer) |p| blk: {
            const order = b.next_selector;
            b.next_selector += 1;
            break :blk .{ .order = order, .pointer = p };
        } else null;
        var lo: usize = 0;
        var hi = b.effects.items.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            switch (targetOrder(b.effects.items[mid].key, key)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => {
                    const prev = &b.effects.items[mid].uses;
                    prev.derived = prev.derived or derived;
                    if (prev.selector == null) prev.selector = selector;
                    return;
                },
            }
        }
        try b.effects.insert(arena, lo, .{ .key = key, .uses = .{ .derived = derived, .selector = selector } });
    }
};

fn useOrderLess(_: void, a: Effect, b: Effect) bool {
    const x = a.uses.selector;
    const y = b.uses.selector;
    if (x != null and y != null) return x.?.order < y.?.order;
    return x != null and y == null;
}

const ScopeResult = struct { scope: *const Scope, effects: []const Effect };

const References = struct {
    v: *V,
    doc: *const Document,
    free: *const std.StringHashMapUnmanaged(NameSet),
    suffixes: *const NameSet,
    /// name → (context key → result)
    cache: std.StringHashMapUnmanaged(std.StringHashMapUnmanaged(ScopeResult)) = .empty,

    const Resolved = struct { target: ReferenceTarget, field: *const Field };

    fn resolve(r: *References, environment: *const Environment, ref: *const Reference) Fail!Resolved {
        const binding = environment.get(ref.path[0]) orelse return r.v.fail(.unresolved_reference, ref.pointer);
        if (!binding.completed) return r.v.fail(.forward_reference, ref.pointer);
        var indices: std.ArrayList(usize) = .empty;
        try indices.append(r.v.arena, binding.slot);
        var field = binding.field;
        for (ref.path[1..]) |name| {
            if (field.condition != null) return r.v.fail(.reference_type_mismatch, ref.pointer);
            const members: []const Field = switch (field.typ) {
                .record => |rec| findType(r.doc.types, rec.type_name).?,
                .bits => |b| b.fields,
                else => return r.v.fail(.reference_type_mismatch, ref.pointer),
            };
            const slot = for (members, 0..) |*f, i| {
                if (std.mem.eql(u8, f.name, name)) break i;
            } else return r.v.fail(.unresolved_reference, ref.pointer);
            try indices.append(r.v.arena, slot);
            field = &members[slot];
        }
        if (field.condition != null) return r.v.fail(.reference_type_mismatch, ref.pointer);
        return .{ .target = .{ .enclosing_records = binding.distance, .field_indices = indices.items }, .field = field };
    }

    fn checkLiteral(r: *References, field: *const Field, pointer: []const u8, value: Literal) Fail!void {
        switch (field.typ) {
            .bool => if (value == .boolean) return,
            .int => |i| if (value == .integer) {
                if (!inBounds(value.integer, bounds(i.signed, i.bits))) return r.v.invalid(pointer);
                return;
            },
            else => {},
        }
        return r.v.invalid(pointer);
    }

    fn selector(r: *References, _: *Builder, environment: *const Environment, ref: *const Reference) Fail!*const Field {
        const res = try r.resolve(environment, ref);
        switch (res.field.typ) {
            .int, .bool => {},
            else => return r.v.fail(.reference_type_mismatch, ref.pointer),
        }
        return res.field;
    }

    fn registerSelector(r: *References, b: *Builder, environment: *const Environment, ref: *const Reference) Fail!void {
        const res = try r.resolve(environment, ref);
        try b.scope.targets.put(r.v.arena, ref.pointer, res.target);
        try b.addUse(r.v.arena, .{ .distance = res.target.enclosing_records, .path = ref.path }, false, ref.pointer);
    }

    fn derivation(r: *References, b: *Builder, environment: *const Environment, ref: *const Reference) Fail!void {
        const res = try r.resolve(environment, ref);
        switch (res.field.typ) {
            .int => |i| if (i.signed) return r.v.fail(.reference_type_mismatch, ref.pointer),
            else => return r.v.fail(.reference_type_mismatch, ref.pointer),
        }
        try b.scope.targets.put(r.v.arena, ref.pointer, res.target);
        try b.addUse(r.v.arena, .{ .distance = res.target.enclosing_records, .path = ref.path }, true, null);
    }

    const Visit = struct {
        r: *References,
        b: *Builder,
        environment: *const Environment,
        field_name: ?[]const u8,
        fn call(self: Visit, typ: *const FieldType, pointer: []const u8) Fail!void {
            return self.r.visit(self.b, self.environment, self.field_name, typ, pointer);
        }
    };

    fn visit(r: *References, b: *Builder, environment: *const Environment, field_name: ?[]const u8, typ: *const FieldType, pointer: []const u8) Fail!void {
        const children: Visit = .{ .r = r, .b = b, .environment = environment, .field_name = null };
        switch (typ.*) {
            .int, .bool, .bits => {},
            .bytes => |*bytes| if (bytes.length == .referenced) try r.derivation(b, environment, &bytes.length.referenced),
            .array => |*a| {
                if (a.count == .referenced) try r.derivation(b, environment, &a.count.referenced);
                try iterChildren(r.v, typ, pointer, children);
            },
            .@"switch" => |*s| {
                // OCaml `selector`: resolve, type-check, run `check`, then register.
                const field = try r.selector(b, environment, &s.selector);
                const cases_pointer = try r.v.child(pointer, "cases");
                for (s.cases, 0..) |c, i| try r.checkLiteral(field, try r.v.child(try r.v.index(cases_pointer, i), "value"), c.value);
                try r.registerSelector(b, environment, &s.selector);
                try iterChildren(r.v, typ, pointer, children);
            },
            .record => |rec| {
                const result = try r.record(environment, rec.type_name);
                try b.scope.records.put(r.v.arena, rec.site, result.scope);
                for (result.effects) |e| {
                    const sel: ?[]const u8 = if (e.uses.selector) |s| s.pointer else null;
                    if (e.key.distance > 0) {
                        try b.addUse(r.v.arena, .{ .distance = e.key.distance - 1, .path = e.key.path }, e.uses.derived, sel);
                    } else if (field_name) |name| {
                        // Array elements and switch branches cannot be followed
                        // by a dotted path, so their targets stay inside.
                        const path = try std.mem.concat(r.v.arena, []const u8, &.{ &.{name}, e.key.path });
                        try b.addUse(r.v.arena, .{ .distance = 0, .path = path }, e.uses.derived, sel);
                    }
                }
            },
        }
    }

    fn fields(r: *References, outer: *const Environment, items: []const Field) Fail!ScopeResult {
        const scope = try r.v.arena.create(Scope);
        scope.* = .{};
        var b: Builder = .{ .scope = scope };
        var environment: Environment = .empty;
        var it = outer.iterator();
        while (it.next()) |e| {
            var binding = e.value_ptr.*;
            binding.distance += 1;
            try environment.put(r.v.arena, e.key_ptr.*, binding);
        }
        for (items, 0..) |*f, slot| try environment.put(r.v.arena, f.name, .{ .field = f, .slot = slot, .distance = 0, .completed = false });
        for (items, 0..) |*f, slot| {
            if (f.condition) |*c| {
                const field = try r.selector(&b, &environment, c.reference());
                const when = try r.v.child(f.pointer, "when");
                switch (c.*) {
                    .equals => |eq| try r.checkLiteral(field, try r.v.child(when, "equals"), eq.value),
                    .in => |in_| {
                        const p = try r.v.child(when, "in");
                        for (in_.values, 0..) |value, i| try r.checkLiteral(field, try r.v.index(p, i), value);
                    },
                }
                try r.registerSelector(&b, &environment, c.reference());
            }
            try r.visit(&b, &environment, f.name, &f.typ, try typePointer(r.v, f));
            try environment.put(r.v.arena, f.name, .{ .field = f, .slot = slot, .distance = 0, .completed = true });
        }
        // verify_conflicts: the earliest selector of a derived local target.
        var first: ?Selection = null;
        for (b.effects.items) |e| if (e.key.distance == 0 and e.uses.derived) if (e.uses.selector) |s| {
            if (first == null or first.?.order > s.order) first = s;
        };
        if (first) |s| return r.v.fail(.reference_type_mismatch, s.pointer);
        var kept: std.ArrayList(Effect) = .empty;
        for (b.effects.items) |e| {
            if (e.key.distance > 0 or r.suffixes.contains(try joinPath(r.v.arena, e.key.path))) try kept.append(r.v.arena, e);
        }
        std.mem.sort(Effect, kept.items, {}, useOrderLess); // stable
        return .{ .scope = scope, .effects = kept.items };
    }

    /// Project enclosing scopes onto only the names this definition can
    /// capture; definitions reused with equivalent bindings share work.
    fn record(r: *References, environment: *const Environment, name: []const u8) Fail!ScopeResult {
        var names: std.ArrayList([]const u8) = .empty;
        var it = r.free.get(name).?.keyIterator();
        while (it.next()) |k| try names.append(r.v.arena, k.*);
        std.mem.sort([]const u8, names.items, {}, strLess);
        var key: std.ArrayList(u8) = .empty;
        for (names.items) |dep| if (environment.get(dep)) |bnd| {
            try key.print(r.v.arena, "{s}\x00{d}\x00{d}\x01", .{ bnd.field.pointer, bnd.distance, @intFromBool(bnd.completed) });
        };
        const gop = try r.cache.getOrPut(r.v.arena, name);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        if (gop.value_ptr.get(key.items)) |result| return result;
        const result = try r.fields(environment, findType(r.doc.types, name).?);
        try r.cache.getPtr(name).?.put(r.v.arena, key.items, result);
        return result;
    }
};

fn checkReferences(v: *V, doc: *const Document, reachable: *const NameSet) Fail!*const Scope {
    var d: Dependencies = .{ .v = v, .doc = doc };
    _ = try d.fields(doc.fields);
    for (doc.types) |t| _ = try d.record(t.name);
    var r: References = .{ .v = v, .doc = doc, .free = &d.free, .suffixes = &d.suffixes };
    const empty: Environment = .empty;
    const root = try r.fields(&empty, doc.fields);
    for (doc.types) |t| if (!reachable.contains(t.name)) {
        _ = try r.record(&empty, t.name);
    };
    return root.scope;
}

// ------------------------------------------------------------ canonical form

const J = json.Value;

fn jsonLiteral(arena: Allocator, l: Literal) Allocator.Error!J {
    return switch (l) {
        .integer => |n| .{ .intlit = try std.fmt.allocPrint(arena, "{d}", .{n}) },
        .boolean => |b| .{ .bool = b },
    };
}

fn jsonReference(arena: Allocator, r: Reference) Allocator.Error!J {
    return .{ .string = try joinPath(arena, r.path) };
}

fn jsonEndian(e: ByteOrder) J {
    return .{ .string = @tagName(e) };
}

const Members_ = std.ArrayList(J.Member);

fn put(arena: Allocator, m: *Members_, key: []const u8, value: J) Allocator.Error!void {
    try m.append(arena, .{ .key = key, .value = value });
}

fn jsonCondition(arena: Allocator, c: Condition) Allocator.Error!J {
    var m: Members_ = .empty;
    switch (c) {
        .equals => |e| {
            try put(arena, &m, "field", try jsonReference(arena, e.reference));
            try put(arena, &m, "equals", try jsonLiteral(arena, e.value));
        },
        .in => |in_| {
            try put(arena, &m, "field", try jsonReference(arena, in_.reference));
            const values = try arena.alloc(J, in_.values.len);
            for (in_.values, values) |l, *slot| slot.* = try jsonLiteral(arena, l);
            try put(arena, &m, "in", .{ .list = values });
        },
    }
    return .{ .assoc = m.items };
}

fn jsonFields(arena: Allocator, byte_order: ByteOrder, fields: []const Field) Allocator.Error!J {
    const out = try arena.alloc(J, fields.len);
    for (fields, out) |f, *slot| slot.* = try jsonField(arena, byte_order, f);
    return .{ .list = out };
}

fn jsonInt64(arena: Allocator, n: i64) Allocator.Error!J {
    return .{ .intlit = try std.fmt.allocPrint(arena, "{d}", .{n}) };
}

fn jsonField(arena: Allocator, byte_order: ByteOrder, f: Field) Allocator.Error!J {
    var m: Members_ = .empty;
    try put(arena, &m, "name", .{ .string = f.name });
    try put(arena, &m, "type", try jsonType(arena, byte_order, f.typ));
    if (f.constant) |c| try put(arena, &m, "constant", try jsonLiteral(arena, c));
    if (f.description) |d| try put(arena, &m, "description", .{ .string = d });
    if (f.condition) |c| try put(arena, &m, "when", try jsonCondition(arena, c));
    if (f.typ == .int) if (f.numeric) |n| {
        const raw = bounds(f.typ.int.signed, f.typ.int.bits);
        if (n.min != raw.min) try put(arena, &m, "min", try jsonInt64(arena, n.min));
        if (n.max != raw.max) try put(arena, &m, "max", try jsonInt64(arena, n.max));
        if (!std.mem.eql(u8, n.scale, "1")) try put(arena, &m, "scale", .{ .string = n.scale });
        if (!std.mem.eql(u8, n.offset, "0")) try put(arena, &m, "offset", .{ .string = n.offset });
        if (n.unit) |u| try put(arena, &m, "unit", .{ .string = u });
        if (n.symbols.len != 0) {
            const symbols = try arena.alloc(J, n.symbols.len);
            for (n.symbols, symbols) |s, *slot| {
                var sm: Members_ = .empty;
                try put(arena, &sm, "name", .{ .string = s.name });
                try put(arena, &sm, "value", try jsonInt64(arena, s.value));
                slot.* = .{ .assoc = sm.items };
            }
            try put(arena, &m, "symbols", .{ .list = symbols });
        }
    };
    return .{ .assoc = m.items };
}

fn jsonExtent(arena: Allocator, m: *Members_, e: Extent, fixed: []const u8, ref: []const u8, remaining: []const u8) Allocator.Error!void {
    switch (e) {
        .fixed => |n| try put(arena, m, fixed, .{ .int = @intCast(n) }),
        .referenced => |r| try put(arena, m, ref, try jsonReference(arena, r)),
        .remaining => try put(arena, m, remaining, .{ .bool = true }),
    }
}

fn jsonType(arena: Allocator, byte_order: ByteOrder, typ: FieldType) Allocator.Error!J {
    var m: Members_ = .empty;
    switch (typ) {
        .int => |i| {
            try put(arena, &m, "kind", .{ .string = if (i.signed) "int" else "uint" });
            try put(arena, &m, "bits", .{ .int = @intCast(i.bits) });
            if (i.endian != byte_order) try put(arena, &m, "endian", jsonEndian(i.endian));
        },
        .bool => try put(arena, &m, "kind", .{ .string = "bool" }),
        .bytes => |b| {
            try put(arena, &m, "kind", .{ .string = "bytes" });
            try jsonExtent(arena, &m, b.length, "length", "length_field", "rest");
            const explicit = switch (b.length) {
                .fixed => |n| n != b.max_length,
                .referenced, .remaining => true,
            };
            if (explicit) try put(arena, &m, "max_length", .{ .int = @intCast(b.max_length) });
        },
        .bits => |b| {
            try put(arena, &m, "kind", .{ .string = "bits" });
            try put(arena, &m, "bits", .{ .int = @intCast(b.bits) });
            try put(arena, &m, "order", .{ .string = @tagName(b.order) });
            try put(arena, &m, "fields", try jsonFields(arena, byte_order, b.fields));
            if (b.endian != byte_order) try put(arena, &m, "endian", jsonEndian(b.endian));
        },
        .record => |r| {
            try put(arena, &m, "kind", .{ .string = "record" });
            try put(arena, &m, "ref", .{ .string = r.type_name });
        },
        .array => |a| {
            try put(arena, &m, "kind", .{ .string = "array" });
            try jsonExtent(arena, &m, a.count, "count", "count_field", "until_end");
            try put(arena, &m, "max_count", .{ .int = @intCast(a.max_count) });
            try put(arena, &m, "of", try jsonType(arena, byte_order, a.element.*));
        },
        .@"switch" => |s| {
            try put(arena, &m, "kind", .{ .string = "switch" });
            try put(arena, &m, "on", try jsonReference(arena, s.selector));
            const cases = try arena.alloc(J, s.cases.len);
            for (s.cases, cases) |c, *slot| {
                var cm: Members_ = .empty;
                try put(arena, &cm, "value", try jsonLiteral(arena, c.value));
                try put(arena, &cm, "type", try jsonType(arena, byte_order, c.typ));
                slot.* = .{ .assoc = cm.items };
            }
            try put(arena, &m, "cases", .{ .list = cases });
            if (s.default) |d| try put(arena, &m, "default", try jsonType(arena, byte_order, d.*));
        },
    }
    return .{ .assoc = m.items };
}

fn jsonDocument(arena: Allocator, doc: *const Document) Allocator.Error!J {
    var m: Members_ = .empty;
    try put(arena, &m, "format", .{ .string = "wiretype/1" });
    try put(arena, &m, "id", .{ .string = doc.id });
    try put(arena, &m, "version", .{ .int = doc.version });
    try put(arena, &m, "byte_order", jsonEndian(doc.byte_order));
    try put(arena, &m, "max_length", .{ .int = @intCast(doc.max_length) });
    try put(arena, &m, "fields", try jsonFields(arena, doc.byte_order, doc.fields));
    if (doc.trailing == .allow) try put(arena, &m, "trailing", .{ .string = "allow" });
    if (doc.types.len != 0) {
        var defs: Members_ = .empty;
        for (doc.types) |t| {
            var tm: Members_ = .empty;
            try put(arena, &tm, "fields", try jsonFields(arena, doc.byte_order, t.fields));
            try put(arena, &defs, t.name, .{ .assoc = tm.items });
        }
        try put(arena, &m, "types", .{ .assoc = defs.items });
    }
    return .{ .assoc = m.items };
}

fn emit(arena: Allocator, out: *std.ArrayList(u8), value: J) Allocator.Error!void {
    switch (value) {
        .assoc => |members| {
            const sorted = try arena.dupe(J.Member, members);
            std.mem.sort(J.Member, sorted, {}, keyLess);
            try out.append(arena, '{');
            for (sorted, 0..) |m, i| {
                if (i != 0) try out.append(arena, ',');
                try quoted(arena, out, m.key);
                try out.append(arena, ':');
                try emit(arena, out, m.value);
            }
            try out.append(arena, '}');
        },
        .list => |items| {
            try out.append(arena, '[');
            for (items, 0..) |item, i| {
                if (i != 0) try out.append(arena, ',');
                try emit(arena, out, item);
            }
            try out.append(arena, ']');
        },
        .string => |s| try quoted(arena, out, s),
        .int => |n| try out.print(arena, "{d}", .{n}),
        .intlit => |s| try out.appendSlice(arena, s),
        .bool => |b| try out.appendSlice(arena, if (b) "true" else "false"),
        .null, .float => unreachable,
    }
}

fn quoted(arena: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    try out.append(arena, '"');
    for (s) |c| {
        if (c == '"' or c == '\\') try out.append(arena, '\\');
        try out.append(arena, c);
    }
    try out.append(arena, '"');
}

/// Canonical JSON; fails `limit_exceeded` at the root above 64 KiB (the
/// buffer only grows, so the OCaml incremental check fails iff the final
/// length does).
fn serialize(v: *V, doc: *const Document) Fail![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try emit(v.arena, &out, try jsonDocument(v.arena, doc));
    if (out.items.len > 65_536) return v.limit("");
    return out.items;
}

/// Parses and validates a complete descriptor before exposing its fields.
/// The schema, and the error on failure, live in `arena`.
pub fn ofString(arena: Allocator, input: []const u8) Allocator.Error!Result(Schema, DescriptorError) {
    const value = switch (try descriptor_json.ofString(arena, input)) {
        .ok => |j| j,
        .err => |e| return .{ .err = e },
    };
    var v: V = .{ .arena = arena };
    const schema = build(&v, value) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Validation => return .{ .err = v.failure },
    };
    return .{ .ok = schema };
}

fn build(v: *V, value: json.Value) Fail!Schema {
    const doc = try v.arena.create(Document);
    doc.* = try parseDocument(v, value);
    const reachable = try namedGraph(v, doc);
    try checkDepth(v, doc);
    try checkElements(v, doc);
    try checkExpandedNodes(v, doc);
    const scope = try checkReferences(v, doc, &reachable);
    const canonical = try serialize(v, doc);
    return .{ .document = doc.*, .scope = scope, .canonical = canonical };
}

/// The lexical context of the document's root record.
pub fn rootScope(self: *const Schema) *const Scope {
    return self.scope;
}

/// The cached canonical serialization used by `Canonical.toString`.
pub fn canonicalBytes(self: *const Schema) []const u8 {
    return self.canonical;
}

// PORT STATUS
// source: lib/wiretype/schema.ml (+ .mli)
// status: complete
// divergences: accessor functions → public struct fields; Validation_error
//   → error.Validation with the error on the validator; record/reference
//   identity (`==`) → lookup by JSON pointer / site; OCaml Map/Set →
//   hash maps plus explicit sorting where iteration order is observable
//   (types, effects, free-name keys); scopes and errors live in the arena.
