//! Port of `test/lns_store/schema_test.ml`, part 1: the schema, row
//! decoders, constraints, the uplink transaction, candidate lookup,
//! restart, migration upgrades, the cursor key and event retention. The
//! downlink, payload and join sections are in `schema_downlink_test.zig`,
//! `schema_payload_test.zig` and `schema_join_test.zig`.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Db = @import("../../../../lib/db/lns_storage.zig").Db;
const gateway_core = @import("../../../../lib/lorawan/gateway_core.zig");
const store = @import("../../store.zig");
const schema = @import("../schema.zig");
const rows = @import("../rows.zig");
const domain = @import("../../domain.zig");
const support = @import("support.zig");
const check = support.check;
const ok = support.ok;
const UplinkTx = store.UplinkTx;
const Revision = domain.Revision;
const Result = @import("../../../../lib/result.zig").Result;

pub const fixture =
    \\INSERT INTO tenants (tenant_id,name) VALUES ('alpha','Alpha'), ('beta','Beta');
    \\INSERT INTO users (id,tenant_id,email,password_hash)
    \\  VALUES ('user','alpha','example@example.test','test-hash');
    \\INSERT INTO api_keys (id,tenant_id,user_id,name,key_prefix,secret_hash)
    \\  VALUES ('key','alpha','user','Key','prefix',x'00');
    \\INSERT INTO network_policies (id,tenant_id,name,net_id) VALUES ('eu','alpha','EU','000000');
    \\INSERT INTO areas (id,tenant_id,network_policy_id,name) VALUES ('area','alpha','eu','Area');
    \\INSERT INTO gateways (gateway_eui,tenant_id,area_id,name)
    \\  VALUES ('00112233445566aa','alpha','area','Gateway');
    \\INSERT INTO gateway_status (gateway_eui,tenant_id,gps_locked) VALUES ('00112233445566aa','alpha',0);
    \\INSERT INTO applications (id,tenant_id,name) VALUES ('app','alpha','App');
    \\INSERT INTO device_groups (id,tenant_id,network_policy_id,name) VALUES ('group','alpha','eu','Group');
    \\INSERT INTO device_profiles (id,tenant_id,group_id,application_id,name)
    \\  VALUES ('profile','alpha','group','app','Profile');
    \\INSERT INTO devices (dev_eui,tenant_id,join_eui,device_profile_id,name,join_credential_ref)
    \\  VALUES ('00112233445566bb','alpha','fedcba9876543210','profile','Device','join-reference');
    \\INSERT INTO audit_events (id,tenant_id,actor_type,actor_id,action,resource_type,
    \\    resource_id,resource_revision,correlation_id,result)
    \\  VALUES ('audit','alpha','key','key','create','device','00112233445566bb',1,'req-42','success');
    \\INSERT INTO command_results (tenant_id,message_id,correlation_id,message_type,
    \\    outcome,result_json,idempotency_key,request_fingerprint)
    \\  VALUES ('alpha','message',42,'create-device','accepted','{}','retry-key',x'00'),
    \\    ('beta','message',42,'create-device','accepted','{}','retry-key',x'00'),
    \\    ('beta','other-method',43,'create-area','accepted','{}','retry-key',x'00');
;

pub const alpha = support.tenant("alpha");
pub const beta = support.tenant("beta");
pub const activation = support.parse(domain.ActivationId.ofInt64(1));
pub const gateway = support.eui("00112233445566aa");
pub const dev_eui = support.eui("00112233445566bb");
pub const dev_addr = domain.DevAddr.ofInt32(42);
pub const revision = support.revision;

/// Open with the first `count` migrations (OCaml `Migration_fixture`).
pub fn openAt(path: []const u8, count: usize) !Db {
    return switch (Db.open(testing.allocator, path, schema.migrations[0..count])) {
        .ok => |db| db,
        .err => error.OpenFailed,
    };
}

pub fn expectVersion(db: *Db) !void {
    try check("schema version 15", try support.scalar(db, "PRAGMA user_version", &.{}) == 15);
}

/// OCaml `one`: the single row of `table` for tenant alpha.
fn oneRow(comptime R: type, arena: Allocator, db: *Db, table: []const u8) !R {
    const sql = try std.mem.concat(arena, u8, &.{ "SELECT ", R.columns, " FROM ", table, " WHERE tenant_id = ?" });
    var q = try db.query(sql, &.{Db.text("alpha")});
    defer q.deinit();
    if (!try q.next()) return error.ExpectedOneRow;
    const row = switch (try R.ofRow(arena, &q)) {
        .ok => |r| r,
        .err => |e| {
            std.debug.print("{s} failed to decode {s}\n", .{ table, e.invalid_column });
            return error.DecodeFailed;
        },
    };
    if (try q.next()) return error.ExpectedOneRow;
    return row;
}

fn checkRows(arena: Allocator, db: *Db) !void {
    const tenant = try oneRow(rows.Tenants, arena, db, "tenants");
    try check("tenant ID", std.mem.eql(u8, tenant.tenant_id.toString(), "alpha"));
    _ = try oneRow(rows.Users, arena, db, "users");
    _ = try oneRow(rows.ApiKeys, arena, db, "api_keys");
    _ = try oneRow(rows.NetworkPolicies, arena, db, "network_policies");
    _ = try oneRow(rows.Areas, arena, db, "areas");
    _ = try oneRow(rows.Gateways, arena, db, "gateways");
    const status = try oneRow(rows.GatewayStatus, arena, db, "gateway_status");
    try check("gateway status boolean", status.gps_locked == false);
    _ = try oneRow(rows.Applications, arena, db, "applications");
    _ = try oneRow(rows.DeviceGroups, arena, db, "device_groups");
    _ = try oneRow(rows.DeviceProfiles, arena, db, "device_profiles");
    const device = try oneRow(rows.Devices, arena, db, "devices");
    try check("device EUI", device.dev_eui.eql(dev_eui));
    try check("join reference", std.mem.eql(u8, device.join_credential_ref, "join-reference"));
    _ = try oneRow(rows.AuditEvents, arena, db, "audit_events");
    const command = try oneRow(rows.CommandResults, arena, db, "command_results");
    try check("command correlation ID", command.correlation_id.toInt64() == 42);
}

