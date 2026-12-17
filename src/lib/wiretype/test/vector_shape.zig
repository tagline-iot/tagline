//! Port of test/wiretype/vector_shape.ml: the vendored conformance vectors
//! have the documented shape, unique names, and a vector for every code.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const V = @import("vectors.zig");
const J = V.json.Value;
const W = @import("../../wiretype.zig");

const Check = error{Shape};

fn require(context: []const u8, condition: bool, message: []const u8) Check!void {
    if (!condition) {
        std.debug.print("{s}: {s}\n", .{ context, message });
        return error.Shape;
    }
}

fn objectFields(context: []const u8, v: J) Check![]const J.Member {
    try require(context, v == .assoc, "expected an object");
    for (v.assoc, 0..) |m, i| for (v.assoc[0..i]) |p| try require(context, !std.mem.eql(u8, m.key, p.key), "duplicate object key");
    return v.assoc;
}

fn has(fields: []const J.Member, key: []const u8) bool {
    for (fields) |f| if (std.mem.eql(u8, f.key, key)) return true;
    return false;
}

fn get(fields: []const J.Member, key: []const u8) J {
    for (fields) |f| if (std.mem.eql(u8, f.key, key)) return f.value;
    return .null;
}

fn contains(list: []const []const u8, key: []const u8) bool {
    for (list) |k| if (std.mem.eql(u8, k, key)) return true;
    return false;
}

fn keys(context: []const u8, fields: []const J.Member, required: []const []const u8, optional: []const []const u8) Check!void {
    for (required) |k| try require(context, has(fields, k), "missing key");
    for (fields) |f| try require(context, contains(required, f.key) or contains(optional, f.key), "unexpected key");
}

fn string(context: []const u8, v: J) Check![]const u8 {
    try require(context, v == .string, "expected a string");
    return v.string;
}

fn array(context: []const u8, v: J) Check![]const J {
    try require(context, v == .list, "expected an array");
    return v.list;
}

fn natural(context: []const u8, v: J) Check!i64 {
    try require(context, v == .int and v.int >= 0, "expected a nonnegative integer");
    return v.int;
}

