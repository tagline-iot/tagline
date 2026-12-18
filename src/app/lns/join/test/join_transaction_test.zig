//! Port of `test/lns_join/join_transaction_test.ml`.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Db = @import("../../../../lib/db/lns_storage.zig").Db;
const Result = @import("../../../../lib/result.zig").Result;
const crypto = @import("../../../../lib/lorawan/crypto.zig");
const C = @import("../commissioning.zig");
const schema = @import("../schema.zig");
const domain = @import("../../domain.zig");
const support = @import("support.zig");
const check = support.check;
const ok = support.ok;

const tenant_id = domain.TenantId.ofString("tenant-a") catch unreachable;
const dev_eui = domain.Eui64.ofInt64(@bitCast(@as(u64, 0x8765_4321_fedc_ba98)));
const join_eui = domain.Eui64.ofInt64(0x1234_5678_9abc_def0);
const app_key: [16]u8 = @splat(0x42);

fn key() crypto.Key {
    return switch (crypto.Key.ofString(&app_key)) {
        .ok => |k| k,
        .err => unreachable,
    };
}

fn frame(arena: Allocator, dev_nonce: u16) ![]const u8 {
    var message: [19]u8 = @splat(0);
    std.mem.writeInt(i64, message[1..9], join_eui.toInt64(), .little);
    std.mem.writeInt(i64, message[9..17], dev_eui.toInt64(), .little);
    std.mem.writeInt(u16, message[17..19], dev_nonce, .little);
    const k = key();
    const mic = try ok("fixture MIC", crypto.Join.requestMic(&k, &message));
    return std.mem.concat(arena, u8, &.{ &message, &mic });
}

const occupied = [_]domain.DevAddr{domain.DevAddr.ofInt32(0x01ff_ffff)};

fn request(arena: Allocator, net_id: i64, credential_ref: []const u8, nonce: u16) !C.JoinRequest {
    return .{
        .tenant_id = tenant_id,
        .dev_eui = dev_eui,
        .join_eui = join_eui,
        .credential_ref = credential_ref,
        .phy_payload = try frame(arena, nonce),
        .rx1_plan = .{
            .gateway_eui = domain.Eui64.ofInt64(3),
            .timing = .{ .tmst = 0xffff_fffc },
            .frequency_hz = 868_100_000,
            .data_rate = "SF7BW125",
            .coding_rate = "4/5",
            .power_dbm = 16,
            .deadline_monotonic_ms = 500,
        },
        .allocation = .{ .net_id = net_id, .next_nwk_addr = 0x01ff_ffff, .active_dev_addrs = &occupied },
        .correlation_id = try std.fmt.allocPrint(arena, "uplink-{d}", .{nonce}),
    };
}

const now_100: i64 = 100;

const Fixture = struct {
    arena: Allocator,
    db: *Db,
    path: []const u8,

    fn provision(self: Fixture) ![]const u8 {
        return (try ok("prepare", C.prepareCredential(self.db, self.arena, "prepare", tenant_id, dev_eui, join_eui, &app_key))).credential_ref;
    }

    fn activate(self: Fixture, credential_ref: []const u8) !void {
        _ = try ok("activate", C.activateCredential(self.db, self.arena, "activate", tenant_id, dev_eui, credential_ref));
    }

    fn submit(self: Fixture, r: C.JoinRequest) Result(C.JoinAccepted, C.JoinError) {
        return C.handleJoinRequest(self.db, self.arena, null, C.Clock.fixed(&now_100), r);
    }

    fn snapshot(self: Fixture) ![]const u8 {
        var db = try support.openSql(self.path);
        defer db.close();
        return std.mem.concat(self.arena, u8, &.{
            try support.cells(self.arena, &db, "SELECT * FROM device_join_state ORDER BY tenant_id, dev_eui", &.{}),
            "|",
            try support.cells(self.arena, &db, "SELECT * FROM used_dev_nonces ORDER BY tenant_id, dev_eui, dev_nonce", &.{}),
            "|",
            try support.cells(self.arena, &db, "SELECT * FROM join_accept_handoffs ORDER BY tenant_id, id", &.{}),
        });
    }
};

const empty_snapshot = "||";

fn isRejected(result: Result(C.JoinAccepted, C.JoinError), reason: C.JoinRejection) bool {
    return result == .err and result.err == .rejected and result.err.rejected == reason;
}

fn isRequestError(result: Result(C.JoinAccepted, C.JoinError), expected: C.Error) bool {
    return result == .err and result.err == .request_error and support.errorEql(result.err.request_error, expected);
}

fn sameKey(a: crypto.Key, b: crypto.Key) bool {
    return std.mem.eql(u8, a.unsafeBytes(), b.unsafeBytes());
}

fn sameKeys(a: crypto.Join.SessionKeys, b: crypto.Join.SessionKeys) bool {
    return sameKey(a.nwk_s_key, b.nwk_s_key) and sameKey(a.app_s_key, b.app_s_key);
}