fn checkConstraints(db: *Db) !void {
    const fk = "CONSTRAINT: FOREIGN KEY";
    try support.expectConstraint(db, "cross-tenant status", fk, "UPDATE gateway_status SET tenant_id='beta' WHERE tenant_id='alpha'");
    try support.expectConstraint(db, "cross-tenant API key", fk, "UPDATE api_keys SET tenant_id='beta' WHERE tenant_id='alpha'");
    try support.expectConstraint(db, "cross-tenant policy", fk, "UPDATE areas SET tenant_id='beta' WHERE tenant_id='alpha'");
    try support.expectConstraint(db, "restrict gateway with status", fk, "DELETE FROM gateways WHERE tenant_id='alpha'");
    var buf: [160]u8 = undefined;
    for ([_][]const u8{
        "'0123'",
        "'0123456789abcdeg'",
        "'0123456789abcdeF'",
        "'0123456789abcdef' || char(0) || 'hidden'",
    }) |join_eui| {
        const sql = try std.fmt.bufPrint(&buf, "UPDATE devices SET join_eui={s} WHERE tenant_id='alpha'", .{join_eui});
        try support.expectConstraint(db, join_eui, "CONSTRAINT: CHECK", sql);
    }
    try support.expectConstraint(db, "duplicate gateway EUI", "CONSTRAINT: UNIQUE", "INSERT INTO gateways (gateway_eui,tenant_id,name) VALUES " ++
        "('00112233445566aa','beta','Another gateway')");
    try support.expectConstraint(db, "duplicate idempotency key", "CONSTRAINT: UNIQUE", "INSERT INTO command_results " ++
        "(tenant_id,message_id,correlation_id,message_type,      " ++
        "outcome,result_json,idempotency_key,request_fingerprint)      VALUES " ++
        "('alpha','other-message',43,'create-device','accepted','{}','retry-key',x'00')");
}

fn expectInvalid(comptime R: type, arena: Allocator, db: *Db, label: []const u8, sql: []const u8, expected: []const u8) !void {
    var q = try db.query(sql, &.{});
    defer q.deinit();
    try check(label, try q.next());
    const decoded = try R.ofRow(arena, &q);
    try check(label, decoded == .err and std.mem.eql(u8, decoded.err.invalid_column, expected));
    try check(label, !try q.next());
}

fn checkBadRows(arena: Allocator, db: *Db) !void {
    try expectInvalid(rows.Tenants, arena, db, "tenant slug", "SELECT 'Bad tenant'", "tenant_id");
    try expectInvalid(rows.Tenants, arena, db, "revision positive", "SELECT 'alpha','Alpha',1,0", "revision");
    try expectInvalid(rows.Tenants, arena, db, "revision integer", "SELECT 'alpha','Alpha',1,'1'", "revision");
    try expectInvalid(rows.Tenants, arena, db, "truncated projection", "SELECT 'alpha'", "name");
    try expectInvalid(rows.Devices, arena, db, "EUI parser", "SELECT '0123456789abcdeg'", "dev_eui");
    try expectInvalid(rows.CommandResults, arena, db, "correlation positive", "SELECT 'alpha','msg',0", "correlation_id");
}

fn checkRollback(db: *Db) !void {
    const Body = struct {
        fn run(d: *Db) Db.Fail!void {
            try d.begin();
            errdefer d.rollback();
            try d.exec("INSERT INTO tenants (tenant_id,name) VALUES ('rollback','Rollback')");
            return d.fail(.not_found);
        }
    };
    const result = Db.protect(db, void, Body.run(db));
    try check("rollback reported", result == .err and result.err == .not_found);
    try check("rollback persisted nothing", try support.scalar(db, "SELECT count(*) FROM tenants WHERE tenant_id = 'rollback'", &.{}) == 0);
}

pub fn insertSessionKeys(db: *Db) !void {
    try db.exec(
        \\INSERT INTO device_sessions (tenant_id,activation_id,dev_eui,dev_addr,
        \\    network_session_key,application_session_key)
        \\  VALUES ('alpha',1,'00112233445566bb',42,zeroblob(16),zeroblob(16));
        \\INSERT INTO device_activations (tenant_id,activation_id,dev_eui,dev_addr)
        \\  VALUES ('alpha',1,'00112233445566bb',42);
    );
}

pub fn fingerprint(arena: Allocator, counter: i64) ![]const u8 {
    const bytes = try arena.alloc(u8, 32);
    @memset(bytes, @intCast(counter));
    return bytes;
}

pub fn frame(arena: Allocator, counter: i64, correlation: i64) !UplinkTx.Frame {
    return .{
        .correlation_id = support.parse(domain.CorrelationId.ofInt64(correlation)),
        .fcnt_up = counter,
        .fingerprint = try fingerprint(arena, counter),
        .phy_payload = "test radio frame",
        .application_payload = .{ .port = 5, .payload = "payload" },
        .acknowledgment = .{ .confirmed = .{ .expires_at_ms = 1000 } },
        .received_at = "2026-01-01T00:00:00Z",
    };
}

pub const rx: gateway_core.Uplink = .{
    .gateway = @bitCast(gateway.toInt64()),
    .phy_payload = "test radio frame",
    .frequency_hz = 868100000,
    .data_rate = .{ .lora = .{ .spreading_factor = 7, .bandwidth_hz = 125000 } },
    .rssi_dbm = -100.5,
    .snr_db = 5.0,
    .counter = .{ .tmst = .{ .counter_us = 42, .rx_rf_chain = 0 } },
    .gps_time_us = null,
};

pub fn radioState(arena: Allocator, db: *Db) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for ([_][]const u8{
        "device_activations",
        "uplink_frames",
        "uplink_receptions",
        "application_events",
        "application_event_sequences",
    }) |table| {
        try out.appendSlice(arena, try support.snapshot(arena, db, table));
        try out.append(arena, '|');
    }
    return out.items;
}

pub fn load(arena: Allocator, db: *Db) !store.Session {
    return ok("reload session", store.loadSession(db, arena, alpha, activation));
}

