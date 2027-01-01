//! Port of `test/lns_store/schema_test.ml`, downlink sections:
//! `check_downlinks`, `check_immediate_downlinks` and
//! `check_printable_downlinks`.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Db = @import("../../../../lib/db/lns_storage.zig").Db;
const store = @import("../../store.zig");
const domain = @import("../../domain.zig");
const StationTxOutcome = @import("../../runtime/station_tx_outcome.zig");
const support = @import("support.zig");
const s = @import("schema_support.zig");
const check = support.check;
const ok = support.ok;
const isErr = support.isErr;
const DownlinkTx = store.DownlinkTx;
const UplinkTx = store.UplinkTx;

const ReservationProbe = struct {
    reservations: *domain.TxReservation,
    calls: usize = 0,

    fn release(context: *anyopaque, _: domain.Eui64, tenant: domain.TenantId, downlink_id: i64) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.reservations.release(.{ .tenant = tenant, .attempt = downlink_id });
    }
};

const now_ms: i64 = 10;

const Fixture = struct {
    tmp: support.TempPath = .{},
    arena_state: std.heap.ArenaAllocator = .init(testing.allocator),

    fn init(self: *Fixture) !void {
        try self.tmp.init();
    }

    fn arena(self: *Fixture) Allocator {
        return self.arena_state.allocator();
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.tmp.deinit();
    }
};

fn status(arena: Allocator, db: *Db, table: []const u8, id: i64) ![]const u8 {
    const sql = try std.mem.concat(arena, u8, &.{ "SELECT status FROM ", table, " WHERE tenant_id = 'alpha' AND id = ?" });
    return support.cells(arena, db, sql, &.{Db.int(id)});
}

fn expectStatus(arena: Allocator, db: *Db, label: []const u8, table: []const u8, id: i64, expected: []const u8) !void {
    const actual = try status(arena, db, table, id);
    const want = try std.fmt.allocPrint(arena, "'{s}';", .{expected});
    if (!std.mem.eql(u8, actual, want)) {
        std.debug.print("{s}: got {s}, expected {s}\n", .{ label, actual, want });
        return error.CheckFailed;
    }
}

fn request(correlation: i64, priority: DownlinkTx.Priority, expires_at_ms: ?i64, payload: []const u8) DownlinkTx.Request {
    return .{
        .correlation_id = support.parse(domain.CorrelationId.ofInt64(correlation)),
        .dev_eui = s.dev_eui,
        .fport = 5,
        .payload = payload,
        .priority = priority,
        .expires_at_ms = expires_at_ms,
    };
}

const Radio = struct {
    arena: Allocator,
    db: *Db,
    plan: DownlinkTx.Plan,

    fn claim(self: Radio) !DownlinkTx.Claimed {
        const claimed = try ok("claim query", DownlinkTx.claimNext(self.db, self.arena, null, null, s.alpha, s.activation, now_ms));
        return claimed orelse error.ExpectedAClaim;
    }

    fn submit(self: Radio, attempt_id: i64) !void {
        try ok("handoff", DownlinkTx.recordHandoff(self.db, self.arena, s.alpha, attempt_id, now_ms, 50));
    }

    fn outcome(self: Radio, attempt_id: i64, now_mono_ms: i64, result: domain.Attempt.Outcome) !bool {
        return ok("outcome", DownlinkTx.recordOutcome(self.db, self.arena, s.alpha, attempt_id, now_ms, now_mono_ms, result));
    }

    fn commitWith(self: Radio, plan: DownlinkTx.Plan, version: i64, claimed: DownlinkTx.Claimed, counter: i64) store.Error!DownlinkTx.Committed {
        return DownlinkTx.commitAttempt(self.db, self.arena, s.alpha, claimed.id, .{ .id = s.activation, .expected_version = s.revision(version) }, counter, "downlink radio bytes", plan, now_ms, 20);
    }

    fn commit(self: Radio, version: i64, claimed: DownlinkTx.Claimed, counter: i64) store.Error!DownlinkTx.Committed {
        return self.commitWith(self.plan, version, claimed, counter);
    }

    fn expire(self: Radio, at_ms: i64, mono_ms: i64) !i64 {
        return ok("expire", DownlinkTx.expireDue(self.db, self.arena, s.alpha, at_ms, mono_ms));
    }
};

