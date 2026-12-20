//! Station outcome completion against the real per-gateway schedule actor.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const core = @import("../../../lib/async/async_core.zig");
const Actors = @import("../../../lib/loop_actor.zig");
const Harness = @import("../../../lib/loop_actor/test/harness.zig");
const Domain = @import("../domain.zig");
const TxSchedule = @import("tx_schedule.zig");
const StationTxOutcome = @import("station_tx_outcome.zig");
const Store = @import("../store.zig");
const StoreService = @import("../store/service.zig");
const Support = @import("../store/test/support.zig");
const Schema = @import("../store/test/schema_test.zig");
const Db = @import("../../../lib/db/lns_storage.zig").Db;
const Uv = @import("../../../lib/uv.zig");
const StationHarness = @import("../station_server/test/station_tls_fixture.zig");
const StationServer = @import("../station_server.zig");
const Bs = @import("../../../lib/lorawan/basic_station.zig");

const gpa = testing.allocator;
const async_gpa = std.heap.page_allocator;

fn now(context: *anyopaque) i64 {
    const loop: *Harness.Loop = @ptrCast(@alignCast(context));
    return @intCast(loop.mock.now_ns / std.time.ns_per_us);
}

fn rebuild(_: *anyopaque, _: Allocator, _: Domain.Eui64, _: Domain.TenantId) anyerror![]const TxSchedule.Interval {
    return &.{};
}

fn nowUv(context: *anyopaque) i64 {
    const loop: *StationHarness.Loop = @ptrCast(@alignCast(context));
    return @intCast(loop.mock.now_ns / std.time.ns_per_us);
}

fn sendClassB(sender: StationServer.Service.Sender, diid: i64) !void {
    const message = switch (try Bs.dnmsg(gpa, 1, diid, 0, .{ .class_b = .{
        .window = .{ .dr = 3, .freq = 869_525_000 },
        .gpstime = 1_384_035_213_125_000,
        .rctx = null,
    } }, "gps")) {
        .ok => |value| value,
        .err => return error.InvalidStationDownlink,
    };
    defer message.deinit(gpa);
    try sender.send(.{}, .{ .downlink = .{ .diid = diid, .message = message } });
}

fn confirmation(buffer: []u8, diid: i64) []const u8 {
    return std.fmt.bufPrint(buffer, "{{\"msgtype\":\"dntxed\",\"diid\":{d},\"DevEui\":\"00-00-00-00-00-00-00-01\",\"rctx\":0,\"xtime\":1,\"txtime\":1,\"gpstime\":0}}", .{diid}) catch unreachable;
}

const Reservation = struct {
    schedule: *TxSchedule.Schedule,

    fn release(context: *anyopaque, gateway: Domain.Eui64, tenant: Domain.TenantId, downlink_id: i64) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.schedule.release(gateway, .{ .tenant = tenant, .attempt = downlink_id });
    }
};

fn releaseSchedule(context: *anyopaque, gateway: Domain.Eui64, tenant: Domain.TenantId, downlink_id: i64) void {
    const schedule: *TxSchedule.Schedule = @ptrCast(@alignCast(context));
    schedule.release(gateway, .{ .tenant = tenant, .attempt = downlink_id });
}

const ReserveProbe = struct {
    called: bool = false,
    decision: ?TxSchedule.Decision = null,

    fn complete(context: *anyopaque, decision: TxSchedule.Decision) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.called = true;
        self.decision = decision;
    }
};

fn reserve(loop: *Harness.Loop, schedule: *TxSchedule.Schedule, gateway: Domain.Eui64, interval: TxSchedule.Interval) !TxSchedule.Decision {
    var probe: ReserveProbe = .{};
    schedule.reserve(gateway, interval, .{ .context = &probe, .call = ReserveProbe.complete });
    loop.settle();
    if (!probe.called) return error.ReservationCallbackMissing;
    return probe.decision orelse error.ReservationDecisionMissing;
}

