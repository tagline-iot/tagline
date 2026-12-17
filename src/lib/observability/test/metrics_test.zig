//! Port of test/observability/metrics_test.ml.

const std = @import("std");
const testing = std.testing;
const Metrics = @import("../metrics.zig");

fn check(text: []const u8, fragment: []const u8) !void {
    if (std.mem.indexOf(u8, text, fragment) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ fragment, text });
        return error.TestUnexpectedResult;
    }
}

test "metrics bounded labels" {
    var m = Metrics.init(testing.allocator);
    defer m.deinit();
    try m.uplink(.success, .v1_0_4);
    try m.uplink(.rejected, .v1_1);
    try m.gatewayReception(.semtech_udp, .success);
    try m.deduplicated(.basic_station);
    try m.micFailure(.v1_0_4);
    try m.join(.failure, .v1_1);
    try m.downlink(.rejected, .no_window);
    try m.macCommandsStopped(.proprietary_cid, .fopts);
    const text = try m.render(testing.allocator);
    defer testing.allocator.free(text);
    try check(text, "lorawan_uplinks_total{result=\"success\",protocol_version=\"1.0.4\"} 1");
    try check(text, "lorawan_gateway_receptions_total{transport=\"semtech_udp\",result=\"success\"} 1");
    try check(text, "lorawan_downlinks_total{result=\"rejected\",reason=\"no_window\"} 1");
    try check(text, "lns_mac_commands_stopped_total{reason=\"proprietary_cid\",source=\"fopts\"} 1");
    // Metric labels never contain unbounded identifiers.
    try testing.expect(std.mem.indexOf(u8, text, "dev_eui") == null and std.mem.indexOf(u8, text, "gateway_id") == null);
}

test "metrics histograms and gauges" {
    var m = Metrics.init(testing.allocator);
    defer m.deinit();
    try m.uplinkDuration(.success, 0.02);
    try m.uplinkDuration(.success, 0.3);
    try m.gatewayConnections(.semtech_udp, 4);
    try m.queueDepth(.uplink, 12);
    try m.telemetryDropped(.traces, .queue_full);
    try m.exportFailure(.traces);
    const text = try m.render(testing.allocator);
    defer testing.allocator.free(text);
    try check(text, "lorawan_uplink_duration_seconds_bucket{result=\"success\",le=\"0.025\"} 1");
    try check(text, "lorawan_uplink_duration_seconds_count{result=\"success\"} 2");
    try check(text, "lorawan_uplink_duration_seconds_sum{result=\"success\"} 0.32000000000000001");
    try check(text, "lorawan_gateway_connections{transport=\"semtech_udp\"} 4");
    try check(text, "lorawan_observability_dropped_total{signal=\"traces\",reason=\"queue_full\"} 1");
    try testing.expect(std.mem.endsWith(u8, text, "\n"));
    // Documented Invalid_argument cases.
    try testing.expectError(error.InvalidArgument, m.uplinkDuration(.success, -1));
    try testing.expectError(error.InvalidArgument, m.queueDepth(.rpc, -1));
}