const downlink_events =
    \\SELECT correlation_id, json_extract(payload_json,'$.status'),
    \\                   json_extract(payload_json,'$.frame_counter'),
    \\                   json_extract(payload_json,'$.tx_ack_code')
    \\            FROM application_events
    \\            WHERE tenant_id = 'alpha' AND event_type = 'application.downlink'
    \\            ORDER BY sequence
;

fn expectCells(arena: Allocator, db: *Db, label: []const u8, sql: []const u8, expected: []const u8) !void {
    const actual = try support.cells(arena, db, sql, &.{});
    if (!std.mem.eql(u8, actual, expected)) {
        std.debug.print("{s}:\n  got      {s}\n  expected {s}\n", .{ label, actual, expected });
        return error.CheckFailed;
    }
}

test "lns_store schema: RX1, GPS and expiry downlinks" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    const radio = try domain.Rx1Plan.plan(.data, s.rx);
    const plan: DownlinkTx.Plan = .{
        .gateway = s.gateway,
        .radio = radio,
        .coding_rate = "4/5",
        .power_dbm = 14,
        .handoff_deadline_ms = 100,
        .outcome_deadline_ms = 200,
    };
    const xtime: i64 = std.math.maxInt(i64);
    const rctx: i64 = std.math.minInt(i64);
    var station_rx = s.rx;
    station_rx.counter = .{ .xtime = .{ .xtime = xtime, .rctx = rctx } };
    var station_plan = plan;
    station_plan.radio = try domain.Rx1Plan.plan(.data, station_rx);

    var attempt_id: i64 = undefined;
    var newer_high: i64 = undefined;
    var first: i64 = undefined;
    var expires: i64 = undefined;
    {
        var db = try support.openDb(f.tmp.path);
        defer db.close();
        const r: Radio = .{ .arena = arena, .db = &db, .plan = plan };
        try db.exec(s.fixture);
        try s.insertSessionKeys(&db);
        const normal = request(21, .normal, null, "test");
        first = try ok("enqueue", DownlinkTx.enqueue(&db, arena, s.alpha, now_ms, normal));
        try check("tenant FK", isErr(DownlinkTx.enqueue(&db, arena, s.beta, now_ms, normal), error.NotFound));
        var changed = normal;
        changed.payload = "changed";
        try check("idempotent enqueue", try ok("enqueue", DownlinkTx.enqueue(&db, arena, s.alpha, now_ms, changed)) == first);
        const older_high = try ok("enqueue", DownlinkTx.enqueue(&db, arena, s.alpha, now_ms, request(22, .high, null, "test")));
        newer_high = try ok("enqueue", DownlinkTx.enqueue(&db, arena, s.alpha, now_ms, request(23, .high, null, "test")));
        expires = try ok("enqueue", DownlinkTx.enqueue(&db, arena, s.alpha, now_ms, request(24, .normal, 30, "test")));
        _ = try ok("confirmed uplink", UplinkTx.accept(&db, arena, null, s.alpha, .{ .id = s.activation, .expected_version = s.revision(1) }, try s.frame(arena, 0, 101), &.{s.rx}));
        const piggyback = try r.claim();
        try check("piggyback applied to oldest high-priority intent", piggyback.id == older_high and piggyback.ack_required and piggyback.fport == 5);
        try db.exec("CREATE TRIGGER abort_attempt BEFORE INSERT ON downlink_attempts BEGIN " ++
            "SELECT RAISE(ABORT, 'test injected crash'); END");
        try check("injected failure", isErr(r.commit(2, piggyback, 1), error.Unavailable));
        const after_abort = try s.load(arena, &db);
        try check("counter and revision rolled back", after_abort.a_fcnt_down == 0 and after_abort.version.eql(s.revision(2)));
        try expectStatus(arena, &db, "schedule rolled back", "downlink_queue", piggyback.id, "claimed");
        try check("no planned attempts survived rollback", (try support.snapshot(arena, &db, "downlink_attempts")).len == 0);
        try db.exec("DROP TRIGGER abort_attempt");
        try check("stale activation CAS", isErr(r.commit(1, piggyback, 1), error.StaleActivation));
        const committed = try ok("committed attempt", r.commitWith(station_plan, 2, piggyback, 1));
        try expectStatus(arena, &db, "planned attempt", "downlink_attempts", committed.attempt_id, "planned");
        try expectStatus(arena, &db, "scheduled queue row", "downlink_queue", piggyback.id, "scheduled");
        try expectCells(arena, &db, "exact bytes persisted", "SELECT phy_payload FROM downlink_attempts", "x'646f776e6c696e6b20726164696f206279746573';");
        attempt_id = committed.attempt_id;
    }
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    const r: Radio = .{ .arena = arena, .db = &db, .plan = plan };
    const restarted = try s.load(arena, &db);
    try check("committed counter survived restart", restarted.a_fcnt_down == 1);
    const timing = try DownlinkTx.loadAttemptTiming(&db, arena, s.alpha, attempt_id);
    try check("Station timing reloaded after restart", timing == .xtime and
        timing.xtime.xtime == xtime and timing.xtime.rctx == rctx and timing.xtime.rx_delay_s == 1);
    try check("Station timing is tenant scoped", isErr(DownlinkTx.loadAttemptTiming(&db, arena, s.beta, attempt_id), error.NotFound));
    try check("outcome before handoff ignored", !try r.outcome(attempt_id, 40, .accepted));
    try r.submit(attempt_id);
    try expectStatus(arena, &db, "submitted attempt", "downlink_attempts", attempt_id, "submitted");
    const wrong_tenant = try DownlinkTx.recordOutcome(&db, arena, s.beta, attempt_id, now_ms, 50, .accepted);
    try check("wrong tenant cannot apply outcome", !wrong_tenant);
    try db.exec("CREATE TRIGGER abort_downlink_event BEFORE INSERT ON " ++
        "application_events WHEN new.event_type = 'application.downlink' BEGIN " ++
        "SELECT RAISE(ABORT, 'test event insert failure'); END");
    try check("event failure rolls back outcome", isErr(DownlinkTx.recordOutcome(&db, arena, s.alpha, attempt_id, now_ms, 50, .accepted), error.Unavailable));
    try expectStatus(arena, &db, "event failure rolls back outcome", "downlink_attempts", attempt_id, "submitted");
    try db.exec("DROP TRIGGER abort_downlink_event");
    try check("accepted outcome", try r.outcome(attempt_id, 50, .accepted));
    try check("duplicate ignored", !try r.outcome(attempt_id, 51, .{ .rejected = .too_late }));
    try expectStatus(arena, &db, "stored acceptance", "downlink_attempts", attempt_id, "accepted");

    const high = try r.claim();
    try check("priority ordering", high.id == newer_high and !high.ack_required);
    try check("counter cannot be reused", isErr(r.commit(3, high, 1), error.StaleActivation));
    const high_attempt = (try ok("second commit", r.commit(3, high, 2))).attempt_id;
    try r.submit(high_attempt);
    try check("rejection applied", try r.outcome(high_attempt, 50, .{ .rejected = .collision_packet }));
    try expectStatus(arena, &db, "stored rejection", "downlink_attempts", high_attempt, "rejected");
    const low = try r.claim();
    try check("oldest normal first", low.id == first);
    const low_attempt = (try ok("third commit", r.commit(4, low, 3))).attempt_id;
    try r.submit(low_attempt);
    try check("late ACK ignored", !try r.outcome(low_attempt, 200, .accepted));
    try check("timeout and expiration", try r.expire(30, 200) == 2);
    try expectStatus(arena, &db, "expired queue row", "downlink_queue", expires, "expired");
    try expectStatus(arena, &db, "timed out attempt", "downlink_attempts", low_attempt, "timeout");
    try check("late timeout duplicate", !try r.outcome(low_attempt, 201, .timeout));

    _ = try ok("ACK-only uplink", UplinkTx.accept(&db, arena, null, s.alpha, .{ .id = s.activation, .expected_version = s.revision(5) }, try s.frame(arena, 1, 102), &.{s.rx}));
    const waiting = try ok("higher-priority application traffic", DownlinkTx.enqueue(&db, arena, s.alpha, now_ms, request(25, .high, null, "waiting")));
    const ack = try r.claim();
    try check("ACK-only intent", ack.ack_required and ack.fport == null and ack.payload.len == 0);
    try check("ACK takes precedence over older high-priority traffic", ack.id != waiting);
    const ack_attempt = (try ok("ACK-only commit", r.commit(6, ack, 4))).attempt_id;
    try check("late handoff refused", isErr(DownlinkTx.recordHandoff(&db, arena, s.alpha, ack_attempt, now_ms, 100), error.DeadlinePassed));
    try check("planned attempt misses its handoff", try r.expire(now_ms, 100) == 1);
    try expectStatus(arena, &db, "missed planned attempt fails its queue row", "downlink_queue", ack.id, "failed");
    try expectStatus(arena, &db, "missed planned attempt is rejected", "downlink_attempts", ack_attempt, "rejected");
    const session = try s.load(arena, &db);
    try check("an expired handoff uses up its counter", session.a_fcnt_down == 3 and session.n_fcnt_down == 4);
    try check("expiration is idempotent", try r.expire(now_ms, 100) == 0);
    const uncommitted = try r.claim();
    try check("claim application downlink", uncommitted.id == waiting);
    try ok("release claim for retry", DownlinkTx.releaseClaim(&db, arena, s.alpha, waiting));
    _ = try r.claim();
    for (0..2) |_| try ok("fail uncommitted claim", DownlinkTx.failClaim(&db, arena, s.alpha, waiting, now_ms));

    try db.exec("UPDATE gateways SET class_b_downlink = 1 WHERE tenant_id = 'alpha'");
    const Miss = struct { correlation: i64, version: i64, counter: i64, sweep: bool };
    for ([_]Miss{
        .{ .correlation = 26, .version = 7, .counter = 5, .sweep = false },
        .{ .correlation = 27, .version = 8, .counter = 6, .sweep = true },
    }) |m| {
        const queue_id = try ok("enqueue GPS downlink", DownlinkTx.enqueue(&db, arena, s.alpha, now_ms, request(m.correlation, .high, null, "gps")));
        const gps = domain.ClassB.GpsTime.ofUs(128_001_500).?;
        const attempt = try ok("commit GPS", DownlinkTx.commitGps(&db, arena, s.alpha, queue_id, .{ .id = s.activation, .expected_version = s.revision(m.version) }, m.counter, "gps", gps, .{
            .gateway = s.gateway,
            .frequency_hz = 869_525_000,
            .data_rate = radio.data_rate,
            .coding_rate = "4/5",
            .power_dbm = 14,
            .handoff_deadline_ms = 100,
            .outcome_deadline_ms = 200,
        }, now_ms, 20));
        if (m.sweep) {
            try check("GPS expiry sweep", try r.expire(now_ms, 100) == 1);
        } else {
            try check("GPS missed handoff", try ok("miss", DownlinkTx.missGps(&db, arena, s.alpha, attempt.attempt_id, now_ms)));
        }
        try check("GPS miss is idempotent", !try ok("miss", DownlinkTx.missGps(&db, arena, s.alpha, attempt.attempt_id, now_ms)));
    }
    try expectCells(arena, &db, "one event per terminal application downlink", downlink_events, "22,'acknowledged',1,'NONE';" ++
        "23,'failed',2,'COLLISION_PACKET';" ++
        "21,'failed',3,NULL;" ++
        "24,'expired',NULL,NULL;" ++
        "25,'failed',NULL,NULL;" ++
        "26,'failed',5,NULL;" ++
        "27,'failed',6,NULL;");
}