pub fn sessionEql(a: store.Session, b: store.Session) bool {
    const counters_equal = switch (a.uplink_counter) {
        .uninitialized => b.uplink_counter == .uninitialized,
        .accepted => |x| switch (b.uplink_counter) {
            .uninitialized => false,
            .accepted => |y| x.fcnt == y.fcnt and std.mem.eql(u8, x.fingerprint, y.fingerprint),
        },
    };
    const ca = a.candidate;
    const cb = b.candidate;
    return counters_equal and a.version.eql(b.version) and a.n_fcnt_down == b.n_fcnt_down and
        a.a_fcnt_down == b.a_fcnt_down and ca.tenant_id.eql(cb.tenant_id) and
        ca.activation_id.eql(cb.activation_id) and ca.dev_eui.eql(cb.dev_eui) and
        ca.dev_addr.eql(cb.dev_addr);
}

fn expectCells(arena: Allocator, db: *Db, label: []const u8, sql: []const u8, expected: []const u8) !void {
    const actual = try support.cells(arena, db, sql, &.{});
    if (!std.mem.eql(u8, actual, expected)) {
        std.debug.print("{s}: got {s}, expected {s}\n", .{ label, actual, expected });
        return error.CheckFailed;
    }
}

const Caller = struct {
    arena: Allocator,
    db: *Db,

    fn accept(self: Caller, expected_version: Revision, f: UplinkTx.Frame) Result(UplinkTx.Accepted, store.Error) {
        return UplinkTx.accept(self.db, self.arena, null, alpha, .{ .id = activation, .expected_version = expected_version }, f, &.{rx});
    }

    /// OCaml `caller_accept`: null unless the counter decision is fresh.
    fn decideAndAccept(self: Caller, received: i64, f: UplinkTx.Frame) !?Result(UplinkTx.Accepted, store.Error) {
        const session = try load(self.arena, self.db);
        return switch (domain.FcntUp.decide(session.uplink_counter, received, f.fingerprint)) {
            .fresh => |fcnt_up| blk: {
                var fresh = f;
                fresh.fcnt_up = fcnt_up;
                break :blk UplinkTx.accept(self.db, self.arena, null, alpha, .{ .id = activation, .expected_version = session.version }, fresh, &.{rx});
            },
            else => null,
        };
    }
};

fn checkUplink(arena: Allocator, db: *Db) !void {
    try insertSessionKeys(db);
    const gateway_row = try ok("gateway resolver", store.resolveGateway(db, arena, gateway));
    try check("gateway tenant", gateway_row.tenant_id.eql(alpha));
    const device_row = try ok("join resolver", store.resolveJoinIdentity(db, arena, support.eui("fedcba9876543210"), dev_eui));
    try check("join tenant", device_row.tenant_id.eql(alpha));
    const wrong = store.resolveJoinIdentity(db, arena, gateway, dev_eui);
    try check("wrong join EUI", wrong == .err and wrong.err == .not_found);
    const scoped = store.loadSession(db, arena, beta, activation);
    try check("session scoped by tenant", scoped == .err and scoped.err == .not_found);
    const candidates = try ok("candidates", store.devAddrCandidates(db, arena, dev_addr));
    try check("one candidate", candidates.len == 1 and sessionEql(candidates[0], try load(arena, db)));
    const keys = try ok("candidate keys", store.loadSessionKeys(db, arena, alpha, activation));
    try check("key length", keys.network_session_key.len == 16);

    const caller: Caller = .{ .arena = arena, .db = db };
    const first = try frame(arena, 0, 101);
    const accepted = (try caller.decideAndAccept(0, first)) orelse return error.ExpectedFirstAcceptedUplink;
    const a = try ok("first accepted uplink", accepted);
    try check("first application sequence", a.application_sequence == 1);
    try check("version incremented", a.version.eql(revision(2)));
    try expectCells(arena, db, "frame and ACK deadline", "SELECT fcnt_up, confirmed, ack_expires_at_ms FROM uplink_frames", "0,1,1000;");
    try expectCells(arena, db, "reception metadata", "SELECT gateway_eui, concentrator_tmst, frequency_hz FROM uplink_receptions", "'00112233445566aa',42,868100000;");
    try expectCells(arena, db, "application event sequence and payload", "SELECT sequence, json_extract(payload_json,'$.payload_base64') FROM " ++
        "application_events", "1,'cGF5bG9hZA==';");

    const before = try radioState(arena, db);
    const session = try load(arena, db);
    const stale = caller.accept(revision(1), try frame(arena, 1, 102));
    try check("stale CAS", stale == .err and stale.err == .stale_activation);
    try check("stale CAS changed nothing", std.mem.eql(u8, try radioState(arena, db), before) and sessionEql(try load(arena, db), session));

    try db.exec("UPDATE device_profiles SET device_class = 'B'");
    try db.exec("CREATE TEMP TRIGGER reject_event BEFORE INSERT ON application_events " ++
        "BEGIN      SELECT RAISE(ABORT, 'test rejection'); END");
    const rolled_back = UplinkTx.accept(db, arena, .{ .bit = true, .periodicity = 3 }, alpha, .{ .id = activation, .expected_version = session.version }, try frame(arena, 1, 102), &.{rx});
    try check("application event failure rolls back", rolled_back == .err and rolled_back.err == .unavailable);
    try expectCells(arena, db, "event failure also rolls back Class B state", "SELECT class_b_bit FROM device_class_b_state", "");
    try db.exec("DROP TRIGGER reject_event");
    try check("rollback changed nothing", std.mem.eql(u8, try radioState(arena, db), before) and sessionEql(try load(arena, db), session));
    try check("caller rejected repeated frame", try caller.decideAndAccept(0, first) == null);
    try check("caller rejected replay counter", try caller.decideAndAccept(-1, first) == null);
    try check("replay changed nothing", std.mem.eql(u8, try radioState(arena, db), before) and sessionEql(try load(arena, db), session));
    const pruned = try store.pruneApplicationEvents(db, arena, 4_102_444_800.0, 1);
    try check("prune the first uplink event", pruned == .ok and pruned.ok == 1);

    var unconfirmed = try frame(arena, 1, 102);
    unconfirmed.acknowledgment = .unconfirmed;
    const second = (try caller.decideAndAccept(1, unconfirmed)) orelse return error.ExpectedUnconfirmedUplink;
    try check("unconfirmed uplink must persist and retain event sequence", second == .ok and second.ok.application_sequence == 2);
    try expectCells(arena, db, "unconfirmed uplink has no ACK deadline", "SELECT confirmed, ack_expires_at_ms FROM uplink_frames WHERE fcnt_up = 1", "0,NULL;");
    try support.expectConstraint(db, "unconfirmed uplink cannot have an ACK deadline", "CONSTRAINT: CHECK", "UPDATE uplink_frames SET ack_expires_at_ms = 1000 WHERE fcnt_up = 1");
    try support.expectConstraint(db, "confirmed ACK deadline must be positive", "CONSTRAINT: CHECK", "UPDATE uplink_frames SET ack_expires_at_ms = 0 WHERE fcnt_up = 0");
}

