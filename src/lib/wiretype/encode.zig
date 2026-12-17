//! Internal shared traversal for tree and leaf encoding.
//!
//! Port of lib/wiretype/encode.ml. Encoding plans the active shape and
//! collects extent proposals before emitting any bytes; the plan is then
//! run against a writer. Error order follows the OCaml exactly; OCaml `Map`
//! iteration order (sorted keys) is kept with sorted child lists.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Schema = @import("schema.zig");
const Reader = @import("reader.zig");
const Writer = @import("writer.zig");
const bits_ = @import("cursor_bits.zig");
const Value = @import("value.zig").Value;
const EncodeError = @import("encode_error.zig");
const Buffer = @import("../compat/buffer.zig");
const Result = @import("../result.zig").Result;

const Fail = error{Invalid} || Allocator.Error;

pub const LeafInput = struct { path: []const u8, value: Value };

// ---------------------------------------------------------------- paths

const Token = union(enum) { field: []const u8, index: []const u8 };

fn tokenKey(t: Token) []const u8 {
    return switch (t) {
        inline else => |k| k,
    };
}

const State = struct {
    arena: Allocator,
    schema: *const Schema,
    size: usize = 0,
    leaves: usize = 0,
    failure: EncodeError = undefined,

    fn fail(s: *State, kind: EncodeError.Kind, path: []const u8) Fail {
        s.failure = .{ .kind = kind, .path = path };
        return error.Invalid;
    }
};

fn isLetter(c: u8) bool {
    return c >= 'a' and c <= 'z';
}

fn isNameChar(c: u8) bool {
    return isLetter(c) or std.ascii.isDigit(c) or c == '_';
}

fn pathTokens(s: *State, path: []const u8) Fail![]const Token {
    var tokens: std.ArrayList(Token) = .empty;
    var start: usize = 0;
    // field
    while (true) {
        if (start >= path.len or !isLetter(path[start])) return s.fail(.unknown_path, path);
        var stop = start + 1;
        while (stop < path.len and isNameChar(path[stop])) stop += 1;
        if (stop - start > 64) return s.fail(.unknown_path, path);
        try tokens.append(s.arena, .{ .field = path[start..stop] });
        start = stop;
        // suffix
        while (true) {
            if (start == path.len) return tokens.items;
            // Eight nested type nodes plus the root field and a bit member.
            if (tokens.items.len > 10) return s.fail(.unknown_path, path);
            switch (path[start]) {
                '.' => {
                    start += 1;
                    break;
                },
                '[' => {
                    const first = start + 1;
                    var stop2 = first;
                    while (stop2 < path.len and std.ascii.isDigit(path[stop2])) stop2 += 1;
                    if (stop2 == first or stop2 == path.len or path[stop2] != ']' or (stop2 - first > 1 and path[first] == '0')) return s.fail(.unknown_path, path);
                    try tokens.append(s.arena, .{ .index = path[start .. stop2 + 1] });
                    start = stop2 + 1;
                },
                else => return s.fail(.unknown_path, path),
            }
        }
    }
}

const Known = struct {
    s: *State,
    cache: std.StringHashMapUnmanaged(bool) = .empty,

    fn record(k: *Known, fields: []const Schema.Field, tokens: []const Token) Allocator.Error!bool {
        if (tokens.len == 0 or tokens[0] != .field) return false;
        for (fields) |*f| {
            if (std.mem.eql(u8, f.name, tokens[0].field) and try k.visit(&f.typ, tokens[1..])) return true;
        }
        return false;
    }

    fn visit(k: *Known, typ: *const Schema.FieldType, tokens: []const Token) Allocator.Error!bool {
        switch (typ.*) {
            .int, .bool, .bytes => return tokens.len == 0,
            .bits => |b| return k.record(b.fields, tokens),
            .record => |r| {
                var key: std.ArrayList(u8) = .empty;
                try key.appendSlice(k.s.arena, r.type_name);
                for (tokens) |t| {
                    try key.append(k.s.arena, 0);
                    try key.appendSlice(k.s.arena, tokenKey(t));
                }
                if (k.cache.get(key.items)) |known| return known;
                const known = try k.record(k.s.schema.namedType(r.type_name).?, tokens);
                try k.cache.put(k.s.arena, key.items, known);
                return known;
            },
            .array => |a| {
                if (tokens.len == 0 or tokens[0] != .index) return false;
                return k.visit(a.element, tokens[1..]);
            },
            .@"switch" => |sw| {
                for (sw.cases) |*c| if (try k.visit(&c.typ, tokens)) return true;
                if (sw.default) |d| return k.visit(d, tokens);
                return false;
            },
        }
    }
};