fn assertResponse(response: C.JoinAccepted, join_nonce: i64, dev_nonce: i64, net_id: i64) !void {
    var body: [12]u8 = @splat(0);
    std.mem.writeInt(u16, body[0..2], @intCast(join_nonce), .little);
    body[3] = @intCast(net_id & 0xff);
    body[4] = @intCast((net_id >> 8) & 0xff);
    body[5] = @intCast((net_id >> 16) & 0xff);
    std.mem.writeInt(i32, body[6..10], 1, .little);
    body[11] = 1;
    const k = key();
    const expected = try ok("fixture accept", crypto.Join.encryptAccept(&k, &body));
    try check("encrypted join-accept bytes", std.mem.eql(u8, expected.bytes(), response.phy_payload));
    try check("tenant sequence wraps and skips occupied address", response.next_nwk_addr == 2 and response.dev_addr.toInt32() == 1);
    const keys = try ok("fixture session keys", crypto.Join.deriveSessionKeys(&k, join_nonce, net_id, dev_nonce));
    try check("derived session keys", sameKeys(keys, response.session_keys));
}

fn checkHandoff(arena: Allocator, path: []const u8, r: C.JoinRequest, response: C.JoinAccepted) !void {
    var db = try support.openSql(path);
    defer db.close();
    const actual = try support.cells(arena, &db,
        \\
        \\SELECT activation_id, gateway_eui, correlation_id, phy_payload, concentrator_tmst,
        \\       frequency_hz, data_rate, coding_rate, power_dbm, deadline_monotonic_ms, status
        \\FROM join_accept_handoffs WHERE tenant_id = ? AND id = ?
        \\
    , &.{ Db.text("tenant-a"), Db.text(response.handoff_id) });
    const expected = try std.fmt.allocPrint(arena, "'{s}','0000000000000003','{s}',x'{x}',4294967292,868100000,'SF7BW125','4/5',16,500,'planned';", .{ response.activation_id, r.correlation_id, response.phy_payload });
    try check("committed handoff retains original RX1 plan and frame", std.mem.eql(u8, actual, expected));
}

test "lns_join transaction: lifecycle" {
    var tmp: support.TempPath = .{};
    try tmp.init("transaction");
    defer tmp.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var first: C.JoinRequest = undefined;
    var first_response: C.JoinAccepted = undefined;
    {
        var db = try support.openDb(tmp.path);
        defer db.close();
        const f: Fixture = .{ .arena = arena, .db = &db, .path = tmp.path };
        const credential_ref = try f.provision();
        first = try request(arena, 0, credential_ref, 7);
        try check("prepared credential cannot join", isRejected(f.submit(first), .inactive_credential));
        try f.activate(credential_ref);
        const bad_frame = try arena.dupe(u8, first.phy_payload);
        bad_frame[22] ^= 1;
        var bad = first;
        bad.phy_payload = bad_frame;
        try check("bad MIC is rejected", isRejected(f.submit(bad), .bad_mic));
        try check("bad MIC leaves nonce state and handoffs empty", std.mem.eql(u8, try f.snapshot(), empty_snapshot));
        first_response = try ok("first join", f.submit(first));
        try check("new request", !first_response.replayed);
        try assertResponse(first_response, 1, 7, 0);
        try check("forged retry is rejected", isRejected(f.submit(bad), .bad_mic));
    }
    try checkHandoff(arena, tmp.path, first, first_response);
    {
        var db = try support.openDb(tmp.path);
        defer db.close();
        const f: Fixture = .{ .arena = arena, .db = &db, .path = tmp.path };
        var before = try f.snapshot();
        var retry = first;
        retry.allocation.next_nwk_addr = 0;
        retry.rx1_plan.deadline_monotonic_ms = 1;
        retry.correlation_id = "retry";
        const replay = try ok("retry after reopen", f.submit(retry));
        try check("duplicate returns the committed activation and bytes", replay.replayed and
            std.mem.eql(u8, replay.phy_payload, first_response.phy_payload) and
            std.mem.eql(u8, replay.activation_id, first_response.activation_id) and
            std.mem.eql(u8, replay.handoff_id, first_response.handoff_id) and
            replay.dev_addr.eql(first_response.dev_addr) and
            replay.next_nwk_addr == first_response.next_nwk_addr and
            sameKeys(replay.session_keys, first_response.session_keys));
        try check("retry does not mutate the database", std.mem.eql(u8, try f.snapshot(), before));
        try check("lower nonce is rejected", isRejected(f.submit(try request(arena, 0, first.credential_ref, 6)), .dev_nonce_not_increasing));
        try check("lower nonce leaves the database unchanged", std.mem.eql(u8, try f.snapshot(), before));
        const later = try request(arena, 0x8e1381, first.credential_ref, 8);
        var conflicting = later;
        conflicting.correlation_id = first.correlation_id;
        try check("correlation conflict does not consume nonce", isRequestError(f.submit(conflicting), .{ .conflict = "correlation_id_reused" }));
        try check("correlation conflict leaves the database unchanged", std.mem.eql(u8, try f.snapshot(), before));
        const second = try ok("next join", f.submit(later));
        try assertResponse(second, 2, 8, 0x8e1381);
        const changed_policy_retry = try ok("retry retains the originally accepted NetID", f.submit(try request(arena, 0, first.credential_ref, 8)));
        try check("replay retains original Join-Accept and session keys", changed_policy_retry.replayed and
            std.mem.eql(u8, changed_policy_retry.phy_payload, second.phy_payload) and
            sameKeys(changed_policy_retry.session_keys, second.session_keys));
        before = try f.snapshot();
        try check("old authenticated request is rejected", isRejected(f.submit(first), .dev_nonce_not_increasing));
        try check("old replay leaves the database unchanged", std.mem.eql(u8, try f.snapshot(), before));
    }
    try checkHandoff(arena, tmp.path, first, first_response);
}

