//! Port of test/ppx_wiretype/acceptance.ml against the comptime deriver:
//! descriptors match the conformance vectors, typed codecs round-trip, and
//! every derived codec agrees with the interpreter (fixed seeds). The
//! benchmark is not ported.

const std = @import("std");
const testing = std.testing;
const derive = @import("../../derive.zig");
const Attr = derive.Attr;
const Schema = @import("../../schema.zig");
const Value = @import("../../value.zig").Value;
const Interp = @import("../../interp.zig");
const Canonical = @import("../../canonical.zig");
const V = @import("../../test/vectors.zig");
const gpa = testing.allocator;
const Allocator = std.mem.Allocator;

// --- derived types -----------------------------------------------------------

const Golden = struct {
    x: i64,
    y: bool,
    z: i64,
    pub const wiretype: derive.Options = .{ .id = "golden", .version = 1, .byte_order = .big, .name = "Golden.t" };
    pub const wiretype_fields = .{
        .x = Attr{ .uint = 8, .constant = 1 },
        .y = Attr{ .bool = true },
        .z = Attr{ .uint = 8, .min = 2, .max = 3 },
    };
};

const Sample = struct {
    reading: i64,
    serial: []const u8,
    pub const wiretype: derive.Options = .{ .id = "sample", .version = 2, .byte_order = .big, .trailing = .allow, .max_length = 5 };
    pub const wiretype_fields = .{
        .reading = Attr{ .int = 16, .endian = .little, .scale = "0.01", .offset = "-1.25", .unit = "Cel", .min = -300 },
        .serial = Attr{ .bytes = 2 },
    };
};

const Invalid = struct {
    x: i64,
    pub const wiretype: derive.Options = .{ .id = "invalid", .version = 1, .byte_order = .big };
    pub const wiretype_fields = .{ .x = Attr{ .uint = 8, .min = 10, .max = 5 } };
};

const u8_attr: Attr = .{ .uint = 8 };

const Arrays = struct {
    fixed: []const i64,
    empty: []const i64,
    n: i64,
    data: []const i64,
    tail: []const i64,
    pub const wiretype: derive.Options = .{ .id = "golden", .version = 1, .byte_order = .big };
    pub const wiretype_fields = .{
        .fixed = Attr{ .count = 2, .max_count = 2, .element = &u8_attr },
        .empty = Attr{ .uint = 8, .count = 0, .max_count = 2 },
        .n = Attr{ .uint = 8 },
        .data = Attr{ .uint = 8, .count_field = "n", .max_count = 2 },
        .tail = Attr{ .uint = 16, .until_end = true, .max_count = 2 },
    };
};

const Octets = struct {
    fixed: []const u8,
    empty: []const u8,
    n: i64,
    data: []const u8,
    tail: []const u8,
    pub const wiretype: derive.Options = .{ .id = "golden", .version = 1, .byte_order = .big };
    pub const wiretype_fields = .{
        .fixed = Attr{ .bytes = 2 },
        .empty = Attr{ .bytes = 0 },
        .n = Attr{ .uint = 8 },
        .data = Attr{ .length_field = "n", .max_length = 10 },
        .tail = Attr{ .rest = true, .max_length = 2 },
    };
};

const Inner = struct {
    tag: i64,
    y: ?i64,
    pub const wiretype: derive.Options = .{ .id = "golden", .version = 1, .byte_order = .big, .name = "inner" };
    pub const wiretype_fields = .{
        .tag = Attr{ .uint = 8 },
        .y = Attr{ .uint = 8, .when = .{ .field = "tag", .equals = .{ .int = 2 } } },
    };
};

const Nested = struct {
    tag: i64,
    inner: Inner,
    pub const wiretype: derive.Options = .{ .id = "golden", .version = 1, .byte_order = .big };
    pub const wiretype_fields = .{ .tag = Attr{ .uint = 8 } };
};

const Item = struct {
    n: i64,
    data: []const u8,
    pub const wiretype: derive.Options = .{ .id = "item", .version = 1, .byte_order = .big, .name = "item" };
    pub const wiretype_fields = .{ .n = Attr{ .uint = 8 }, .data = Attr{ .length_field = "n", .max_length = 10 } };
};

