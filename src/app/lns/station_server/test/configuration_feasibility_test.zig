//! Port of test/basic_station_server/configuration_feasibility_test.ml.

const std = @import("std");
const testing = std.testing;
const gpa = testing.allocator;
const Bs = @import("../../../../lib/lorawan/basic_station.zig");
const Eu868 = @import("../../../../lib/lorawan/region.zig").Eu868;
const Builder = @import("../../station_server.zig").RouterConfig;

fn encoded(beacon_enabled: bool) ![]u8 {
    const built = try Builder.buildWithBeacon(gpa, beacon_enabled, "EU868", "000013");
    defer built.deinit(gpa);
    return Bs.encodeServerMessage(gpa, .{ .router_config = built.config });
}

fn member(object: std.json.Value, name: []const u8) std.json.Value {
    return object.object.get(name) orelse .null;
}

fn checkJson(field: []const u8, expected_text: []const u8, actual: std.json.Value) !void {
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try std.json.Stringify.value(actual, .{}, &buf.writer);
    if (!std.mem.eql(u8, expected_text, buf.written())) {
        std.debug.print("{s}: expected {s}, got {s}\n", .{ field, expected_text, buf.written() });
        return error.TestUnexpectedResult;
    }
}

test "configuration feasibility" {
    try testing.expectError(error.UnsupportedRegion, Builder.build(gpa, "US915", "000013"));
    try testing.expectError(error.InvalidNetId, Builder.build(gpa, "EU868", "00_013"));
    const plain = try Builder.build(gpa, "EU868", "000013");
    defer plain.deinit(gpa);
    const json = try Bs.encodeServerMessage(gpa, .{ .router_config = plain.config });
    defer gpa.free(json);

    const without = try encoded(false);
    defer gpa.free(without);
    try testing.expectEqualStrings(json, without);

    // Basic Station 2.0.6 LNS Protocol, router_config / Beaconing: the
    // beacon is the only added field (checked on the bytes, which is
    // stricter than the OCaml tree comparison).
    const with = try encoded(true);
    defer gpa.free(with);
    const bcning = ",\"bcning\":{\"DR\":3,\"layout\":[2,8,17],\"freqs\":[869525000]}";
    const at = std.mem.indexOf(u8, with, bcning) orelse return error.TestUnexpectedResult;
    const removed = try std.mem.concat(gpa, u8, &.{ with[0..at], with[at + bcning.len ..] });
    defer gpa.free(removed);
    try testing.expectEqualStrings(json, removed);

    const parsed = try std.json.parseFromSlice(std.json.Value, gpa, json, .{});
    defer parsed.deinit();
    const root = parsed.value;
    try checkJson("region", "\"EU868\"", member(root, "region"));
    try checkJson("hwspec", "\"sx1301/1\"", member(root, "hwspec"));
    try checkJson("NetID", "[19]", member(root, "NetID"));
    try checkJson("JoinEui", "null", member(root, "JoinEui"));
    try checkJson("freq_range", "[863000000,870000000]", member(root, "freq_range"));
    try testing.expectEqual(@as(f64, 16.0), member(root, "max_eirp").float);
    try checkJson("DRs", "[[12,125,0],[11,125,0],[10,125,0],[9,125,0],[8,125,0],[7,125,0],[7,250,0],[0,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0],[-1,0,0]]", member(root, "DRs"));
    const chips = member(root, "sx1301_conf").array.items;
    try testing.expectEqual(@as(usize, 1), chips.len);
    const chip = chips[0];
    const radio = member(chip, "radio_0");
    try checkJson("radio_0 enable", "true", member(radio, "enable"));
    const center = member(radio, "freq").integer;
    for (Eu868.default_channels, 0..) |channel, index| {
        var name_buf: [32]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "chan_multiSF_{d}", .{index});
        const config = member(chip, name);
        try checkJson(name, "true", member(config, "enable"));
        try checkJson(name, "0", member(config, "radio"));
        try testing.expectEqual(channel.frequency_hz, center + member(config, "if").integer);
    }
}