fn addCandidate(arena: Allocator, db: *Db, n: usize) !void {
    const sql = try std.fmt.allocPrint(arena,
        \\INSERT INTO tenants (tenant_id,name) VALUES ('tenant-{[n]d}','Tenant {[n]d}');
        \\INSERT INTO network_policies (id,tenant_id,name,net_id)
        \\  VALUES ('net-{[n]d}','tenant-{[n]d}','EU','000000');
        \\INSERT INTO applications (id,tenant_id,name) VALUES ('app-{[n]d}','tenant-{[n]d}','App');
        \\INSERT INTO device_groups (id,tenant_id,network_policy_id,name)
        \\  VALUES ('group-{[n]d}','tenant-{[n]d}','net-{[n]d}','Group');
        \\INSERT INTO device_profiles (id,tenant_id,group_id,application_id,name)
        \\  VALUES ('profile-{[n]d}','tenant-{[n]d}','group-{[n]d}','app-{[n]d}','Profile');
        \\INSERT INTO devices (dev_eui,tenant_id,join_eui,device_profile_id,name,join_credential_ref)
        \\  VALUES ('{[n]x:0>16}','tenant-{[n]d}','fedcba9876543210','profile-{[n]d}','Device','ref');
        \\INSERT INTO device_sessions (tenant_id,activation_id,dev_eui,dev_addr,
        \\    network_session_key,application_session_key)
        \\  VALUES ('tenant-{[n]d}',1,'{[n]x:0>16}',42,zeroblob(16),zeroblob(16));
        \\INSERT INTO device_activations (tenant_id,activation_id,dev_eui,dev_addr)
        \\  VALUES ('tenant-{[n]d}',1,'{[n]x:0>16}',42);
    , .{ .n = n });
    try db.begin();
    errdefer db.rollback();
    try db.exec(sql);
    try db.commit();
}

fn checkCandidateLimit(arena: Allocator, db: *Db) !void {
    const max = domain.Resolution.max_candidates;
    for (1..max) |n| try addCandidate(arena, db, n);
    const candidates = try ok("candidate lookup at limit", store.devAddrCandidates(db, arena, dev_addr));
    try check("eight candidates", candidates.len == max);
    try addCandidate(arena, db, max);
    const overflow = store.devAddrCandidates(db, arena, dev_addr);
    try check("overflow fails closed", overflow == .err and overflow.err == .candidate_limit);
}

fn checkRestart(arena: Allocator, db: *Db) !void {
    const session = try load(arena, db);
    try check("restart reloaded activation version", session.version.eql(revision(3)));
    const expected = try fingerprint(arena, 1);
    try check("restart reloaded counter and fingerprint", switch (session.uplink_counter) {
        .accepted => |acc| acc.fcnt == 1 and std.mem.eql(u8, acc.fingerprint, expected),
        .uninitialized => false,
    });
}

const Fixture = struct {
    tmp: support.TempPath = .{},
    arena_state: std.heap.ArenaAllocator = .init(testing.allocator),

    fn init(self: *Fixture) !void {
        try self.tmp.init("schema");
    }

    fn arena(self: *Fixture) Allocator {
        return self.arena_state.allocator();
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.tmp.deinit();
    }
};

fn strings(arena: Allocator, db: *Db, sql: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var q = try db.query(sql, &.{});
    defer q.deinit();
    while (try q.next()) try out.append(arena, try arena.dupe(u8, q.columnText(0)));
    return out.items;
}

fn expectStrings(arena: Allocator, db: *Db, label: []const u8, sql: []const u8, expected: []const []const u8) !void {
    const actual = try strings(arena, db, sql);
    var equal = actual.len == expected.len;
    if (equal) for (actual, expected) |x, y| {
        if (!std.mem.eql(u8, x, y)) equal = false;
    };
    if (!equal) {
        std.debug.print("{s}: got {d} rows\n", .{ label, actual.len });
        for (actual) |s| std.debug.print("  {s}\n", .{s});
        return error.CheckFailed;
    }
}

fn foreignKeysValid(arena: Allocator, db: *Db) !bool {
    return (try support.cells(arena, db, "PRAGMA foreign_key_check", &.{})).len == 0;
}