const Batch = struct {
    items: []const Item,
    pub const wiretype: derive.Options = .{ .id = "golden", .version = 1, .byte_order = .big };
    pub const wiretype_fields = .{ .items = Attr{ .count = 2, .max_count = 2 } };
};

const Header = struct {
    size: i64,
    pub const wiretype: derive.Options = .{ .id = "header", .version = 1, .byte_order = .little, .name = "Header.t" };
    pub const wiretype_fields = .{ .size = Attr{ .uint = 16 } };
};

const Qualified = struct {
    flag: bool,
    header: Header,
    msg: ?[]const u8,
    pub const wiretype: derive.Options = .{ .id = "qualified", .version = 1, .byte_order = .big, .max_length = 32 };
    pub const wiretype_fields = .{
        .flag = Attr{ .bool = true },
        .msg = Attr{ .when = .{ .field = "flag", .equals = .{ .bool = true } }, .length_field = "header.size" },
    };
};

const LeftLeaf = struct {
    value: i64,
    pub const wiretype: derive.Options = .{ .id = "leaf", .version = 1, .byte_order = .big, .name = "leaf" };
    pub const wiretype_fields = .{ .value = Attr{ .uint = 8 } };
};
const Left = struct {
    leaf: LeftLeaf,
    pub const wiretype: derive.Options = .{ .id = "left", .version = 1, .byte_order = .big, .name = "Left.t" };
};
const RightLeaf = struct {
    value: i64,
    pub const wiretype: derive.Options = .{ .id = "leaf", .version = 1, .byte_order = .big, .name = "leaf" };
    pub const wiretype_fields = .{ .value = Attr{ .uint = 16 } };
};
const Right = struct {
    leaf: RightLeaf,
    pub const wiretype: derive.Options = .{ .id = "right", .version = 1, .byte_order = .big, .name = "Right.t" };
};
const Composite = struct {
    left: Left,
    right: Right,
    pub const wiretype: derive.Options = .{ .id = "composite", .version = 1, .byte_order = .big };
};

const flag_members = .{
    .ok = Attr{ .bool = true },
    .signed = Attr{ .int = 3 },
    .reserved = Attr{ .uint = 12, .constant = 0 },
};

const MsbFlags = struct {
    ok: bool,
    signed: i64,
    reserved: i64,
    pub const wiretype: derive.Options = .{ .id = "flags", .version = 1, .byte_order = .big, .bits = .{ .width = 16, .order = .msb_first, .endian = .little }, .name = "Msb.t" };
    pub const wiretype_fields = flag_members;
};
const Msb = struct {
    flags: MsbFlags,
    pub const wiretype: derive.Options = .{ .id = "golden", .version = 1, .byte_order = .big };
};
const LsbFlags = struct {
    ok: bool,
    signed: i64,
    reserved: i64,
    pub const wiretype: derive.Options = .{ .id = "golden", .version = 1, .byte_order = .big, .bits = .{ .width = 16, .order = .lsb_first, .endian = .little } };
    pub const wiretype_fields = flag_members;
};
const Lsb = struct {
    flags: LsbFlags,
    pub const wiretype: derive.Options = .{ .id = "golden", .version = 1, .byte_order = .big };
};

const OctetGroup = struct {
    flag: bool,
    code: i64,
    pub const wiretype: derive.Options = .{ .id = "octet", .version = 1, .byte_order = .big, .bits = .{ .width = 8, .order = .msb_first } };
    pub const wiretype_fields = .{ .flag = Attr{ .bool = true }, .code = Attr{ .uint = 7 } };
};
const BitArray = struct {
    groups: []const OctetGroup,
    pub const wiretype: derive.Options = .{ .id = "bit_array", .version = 1, .byte_order = .big };
    pub const wiretype_fields = .{ .groups = Attr{ .count = 2, .max_count = 2 } };
};

const byte1: Attr = .{ .bytes = 1 };
const ConditionalConstants = struct {
    active: bool,
    magic: ?i64,
    padding: ?[]const []const u8,
    last: i64,
    pub const wiretype: derive.Options = .{ .id = "conditional", .version = 1, .byte_order = .big, .max_length = 3 };
    pub const wiretype_fields = .{
        .active = Attr{ .bool = true },
        .magic = Attr{ .when = .{ .field = "active", .equals = .{ .bool = true } }, .uint = 8, .constant = 5 },
        .padding = Attr{ .when = .{ .field = "active", .equals = .{ .bool = true } }, .count = 0, .max_count = 1, .element = &byte1 },
        .last = Attr{ .uint = 8 },
    };
};