test "lns_store: Basic Station outcomes correlate and retain reservation identity" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try db.exec(s.fixture);
    try s.insertSessionKeys(&db);
    try db.exec("UPDATE gateways SET class_b_downlink = 1 WHERE tenant_id = 'alpha'");

    const gps = domain.ClassB.GpsTime.ofUs(128_001_500).?;
    const cases = [_]struct { correlation: i64, version: i64, counter: i64, outcome: domain.Attempt.Outcome, status: []const u8 }{
        .{ .correlation = 61, .version = 1, .counter = 1, .outcome = .accepted, .status = "accepted" },
        .{ .correlation = 62, .version = 2, .counter = 2, .outcome = .{ .rejected = .{ .unknown = "STATION_FAILED" } }, .status = "rejected" },
    };
    for (cases) |item| {
        const queue_id = try ok("enqueue Station outcome downlink", DownlinkTx.enqueue(&db, arena, s.alpha, now_ms, request(item.correlation, .high, null, "gps")));
        const attempt = try ok("commit Station outcome downlink", DownlinkTx.commitGps(&db, arena, s.alpha, queue_id, .{ .id = s.activation, .expected_version = s.revision(item.version) }, item.counter, "gps", gps, .{
            .gateway = s.gateway,
            .frequency_hz = 869_525_000,
            .data_rate = .{ .lora = .{ .spreading_factor = 9, .bandwidth_hz = 125_000 } },
            .coding_rate = "4/5",
            .power_dbm = 14,
            .handoff_deadline_ms = 100,
            .outcome_deadline_ms = 200,
        }, now_ms, 20));
        try ok("record Station handoff", DownlinkTx.recordHandoff(&db, arena, s.alpha, attempt.attempt_id, now_ms, 50));

        var reservations = try domain.TxReservation.empty(testing.allocator, 1);
        defer reservations.deinit(testing.allocator);
        try check("reserve Class B interval", reservations.reserve(.{
            .start = 1_000,
            .stop = 2_000,
            .tag = .{ .tenant = s.alpha, .attempt = queue_id },
        }) == null);
        var release_probe: ReservationProbe = .{ .reservations = &reservations };

        const wrong_gateway = try DownlinkTx.recordOutcomeFromGateway(&db, arena, .{ .bits = s.gateway.bits ^ 1 }, attempt.attempt_id, now_ms, 60, item.outcome);
        try check("wrong Station router cannot correlate", wrong_gateway == null);
        StationTxOutcome.complete(item.outcome, null, s.gateway, .{ .context = &release_probe, .call = ReservationProbe.release });
        try check("uncorrelated outcome preserves reservation", reservations.len == 1 and release_probe.calls == 0);
        const result = try DownlinkTx.recordOutcomeFromGateway(&db, arena, s.gateway, attempt.attempt_id, now_ms, 60, item.outcome);
        try check("Station outcome returns reservation identity", result != null and result.?.tenant.eql(s.alpha) and result.?.downlink_id == queue_id);
        StationTxOutcome.complete(item.outcome, result, s.gateway, .{ .context = &release_probe, .call = ReservationProbe.release });
        try check("confirmed attempt keeps reservation; failed attempt releases it", reservations.len == @as(usize, if (item.outcome == .accepted) 1 else 0));
        try check("only failed Station outcome releases", release_probe.calls == @as(usize, if (item.outcome == .accepted) 0 else 1));
        try expectStatus(arena, &db, "Station outcome status", "downlink_attempts", attempt.attempt_id, item.status);
    }
}