// ---------------------------------------------------------------- inputs

const Entry = struct { path: []const u8, value: Value };

/// A node of the leaf-input trie. `children` is sorted by key, as OCaml's
/// `Map.Make (String)`.
const Node = struct {
    first: Entry,
    scalar: ?Entry = null,
    children: Children = .empty,
};

const Child = struct { key: []const u8, node: *Node };
const Children = std.ArrayList(Child);

fn findChild(children: *const Children, key: []const u8) ?*Node {
    for (children.items) |c| if (std.mem.eql(u8, c.key, key)) return c.node;
    return null;
}

fn insertChild(arena: Allocator, children: *Children, key: []const u8, entry: Entry) Allocator.Error!*Node {
    var lo: usize = 0;
    var hi = children.items.len;
    while (lo < hi) {
        const mid = (lo + hi) / 2;
        switch (std.mem.order(u8, children.items[mid].key, key)) {
            .eq => return children.items[mid].node,
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    const node = try arena.create(Node);
    node.* = .{ .first = entry };
    try children.insert(arena, lo, .{ .key = key, .node = node });
    return node;
}

fn leafInputs(s: *State, inputs: []const LeafInput) Fail!Children {
    var root: Children = .empty;
    var count: usize = 0;
    var known: Known = .{ .s = s };
    for (inputs) |input| {
        const tokens = try pathTokens(s, input.path);
        if (!try known.record(s.schema.document.fields, tokens)) return s.fail(.unknown_path, input.path);
        const entry: Entry = .{ .path = input.path, .value = input.value };
        var children = &root;
        for (tokens, 0..) |token, i| {
            const node = try insertChild(s.arena, children, tokenKey(token), entry);
            if (i == tokens.len - 1) {
                if (node.scalar != null) return s.fail(.duplicate_path, entry.path);
                if (count >= Schema.max_leaves) return s.fail(.out_of_range, entry.path);
                count += 1;
                node.scalar = entry;
            } else children = &node.children;
        }
    }
    return root;
}

const Input = union(enum) { tree: Value, leaves: *const Node, absent };

fn unexpectedInput(s: *State, path: []const u8, input: Input) Fail!void {
    switch (input) {
        .tree => return s.fail(.unexpected_value, path),
        .leaves => |node| return s.fail(.unexpected_value, node.first.path),
        .absent => {},
    }
}

fn child(children: *const Children, key: []const u8) Input {
    return if (findChild(children, key)) |n| .{ .leaves = n } else .absent;
}

fn rejectChildren(s: *State, children: *const Children) Fail!void {
    if (children.items.len != 0) return s.fail(.unexpected_value, children.items[0].node.first.path);
}

fn leafChildren(s: *State, node: *const Node) Fail!*const Children {
    if (node.scalar) |e| return s.fail(.unexpected_value, e.path);
    return &node.children;
}

fn scalarInput(s: *State, input: Input) Fail!?Value {
    return switch (input) {
        .leaves => |node| blk: {
            try rejectChildren(s, &node.children);
            break :blk if (node.scalar) |e| e.value else null;
        },
        .tree => |v| v,
        .absent => null,
    };
}

// ---------------------------------------------------------------- scalars

const Scalar = struct {
    path: []const u8,
    supplied: ?Schema.Literal,
    proposal: ?i64 = null,
    conflict: bool = false,
    bounds: ?struct { min: i64, max: i64 },
};

const Slot = union(enum) { empty, scalar: *Scalar, fields: []Slot };

const Scope = struct {
    context: *const Schema.Scope,
    parent: ?*const Scope,
    slots: []Slot,
};

fn target(scope: *const Scope, reference: *const Schema.Reference) *Scalar {
    const t = Schema.referenceTarget(scope.context, reference).?;
    var owner = scope;
    for (0..t.enclosing_records) |_| owner = owner.parent.?;
    var slot: Slot = .{ .fields = owner.slots };
    for (t.field_indices) |i| slot = slot.fields[i];
    return slot.scalar;
}

fn scalarValue(s: *State, scalar: *Scalar) Fail!Schema.Literal {
    if (scalar.conflict) return s.fail(.inconsistent_length, scalar.path);
    const value: Schema.Literal = if (scalar.supplied) |supplied| blk: {
        if (scalar.proposal) |n| if (!supplied.eql(.{ .integer = n })) return s.fail(.inconsistent_length, scalar.path);
        break :blk supplied;
    } else if (scalar.proposal) |n| .{ .integer = n } else return s.fail(.missing_value, scalar.path);
    if (value == .integer) if (scalar.bounds) |b| {
        if (value.integer < b.min or value.integer > b.max) return s.fail(.out_of_range, scalar.path);
    };
    return value;
}

fn present(s: *State, scope: *const Scope, field: *const Schema.Field) Fail!bool {
    const c = field.condition orelse return true;
    return switch (c) {
        .equals => |*e| (try scalarValue(s, target(scope, &e.reference))).eql(e.value),
        .in => |*in_| blk: {
            const actual = try scalarValue(s, target(scope, &in_.reference));
            for (in_.values) |v| if (actual.eql(v)) break :blk true;
            break :blk false;
        },
    };
}

fn checkExtent(s: *State, scope: *const Scope, path: []const u8, extent: *const Schema.Extent, length: usize) Fail!void {
    switch (extent.*) {
        .fixed => |expected| if (expected != length) return s.fail(.inconsistent_length, path),
        .remaining => {},
        .referenced => |*r| {
            const scalar = target(scope, r);
            const proposal: i64 = @intCast(length);
            if (scalar.proposal) |previous| {
                if (proposal != previous) scalar.conflict = true;
            } else scalar.proposal = proposal;
        },
    }
}

fn makeScalar(s: *State, path: []const u8, input: Input, field: ?*const Schema.Field, integer: bool) Fail!*Scalar {
    const constant: ?Schema.Literal = if (field) |f| f.constant else null;
    if (constant != null and input == .leaves) return s.fail(.unexpected_value, input.leaves.first.path);
    var supplied: ?Schema.Literal = null;
    if (try scalarInput(s, input)) |v| {
        supplied = switch (v) {
            .int => |raw| if (integer) .{ .integer = raw } else return s.fail(.type_mismatch, path),
            .bool => |raw| if (!integer) .{ .boolean = raw } else return s.fail(.type_mismatch, path),
            else => return s.fail(.type_mismatch, path),
        };
    }
    if (constant) |c| {
        if (supplied) |raw| if (!raw.eql(c)) return s.fail(.unexpected_value, path);
        supplied = c;
    }
    const scalar = try s.arena.create(Scalar);
    scalar.* = .{ .path = path, .supplied = supplied, .bounds = null };
    if (field) |f| if (f.numeric) |m| {
        scalar.bounds = .{ .min = m.min, .max = m.max };
    };
    return scalar;
}

fn reserve(s: *State, bytes: usize) Fail!void {
    if (bytes > s.schema.document.max_length - s.size) return s.fail(.too_long, "");
    s.size += bytes;
}

fn leaf(s: *State, path: []const u8) Fail!void {
    if (s.leaves >= Schema.max_leaves) return s.fail(.out_of_range, path);
    s.leaves += 1;
}

// ---------------------------------------------------------------- plans

const GroupMember = struct { name: []const u8, layout: Reader.BitField, scalar: *Scalar };
const NamedPlan = struct { name: []const u8, plan: *const Plan };

const Plan = union(enum) {
    int: struct { scalar: *Scalar, path: []const u8, endian: Schema.ByteOrder, bits: usize, signed: bool },
    bool: struct { scalar: *Scalar, path: []const u8 },
    bytes: struct { raw: []const u8, path: []const u8 },
    group: struct { path: []const u8, endian: Schema.ByteOrder, order: Schema.BitOrder, bits: usize, members: []const GroupMember },
    record: []const NamedPlan,
    array: []const *const Plan,
};

const Planned = struct { plan: *const Plan, slot: Slot };

fn newPlan(s: *State, plan: Plan) Allocator.Error!*const Plan {
    const p = try s.arena.create(Plan);
    p.* = plan;
    return p;
}

fn fieldPath(s: *State, parent: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (parent.len == 0) return name;
    return std.mem.concat(s.arena, u8, &.{ parent, ".", name });
}

fn indexPath(s: *State, parent: []const u8, index: usize) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(s.arena, "{s}[{d}]", .{ parent, index });
}

fn hasField(fields: []const Schema.Field, name: []const u8) bool {
    for (fields) |f| if (std.mem.eql(u8, f.name, name)) return true;
    return false;
}

/// `record_inputs`: how a record's field inputs are looked up.
const Getter = union(enum) {
    absent,
    leaves: *const Children,
    tree: std.StringHashMapUnmanaged(Value),

    fn get(g: *const Getter, name: []const u8) Input {
        return switch (g.*) {
            .absent => .absent,
            .leaves => |c| child(c, name),
            .tree => |m| if (m.get(name)) |v| .{ .tree = v } else .absent,
        };
    }
};

fn recordInputs(s: *State, fields: []const Schema.Field, path: []const u8, input: Input) Fail!Getter {
    switch (input) {
        .absent => return .absent,
        .leaves => |node| {
            const children = try leafChildren(s, node);
            for (children.items) |c| if (!hasField(fields, c.key)) return s.fail(.unexpected_value, c.node.first.path);
            return .{ .leaves = children };
        },
        .tree => |v| {
            if (v != .record) return s.fail(.type_mismatch, path);
            var inputs: std.StringHashMapUnmanaged(Value) = .empty;
            for (v.record) |m| {
                const fp = try fieldPath(s, path, m.name);
                if (!hasField(fields, m.name)) return s.fail(.unknown_path, fp);
                if (inputs.contains(m.name)) return s.fail(.duplicate_path, fp);
                try inputs.put(s.arena, m.name, m.value);
            }
            return .{ .tree = inputs };
        },
    }
}

const ArrayInputs = struct { count: usize, inputs: []const Input };

fn arrayInputs(s: *State, path: []const u8, extent: *const Schema.Extent, max_count: usize, input: Input) Fail!ArrayInputs {
    switch (input) {
        .tree => |v| {
            if (v != .array) return s.fail(.type_mismatch, path);
            var count: usize = 0;
            for (v.array) |_| {
                count += 1;
                if (extent.* == .fixed and count > extent.fixed) return s.fail(.inconsistent_length, path);
                if (count > max_count) return s.fail(.out_of_range, path);
            }
            const inputs = try s.arena.alloc(Input, v.array.len);
            for (v.array, inputs) |e, *slot| slot.* = .{ .tree = e };
            return .{ .count = count, .inputs = inputs };
        },
        .absent, .leaves => {
            const empty: Children = .empty;
            const children: *const Children = if (input == .leaves) try leafChildren(s, input.leaves) else &empty;
            var count: usize = if (extent.* == .fixed) extent.fixed else 0;
            for (children.items) |c| {
                const key = c.key;
                if (key[0] != '[') return s.fail(.unexpected_value, c.node.first.path);
                const index: usize = if (key.len > 5) max_count else std.fmt.parseInt(usize, key[1 .. key.len - 1], 10) catch unreachable;
                switch (extent.*) {
                    .fixed => |fixed| if (index >= fixed) return s.fail(.unexpected_value, c.node.first.path),
                    .referenced, .remaining => {
                        if (index + 1 > max_count) return s.fail(.out_of_range, path);
                        count = @max(count, index + 1);
                    },
                }
            }
            const inputs = try s.arena.alloc(Input, count);
            for (inputs, 0..) |*slot, index| {
                var buf: [24]u8 = undefined;
                slot.* = child(children, std.fmt.bufPrint(&buf, "[{d}]", .{index}) catch unreachable);
            }
            return .{ .count = count, .inputs = inputs };
        },
    }
}

fn record(s: *State, context: *const Schema.Scope, parent: ?*const Scope, path: []const u8, input: Input, fields: []const Schema.Field) Fail!Planned {
    const getter = try recordInputs(s, fields, path, input);
    const slots = try s.arena.alloc(Slot, fields.len);
    @memset(slots, .empty);
    const scope = try s.arena.create(Scope);
    scope.* = .{ .context = context, .parent = parent, .slots = slots };
    var plans: std.ArrayList(NamedPlan) = .empty;
    for (fields, 0..) |*field, index| {
        const fp = try fieldPath(s, path, field.name);
        const field_input = getter.get(field.name);
        if (try present(s, scope, field)) {
            const planned = try visitType(s, scope, fp, field_input, field, &field.typ);
            slots[index] = planned.slot;
            try plans.append(s.arena, .{ .name = field.name, .plan = planned.plan });
        } else try unexpectedInput(s, fp, field_input);
    }
    return .{ .plan = try newPlan(s, .{ .record = plans.items }), .slot = .{ .fields = slots } };
}

fn visitType(s: *State, scope: *const Scope, path: []const u8, input: Input, field: ?*const Schema.Field, typ: *const Schema.FieldType) Fail!Planned {
    switch (typ.*) {
        .int => |i| {
            const scalar = try makeScalar(s, path, input, field, true);
            try leaf(s, path);
            try reserve(s, i.bits / 8);
            return .{ .plan = try newPlan(s, .{ .int = .{ .scalar = scalar, .path = path, .endian = i.endian, .bits = i.bits, .signed = i.signed } }), .slot = .{ .scalar = scalar } };
        },
        .bool => {
            const scalar = try makeScalar(s, path, input, field, false);
            try leaf(s, path);
            try reserve(s, 1);
            return .{ .plan = try newPlan(s, .{ .bool = .{ .scalar = scalar, .path = path } }), .slot = .{ .scalar = scalar } };
        },
        .bytes => |*b| {
            const v = try scalarInput(s, input) orelse return s.fail(.missing_value, path);
            if (v != .bytes) return s.fail(.type_mismatch, path);
            const raw = v.bytes;
            try checkExtent(s, scope, path, &b.length, raw.len);
            if (raw.len > b.max_length) return s.fail(.out_of_range, path);
            try leaf(s, path);
            try reserve(s, raw.len);
            return .{ .plan = try newPlan(s, .{ .bytes = .{ .raw = raw, .path = path } }), .slot = .empty };
        },
        .bits => |b| return group(s, path, input, b.bits, b.endian, b.order, b.fields),
        .record => |*r| {
            const context = Schema.recordScope(scope.context, r).?;
            return record(s, context, scope, path, input, s.schema.namedType(r.type_name).?);
        },
        .array => |*a| {
            const ai = try arrayInputs(s, path, &a.count, a.max_count, input);
            try checkExtent(s, scope, path, &a.count, ai.count);
            const plans = try s.arena.alloc(*const Plan, ai.inputs.len);
            for (ai.inputs, plans, 0..) |element_input, *slot, index| {
                const ep = try indexPath(s, path, index);
                if (a.count != .fixed and element_input == .absent) return s.fail(.missing_value, ep);
                slot.* = (try visitType(s, scope, ep, element_input, null, a.element)).plan;
            }
            return .{ .plan = try newPlan(s, .{ .array = plans }), .slot = .empty };
        },
        .@"switch" => |*sw| {
            const actual = try scalarValue(s, target(scope, &sw.selector));
            for (sw.cases) |*c| if (c.value.eql(actual)) return visitType(s, scope, path, input, null, &c.typ);
            if (sw.default) |d| return visitType(s, scope, path, input, null, d);
            return s.fail(.missing_value, path);
        },
    }
}

fn group(s: *State, path: []const u8, input: Input, bits: usize, endian: Schema.ByteOrder, order: Schema.BitOrder, fields: []const Schema.Field) Fail!Planned {
    const getter = try recordInputs(s, fields, path, input);
    const members = try s.arena.alloc(GroupMember, fields.len);
    const slots = try s.arena.alloc(Slot, fields.len);
    for (fields, members, slots) |*field, *m, *slot| {
        const mp = try fieldPath(s, path, field.name);
        const layout: Reader.BitField, const integer = switch (field.typ) {
            .int => |i| .{ .{ .bits = i.bits, .signed = i.signed }, true },
            .bool => .{ .{ .bits = 1, .signed = false }, false },
            else => unreachable,
        };
        const scalar = try makeScalar(s, mp, getter.get(field.name), field, integer);
        try leaf(s, mp);
        m.* = .{ .name = field.name, .layout = layout, .scalar = scalar };
        slot.* = .{ .scalar = scalar };
    }
    try reserve(s, bits / 8);
    return .{ .plan = try newPlan(s, .{ .group = .{ .path = path, .endian = endian, .order = order, .bits = bits, .members = members } }), .slot = .{ .fields = slots } };
}

fn write(s: *State, path: []const u8, r: Result(void, Writer.Error)) Fail!void {
    switch (r) {
        .ok => {},
        .err => |e| switch (e) {
            .out_of_range => return s.fail(.out_of_range, path),
            .too_long => return s.fail(.too_long, ""),
            .invalid_width, .invalid_layout => unreachable,
        },
    }
}

fn run(s: *State, plan: *const Plan, w: *Writer) Fail!Value {
    switch (plan.*) {
        .int => |p| {
            const raw = (try scalarValue(s, p.scalar)).integer;
            try write(s, p.path, try w.writeInt(p.endian, p.bits, p.signed, raw));
            return .{ .int = raw };
        },
        .bool => |p| {
            const raw = (try scalarValue(s, p.scalar)).boolean;
            try write(s, p.path, try w.writeInt(.big, 8, false, @intFromBool(raw)));
            return .{ .bool = raw };
        },
        .bytes => |p| {
            try write(s, p.path, try w.writeBytes(p.raw));
            return .{ .bytes = p.raw };
        },
        .group => |p| {
            const layout = try s.arena.alloc(Writer.Member, p.members.len);
            const values = try s.arena.alloc(Value.Member, p.members.len);
            for (p.members, layout, values) |m, *l, *v| {
                const raw: i64, const value: Value = switch (try scalarValue(s, m.scalar)) {
                    .integer => |n| .{ n, .{ .int = n } },
                    .boolean => |b| .{ @intFromBool(b), .{ .bool = b } },
                };
                if (!bits_.fits(@intCast(m.layout.bits), m.layout.signed, raw)) return s.fail(.out_of_range, m.scalar.path);
                l.* = .{ .field = m.layout, .value = raw };
                v.* = .{ .name = m.name, .value = value };
            }
            try write(s, p.path, try w.writeGroup(p.endian, p.order, p.bits, layout));
            return .{ .record = values };
        },
        .record => |plans| {
            const values = try s.arena.alloc(Value.Member, plans.len);
            for (plans, values) |p, *v| v.* = .{ .name = p.name, .value = try run(s, p.plan, w) };
            return .{ .record = values };
        },
        .array => |plans| {
            const values = try s.arena.alloc(Value, plans.len);
            for (plans, values) |p, *v| v.* = try run(s, p, w);
            return .{ .array = values };
        },
    }
}

const Ran = struct { value: Value, bytes: []const u8 };

fn runAll(s: *State, input: Input) Fail!Ran {
    const planned = try record(s, s.schema.rootScope(), null, "", input, s.schema.document.fields);
    var buffer = Buffer.init(s.arena);
    var w = Writer.init(&buffer);
    const value = try run(s, planned.plan, &w);
    return .{ .value = value, .bytes = buffer.contents() };
}

fn protect(s: *State, r: Fail!Ran) Allocator.Error!Result(Ran, EncodeError) {
    const ran = r catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return .{ .err = s.failure },
    };
    return .{ .ok = ran };
}