const GroupExtent = struct {
    size: OctetGroup,
    first: []const u8,
    second: []const u8,
    pub const wiretype: derive.Options = .{ .id = "group_extent", .version = 1, .byte_order = .big };
    pub const wiretype_fields = .{
        .first = Attr{ .length_field = "size.code", .max_length = 3 },
        .second = Attr{ .length_field = "size.code", .max_length = 3 },
    };
};

const Cell = struct {
    marker: bool,
    empty: []const u8,
    pub const wiretype: derive.Options = .{ .id = "cell", .version = 1, .byte_order = .big };
    pub const wiretype_fields = .{ .marker = Attr{ .bool = true }, .empty = Attr{ .bytes = 0 } };
};
const row_attr: Attr = .{ .count = 256, .max_count = 256 };
const ManyLeaves = struct {
    rows: []const []const Cell,
    pub const wiretype: derive.Options = .{ .id = "many_leaves", .version = 1, .byte_order = .big };
    pub const wiretype_fields = .{ .rows = Attr{ .count = 3, .max_count = 3, .element = &row_attr } };
};

const Wide = struct {
    unsigned: i64,
    signed: i64,
    pub const wiretype: derive.Options = .{ .id = "wide", .version = 1, .byte_order = .big };
    pub const wiretype_fields = .{ .unsigned = Attr{ .uint = 48 }, .signed = Attr{ .int = 48, .endian = .little } };
};

// --- helpers -----------------------------------------------------------------

fn codec(comptime T: type, a: Allocator) !derive.Codec(T) {
    return derive.Codec(T).init(a);
}

fn vectorSchema(a: Allocator, file: []const u8, name: []const u8) !Schema {
    for (try V.cases(a, file)) |case| if (std.mem.eql(u8, V.str(case, "name"), name)) {
        const text = try V.toJson(a, case.member("schema").?);
        return (try Schema.ofString(a, text)).ok;
    };
    return error.NoSuchVector;
}

const structures = @embedFile("../../test/vectors/structures.json");
const references = @embedFile("../../test/vectors/references.json");
const scalars = @embedFile("../../test/vectors/scalars.json");
const errors = @embedFile("../../test/vectors/errors.json");

fn checkDescriptor(a: Allocator, file: []const u8, name: []const u8, s: *const Schema) !void {
    const expected = try vectorSchema(a, file, name);
    try testing.expectEqualStrings(Canonical.toString(&expected), Canonical.toString(s));
}

fn show(a: Allocator, r: anytype) ![]const u8 {
    return switch (r) {
        .ok => |v| std.fmt.allocPrint(a, "ok {any}", .{v}),
        .err => |e| std.fmt.allocPrint(a, "err {f}", .{e}),
    };
}

fn showValue(a: Allocator, v: Value) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    try writeValue(&out.writer, v);
    return out.written();
}

fn writeValue(w: *std.Io.Writer, v: Value) !void {
    switch (v) {
        .int => |n| try w.print("{d}", .{n}),
        .bool => |b| try w.print("{}", .{b}),
        .bytes => |s| try w.print("\"{x}\"", .{s}),
        .record => |ms| {
            try w.writeByte('{');
            for (ms, 0..) |m, i| {
                if (i > 0) try w.writeAll("; ");
                try w.print("{s}=", .{m.name});
                try writeValue(w, m.value);
            }
            try w.writeByte('}');
        },
        .array => |xs| {
            try w.writeByte('[');
            for (xs, 0..) |x, i| {
                if (i > 0) try w.writeAll("; ");
                try writeValue(w, x);
            }
            try w.writeByte(']');
        },
    }
}

fn checkRoundTrip(comptime T: type, a: Allocator, c: *const derive.Codec(T), value: T, payload: []const u8) !void {
    try testing.expectEqualSlices(u8, payload, (try c.encode(a, value)).ok);
    const decoded = (try c.decode(a, payload)).ok;
    try testing.expectEqualStrings(try showValue(a, try derive.toValue(T, a, value)), try showValue(a, try derive.toValue(T, a, decoded)));
}