fn hex(context: []const u8, v: J) Check![]const u8 {
    const s = try string(context, v);
    var ok = s.len % 2 == 0;
    for (s) |c| ok = ok and ((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'));
    try require(context, ok, "expected lowercase hex bytes");
    return s;
}

fn isLower(c: u8) bool {
    return c >= 'a' and c <= 'z';
}

fn validPath(value: []const u8) bool {
    var i: usize = 0;
    while (true) {
        // name
        if (!(i < value.len and isLower(value[i]))) return false;
        var next = i + 1;
        while (next < value.len and (isLower(value[next]) or std.ascii.isDigit(value[next]) or value[next] == '_')) next += 1;
        if (next - i > 64) return false;
        i = next;
        // suffix
        while (true) {
            if (i == value.len) return true;
            switch (value[i]) {
                '.' => {
                    i += 1;
                    break;
                },
                '[' => {
                    const start = i + 1;
                    var stop = start;
                    while (stop < value.len and std.ascii.isDigit(value[stop])) stop += 1;
                    if (!(stop > start and (stop == start + 1 or value[start] != '0') and stop < value.len and value[stop] == ']')) return false;
                    i = stop + 1;
                },
                else => return false,
            }
        }
    }
}

fn validPointer(value: []const u8) bool {
    if (value.len == 0) return true;
    if (value[0] != '/') return false;
    var i: usize = 1;
    while (i < value.len) : (i += 1) if (value[i] == '~') {
        if (!(i + 1 < value.len and (value[i + 1] == '0' or value[i + 1] == '1'))) return false;
        i += 1;
    };
    return true;
}

fn validDecimal(value: []const u8) bool {
    if (value.len == 0) return false;
    const start: usize = if (value[0] == '-') 1 else 0;
    var stop = start;
    while (stop < value.len and std.ascii.isDigit(value[stop])) stop += 1;
    if (!(stop > start and (stop == start + 1 or value[start] != '0'))) return false;
    if (stop == value.len) return !std.mem.eql(u8, value, "-0");
    if (value[stop] != '.' or stop + 1 >= value.len) return false;
    var d = stop + 1;
    while (d < value.len and std.ascii.isDigit(value[d])) d += 1;
    return d == value.len and value[value.len - 1] != '0';
}

fn printableAscii(value: []const u8) bool {
    for (value) |c| if (c < ' ' or c > '~') return false;
    return true;
}

fn leaf(context: []const u8, decoded: bool, allow_bad_path: bool, value: J) Check![]const u8 {
    const fields = try objectFields(context, value);
    const raw = get(fields, "raw");
    if (raw == .int and decoded) {
        try keys(context, fields, &.{ "path", "raw", "decimal", "double_bits" }, &.{ "unit", "symbol" });
    } else try keys(context, fields, &.{ "path", "raw" }, &.{});
    const leaf_path = try string(context, get(fields, "path"));
    try require(context, allow_bad_path or validPath(leaf_path), "invalid leaf path");
    switch (raw) {
        .int => |n| try require(context, (n >= -(1 << 47) and n < 1 << 48) or !decoded, "raw integer outside the value model"),
        .intlit => try require(context, !decoded, "expected integer, boolean or hex raw value"),
        .bool => {},
        .string => _ = try hex(context, raw),
        else => try require(context, false, "expected integer, boolean or hex raw value"),
    }
    for (fields) |f| {
        if (std.mem.eql(u8, f.key, "decimal")) {
            try require(context, validDecimal(try string(context, f.value)), "invalid decimal");
        } else if (std.mem.eql(u8, f.key, "double_bits")) {
            try require(context, (try hex(context, f.value)).len == 16, "double_bits must contain 16 digits");
        } else if (std.mem.eql(u8, f.key, "unit") or std.mem.eql(u8, f.key, "symbol")) {
            const s = try string(context, f.value);
            try require(context, printableAscii(s), "expected printable ASCII");
            try require(context, if (std.mem.eql(u8, f.key, "unit")) s.len <= 32 else s.len > 0, "metadata length out of bounds");
        }
    }
    return leaf_path;
}

fn codesOf(kind: []const u8) []const []const u8 {
    if (std.mem.eql(u8, kind, "descriptor")) return comptime std.meta.fieldNames(W.DescriptorError.Kind);
    if (std.mem.eql(u8, kind, "decode")) return comptime std.meta.fieldNames(W.DecodeError.Kind);
    return comptime std.meta.fieldNames(W.EncodeError.Kind);
}

fn errorShape(context: []const u8, kind: []const u8, payload_length: ?usize, value: J) Check![]const u8 {
    const fields = try objectFields(context, value);
    const required: []const []const u8 = if (std.mem.eql(u8, kind, "descriptor"))
        &.{ "code", "pointer" }
    else if (std.mem.eql(u8, kind, "decode"))
        &.{ "code", "path", "byte_offset", "bit_offset" }
    else
        &.{ "code", "path" };
    try keys(context, fields, required, &.{});
    const code = try string(context, get(fields, "code"));
    try require(context, contains(codesOf(kind), code), "unknown error code");
    if (std.mem.eql(u8, kind, "descriptor")) {
        try require(context, validPointer(try string(context, get(fields, "pointer"))), "invalid JSON pointer");
    } else {
        const p = try string(context, get(fields, "path"));
        try require(context, p.len == 0 or validPath(p) or std.mem.eql(u8, code, "unknown_path"), "invalid error path");
    }
    if (payload_length) |length| {
        try require(context, try natural(context, get(fields, "byte_offset")) <= length, "byte offset beyond payload");
        const bit = get(fields, "bit_offset");
        if (bit != .null) try require(context, try natural(context, bit) <= 31, "bit offset outside container");
    }
    return code;
}

fn leaves(a: Allocator, context: []const u8, decoded: bool, allow_bad_path: bool, value: J) !void {
    var paths: std.StringHashMapUnmanaged(void) = .empty;
    for (try array(context, value)) |l| {
        const p = try leaf(context, decoded, allow_bad_path, l);
        if (decoded) try require(context, (try paths.fetchPut(a, p, {})) == null, "duplicate decoded leaf path");
    }
}

test "wiretype vector shape" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var names: std.StringHashMapUnmanaged(void) = .empty;
    var errors: std.StringHashMapUnmanaged(void) = .empty;
    for (V.files) |file| {
        const doc = try V.json.fromString(a, file.bytes);
        const top = try objectFields(file.name, doc);
        try keys(file.name, top, &.{ "format", "cases" }, &.{});
        try require(file.name, std.mem.eql(u8, try string(file.name, get(top, "format")), "wiretype-vectors/1"), "wrong vector format");
        const cases = try array(file.name, get(top, "cases"));
        try require(file.name, cases.len > 0, "empty cases");
        for (cases, 0..) |value, index| {
            const location = try std.fmt.allocPrint(a, "{s} cases[{d}]", .{ file.name, index });
            const fields = try objectFields(location, value);
            const name = try string(location, get(fields, "name"));
            const context = try std.fmt.allocPrint(a, "{s} ({s})", .{ location, name });
            try require(context, name.len > 0, "empty vector name");
            try require(context, (try names.fetchPut(a, name, {})) == null, "duplicate vector name");
            const kind = try string(context, get(fields, "kind"));
            const input: []const []const u8, const success: []const []const u8 = if (std.mem.eql(u8, kind, "descriptor"))
                .{ &.{"input"}, &.{ "canonical", "hash" } }
            else if (std.mem.eql(u8, kind, "decode"))
                .{ &.{ "schema", "hex" }, &.{ "leaves", "consumed_bytes" } }
            else if (std.mem.eql(u8, kind, "encode"))
                .{ &.{ "schema", "leaves" }, &.{"hex"} }
            else
                return error.Shape;
            try keys(context, fields, try std.mem.concat(a, []const u8, &.{ &.{ "name", "kind", "expect" }, input }), &.{});
            const expected = try objectFields(context, get(fields, "expect"));
            const failure = get(expected, "error");
            const has_failure = has(expected, "error");
            try keys(context, expected, if (has_failure) &.{"error"} else success, &.{});
            var payload_length: ?usize = null;
            if (std.mem.eql(u8, kind, "descriptor")) {
                _ = try string(context, get(fields, "input"));
            } else {
                const schema = try objectFields(context, get(fields, "schema"));
                try require(context, std.mem.eql(u8, try string(context, get(schema, "format")), "wiretype/1"), "wrong schema format");
                if (std.mem.eql(u8, kind, "decode")) {
                    payload_length = (try hex(context, get(fields, "hex"))).len / 2;
                } else try leaves(a, context, false, has_failure, get(fields, "leaves"));
            }
            if (has_failure) {
                const code = try errorShape(context, kind, payload_length, failure);
                try errors.put(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ kind, code }), {});
            } else if (std.mem.eql(u8, kind, "descriptor")) {
                const canonical = try string(context, get(expected, "canonical"));
                _ = try objectFields(context, try V.json.fromString(a, canonical));
                var digest: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(canonical, &digest, .{});
                const h = try std.fmt.allocPrint(a, "sha256:{s}", .{&std.fmt.bytesToHex(digest, .lower)});
                try require(context, std.mem.eql(u8, h, try string(context, get(expected, "hash"))), "canonical hash mismatch");
            } else if (std.mem.eql(u8, kind, "decode")) {
                try require(context, try natural(context, get(expected, "consumed_bytes")) <= payload_length.?, "consumed_bytes beyond payload");
                try leaves(a, context, true, false, get(expected, "leaves"));
            } else _ = try hex(context, get(expected, "hex"));
        }
    }
    for ([_][]const u8{ "descriptor", "decode", "encode" }) |kind| for (codesOf(kind)) |code| {
        try require(kind, errors.contains(try std.fmt.allocPrint(a, "{s}/{s}", .{ kind, code })), "missing vector for code");
    };
}