test "lns_store schema: tables, constraints, uplink, candidates and restart" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    {
        var db = try support.openDb(f.tmp.path);
        defer db.close();
        try expectVersion(&db);
        try expectStrings(arena, &db, "missing downlink expiry indexes", "SELECT name FROM sqlite_schema WHERE type='index' " ++
            "AND name GLOB 'downlink*_expiry_*' ORDER BY name", &.{
            "downlink_attempts_expiry_planned",
            "downlink_attempts_expiry_submitted",
            "downlink_attempts_tenant_expiry_planned",
            "downlinks_expiry_ack",
            "downlinks_expiry_expires",
            "downlinks_expiry_mac",
            "downlinks_expiry_piggyback",
            "downlinks_tenant_expiry_ack",
            "downlinks_tenant_expiry_expires",
            "downlinks_tenant_expiry_mac",
        });
        try expectStrings(arena, &db, "unexpected LNS tables", "SELECT name FROM sqlite_schema WHERE type = 'table' AND name " ++
            "NOT GLOB 'sqlite_*' ORDER BY name", &.{
            "actor_dead_letters",          "api_keys",
            "application_event_sequences", "application_events",
            "applications",                "areas",
            "audit_events",                "command_results",
            "device_activations",          "device_class_b_state",
            "device_groups",               "device_profiles",
            "device_sessions",             "devices",
            "downlink_attempts",           "downlink_queue",
            "gateway_status",              "gateways",
            "network_policies",            "payload_bindings",
            "payload_schemas",             "server_keys",
            "tenant_dev_addr_state",       "tenants",
            "uplink_frames",               "uplink_payload_refs",
            "uplink_receptions",           "users",
        });
        try db.begin();
        try db.exec(fixture);
        try db.commit();
        try checkConstraints(&db);
        try checkBadRows(arena, &db);
        try checkRollback(&db);
        try checkUplink(arena, &db);
        try checkCandidateLimit(arena, &db);
    }
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try expectVersion(&db);
    try checkRows(arena, &db);
    try checkRestart(arena, &db);
}

test "lns_store schema: v5 upgrade" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    {
        var db = try openAt(f.tmp.path, schema.v5_migrations.len);
        defer db.close();
        try db.exec(fixture);
        try db.exec(
            \\INSERT INTO downlink_queue (id, tenant_id, dev_eui, correlation_id, fport,
            \\                            payload, priority, status, created_at_ms)
            \\VALUES (7, 'alpha', '00112233445566bb', 'legacy/1', 4, x'00ff', 'normal', 'queued', 123);
            \\INSERT INTO downlink_attempts (
            \\  id, tenant_id, downlink_id, gateway_eui, attempt, rx_window, concentrator_tmst,
            \\  frequency_hz, data_rate, coding_rate, power_dbm, handoff_deadline_monotonic_ms,
            \\  deadline_monotonic_ms, phy_payload, status, created_at_ms
            \\) VALUES (9, 'alpha', 7, '00112233445566aa', 1, 1, 42, 868100000, 'SF7BW125',
            \\          '4/5', 14, 100, 200, x'aabb', 'planned', 123);
            \\UPDATE sqlite_sequence SET seq = 70 WHERE name = 'downlink_queue';
            \\UPDATE sqlite_sequence SET seq = 90 WHERE name = 'downlink_attempts';
        );
    }
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try expectVersion(&db);
    try checkRows(arena, &db);
    try expectCells(arena, &db, "v5 downlink preserved with a null schema reference", "SELECT id, correlation_id, payload, schema_id, schema_version FROM " ++
        "downlink_queue WHERE tenant_id = 'alpha'", "7,'legacy/1',x'00ff',NULL,NULL;");
    try expectCells(arena, &db, "v5 attempt preserved", "SELECT id, downlink_id, phy_payload FROM downlink_attempts WHERE " ++
        "tenant_id = 'alpha'", "9,7,x'aabb';");
    const timing = store.DownlinkTx.loadAttemptTiming(&db, arena, alpha, 9);
    try check("v5 attempt reloaded with its original tmst", timing == .ok and timing.ok == .tmst and timing.ok.tmst == 42);
    for ([_][]const u8{
        "UPDATE downlink_attempts SET concentrator_tmst = NULL",
        "UPDATE downlink_attempts SET station_xtime = 1, station_rctx = 2, " ++
            "rx_delay_s = 1",
        "UPDATE downlink_attempts SET concentrator_tmst = NULL, " ++
            "station_xtime = 1, rx_delay_s = 1",
    }) |sql| try check("invalid timing rejected by the schema", Db.protect(&db, void, db.exec(sql)) == .err);
    try expectCells(arena, &db, "v5 autoincrement sequences preserved", "SELECT seq FROM sqlite_sequence WHERE name IN ('downlink_queue', " ++
        "'downlink_attempts') ORDER BY name", "90;70;");
    try check("foreign keys hold after upgrade", try foreignKeysValid(arena, &db));
}

test "lns_store schema: gateway transport upgrade" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    {
        var db = try openAt(f.tmp.path, schema.v5_migrations.len + 4);
        defer db.close();
        try db.exec(fixture);
        try db.exec("UPDATE gateways SET revision = 6 WHERE tenant_id = 'alpha'");
    }
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try expectVersion(&db);
    const migrated = try oneRow(rows.Gateways, arena, &db, "gateways");
    try check("existing UDP gateway is preserved", migrated.transport == .semtech_udp and
        migrated.revision.toInt64() == 6 and std.mem.eql(u8, migrated.name, "Gateway"));
    const status = try oneRow(rows.GatewayStatus, arena, &db, "gateway_status");
    try check("dependent status is preserved", status.gps_locked == false);
    try check("gateway foreign keys are valid", try foreignKeysValid(arena, &db));
    try checkConstraints(&db);
    try support.expectConstraint(&db, "invalid transport", "CONSTRAINT: CHECK", "UPDATE gateways SET transport = 'other' WHERE tenant_id = 'alpha'");
    try db.exec("UPDATE gateways SET transport = 'basic_station' WHERE tenant_id = " ++
        "'alpha'");
    try check("Basic Station is stored and decoded", (try oneRow(rows.Gateways, arena, &db, "gateways")).transport == .basic_station);
    try db.exec("INSERT INTO gateways (gateway_eui, tenant_id, name) VALUES " ++
        "('00112233445566cc', 'beta', 'New gateway')");
    try expectStrings(arena, &db, "transport still defaults to UDP", "SELECT transport FROM gateways WHERE tenant_id = 'beta'", &.{"semtech_udp"});
}