test "lns_join transaction: exhaustion, deadline and rollback" {
    var tmp: support.TempPath = .{};
    try tmp.init("transaction");
    defer tmp.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db = try support.openDb(tmp.path);
    defer db.close();
    const f: Fixture = .{ .arena = arena, .db = &db, .path = tmp.path };
    const credential_ref = try f.provision();
    try f.activate(credential_ref);
    const fresh = try request(arena, 0, credential_ref, 1);
    var all: [32]domain.DevAddr = undefined;
    for (&all, 1..) |*a, i| a.* = domain.DevAddr.ofInt32(@intCast(i));
    var full = fresh;
    full.allocation = .{ .net_id = 0, .next_nwk_addr = 1, .active_dev_addrs = &all };
    try check("32 occupied candidates exhaust allocation", isRejected(f.submit(full), .address_exhausted));
    try check("address exhaustion changes no state", std.mem.eql(u8, try f.snapshot(), empty_snapshot));
    var late = fresh;
    late.rx1_plan.deadline_monotonic_ms = 99;
    try check("expired plan is rejected", isRejected(f.submit(late), .deadline_passed));
    try check("expired plan changes no state", std.mem.eql(u8, try f.snapshot(), empty_snapshot));
    {
        var sql = try support.openSql(tmp.path);
        defer sql.close();
        try sql.exec(
            \\
            \\CREATE TRIGGER fail_handoff BEFORE INSERT ON join_accept_handoffs
            \\BEGIN SELECT RAISE(ABORT, 'test handoff failure'); END
            \\
        );
    }
    try check("handoff insert failure is reported", isRequestError(f.submit(fresh), .unavailable));
    try check("failed insert rolls back both nonce writes", std.mem.eql(u8, try f.snapshot(), empty_snapshot));
    {
        var sql = try support.openSql(tmp.path);
        defer sql.close();
        try sql.exec("DROP TRIGGER fail_handoff");
    }
    const response = try ok("same nonce can join with a free address", f.submit(fresh));
    try assertResponse(response, 1, 1, 0);
}

test "lns_join transaction: v7 handoff migration" {
    var tmp: support.TempPath = .{};
    try tmp.init("transaction");
    defer tmp.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        var db = switch (Db.open(testing.allocator, tmp.path, schema.migrations[0..7])) {
            .ok => |db| db,
            .err => return error.OpenFailed,
        };
        defer db.close();
        try db.exec(
            \\INSERT INTO join_accept_handoffs
            \\            (tenant_id, id, dev_eui, activation_id, gateway_eui, correlation_id,
            \\             phy_payload, concentrator_tmst, frequency_hz, data_rate, coding_rate,
            \\             power_dbm, deadline_monotonic_ms, created_at, boot_id, status)
            \\          VALUES ('tenant-a', 'legacy', '87654321fedcba98', '123',
            \\                  '0000000000000003', 'old-uplink', x'aabb', 4294967295,
            \\                  868100000, 'SF7BW125', '4/5', 16, 500, 10, 'test-boot', 'submitted')
        );
    }
    var db = try support.openDb(tmp.path);
    defer db.close();
    const page = try ok("list migrated handoff", C.listPending(&db, arena, "test-boot", 100, 10, null));
    try check("expected one migrated handoff", page.handoffs.len == 1 and page.next_cursor == null);
    const handoff = page.handoffs[0];
    try check("legacy handoff replay retains its radio plan and state", std.mem.eql(u8, handoff.handoff_id, "legacy") and
        std.mem.eql(u8, handoff.phy_payload, "\xaa\xbb") and handoff.status == .submitted and
        handoff.rx1_plan.timing == .tmst and handoff.rx1_plan.timing.tmst == 0xffff_ffff and
        handoff.rx1_plan.frequency_hz == 868_100_000 and handoff.rx1_plan.deadline_monotonic_ms == 500);
}

// PORT STATUS
// source: test/lns_join/join_transaction_test.ml
// todos: 0    confidence: high