test "lns_store schema: immediate downlinks" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    const Immediate = struct {
        arena: Allocator,
        db: *Db,

        fn schedule(self: @This(), correlation: i64) !i64 {
            const db = self.db;
            const queue_id = try ok("enqueue immediate downlink", DownlinkTx.enqueue(db, self.arena, s.alpha, now_ms, request(correlation, .normal, null, "application")));
            const session = try s.load(self.arena, db);
            const attempt_id = (try ok("commit immediate", DownlinkTx.commitImmediate(db, self.arena, s.alpha, queue_id, .{ .id = s.activation, .expected_version = session.version }, session.a_fcnt_down + 1, "frame", .{
                .gateway = s.gateway,
                .frequency_hz = s.rx.frequency_hz,
                .data_rate = s.rx.data_rate,
                .coding_rate = "4/5",
                .power_dbm = 14,
                .handoff_deadline_ms = 100,
                .outcome_deadline_ms = 200,
            }, now_ms, 20))).attempt_id;
            const plan_timing = try DownlinkTx.loadAttemptPlanTiming(db, self.arena, s.alpha, attempt_id);
            try check("reload immediate timing", plan_timing == .immediate and
                isErr(DownlinkTx.loadAttemptTiming(db, self.arena, s.alpha, attempt_id), error.InvalidTransition) and
                isErr(DownlinkTx.loadAttemptPlanTiming(db, self.arena, s.beta, attempt_id), error.NotFound));
            try check("Class B recovery leaves immediate attempts alone", !try ok("miss", DownlinkTx.missGps(db, self.arena, s.alpha, attempt_id, now_ms)));
            return attempt_id;
        }
    };
    var pending: i64 = undefined;
    {
        var db = try support.openDb(f.tmp.path);
        defer db.close();
        const r: Radio = .{ .arena = arena, .db = &db, .plan = undefined };
        const im: Immediate = .{ .arena = arena, .db = &db };
        try db.exec(s.fixture);
        try s.insertSessionKeys(&db);
        try db.exec("UPDATE device_profiles SET device_class = 'C'");
        const handed_off = try im.schedule(28);
        try r.submit(handed_off);
        try check("complete immediate handoff exactly once", try r.outcome(handed_off, 60, .accepted) and !try r.outcome(handed_off, 61, .accepted));
        const expired = try im.schedule(30);
        try check("expiry closes a planned immediate attempt", try r.expire(now_ms, 100) == 1);
        try expectStatus(arena, &db, "expiry closes a planned immediate attempt", "downlink_attempts", expired, "rejected");
        const timed_out = try im.schedule(31);
        try r.submit(timed_out);
        try check("expiry times out a submitted immediate attempt", try r.expire(now_ms, 200) == 1);
        try expectStatus(arena, &db, "expiry times out a submitted immediate attempt", "downlink_attempts", timed_out, "timeout");
        pending = try im.schedule(29);
    }
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    const reloaded = try DownlinkTx.loadAttemptPlanTiming(&db, arena, s.alpha, pending);
    try check("reload pending immediate timing after restart", reloaded == .immediate);
    try check("recovery closes a planned immediate attempt exactly once", try ok("miss", DownlinkTx.missImmediate(&db, arena, s.alpha, pending, now_ms)) and
        !try ok("miss", DownlinkTx.missImmediate(&db, arena, s.alpha, pending, now_ms)));
    try expectCells(arena, &db, "one event per terminal immediate downlink", downlink_events, "28,'acknowledged',1,'NONE';" ++
        "30,'failed',2,NULL;" ++
        "31,'failed',3,NULL;" ++
        "29,'failed',4,NULL;");
}