test "lns_store schema: Class B upgrade" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    {
        var db = try openAt(f.tmp.path, schema.v5_migrations.len + 5);
        defer db.close();
        try db.exec(fixture);
        try db.exec(
            \\INSERT INTO gateways (gateway_eui,tenant_id,name,transport)
            \\  VALUES ('00112233445566cc','alpha','Station','basic_station');
            \\INSERT INTO device_sessions (tenant_id,activation_id,dev_eui,dev_addr,
            \\    network_session_key,application_session_key)
            \\  VALUES ('alpha',1,'00112233445566bb',42,zeroblob(16),zeroblob(16));
            \\INSERT INTO device_activations (tenant_id,activation_id,dev_eui,dev_addr)
            \\  VALUES ('alpha',1,'00112233445566bb',42);
            \\INSERT INTO downlink_queue (id,tenant_id,dev_eui,correlation_id,fport,payload,
            \\    priority,status,created_at_ms)
            \\  VALUES (10,'alpha','00112233445566bb','udp',1,x'01','normal','scheduled',1),
            \\         (11,'alpha','00112233445566bb','station',1,x'01','normal','scheduled',1);
            \\INSERT INTO downlink_attempts (id, tenant_id, downlink_id, gateway_eui, attempt,
            \\    rx_window, concentrator_tmst, station_xtime, station_rctx, rx_delay_s,
            \\    frequency_hz, data_rate, coding_rate, power_dbm, handoff_deadline_monotonic_ms,
            \\    deadline_monotonic_ms, phy_payload, status, created_at_ms)
            \\  VALUES (20,'alpha',10,'00112233445566aa',1,1,123,NULL,NULL,NULL,
            \\    868100000,'SF7BW125','4/5',14,10,20,x'01','planned',1),
            \\    (21,'alpha',11,'00112233445566cc',1,1,NULL,456,789,1,
            \\    868100000,'SF7BW125','4/5',14,10,20,x'01','planned',1);
            \\UPDATE sqlite_sequence SET seq = 30 WHERE name = 'downlink_attempts';
        );
    }
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try expectVersion(&db);
    const profile = try oneRow(rows.DeviceProfiles, arena, &db, "device_profiles");
    try check("migrated Class A profile has no Class B settings", std.mem.eql(u8, profile.device_class, "A") and
        profile.ping_slot_periodicity == null and profile.class_b_timeout_s == null);
    try expectCells(arena, &db, "existing queue rows have empty FOpts after migration", "SELECT length(mac_fopts) FROM downlink_queue ORDER BY id", "0;0;");
    try expectCells(arena, &db, "gateway flags default to false on upgrade", "SELECT beacon_enabled, class_b_downlink FROM gateways", "0,0;0,0;");
    const timings = "SELECT id, concentrator_tmst, station_xtime, station_rctx, " ++
        "rx_delay_s, gps_time_us\n           FROM downlink_attempts ORDER BY id";
    try expectCells(arena, &db, "migrated UDP and Station attempts keep IDs and timing", timings, "20,123,NULL,NULL,NULL,NULL;21,NULL,456,789,1,NULL;");
    try expectCells(arena, &db, "attempt sequence preserves its high-water mark", "SELECT seq FROM sqlite_sequence WHERE name = 'downlink_attempts'", "30;");
    const check_constraint = "CONSTRAINT: CHECK";
    try support.expectConstraint(&db, "UDP timing and GPS timing cannot coexist", check_constraint, "UPDATE downlink_attempts SET gps_time_us = 1000 WHERE id = 20");
    try support.expectConstraint(&db, "partial Station timing is invalid", check_constraint, "UPDATE downlink_attempts SET station_rctx = NULL WHERE id = 21");
    try support.expectConstraint(&db, "timing is required", check_constraint, "UPDATE downlink_attempts SET concentrator_tmst = NULL WHERE id = 20");
    try support.expectConstraint(&db, "Class A cannot store Class B settings", check_constraint, "UPDATE device_profiles SET ping_slot_periodicity = 7");
    try support.expectConstraint(&db, "Class B periodicity is bounded", check_constraint, "UPDATE device_profiles SET device_class = 'B', ping_slot_periodicity " ++
        "= 8");
    try support.expectConstraint(&db, "gateway flags must be boolean", check_constraint, "UPDATE gateways SET beacon_enabled = 2");
    try support.expectConstraint(&db, "activation state is tenant scoped", "CONSTRAINT: FOREIGN KEY", "INSERT INTO device_class_b_state(tenant_id, activation_id) VALUES " ++
        "('beta',1)");
    try db.exec(
        \\UPDATE device_profiles SET device_class = 'B', ping_slot_periodicity = 0, class_b_timeout_s = 60;
        \\INSERT INTO device_class_b_state VALUES ('alpha',1,0,1,1234);
        \\UPDATE downlink_attempts SET concentrator_tmst = NULL, rx_window = NULL, gps_time_us = 1000 WHERE id = 20;
    );
    const after = try support.cells(arena, &db, timings, &.{});
    try check("new GPS timing persists", std.mem.startsWith(u8, after, "20,NULL,NULL,NULL,NULL,1000;"));
    try check("all migrated foreign keys are intact", try foreignKeysValid(arena, &db));
}