const OutcomeOp = StoreService.Op(*AsyncOutcome, ?Store.DownlinkTx.GatewayAttempt, Store.Error);
const AsyncOutcome = struct {
    arena: std.heap.ArenaAllocator,
    gateway: Domain.Eui64,
    attempt_id: i64,
    outcome: Domain.Attempt.Outcome,
    schedule: *TxSchedule.Schedule,
    result: ?OutcomeOp.Outcome = null,
    completed: std.atomic.Value(bool) = .init(false),

    fn run(self: *@This(), db: *Db) anyerror!@import("../../../lib/result.zig").Result(?Store.DownlinkTx.GatewayAttempt, Store.Error) {
        return Store.DownlinkTx.recordOutcomeFromGateway(db, self.arena.allocator(), self.gateway, self.attempt_id, 10, 60, self.outcome);
    }

    fn done(self: *@This(), result: OutcomeOp.Outcome) void {
        self.result = result;
        if (result) |stored| switch (stored) {
            .ok => |attempt| StationTxOutcome.complete(self.outcome, attempt, self.gateway, .{ .context = self.schedule, .call = releaseSchedule }),
            .err => {},
        } else |_| {}
        self.completed.store(true, .release);
    }
};

fn waitOutcome(loop: *StationHarness.Loop, probe: *AsyncOutcome) !void {
    try StationHarness.waitUntil(loop, probe, struct {
        fn finished(value: *AsyncOutcome) bool {
            return value.completed.load(.acquire);
        }
    }.finished);
}

fn reserveAsync(loop: *StationHarness.Loop, schedule: *TxSchedule.Schedule, gateway: Domain.Eui64, tenant: Domain.TenantId, at: i64, id: i64) !TxSchedule.Decision {
    var probe: ReserveProbe = .{};
    schedule.reserve(gateway, .{ .start = at, .stop = at + 1_000, .tag = .{ .tenant = tenant, .attempt = id } }, .{ .context = &probe, .call = ReserveProbe.complete });
    try StationHarness.waitUntil(loop, &probe, struct {
        fn finished(value: *ReserveProbe) bool {
            return value.called;
        }
    }.finished);
    return probe.decision orelse error.ReservationDecisionMissing;
}

fn asyncOutcome(loop: *StationHarness.Loop, service: *StoreService.Service, schedule: *TxSchedule.Schedule, gateway: Domain.Eui64, attempt_id: i64, outcome: Domain.Attempt.Outcome) !?Store.DownlinkTx.GatewayAttempt {
    var probe: AsyncOutcome = .{ .arena = std.heap.ArenaAllocator.init(async_gpa), .gateway = gateway, .attempt_id = attempt_id, .outcome = outcome, .schedule = schedule };
    defer probe.arena.deinit();
    var op: OutcomeOp = .{ .context = &probe, .operation = AsyncOutcome.run, .done = AsyncOutcome.done };
    try testing.expect(op.write(service, .deadline) == null);
    try waitOutcome(loop, &probe);
    const operation = probe.result orelse return error.OutcomeOperationMissing;
    const stored = try operation;
    return switch (stored) {
        .ok => |value| value,
        .err => error.StoreOutcomeFailed,
    };
}

const AttemptFixture = struct { queue_id: i64, attempt_id: i64 };

fn createGpsAttempt(db: *Db, arena: Allocator, correlation: i64, counter: i64) !AttemptFixture {
    const correlation_id = Support.parse(Domain.CorrelationId.ofInt64(correlation));
    const queue_id = try Support.ok("enqueue integration GPS downlink", Store.DownlinkTx.enqueue(db, arena, Schema.alpha, 10, .{
        .correlation_id = correlation_id,
        .dev_eui = Schema.dev_eui,
        .fport = 5,
        .payload = "gps",
        .priority = .high,
        .expires_at_ms = null,
    }));
    const session = try Schema.load(arena, db);
    const committed = try Support.ok("commit integration GPS downlink", Store.DownlinkTx.commitGps(db, arena, Schema.alpha, queue_id, .{ .id = Schema.activation, .expected_version = session.version }, counter, "gps", Domain.ClassB.GpsTime.ofUs(128_001_500 + counter * 1_000_000).?, .{
        .gateway = Schema.gateway,
        .frequency_hz = 869_525_000,
        .data_rate = .{ .lora = .{ .spreading_factor = 9, .bandwidth_hz = 125_000 } },
        .coding_rate = "4/5",
        .power_dbm = 14,
        .handoff_deadline_ms = 100,
        .outcome_deadline_ms = 200,
    }, 10, 20));
    try Support.ok("record integration handoff", Store.DownlinkTx.recordHandoff(db, arena, Schema.alpha, committed.attempt_id, 10, 50));
    return .{ .queue_id = queue_id, .attempt_id = committed.attempt_id };
}