/// `differential`: interpreter decode vs typed decode (as raw values), and
/// interpreter encode vs typed encode, on samples and random payloads.
fn differential(comptime T: type, a: Allocator, c: *const derive.Codec(T), sample: *const fn (std.Random) T, payloads: []const []const u8) !void {
    var prng = std.Random.DefaultPrng.init(2026_4);
    const random = prng.random();
    const Check = struct {
        fn decode(arena: Allocator, cc: *const derive.Codec(T), payload: []const u8) !void {
            const expected = switch (try Interp.decode(arena, &cc.schema, payload)) {
                .ok => |d| try showValue(arena, d.value),
                .err => |e| try std.fmt.allocPrint(arena, "{f}", .{e}),
            };
            const actual = switch (try cc.decode(arena, payload)) {
                .ok => |v| try showValue(arena, try derive.Codec(T).wireValue(arena, v)),
                .err => |e| try std.fmt.allocPrint(arena, "{f}", .{e}),
            };
            try testing.expectEqualStrings(expected, actual);
        }
    };
    for (0..500) |_| {
        const record = sample(random);
        const raw = try derive.Codec(T).wireValue(a, record);
        const expected = try Interp.encode(a, &c.schema, raw);
        const actual = try c.encode(a, record);
        try testing.expectEqualStrings(try show(a, expected), try show(a, actual));
        switch (actual) {
            .err => {},
            .ok => |payload| {
                try Check.decode(a, c, payload);
                try Check.decode(a, c, try std.mem.concat(a, u8, &.{ payload, "\xff" }));
                if (payload.len > 0) try Check.decode(a, c, payload[0 .. payload.len - 1]);
            },
        }
        const junk = try a.alloc(u8, random.uintLessThan(usize, 14));
        random.bytes(junk);
        try Check.decode(a, c, junk);
    }
    const long = try a.alloc(u8, c.schema.document.max_length + 1);
    @memset(long, 0);
    try Check.decode(a, c, long);
    for (payloads) |p| try Check.decode(a, c, p);
}

fn span(r: std.Random, low: i64, high: i64) i64 {
    return r.intRangeAtMost(i64, low, high);
}
fn number(r: std.Random, limit: i64) i64 {
    return r.intRangeLessThan(i64, 0, limit);
}

var sample_arena: std.heap.ArenaAllocator = undefined;
fn sa() Allocator {
    return sample_arena.allocator();
}
fn randomText(r: std.Random, len: i64) []const u8 {
    const out = sa().alloc(u8, @intCast(@max(0, len))) catch @panic("oom");
    r.bytes(out);
    return out;
}
fn ints(r: std.Random, len: i64, low: i64, high: i64) []const i64 {
    const out = sa().alloc(i64, @intCast(len)) catch @panic("oom");
    for (out) |*x| x.* = span(r, low, high);
    return out;
}

const zeros_1025: [1025]u8 = @splat(0);
const zeros_768: [768]u8 = @splat(0);

// --- tests -------------------------------------------------------------------

test "wiretype derive differential golden" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try codec(Golden, a);
    const vector = try vectorSchema(a, errors, "invalid_constant");
    try testing.expectEqualStrings(Canonical.toString(&vector), Canonical.toString(&c.schema));
    for ([_][]const u8{ "", "\x01\x02\x02", "\x02\x00\x02", "\x01\x01\x04", "\x01\x01\x02!", &zeros_1025 }) |p| {
        const expected = switch (try Interp.decode(a, &vector, p)) {
            .ok => |d| try showValue(a, d.value),
            .err => |e| try std.fmt.allocPrint(a, "{f}", .{e}),
        };
        const actual = switch (try c.decode(a, p)) {
            .ok => |v| try showValue(a, try derive.toValue(Golden, a, v)),
            .err => |e| try std.fmt.allocPrint(a, "{f}", .{e}),
        };
        try testing.expectEqualStrings(expected, actual);
    }
}