pub fn tree(arena: Allocator, schema: *const Schema, value: Value) Allocator.Error!Result([]const u8, EncodeError) {
    var s: State = .{ .arena = arena, .schema = schema };
    return switch (try protect(&s, runAll(&s, .{ .tree = value }))) {
        .ok => |ran| .{ .ok = ran.bytes },
        .err => |e| .{ .err = e },
    };
}

fn leavesRun(s: *State, inputs: []const LeafInput) Fail!Ran {
    const children = try leafInputs(s, inputs);
    if (children.items.len == 0) return runAll(s, .absent);
    const root = try s.arena.create(Node);
    root.* = .{ .first = children.items[0].node.first, .children = children };
    return runAll(s, .{ .leaves = root });
}

pub fn leaves(arena: Allocator, schema: *const Schema, inputs: []const LeafInput) Allocator.Error!Result(Value, EncodeError) {
    var s: State = .{ .arena = arena, .schema = schema };
    return switch (try protect(&s, leavesRun(&s, inputs))) {
        .ok => |ran| .{ .ok = ran.value },
        .err => |e| .{ .err = e },
    };
}

// PORT STATUS
// source: lib/wiretype/encode.ml (+ .mli)
// status: complete
// divergences: plan closures → a `Plan` tree run by `run`; Invalid_input →
//   error.Invalid with the error on the state; maps → sorted child lists /
//   hash maps where order is unobservable; results in a caller arena.