const Shutdown = struct {
    waiter: core.Promise(Actors.ActorSystem.Report).Waiter = .{ .task = .{ .run = done } },
    report: ?Actors.ActorSystem.Report = null,

    fn begin(self: *@This(), system: *Actors.ActorSystem.System) !void {
        self.report = try system.shutdown(null, &self.waiter);
    }

    fn done(task: *core.Task) void {
        const waiter: *core.Promise(Actors.ActorSystem.Report).Waiter = @fieldParentPtr("task", task);
        const self: *@This() = @fieldParentPtr("waiter", waiter);
        self.report = waiter.value;
    }
};

test "Station outcomes release or retain real TxSchedule reservations" {
    var loop: Harness.Loop = undefined;
    loop.init();
    var system = try Actors.ActorSystem.System.create(gpa, &loop.queue, &loop.scope, loop.clock(), .{ .name = "station-outcome-test", .max_children = 4 });
    var schedule_storage: ?TxSchedule.Schedule = null;
    defer {
        var shutdown: Shutdown = .{};
        shutdown.begin(system) catch @panic("actor system shutdown failed");
        loop.settle();
        if (shutdown.report == null) @panic("actor system shutdown did not complete");
        system.destroy();
        if (schedule_storage) |*schedule| schedule.deinit();
    }
    schedule_storage = try TxSchedule.Schedule.create(gpa, system, loop.clock(), 4, .{ .context = &loop, .call = now }, .{ .context = &loop, .call = rebuild });
    const schedule = &schedule_storage.?;
    const gateway: Domain.Eui64 = .{ .bits = 1 };
    const tenant = try Domain.TenantId.ofString("alpha");
    var reservation: Reservation = .{ .schedule = schedule };

    const confirmed_interval: TxSchedule.Interval = .{ .start = 1_000_000, .stop = 1_001_000, .tag = .{ .tenant = tenant, .attempt = 73 } };
    try testing.expectEqual(TxSchedule.Decision.reserved, try reserve(&loop, schedule, gateway, confirmed_interval));
    StationTxOutcome.complete(.accepted, .{ .tenant = tenant, .downlink_id = 73 }, gateway, .{ .context = &reservation, .call = Reservation.release });
    loop.settle();
    try testing.expectEqual(TxSchedule.Decision.busy, try reserve(&loop, schedule, gateway, .{ .start = confirmed_interval.start, .stop = confirmed_interval.stop, .tag = .{ .tenant = tenant, .attempt = 74 } }));

    const failed_interval: TxSchedule.Interval = .{ .start = 2_000_000, .stop = 2_001_000, .tag = .{ .tenant = tenant, .attempt = 75 } };
    try testing.expectEqual(TxSchedule.Decision.reserved, try reserve(&loop, schedule, gateway, failed_interval));
    StationTxOutcome.complete(.{ .rejected = .{ .unknown = "STATION_FAILED" } }, .{ .tenant = tenant, .downlink_id = 75 }, gateway, .{ .context = &reservation, .call = Reservation.release });
    loop.settle();
    try testing.expectEqual(TxSchedule.Decision.reserved, try reserve(&loop, schedule, gateway, .{ .start = failed_interval.start, .stop = failed_interval.stop, .tag = .{ .tenant = tenant, .attempt = 76 } }));
}

