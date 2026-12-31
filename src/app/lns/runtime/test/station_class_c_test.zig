//! A Class C downlink from the queue to a connected Basic Station.

const std = @import("std");
const testing = std.testing;
const Domain = @import("../../domain.zig");
const Store = @import("../../store.zig");
const Support = @import("../../store/test/support.zig");
const Schema = @import("../../store/test/schema_support.zig");
const StationHarness = @import("../../station_server/test/station_tls_fixture.zig");
const Passes = @import("../downlink_passes.zig").Passes;
const ClassB = @import("../class_b.zig");
const ClassC = @import("../class_c.zig");
const TxSchedule = @import("../tx_schedule.zig");
const Bs = @import("lorawan").basic_station;

const gpa = std.heap.page_allocator;
const key: @import("../downlink_passes.zig").Key = .{ .tenant = Schema.alpha, .dev_eui = Schema.dev_eui };

fn noGps(_: *anyopaque) ?ClassB.Anchor {
    return null;
}

fn drained(passes: *Passes) bool {
    return passes.drained();
}

test "a Class C downlink waits for its Basic Station and goes out through it" {
    var rates: [16]Bs.DataRate = StationHarness.unavailable_rates;
    rates[0] = .{ .lora = .{ .spreading_factor = 12, .bandwidth_khz = 125, .downlink_only = false } };
    const router_config = try StationHarness.routerConfigFixture(testing.allocator);
    defer router_config.deinit(testing.allocator);
    var station: StationHarness.Fixture = undefined;
    try station.init(testing.allocator, .{ .setup = .{ .config = router_config, .data_rates = &rates } });
    defer station.deinit();
    const loop = &station.loop;

    var tmp: Support.TempPath = .{};
    try tmp.init();
    defer tmp.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        var db = try Support.openDb(tmp.path);
        defer db.close();
        try db.exec(Schema.fixture);
        try Schema.insertSessionKeys(&db);
        try db.exec(
            \\UPDATE device_profiles SET device_class = 'C';
            \\INSERT INTO gateways (gateway_eui,tenant_id,name) VALUES ('0000000000000001','alpha','Station');
            \\INSERT INTO uplink_frames (id,tenant_id,dev_eui,activation_id,correlation_id,dev_addr,fcnt_up,confirmed,phy_payload,received_at)
            \\  VALUES (1,'alpha','00112233445566bb',1,1,42,1,0,x'00','2026-01-01T00:00:00Z');
            \\INSERT INTO uplink_receptions (tenant_id,uplink_id,gateway_eui,frequency_hz,data_rate,received_at)
            \\  VALUES ('alpha',1,'0000000000000001',868100000,'SF7BW125','2026-01-01T00:00:00Z');
        );
        _ = try Support.ok("queue a downlink", Store.DownlinkTx.enqueue(&db, arena, Schema.alpha, 10, .{
            .correlation_id = Support.parse(Domain.CorrelationId.ofInt64(7)),
            .dev_eui = Schema.dev_eui,
            .fport = 5,
            .payload = "open",
            .priority = .normal,
            .expires_at_ms = null,
        }));
    }
    const store = try Store.Service.Service.start(gpa, loop.loop, .{ .path = tmp.path, .deadline_capacity = 8, .normal_capacity = 8, .read_capacity = 8, .reader_count = 1 });
    defer store.destroy();
    var schedule: TxSchedule.Schedule = .init(gpa, loop.mock.clock());
    defer schedule.deinit();
    var passes: Passes = .{
        .link = .{ .gpa = testing.allocator, .store = store, .clock = loop.mock.clock(), .wall_now = StationHarness.wallNow, .schedule = &schedule, .bridge = null, .station = &station.service },
        .class_b = try ClassB.config(3_000_000, 1_000_000, 100_000, 2),
        .class_c = try ClassC.config(ClassC.default_immediate_slack_us, ClassC.default_rx1_hold_us, 100_000),
        .gps = .{ .context = &station, .call = noGps },
    };
    defer passes.deinit();
    defer passes.stop();

    // Not connected: the downlink stays in the queue.
    passes.wake(key);
    loop.setMs(1);
    try StationHarness.waitUntil(loop, &passes, drained);
    {
        var db = try Support.openDb(tmp.path);
        defer db.close();
        try testing.expectEqualStrings("'queued';", try Support.cells(arena, &db, "SELECT status FROM downlink_queue", &.{}));
    }

    const client = try station.connect(StationHarness.data_path, "test-router");
    defer client.close();
    try StationHarness.enableConfig(client, router_config.json);
    passes.gatewayReady(.{ .bits = StationHarness.router });
    const message = try client.recvText();
    try testing.expect(std.mem.indexOf(u8, message, "\"msgtype\":\"dnmsg\"") != null);
    try testing.expect(std.mem.indexOf(u8, message, "\"dC\":2") != null);
    try testing.expect(std.mem.indexOf(u8, message, "\"RX2Freq\":869525000") != null);
    try StationHarness.waitUntil(loop, &passes, drained);
    var db = try Support.openDb(tmp.path);
    defer db.close();
    try testing.expectEqualStrings("'submitted','0000000000000001';", try Support.cells(arena, &db, "SELECT status,gateway_eui FROM downlink_attempts", &.{}));
}