test "lns_store schema: RX1 and a ping slot planned after it" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try db.exec(s.fixture);
    try s.insertSessionKeys(&db);
    try db.exec("UPDATE gateways SET class_b_downlink = 1 WHERE tenant_id = 'alpha'");
    const r: Radio = .{ .arena = arena, .db = &db, .plan = .{
        .gateway = s.gateway,
        .radio = try domain.Rx1Plan.plan(.data, s.rx),
        .coding_rate = "4/5",
        .power_dbm = 14,
        .handoff_deadline_ms = 1_000,
        .outcome_deadline_ms = 6_000,
    } };
    const radio: DownlinkTx.Radio = .{
        .gateway = s.gateway,
        .frequency_hz = 869_525_000,
        .data_rate = s.rx.data_rate,
        .coding_rate = "4/5",
        .power_dbm = 14,
        .handoff_deadline_ms = 2_000,
        .outcome_deadline_ms = 7_000, // The slot is at 2000.
    };
    const rx1: DownlinkTx.Rx1 = .{ .mono_ms = 1_000, .max_payload = 51 };
    const Claim = struct {
        fn next(database: *Db, allocator: Allocator, window: DownlinkTx.Rx1) !?DownlinkTx.Claimed {
            return ok("claim for RX1", DownlinkTx.claimNext(database, allocator, null, window, s.alpha, s.activation, now_ms));
        }
        fn slot(database: *Db, allocator: Allocator, id: i64, settings: DownlinkTx.Radio) !i64 {
            const session = try s.load(allocator, database);
            return (try ok("plan a slot", DownlinkTx.commitGps(database, allocator, s.alpha, id, .{ .id = s.activation, .expected_version = session.version }, try session.nextDownlinkCounter(), "slot", domain.ClassB.GpsTime.ofUs(128_001_500).?, settings, now_ms, 20))).attempt_id;
        }
    };

    const data = try ok("enqueue", DownlinkTx.enqueue(&db, arena, s.alpha, now_ms, request(71, .normal, null, "data")));
    const planned = try Claim.slot(&db, arena, data, radio);
    try check("nothing to answer keeps the slot", try Claim.next(&db, arena, rx1) == null);
    try expectStatus(arena, &db, "the slot stays planned", "downlink_attempts", planned, "planned");

    var version = (try s.load(arena, &db)).version;
    _ = try ok("confirmed uplink", UplinkTx.accept(&db, arena, null, s.alpha, .{ .id = s.activation, .expected_version = version }, try s.frame(arena, 0, 101), &.{s.rx}));
    try check("data too long for RX1 keeps its slot", try Claim.next(&db, arena, .{ .mono_ms = 1_000, .max_payload = 3 }) == null);
    const taken = (try Claim.next(&db, arena, rx1)) orelse return error.ExpectedAClaim;
    try check("RX1 takes the data with the ACK", taken.id == data and taken.ack_required and taken.fport == 5);
    try check("the slot is withdrawn", taken.withdrawn != null and taken.withdrawn.?.downlink_id == data and taken.withdrawn.?.gateway.eql(s.gateway));
    try check("no attempt and no second ACK are left", (try support.snapshot(arena, &db, "downlink_attempts")).len == 0 and
        try support.scalar(&db, "SELECT count(*) FROM downlink_queue", &.{}) == 1);

    const session = try s.load(arena, &db);
    try check("the counter of the slot is not used again", try session.nextDownlinkCounter() == 2);
    const answer = (try ok("commit RX1", r.commit(session.version.toInt64(), taken, 2))).attempt_id;

    // An immediate frame must not overtake the one in RX1.
    const next = try ok("enqueue", DownlinkTx.enqueue(&db, arena, s.alpha, now_ms, request(72, .normal, null, "next")));
    version = (try s.load(arena, &db)).version;
    const early = DownlinkTx.commitImmediate(&db, arena, s.alpha, next, .{ .id = s.activation, .expected_version = version }, 3, "next", radio, now_ms, 20);
    try check("an immediate frame waits for RX1", isErr(early, error.InvalidTransition));
    try r.submit(answer);
    try check("RX1 accepted", try r.outcome(answer, 60, .accepted));

    // The ACK put on a queued downlink stays behind when that goes in a slot.
    _ = try ok("confirmed uplink", UplinkTx.accept(&db, arena, null, s.alpha, .{ .id = s.activation, .expected_version = version }, try s.frame(arena, 1, 102), &.{s.rx}));
    const handed = try Claim.slot(&db, arena, next, radio);
    try check("the ACK has a row of its own", try support.scalar(&db, "SELECT count(*) FROM downlink_queue WHERE status = 'queued' AND fport IS NULL AND ack_required = 1", &.{}) == 1);
    try r.submit(handed);
    try check("a slot the gateway has keeps RX1 silent", try Claim.next(&db, arena, rx1) == null);
    const later = (try Claim.next(&db, arena, .{ .mono_ms = 2_001, .max_payload = 51 })) orelse return error.ExpectedAClaim;
    try check("RX1 after the slot answers", later.ack_required and later.fport == null and later.withdrawn == null);
}