test "wiretype derive sample" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const expected = (try Schema.ofString(a,
        \\{"format":"wiretype/1","id":"sample","version":2,"byte_order":"big",
        \\ "trailing":"allow","max_length":5,"fields":[
        \\ {"name":"reading","type":{"kind":"int","bits":16,"endian":"little"},
        \\  "scale":"0.01","offset":"-1.25","unit":"Cel","min":-300},
        \\ {"name":"serial","type":{"kind":"bytes","length":2}}]}
    )).ok;
    const c = try codec(Sample, a);
    try testing.expectEqualStrings(Canonical.toString(&expected), Canonical.toString(&c.schema));
    try testing.expectEqualSlices(u8, "\xfd\xfeAB", (try c.encode(a, .{ .reading = -259, .serial = "AB" })).ok);
    const d = (try c.decode(a, "\xfd\xfeAB!")).ok;
    try testing.expect(d.reading == -259 and std.mem.eql(u8, d.serial, "AB"));
    const e = (try c.decode(a, "\xfd\xfeAB!!")).err;
    try testing.expectEqualStrings("too_long", e.code());
    try testing.expectEqualStrings("", e.location.path);
    try testing.expect(e.location.byte_offset == 0 and e.location.bit_offset == null);
}

test "wiretype derive invalid schema" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const e = (try derive.schema(Invalid, a)).err;
    try testing.expectEqualStrings("wiretype: invalid_value at \"/fields/0/min\"", try std.fmt.allocPrint(a, "wiretype: {f}", .{e}));
    try testing.expectError(error.InvalidDescriptor, derive.Codec(Invalid).init(a));
}

test "wiretype derive structures" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const arrays = try codec(Arrays, a);
    try checkDescriptor(a, structures, "array-modes-decode", &arrays.schema);
    try checkRoundTrip(Arrays, a, &arrays, .{ .fixed = &.{ 1, 2 }, .empty = &.{}, .n = 1, .data = &.{3}, .tail = &.{258} }, "\x01\x02\x01\x03\x01\x02");
    const octets = try codec(Octets, a);
    try checkDescriptor(a, structures, "bytes-modes-decode", &octets.schema);
    try checkRoundTrip(Octets, a, &octets, .{ .fixed = "\xca\xfe", .empty = "", .n = 1, .data = "\xab", .tail = "\xcd\x00" }, "\xca\xfe\x01\xab\xcd\x00");
    const nested = try codec(Nested, a);
    try checkDescriptor(a, references, "innermost-tag-shadows-outer-decode", &nested.schema);
    try checkRoundTrip(Nested, a, &nested, .{ .tag = 1, .inner = .{ .tag = 2, .y = 254 } }, "\x01\x02\xfe");
    try checkRoundTrip(Nested, a, &nested, .{ .tag = 2, .inner = .{ .tag = 1, .y = null } }, "\x02\x01");
    const batch = try codec(Batch, a);
    try checkDescriptor(a, references, "derive-per-array-element-decode", &batch.schema);
    try checkRoundTrip(Batch, a, &batch, .{ .items = &.{ .{ .n = 1, .data = "\xab" }, .{ .n = 2, .data = "\xcd\xef" } } }, "\x01\xab\x02\xcd\xef");
    const qualified = try codec(Qualified, a);
    try checkRoundTrip(Qualified, a, &qualified, .{ .flag = true, .header = .{ .size = 1 }, .msg = "A" }, "\x01\x01\x00A");
    try checkRoundTrip(Qualified, a, &qualified, .{ .flag = false, .header = .{ .size = 256 }, .msg = null }, "\x00\x00\x01");
    const composite = try codec(Composite, a);
    try checkRoundTrip(Composite, a, &composite, .{ .left = .{ .leaf = .{ .value = 1 } }, .right = .{ .leaf = .{ .value = 258 } } }, "\x01\x01\x02");
    // Two distinct records named "leaf" get distinct descriptor names.
    try testing.expect(std.mem.indexOf(u8, try derive.descriptorJson(Composite, a), "\"leaf_2\"") != null);
}

