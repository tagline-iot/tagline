//! Port of test/lns_domain/payload_acceptance.ml.

const std = @import("std");
const testing = std.testing;
const domain = @import("../../domain.zig");
const wiretype = @import("../../../../lib/wiretype.zig");
const PayloadSchemaRef = domain.PayloadSchemaRef;
const PayloadBinding = domain.PayloadBinding;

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