test "lns_store schema: Class C upgrade" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    const profiles = "SELECT * FROM device_profiles ORDER BY id";
    const attempts =
        \\SELECT id, tenant_id, downlink_id, gateway_eui, attempt, rx_window,
        \\          concentrator_tmst, station_xtime, station_rctx, rx_delay_s, gps_time_us,
        \\          frequency_hz, data_rate, coding_rate, power_dbm, handoff_deadline_monotonic_ms,
        \\          deadline_monotonic_ms, phy_payload, status, tx_ack_code, created_at_ms, completed_at_ms
        \\        FROM downlink_attempts ORDER BY id
    ;
    var old_profiles: []const u8 = undefined;
    var old_attempts: []const u8 = undefined;
    {
        var db = try openAt(f.tmp.path, schema.v5_migrations.len + 7);
        defer db.close();
        try db.exec(fixture);
        try db.exec(
            \\INSERT INTO device_profiles
            \\  (id,tenant_id,group_id,application_id,name,device_class,ping_slot_periodicity,class_b_timeout_s)
            \\  VALUES ('class-b','alpha','group','app','Class B','B',0,60);
            \\INSERT INTO gateways (gateway_eui,tenant_id,name,transport)
            \\  VALUES ('00112233445566cc','alpha','Station','basic_station');
            \\INSERT INTO downlink_queue
            \\  (id,tenant_id,dev_eui,correlation_id,fport,payload,priority,status,created_at_ms)
            \\  VALUES (10,'alpha','00112233445566bb','udp',1,x'01','normal','acknowledged',1),
            \\         (11,'alpha','00112233445566bb','station',1,x'01','normal','sent',1),
            \\         (12,'alpha','00112233445566bb','gps',1,x'01','normal','scheduled',1);
            \\INSERT INTO downlink_attempts
            \\  (id,tenant_id,downlink_id,gateway_eui,attempt,rx_window,concentrator_tmst,
            \\   station_xtime,station_rctx,rx_delay_s,gps_time_us,frequency_hz,data_rate,
            \\   coding_rate,power_dbm,handoff_deadline_monotonic_ms,deadline_monotonic_ms,
            \\   phy_payload,status,tx_ack_code,created_at_ms,completed_at_ms)
            \\  VALUES (20,'alpha',10,'00112233445566aa',1,1,123,NULL,NULL,NULL,NULL,
            \\    868100000,'SF7BW125','4/5',14,10,20,x'01','accepted','NONE',1,4),
            \\    (21,'alpha',11,'00112233445566cc',1,1,NULL,456,789,1,NULL,
            \\    868100000,'SF7BW125','4/5',14,10,20,x'02','submitted',NULL,2,NULL),
            \\    (22,'alpha',12,'00112233445566aa',1,NULL,NULL,NULL,NULL,NULL,128001500,
            \\    868100000,'SF7BW125','4/5',14,10,20,x'03','planned',NULL,3,NULL);
            \\UPDATE sqlite_sequence SET seq = 30 WHERE name = 'downlink_attempts';
        );
        old_profiles = try support.cells(arena, &db, profiles, &.{});
        old_attempts = try support.cells(arena, &db, attempts, &.{});
    }
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try expectVersion(&db);
    try expectCells(arena, &db, "v13 preserves Class A and Class B profiles", profiles, old_profiles);
    try expectCells(arena, &db, "v13 preserves UDP, Station and GPS attempts", attempts, old_attempts);
    try expectCells(arena, &db, "v13 preserves the attempt sequence high-water mark", "SELECT seq FROM sqlite_sequence WHERE name = 'downlink_attempts'", "30;");
    try expectCells(arena, &db, "existing timings have no immediate flag", "SELECT id FROM downlink_attempts WHERE immediate IS NOT NULL", "");
    try expectCells(arena, &db, "v13 preserves all three indexes",
        \\SELECT count(*) FROM sqlite_schema WHERE name IN
        \\             ('downlink_attempts_pending','profiles_tenant_group','profiles_tenant_application')
    , "3;");
    try check("v13 retains valid foreign keys", try foreignKeysValid(arena, &db));
    try support.expectConstraint(&db, "profile remains referenced by devices", "CONSTRAINT: FOREIGN KEY", "DELETE FROM device_profiles WHERE id = 'profile'");
    try support.expectConstraint(&db, "attempt still references its queue row", "CONSTRAINT: FOREIGN KEY", "DELETE FROM downlink_queue WHERE id = 12");
    const check_constraint = "CONSTRAINT: CHECK";
    try support.expectConstraint(&db, "Class C cannot retain Class B periodicity", check_constraint, "UPDATE device_profiles SET device_class = 'C', class_b_timeout_s = " ++
        "NULL WHERE id = 'class-b'");
    try support.expectConstraint(&db, "Class C cannot retain Class B timeout", check_constraint, "UPDATE device_profiles SET device_class = 'C', ping_slot_periodicity " ++
        "= NULL WHERE id = 'class-b'");
    var buf: [96]u8 = undefined;
    for ([_]i64{ 20, 21, 22 }) |id| {
        const sql = try std.fmt.bufPrint(&buf, "UPDATE downlink_attempts SET immediate = 1 WHERE id = {d}", .{id});
        try support.expectConstraint(&db, "immediate cannot coexist with timed plans", check_constraint, sql);
    }
    try db.exec("UPDATE downlink_attempts SET gps_time_us = NULL, immediate = 1 WHERE " ++
        "id = 22");
    try support.expectConstraint(&db, "immediate forbids an RX window", check_constraint, "UPDATE downlink_attempts SET rx_window = 1 WHERE id = 22");
    try support.expectConstraint(&db, "immediate requires true", check_constraint, "UPDATE downlink_attempts SET immediate = 0 WHERE id = 22");
    try support.expectConstraint(&db, "an attempt requires timing", check_constraint, "UPDATE downlink_attempts SET immediate = NULL WHERE id = 22");
}

test "lns_store schema: integration removal" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    {
        var db = try openAt(f.tmp.path, schema.v5_migrations.len + 1);
        defer db.close();
        try db.exec(fixture);
        try db.exec(
            \\UPDATE api_keys SET scopes_json =
            \\  '["events:read","integrations:read","applications:write","integrations:write"]'
            \\WHERE id = 'key';
            \\INSERT INTO api_keys (id,tenant_id,user_id,name,key_prefix,secret_hash,scopes_json)
            \\  VALUES ('integration-only','alpha','user','Integration only','prefix-2',x'00',
            \\          '["integrations:write"]'),
            \\         ('unchanged','alpha','user','Unchanged','prefix-3',x'00',
            \\          '[ "events:read" ]'),
            \\         ('malformed','alpha','user','Malformed','prefix-4',x'00',
            \\          '["integrations:read",'),
            \\         ('mixed-type','alpha','user','Mixed type','prefix-5',x'00',
            \\          '["integrations:read","events:read",null]'),
            \\         ('object','alpha','user','Object','prefix-6',x'00',
            \\          '{"scope":"integrations:write"}');
            \\INSERT INTO integrations (id,tenant_id,application_id,name,kind,endpoint)
            \\  VALUES ('integration','alpha','app','Integration','http','https://example.test');
            \\INSERT INTO outbox_events (tenant_id,application_id,integration_id,correlation_id,
            \\    event_type,aggregate_type,aggregate_id,payload_json)
            \\  VALUES ('alpha','app','integration',42,'application.uplink','device',
            \\          '00112233445566bb','{}');
            \\INSERT INTO application_event_sequences (tenant_id,last_sequence)
            \\  VALUES ('alpha',1);
            \\INSERT INTO application_events
            \\    (tenant_id,sequence,application_id,correlation_id,event_type,payload_json)
            \\  VALUES ('alpha',1,'app',42,'application.uplink','{}');
        );
    }
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try expectVersion(&db);
    try expectStrings(arena, &db, "integration tables and indexes were removed", "SELECT name FROM sqlite_schema WHERE name GLOB 'integrations*' OR " ++
        "name GLOB 'outbox_events*'", &.{});
    try expectStrings(arena, &db, "only retired scopes are removed, in place", "SELECT scopes_json FROM api_keys ORDER BY id", &.{
        "[]",
        \\["events:read","applications:write"]
        ,
        \\["integrations:read",
        ,
        \\["integrations:read","events:read",null]
        ,
        \\{"scope":"integrations:write"}
        ,
        \\[ "events:read" ]
        ,
    });
    try expectStrings(arena, &db, "application events and sequence stay available", "SELECT application_id FROM application_events JOIN " ++
        "application_event_sequences USING (tenant_id) WHERE sequence = " ++
        "last_sequence", &.{"app"});
    try expectStrings(arena, &db, "audit history is retained", "SELECT id FROM audit_events", &.{"audit"});
    try check("upgraded database has valid foreign keys", try foreignKeysValid(arena, &db));
}