test "wiretype derive bit groups" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const msb = try codec(Msb, a);
    const lsb = try codec(Lsb, a);
    try checkDescriptor(a, scalars, "msb_first-decode", &msb.schema);
    try checkDescriptor(a, scalars, "lsb_first-decode", &lsb.schema);
    try checkRoundTrip(Msb, a, &msb, .{ .flags = .{ .ok = true, .signed = -3, .reserved = 0 } }, "\x00\xd0");
    try checkRoundTrip(Lsb, a, &lsb, .{ .flags = .{ .ok = true, .signed = -3, .reserved = 0 } }, "\x0b\x00");
    const e1 = (try msb.decode(a, "\x01\xd0")).err;
    try testing.expectEqualStrings("invalid_constant", e1.code());
    try testing.expectEqualStrings("flags.reserved", e1.location.path);
    try testing.expect(e1.location.byte_offset == 0 and e1.location.bit_offset.? == 4);
    const e2 = (try lsb.decode(a, "\x1b\x00")).err;
    try testing.expectEqualStrings("flags.reserved", e2.location.path);
    try testing.expectEqual(@as(?usize, 0), e2.location.bit_offset);
    inline for (.{ &msb, &lsb }) |c| {
        const t = (try c.decode(a, "\x00")).err;
        try testing.expectEqualStrings("truncated", t.code());
        try testing.expectEqualStrings("flags", t.location.path);
        try testing.expect(t.location.bit_offset == null);
    }
    const flags = try codec(MsbFlags, a);
    try checkRoundTrip(MsbFlags, a, &flags, .{ .ok = true, .signed = -3, .reserved = 0 }, "\x00\xd0");
    const bit_array = try codec(BitArray, a);
    try checkRoundTrip(BitArray, a, &bit_array, .{ .groups = &.{ .{ .flag = true, .code = 35 }, .{ .flag = false, .code = 127 } } }, "\xa3\x7f");
}

fn sampleInner(r: std.Random) Inner {
    return .{ .tag = number(r, 4), .y = if (r.boolean()) span(r, -1, 257) else null };
}
fn sampleItem(r: std.Random) Item {
    const size = number(r, 4);
    return .{ .n = if (r.boolean()) size else span(r, -1, 4), .data = randomText(r, size) };
}
fn sampleOctet(r: std.Random) OctetGroup {
    return .{ .flag = r.boolean(), .code = span(r, -1, 130) };
}
fn sampleFlags(comptime F: type, r: std.Random) F {
    return .{ .ok = r.boolean(), .signed = span(r, -5, 5), .reserved = number(r, 2) };
}
fn around(r: std.Random, low: i64, high: i64) i64 {
    return switch (number(r, 3)) {
        0 => low + span(r, -2, 2),
        1 => high + span(r, -2, 2),
        else => low + r.intRangeLessThan(i64, 0, high - low),
    };
}