test "async Store Station outcome updates persistence and real TxSchedule actor" {
    var station: StationHarness.Fixture = undefined;
    try station.init(gpa, .{});
    defer station.deinit();
    const loop = &station.loop;
    var tmp: Support.TempPath = .{};
    try tmp.init("station-outcome-runtime");
    defer tmp.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var confirmed: AttemptFixture = undefined;
    {
        var db = try Support.openDb(tmp.path);
        defer db.close();
        try db.exec(Schema.fixture);
        try Schema.insertSessionKeys(&db);
        try db.exec("UPDATE gateways SET class_b_downlink = 1 WHERE tenant_id = 'alpha'");
        confirmed = try createGpsAttempt(&db, arena, 91, 1);
    }

    const store_service = try StoreService.Service.start(async_gpa, .{ .handle = &loop.loop }, .{
        .path = tmp.path,
        .deadline_capacity = 8,
        .normal_capacity = 8,
        .read_capacity = 8,
        .reader_count = 1,
    });
    defer store_service.destroy();

    var scope = Actors.Scope.init(&loop.runtime.queue);
    var system = try Actors.ActorSystem.System.create(async_gpa, &loop.runtime.queue, &scope, loop.mock.clock(), .{ .name = "station-outcome-runtime", .max_children = 4 });
    var schedule: ?*TxSchedule.Schedule = null;
    defer {
        var shutdown: Shutdown = .{};
        shutdown.begin(system) catch @panic("actor system shutdown failed");
        StationHarness.waitUntil(loop, &shutdown, struct {
            fn finished(value: *Shutdown) bool {
                return value.report != null;
            }
        }.finished) catch @panic("actor system shutdown did not complete");
        system.destroy();
        if (schedule) |value| {
            value.deinit();
            async_gpa.destroy(value);
        }
    }
    schedule = try async_gpa.create(TxSchedule.Schedule);
    schedule.?.* = try TxSchedule.Schedule.create(async_gpa, system, loop.mock.clock(), 4, .{ .context = loop, .call = nowUv }, .{ .context = loop, .call = rebuild });
    const tx_schedule = schedule.?;
    const gateway = Schema.gateway;
    try testing.expectEqual(TxSchedule.Decision.reserved, try reserveAsync(loop, tx_schedule, gateway, Schema.alpha, 1_000_000, confirmed.queue_id));

    const client = try station.connect(StationHarness.data_path, "test-router");
    defer client.close();
    try StationHarness.enableConfig(client, station.router_config.json);
    const sender = station.service.sender(1).?;
    try sendClassB(sender, confirmed.attempt_id);
    _ = try client.recvText();
    var confirm_buffer: [256]u8 = undefined;
    try client.sendText(confirmation(&confirm_buffer, confirmed.attempt_id));
    const confirmed_event = try station.recorder.nextOutcome(loop);
    try testing.expectEqual(@as(i64, confirmed.attempt_id), confirmed_event.diid);
    try testing.expect(confirmed_event.outcome == .confirmed);
    const confirmed_result = try asyncOutcome(loop, store_service, tx_schedule, gateway, confirmed.attempt_id, StationTxOutcome.fromStation(confirmed_event.outcome));
    try testing.expect(confirmed_result != null and confirmed_result.?.tenant.eql(Schema.alpha) and confirmed_result.?.downlink_id == confirmed.queue_id);
    try testing.expectEqual(TxSchedule.Decision.busy, try reserveAsync(loop, tx_schedule, gateway, Schema.alpha, 1_000_000, confirmed.queue_id + 100));

    var failed: AttemptFixture = undefined;
    {
        var db = try Support.openDb(tmp.path);
        defer db.close();
        failed = try createGpsAttempt(&db, arena, 92, 2);
    }
    try testing.expectEqual(TxSchedule.Decision.reserved, try reserveAsync(loop, tx_schedule, gateway, Schema.alpha, 2_000_000, failed.queue_id));
    try sendClassB(sender, failed.attempt_id);
    _ = try client.recvText();
    try client.closeNormally();
    const failed_event = try station.recorder.nextOutcome(loop);
    try testing.expectEqual(@as(i64, failed.attempt_id), failed_event.diid);
    try testing.expect(failed_event.outcome == .failed);
    const failed_result = try asyncOutcome(loop, store_service, tx_schedule, gateway, failed.attempt_id, StationTxOutcome.fromStation(failed_event.outcome));
    try testing.expect(failed_result != null and failed_result.?.tenant.eql(Schema.alpha) and failed_result.?.downlink_id == failed.queue_id);
    try testing.expectEqual(TxSchedule.Decision.reserved, try reserveAsync(loop, tx_schedule, gateway, Schema.alpha, 2_000_000, failed.queue_id + 100));

    var verify = try Support.openDb(tmp.path);
    defer verify.close();
    try testing.expectEqualStrings("'accepted';", try Support.cells(arena, &verify, "SELECT status FROM downlink_attempts WHERE id = ?", &.{Db.int(confirmed.attempt_id)}));
    try testing.expectEqualStrings("'rejected';", try Support.cells(arena, &verify, "SELECT status FROM downlink_attempts WHERE id = ?", &.{Db.int(failed.attempt_id)}));
}