const KeyRace = struct {
    path: []const u8,
    fill: u8,
    barrier: *std.atomic.Value(u32),
    generated: bool = false,
    failed: bool = false,

    const Random = struct {
        race: *KeyRace,

        pub fn bytes(self: Random, arena: Allocator, n: usize) Allocator.Error![]const u8 {
            self.race.generated = true;
            const out = try arena.alloc(u8, n);
            @memset(out, self.race.fill);
            return out;
        }
    };

    const Refuse = struct {
        race: *KeyRace,

        pub fn bytes(self: Refuse, _: Allocator, _: usize) Allocator.Error![]const u8 {
            self.race.failed = true;
            return error.OutOfMemory;
        }
    };

    fn run(self: *KeyRace) void {
        self.body() catch {
            self.failed = true;
        };
    }

    fn body(self: *KeyRace) !void {
        var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var db = switch (schema.openDb(std.heap.page_allocator, self.path)) {
            .ok => |db| db,
            .err => return error.OpenFailed,
        };
        defer db.close();
        // Both connections are open before either initializes the key.
        _ = self.barrier.fetchSub(1, .acq_rel);
        while (self.barrier.load(.acquire) != 0) std.Thread.yield() catch {};
        const key = switch (store.cursorKey(&db, arena, Random{ .race = self })) {
            .ok => |k| k,
            .err => return error.InitializeFailed,
        };
        const stored = switch (store.cursorKey(&db, arena, Refuse{ .race = self })) {
            .ok => |k| k,
            .err => return error.RereadFailed,
        };
        if (!std.mem.eql(u8, key, stored)) return error.KeyChanged;
    }
};

// OCaml forks two startup processes; two threads with their own
// connections race on the same SQLite locks.
test "lns_store schema: cursor key initialization race" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    {
        var db = try openAt(f.tmp.path, schema.v5_migrations.len + 1);
        db.close();
    }
    var barrier: std.atomic.Value(u32) = .init(2);
    var first: KeyRace = .{ .path = f.tmp.path, .fill = 'a', .barrier = &barrier };
    var second: KeyRace = .{ .path = f.tmp.path, .fill = 'b', .barrier = &barrier };
    const t1 = try std.Thread.spawn(.{}, KeyRace.run, .{&first});
    const t2 = try std.Thread.spawn(.{}, KeyRace.run, .{&second});
    t1.join();
    t2.join();
    try check("both startup connections succeeded", !first.failed and !second.failed);
    try check("exactly one startup connection generated the durable key", first.generated != second.generated);
}

test "lns_store schema: application event retention" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try db.exec(fixture);
    try db.exec(
        \\INSERT INTO application_event_sequences VALUES ('alpha', 4);
        \\          INSERT INTO application_events
        \\            (tenant_id, sequence, application_id, correlation_id, event_type,
        \\             payload_json, created_at)
        \\          VALUES ('alpha', 1, 'app', 1, 'application.join', '{}', '1970-01-01 00:00:01'),
        \\                 ('alpha', 2, 'app', 2, 'application.join', '{}', '1970-01-01 00:00:02'),
        \\                 ('alpha', 3, 'app', 3, 'application.join', '{}', '1970-01-01 00:00:03'),
        \\                 ('alpha', 4, 'app', 4, 'application.join', '{}', '1970-01-01 00:00:04');
    );
    const remaining = "SELECT sequence FROM application_events ORDER BY sequence";
    const Case = struct { []const u8, f64, i64, i64, []const u8 };
    for ([_]Case{
        .{ "one deletion per transaction with a limit of one", 3.0, 1, 1, "2;3;4;" },
        .{ "the cutoff is exclusive", 3.0, 500, 1, "3;4;" },
        .{ "fractional cutoffs preserve strict age comparison", 3.5, 500, 1, "4;" },
        .{ "no qualifying rows", 4.0, 500, 0, "4;" },
    }) |c| {
        const pruned = try store.pruneApplicationEvents(&db, arena, c[1], c[2]);
        try check(c[0], pruned == .ok and pruned.ok == c[3]);
        try expectCells(arena, &db, c[0], remaining, c[4]);
    }
    try expectCells(arena, &db, "pruning preserves sequence high-water mark", "SELECT last_sequence FROM application_event_sequences", "4;");
    try testing.expectError(error.InvalidArgument, store.pruneApplicationEvents(&db, arena, 1.0, 0));
    try testing.expectError(error.InvalidArgument, store.pruneApplicationEvents(&db, arena, std.math.nan(f64), 1));
}

// PORT STATUS
// source: test/lns_store/schema_test.ml (lines 1-420, 999-1070, 1589-1963)
// todos: 0    confidence: medium
// note: `Sqlite3.row_data` comparisons → `support.cells` text; the forked
//       cursor-key race → two threads with separate connections