const Samples = struct {
    fn wide(r: std.Random) Wide {
        return .{ .unsigned = around(r, 0, 1 << 48), .signed = around(r, -(1 << 47), 1 << 47) };
    }
    fn golden(r: std.Random) Golden {
        return .{ .x = number(r, 4), .y = r.boolean(), .z = number(r, 5) };
    }
    fn sample(r: std.Random) Sample {
        return .{ .reading = span(r, -350, 33000), .serial = randomText(r, span(r, 1, 3)) };
    }
    fn arrays(r: std.Random) Arrays {
        const n = number(r, 4);
        return .{
            .fixed = ints(r, span(r, 1, 3), 0, 257),
            .empty = ints(r, number(r, 2), 0, 257),
            .n = n,
            .data = ints(r, if (r.boolean()) n else number(r, 4), 0, 257),
            .tail = ints(r, number(r, 4), -1, 500),
        };
    }
    fn octets(r: std.Random) Octets {
        const n = number(r, 4);
        return .{ .fixed = randomText(r, span(r, 1, 3)), .empty = randomText(r, number(r, 2)), .n = n, .data = randomText(r, if (r.boolean()) n else number(r, 12)), .tail = randomText(r, number(r, 4)) };
    }
    fn nested(r: std.Random) Nested {
        return .{ .tag = number(r, 256), .inner = sampleInner(r) };
    }
    fn batch(r: std.Random) Batch {
        const items = sa().alloc(Item, @intCast(span(r, 1, 3))) catch @panic("oom");
        for (items) |*i| i.* = sampleItem(r);
        return .{ .items = items };
    }
    fn header(r: std.Random) Header {
        return .{ .size = span(r, -1, 4) };
    }
    fn qualified(r: std.Random) Qualified {
        const h = header(r);
        return .{ .flag = r.boolean(), .header = h, .msg = if (r.boolean()) randomText(r, @max(0, h.size)) else null };
    }
    fn leftLeaf(r: std.Random) LeftLeaf {
        return .{ .value = span(r, -2, 300) };
    }
    fn rightLeaf(r: std.Random) RightLeaf {
        return .{ .value = span(r, 65530, 65540) };
    }
    fn left(r: std.Random) Left {
        return .{ .leaf = leftLeaf(r) };
    }
    fn right(r: std.Random) Right {
        return .{ .leaf = rightLeaf(r) };
    }
    fn composite(r: std.Random) Composite {
        return .{ .left = left(r), .right = right(r) };
    }
    fn msbFlags(r: std.Random) MsbFlags {
        return sampleFlags(MsbFlags, r);
    }
    fn lsbFlags(r: std.Random) LsbFlags {
        return sampleFlags(LsbFlags, r);
    }
    fn msb(r: std.Random) Msb {
        return .{ .flags = msbFlags(r) };
    }
    fn lsb(r: std.Random) Lsb {
        return .{ .flags = lsbFlags(r) };
    }
    fn bitArray(r: std.Random) BitArray {
        const g = sa().alloc(OctetGroup, @intCast(span(r, 1, 3))) catch @panic("oom");
        for (g) |*x| x.* = sampleOctet(r);
        return .{ .groups = g };
    }
    fn conditional(r: std.Random) ConditionalConstants {
        return .{
            .active = r.boolean(),
            .magic = if (r.boolean()) span(r, 4, 6) else null,
            .padding = if (r.boolean()) &.{} else null,
            .last = span(r, 254, 257),
        };
    }
    fn groupExtent(r: std.Random) GroupExtent {
        return .{ .size = .{ .flag = r.boolean(), .code = span(r, 0, 4) }, .first = randomText(r, number(r, 5)), .second = randomText(r, number(r, 5)) };
    }
    fn cell(r: std.Random) Cell {
        return .{ .marker = r.boolean(), .empty = "" };
    }
    fn manyLeaves(r: std.Random) ManyLeaves {
        const rows = sa().alloc([]const Cell, @intCast(span(r, 2, 3))) catch @panic("oom");
        for (rows) |*row| {
            const cells = sa().alloc(Cell, 256) catch @panic("oom");
            for (cells) |*c| c.* = cell(r);
            row.* = cells;
        }
        return .{ .rows = rows };
    }
};

fn runDifferential(comptime T: type, sample: *const fn (std.Random) T, payloads: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    sample_arena = .init(gpa);
    defer sample_arena.deinit();
    const a = arena.allocator();
    const c = try codec(T, a);
    try differential(T, a, &c, sample, payloads);
}

test "wiretype derive all differential" {
    try runDifferential(Wide, Samples.wide, &.{});
    try runDifferential(Golden, Samples.golden, &.{});
    try runDifferential(Sample, Samples.sample, &.{});
    try runDifferential(Arrays, Samples.arrays, &.{});
    try runDifferential(Octets, Samples.octets, &.{});
    try runDifferential(Nested, Samples.nested, &.{});
    try runDifferential(Inner, sampleInner, &.{});
    try runDifferential(Item, sampleItem, &.{});
    try runDifferential(Batch, Samples.batch, &.{});
    try runDifferential(Header, Samples.header, &.{});
    try runDifferential(Qualified, Samples.qualified, &.{});
    try runDifferential(LeftLeaf, Samples.leftLeaf, &.{});
    try runDifferential(RightLeaf, Samples.rightLeaf, &.{});
    try runDifferential(Left, Samples.left, &.{});
    try runDifferential(Right, Samples.right, &.{});
    try runDifferential(Composite, Samples.composite, &.{});
    try runDifferential(MsbFlags, Samples.msbFlags, &.{});
    try runDifferential(Msb, Samples.msb, &.{});
    try runDifferential(LsbFlags, Samples.lsbFlags, &.{});
    try runDifferential(Lsb, Samples.lsb, &.{});
    try runDifferential(OctetGroup, sampleOctet, &.{});
    try runDifferential(BitArray, Samples.bitArray, &.{});
    try runDifferential(ConditionalConstants, Samples.conditional, &.{});
    try runDifferential(GroupExtent, Samples.groupExtent, &.{});
    try runDifferential(Cell, Samples.cell, &.{});
    try runDifferential(ManyLeaves, Samples.manyLeaves, &.{&zeros_768});
}
