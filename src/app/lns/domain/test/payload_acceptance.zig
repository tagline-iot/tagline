//! Port of test/lns_domain/payload_acceptance.ml.

const std = @import("std");
const testing = std.testing;
const domain = @import("../../domain.zig");
const wiretype = @import("../../../../lib/wiretype.zig");
const equal = @import("../../../../lib/compat/equal.zig");
const PayloadSchemaRef = domain.PayloadSchemaRef;
const PayloadBinding = domain.PayloadBinding;
const PayloadDecode = domain.PayloadDecode;

const descriptor =
    \\{"format":"wiretype/1","id":"9sensor.v_1-a","version":1,"byte_order":"big","max_length":1,"fields":[{"name":"ready","type":{"kind":"bool"}}]}
;

fn rep(comptime n: usize, comptime c: u8) [n]u8 {
    return @splat(c);
}

fn loadSchema(arena: std.mem.Allocator) !wiretype.Schema {
    return switch (try wiretype.Schema.ofString(arena, descriptor)) {
        .ok => |schema| schema,
        .err => error.TestUnexpectedResult,
    };
}

test "payload acceptance schema ref" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const schema = try loadSchema(arena_state.allocator());
    const reference = PayloadSchemaRef.ofSchema(&schema);
    const reconstructed = try PayloadSchemaRef.make("9sensor.v_1-a", 1, &reference.content_hash);
    try testing.expect(reconstructed.eql(reference));
    for ([_][]const u8{ "a", &rep(128, 'a') }) |id| _ = try PayloadSchemaRef.make(id, 1, &reference.content_hash);
    for ([_][]const u8{ "", ".sensor", "_sensor", "-sensor", "Sensor", "a/b", "a b", &rep(129, 'a') }) |id| {
        try testing.expectError(error.InvalidSchemaId, PayloadSchemaRef.make(id, 1, &reference.content_hash));
    }
    for ([_]i64{ std.math.minInt(i64), -1, 0 }) |version| {
        try testing.expectError(error.InvalidVersion, PayloadSchemaRef.make("sensor", version, &reference.content_hash));
    }
    for ([_][]const u8{
        "",
        "sha256:" ++ rep(63, 'a'),
        "sha256:" ++ rep(65, 'a'),
        "SHA256:" ++ rep(64, 'a'),
        "sha256:" ++ rep(64, 'A'),
        "sha256:" ++ rep(64, 'g'),
    }) |hash| {
        try testing.expectError(error.InvalidContentHash, PayloadSchemaRef.make("sensor", 1, hash));
    }
}

test "payload acceptance binding" {
    const device_profile_id = try domain.ResourceId.ofString("sensor");
    for ([_]PayloadBinding.Direction{ .uplink, .downlink }) |direction| {
        for ([_]i64{ 1, 223 }) |fport| {
            const binding = try PayloadBinding.make(device_profile_id, direction, fport);
            try testing.expect(binding.fport == fport and binding.direction == direction and binding.device_profile_id.eql(device_profile_id));
        }
        for ([_]i64{ std.math.minInt(i64), -1, 0, 224, 255, std.math.maxInt(i64) }) |fport| {
            try testing.expectError(error.InvalidFport, PayloadBinding.make(device_profile_id, direction, fport));
        }
    }
}

fn expectStatus(expected: PayloadDecode, actual: PayloadDecode) !void {
    const same = switch (expected) {
        .no_schema => actual == .no_schema,
        .decoded => |e| actual == .decoded and e.schema_ref.eql(actual.decoded.schema_ref) and equal.eql(e.value, actual.decoded.value),
        .failed => |e| actual == .failed and e.schema_ref.eql(actual.failed.schema_ref) and equal.eql(e.err, actual.failed.err),
    };
    if (!same) {
        std.debug.print("expected {t}, got {t}\n", .{ expected, actual });
        return error.TestUnexpectedResult;
    }
}

test "payload acceptance decode" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const schema = try loadSchema(arena);
    const reference = PayloadSchemaRef.ofSchema(&schema);
    const valid = switch (try wiretype.Interp.decode(arena, &schema, "\x01")) {
        .ok => |decoded| decoded,
        .err => return error.TestUnexpectedResult,
    };
    const Case = struct { []const u8, PayloadDecode };
    for ([_]Case{
        .{ "\x01", .{ .decoded = .{ .schema_ref = reference, .value = valid } } },
        .{ "", .{ .failed = .{ .schema_ref = reference, .err = .{ .kind = .truncated, .location = .{ .path = "ready", .byte_offset = 0, .bit_offset = null } } } } },
    }) |case| {
        const payload, const expected = case;
        const result = try wiretype.Interp.decode(arena, &schema, payload);
        try expectStatus(.no_schema, PayloadDecode.ofResult(null, result));
        try expectStatus(expected, PayloadDecode.ofResult(reference, result));
        const Combination = struct { ?PayloadSchemaRef, ?*const wiretype.Schema, PayloadDecode };
        for ([_]i64{ 1, 223 }) |fport| {
            for ([_]Combination{
                .{ reference, &schema, expected },
                .{ reference, null, .no_schema },
                .{ null, &schema, .no_schema },
                .{ null, null, .no_schema },
            }) |combination| {
                const schema_ref, const loaded, const status = combination;
                try expectStatus(status, try PayloadDecode.decodeApplication(arena, schema_ref, loaded, fport, payload));
            }
        }
        for ([_]i64{ -1, 0, 224, 255 }) |fport| {
            try expectStatus(.no_schema, try PayloadDecode.decodeApplication(arena, reference, &schema, fport, payload));
        }
    }
}
