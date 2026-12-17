//! Port of test/lns_domain/dedup_resolution_test.ml.

const std = @import("std");
const testing = std.testing;
const domain = @import("../../domain.zig");
const Dedup = domain.Dedup;
const Resolution = domain.Resolution;
const TenantId = domain.TenantId;
const ActivationId = domain.ActivationId;

const min_int = std.math.minInt(i64);
const max_int = std.math.maxInt(i64);

const Options = struct {
    bytes: []const u8 = "\x40\x00",
    snr: f64 = 5.0,
    rssi: f64 = -90.0,
    frequency_hz: i64 = 868_100_000,
};

fn reception(options: Options, gateway_id: i64, received_mono_ns: i64) Dedup.Reception {
    return .{
        .uplink = .{
            .gateway = @bitCast(gateway_id),
            .phy_payload = options.bytes,
            .frequency_hz = options.frequency_hz,
            .data_rate = .{ .lora = .{ .spreading_factor = 7, .bandwidth_hz = 125_000 } },
            .snr_db = options.snr,
            .rssi_dbm = options.rssi,
            .counter = .{ .tmst = .{ .counter_us = 123, .rx_rf_chain = null } },
            .gps_time_us = null,
        },
        .received_mono_ns = received_mono_ns,
    };
}

fn start(window_ns: ?i64, first: Dedup.Reception) !Dedup {
    return Dedup.start(window_ns, first.received_mono_ns, first.uplink);
}

fn gateway(r: Dedup.Reception) i64 {
    return @bitCast(r.uplink.gateway);
}

fn checkOrder(expected: []const i64, logical: Dedup.LogicalUplink) !void {
    var actual: [Dedup.max_observations]i64 = undefined;
    for (logical.receptions.slice(), 0..) |r, i| actual[i] = gateway(r);
    try testing.expectEqualSlices(i64, expected, actual[0..logical.receptions.len]);
    try testing.expectEqual(expected[0], gateway(logical.best));
}

test "dedup resolution order" {
    const first = reception(.{}, 3, 10);
    var t = try start(null, first);
    for ([_]Dedup.Reception{
        reception(.{ .snr = 6.0, .rssi = -110.0 }, 9, 30),
        reception(.{ .rssi = -80.0 }, 8, 20),
        reception(.{}, 2, 11),
        reception(.{}, min_int, 10),
        reception(.{}, 1, 10),
        reception(.{ .snr = std.math.nan(f64), .rssi = -40.0 }, 5, 10),
        reception(.{ .snr = 4.0, .rssi = -60.0 }, 3, 9),
        reception(.{ .frequency_hz = 868_300_000 }, 3, 9),
        reception(.{ .frequency_hz = 868_500_000 }, 3, 9),
    }) |r| t = try t.add(r);
    const logical = t.finalize();
    try checkOrder(&.{ 9, 8, 3, 1, min_int, 2, 5 }, logical);
    try testing.expectEqualStrings(first.uplink.phy_payload, logical.phy_payload);
    for (logical.receptions.slice()) |r| {
        if (gateway(r) == 3) try testing.expectEqual(@as(i64, 868_300_000), r.uplink.frequency_hz);
    }
}

test "dedup resolution bounds" {
    const t = try start(null, reception(.{}, 0, 0));
    var full = t;
    for (0..15) |i| full = try full.add(reception(.{}, @intCast(i + 1), 1));
    var sixteen: [16]i64 = undefined;
    for (&sixteen, 0..) |*g, i| g.* = @intCast(i);
    try checkOrder(&sixteen, full.finalize());
    try testing.expectError(error.ObservationLimit, full.add(reception(.{ .snr = 7.0 }, 16, 1)));
    const improved = try full.add(reception(.{ .snr = 7.0 }, 15, 1));
    var reordered: [16]i64 = undefined;
    reordered[0] = 15;
    for (1..16) |i| reordered[i] = @intCast(i - 1);
    try checkOrder(&reordered, improved.finalize());
    try testing.expectError(error.PayloadMismatch, t.add(reception(.{ .bytes = "\x40\x01" }, 0, 1)));
}