test "lns_store schema: printable downlink correlations" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    const Queue = store.Management.Downlinks;
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try db.exec(s.fixture);
    try s.insertSessionKeys(&db);
    var context: store.Management.Context = .{
        .key_id = support.resourceId("operator"),
        .request_id = "enqueue",
        .correlation_id = support.parse(domain.CorrelationId.ofInt64(505)),
        .now_ms = 10,
    };
    const fingerprint_a: [32]u8 = @splat('a');
    const fingerprint_b: [32]u8 = @splat('b');
    const idempotency: store.Management.Idempotency = .{ .key = "downlink-1", .fingerprint = &fingerprint_a };
    const req: Queue.Request = .{
        .correlation_id = "request/A:01",
        .dev_eui = s.dev_eui,
        .fport = 2,
        .payload = "data",
        .priority = .high,
        .expires_at_ms = null,
    };
    const receipt = try ok("printable enqueue", Queue.enqueue(&db, arena, s.alpha, context, idempotency, req));
    try check("enqueue captures active activation", receipt.activation_id.eql(s.activation));
    const duplicate = Queue.enqueue(&db, arena, s.alpha, context, null, req);
    try check("duplicate correlation conflicts", duplicate == .err and duplicate.err == .already_exists);
    const cross = Queue.enqueue(&db, arena, s.beta, context, null, req);
    try check("cross-tenant enqueue is not found", cross == .err and cross.err == .not_found);
    var invalid = req;
    invalid.correlation_id = "a b";
    const rejected = Queue.enqueue(&db, arena, s.alpha, context, null, invalid);
    try check("invalid printable identifier rejected", rejected == .err and rejected.err == .invalid_input);

    _ = try ok("confirmed uplink", UplinkTx.accept(&db, arena, null, s.alpha, .{ .id = s.activation, .expected_version = s.revision(1) }, try s.frame(arena, 0, 101), &.{s.rx}));
    _ = try ok("release expired ACK", DownlinkTx.expireDue(&db, arena, s.alpha, 1000, 1000));
    const binding = "SELECT correlation_id, activation_id, ack_required FROM " ++
        "downlink_queue WHERE id = ?";
    const original = "'request/A:01',1,0;";
    try check("releasing piggyback preserves binding", std.mem.eql(u8, try support.cells(arena, &db, binding, &.{Db.int(receipt.id)}), original));
    try db.exec(
        \\UPDATE device_sessions SET active = 0 WHERE tenant_id = 'alpha' AND activation_id = 1;
        \\UPDATE device_activations SET ended_at = CURRENT_TIMESTAMP WHERE tenant_id = 'alpha' AND activation_id = 1;
        \\INSERT INTO device_sessions (tenant_id, activation_id, dev_eui, dev_addr, network_session_key, application_session_key)
        \\VALUES ('alpha', 2, '00112233445566bb', 42, zeroblob(16), zeroblob(16));
        \\INSERT INTO device_activations (tenant_id, activation_id, dev_eui, dev_addr)
        \\VALUES ('alpha', 2, '00112233445566bb', 42);
    );
    const replacement = support.parse(domain.ActivationId.ofInt64(2));
    _ = try ok("confirmed uplink", UplinkTx.accept(&db, arena, null, s.alpha, .{ .id = replacement, .expected_version = s.revision(1) }, try s.frame(arena, 1, 102), &.{s.rx}));
    try check("ACK for new activation leaves original binding", std.mem.eql(u8, try support.cells(arena, &db, binding, &.{Db.int(receipt.id)}), original));
    context.now_ms = 20;
    const replay = try ok("replay after activation replacement", Queue.enqueue(&db, arena, s.alpha, context, idempotency, req));
    try check("replay preserves original queue ID and creation time", replay.id == receipt.id and
        replay.created_at_ms == receipt.created_at_ms and replay.activation_id.eql(s.activation));
    const reused = Queue.enqueue(&db, arena, s.alpha, context, .{ .key = "downlink-1", .fingerprint = &fingerprint_b }, req);
    try check("changed fingerprint conflicts", reused == .err and reused.err == .idempotency_key_reused);
}
