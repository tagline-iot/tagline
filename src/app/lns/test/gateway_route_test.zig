//! Data and join downlinks become PULL_RESP packets a gateway accepts.

const std = @import("std");
const testing = std.testing;
const Json = @import("../../../lib/lorawan/gwmp/gwmp_json.zig");
const Core = @import("../../../lib/lorawan/gateway_core.zig");
const Route = @import("../gateway_route.zig");

fn expectEncoded(downlink: Core.Downlink, expected: []const []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const txpk = switch (try Route.txpk(arena.allocator(), downlink, 14)) {
        .ok => |value| value,
        .err => |err| {
            std.debug.print("downlink not encoded: {s}\n", .{@tagName(err)});
            return error.TestUnexpectedResult;
        },
    };
    const json = try Json.encodePullResp(arena.allocator(), txpk);
    for (expected) |part| if (std.mem.indexOf(u8, json, part) == null) {
        std.debug.print("{s} is missing from {s}\n", .{ part, json });
        return error.TestUnexpectedResult;
    };
}

test "gateway route encodes LoRa downlinks with coding rate 4/5" {
    const lora: Core.DataRate = .{ .lora = .{ .spreading_factor = 10, .bandwidth_hz = 125_000 } };
    const timings = [_]struct { Core.Timing, []const u8 }{
        .{ .{ .concentrator = .{ .tmst = .{ .counter_us = 1_188_660_761, .rx_rf_chain = null } } }, "\"tmst\":1188660761" },
        .{ .immediate, "\"imme\":true" },
    };
    for (timings) |timing| try expectEncoded(
        .{ .gateway = 1, .phy_payload = "\x60\x01", .frequency_hz = 868_300_000, .data_rate = lora, .timing = timing[0] },
        &.{ "\"datr\":\"SF10BW125\"", "\"codr\":\"4/5\"", "\"ipol\":true", timing[1] },
    );
}

test "gateway route encodes FSK downlinks" {
    try expectEncoded(
        .{ .gateway = 1, .phy_payload = "\x60\x01", .frequency_hz = 868_800_000, .data_rate = .{ .fsk = .{ .bitrate = 50_000 } }, .timing = .immediate },
        &.{ "\"modu\":\"FSK\"", "\"datr\":50000" },
    );
}