test "dedup resolution window" {
    var t = try start(null, reception(.{}, 0, 17));
    const deadline: i64 = 200_000_017;
    try testing.expect(!t.due(200_000_016));
    try testing.expect(t.due(deadline));
    try testing.expect(t.due(200_000_018));
    t = try t.add(reception(.{}, 1, 200_000_016));
    try testing.expect(t.due(deadline));
    try testing.expectError(error.WindowClosed, t.add(reception(.{}, 2, deadline)));
    const custom = try start(2, reception(.{}, 0, min_int));
    try testing.expect(!custom.due(min_int + 1));
    try testing.expect(custom.due(min_int + 2));
    try testing.expect(custom.due(max_int));
    const near_max = try start(2, reception(.{}, 0, max_int - 1));
    try testing.expect(!near_max.due(max_int));
    for ([_]i64{ 0, -1 }) |window_ns| {
        try testing.expectError(error.InvalidArgument, start(window_ns, reception(.{}, 0, 0)));
    }
}

fn candidate(tenant_id: TenantId, id: i64) !Resolution.Candidate {
    return .{
        .tenant_id = tenant_id,
        .activation_id = try ActivationId.ofInt64(id),
        .dev_eui = domain.Eui64.ofInt64(id),
        .dev_addr = domain.DevAddr.ofInt32(0x01020304),
    };
}

fn checkDecision(label: []const u8, gateway_evidence: Resolution.GatewayEvidence, candidates: []const Resolution.Checked, expected: Resolution.Decision) !void {
    const actual = Resolution.decide(gateway_evidence, candidates);
    const same = switch (expected) {
        .selected => |e| actual == .selected and e.tenant_id.eql(actual.selected.tenant_id) and e.activation_id.eql(actual.selected.activation_id),
        else => std.meta.activeTag(expected) == std.meta.activeTag(actual),
    };
    if (!same) {
        std.debug.print("{s}: expected {t}, got {t}\n", .{ label, expected, actual });
        return error.TestUnexpectedResult;
    }
}

test "dedup resolution resolution" {
    const owner = try TenantId.ofString("owner");
    const other = try TenantId.ofString("other");
    const a = try candidate(owner, 1);
    const b = try candidate(other, 2);
    try testing.expect(a.dev_addr.eql(b.dev_addr));
    const owned: Resolution.GatewayEvidence = .{ .owner = owner, .authorized_tenants = &.{} };
    const shared: Resolution.GatewayEvidence = .{ .owner = owner, .authorized_tenants = &.{other} };
    try checkDecision("empty", owned, &.{}, .authentication_failed);
    try checkDecision("failed MIC", owned, &.{.{ .candidate = a, .mic = .failed }}, .authentication_failed);
    try checkDecision("unauthorized only", owned, &.{.{ .candidate = b, .mic = .verified }}, .tenant_mismatch);
    try checkDecision("tenant evidence alone cannot select", owned, &.{ .{ .candidate = a, .mic = .failed }, .{ .candidate = b, .mic = .verified } }, .authentication_failed);
    try checkDecision("unauthorized MIC match excluded", owned, &.{ .{ .candidate = b, .mic = .verified }, .{ .candidate = a, .mic = .verified } }, .{ .selected = a });
    try checkDecision("authorized tenant with equal DevAddr", shared, &.{ .{ .candidate = a, .mic = .failed }, .{ .candidate = b, .mic = .verified } }, .{ .selected = b });
    try checkDecision("ambiguous across compatible tenants", shared, &.{ .{ .candidate = a, .mic = .verified }, .{ .candidate = b, .mic = .verified } }, .ambiguous_session);
    var eight: [8]Resolution.Checked = undefined;
    eight[0] = .{ .candidate = a, .mic = .verified };
    for (1..8) |i| eight[i] = .{ .candidate = try candidate(other, @intCast(i + 2)), .mic = .failed };
    try checkDecision("eight candidates", owned, &eight, .{ .selected = a });
    var nine: [9]Resolution.Checked = undefined;
    nine[0] = .{ .candidate = a, .mic = .verified };
    nine[1] = .{ .candidate = b, .mic = .failed };
    @memcpy(nine[2..], eight[1..]);
    try checkDecision("nine candidates before tenant and MIC checks", owned, &nine, .candidate_limit);
}
