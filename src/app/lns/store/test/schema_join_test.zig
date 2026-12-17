//! Port of `test/lns_store/schema_test.ml`, `check_join_storage`.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Db = @import("../../../../lib/db/lns_storage.zig").Db;
const store = @import("../../store.zig");
const domain = @import("../../domain.zig");
const support = @import("support.zig");
const s = @import("schema_test.zig");
const check = support.check;
const ok = support.ok;
const JoinTx = store.JoinTx;
const Result = @import("../../../../lib/result.zig").Result;

fn response(arena: Allocator, activation_id: i64, address: i64) !JoinTx.Accepted {
    const fingerprint = try arena.alloc(u8, 32);
    @memset(fingerprint, @intCast(address));
    const nwk: [16]u8 = @splat('n');
    const app: [16]u8 = @splat('a');
    const join_accept: [17]u8 = @splat('j');
    return .{
        .activation_id = support.parse(domain.ActivationId.ofInt64(activation_id)),
        .dev_addr = support.parse(domain.DevAddr.ofInt64(address)),
        .keys = .{
            .network_session_key = try arena.dupe(u8, &nwk),
            .application_session_key = try arena.dupe(u8, &app),
        },
        .next_nwk_addr = address + 1,
        .fingerprint = fingerprint,
        .join_accept_payload = try arena.dupe(u8, &join_accept),
    };
}

const Join = struct {
    arena: Allocator,
    db: *Db,

    fn allocation(self: Join) !JoinTx.Allocation {
        return ok("join allocation", JoinTx.loadAllocation(self.db, self.arena, s.alpha, s.dev_eui));
    }

    fn commit(self: Join, expected_next_nwk_addr: i64, accepted: JoinTx.Accepted) Result(JoinTx.Committed, store.Error) {
        return JoinTx.commit(self.db, self.arena, s.alpha, s.dev_eui, support.eui("fedcba9876543210"), "join-reference", expected_next_nwk_addr, support.parse(domain.CorrelationId.ofInt64(100)), accepted);
    }

    fn events(self: Join) ![]const u8 {
        return support.cells(self.arena, self.db, "SELECT sequence, correlation_id, json_extract(payload_json, " ++
            "'$.activation_id') FROM application_events WHERE tenant_id = 'alpha' " ++
            "AND event_type = 'application.join' ORDER BY sequence", &.{});
    }
};

fn is(result: Result(JoinTx.Committed, store.Error), expected: JoinTx.Committed) bool {
    return result == .ok and result.ok == expected;
}

fn isErr(result: anytype, comptime tag: std.meta.Tag(store.Error)) bool {
    return result == .err and result.err == tag;
}

test "lns_store schema: join storage" {
    var tmp: support.TempPath = .{};
    try tmp.init("join");
    defer tmp.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const first = try response(arena, 11, 1);
    const second = try response(arena, 12, 2);
    {
        var db = try support.openDb(tmp.path);
        defer db.close();
        const j: Join = .{ .arena = arena, .db = &db };
        try db.exec(s.fixture);
        try s.insertSessionKeys(&db);
        const initial = try j.allocation();
        try check("new tenant allocation starts at one", initial.net_id == 0 and initial.next_nwk_addr == 1 and initial.active_dev_addrs.len == 0);
        try check("allocation does not cross tenant boundary", isErr(JoinTx.loadAllocation(&db, arena, s.beta, s.dev_eui), .not_found));
        try check("first join installs activation", is(j.commit(1, first), .installed));
        try check("first join records an application event", std.mem.eql(u8, try j.events(), "1,100,'11';"));
        try check("old activation is inactive", isErr(store.loadSession(&db, arena, s.alpha, s.activation), .not_found));
        try check("allocator advanced after commit", (try j.allocation()).next_nwk_addr == 2);
        _ = try ok("first uplink after join", store.UplinkTx.accept(&db, arena, null, s.alpha, .{ .id = first.activation_id, .expected_version = s.revision(1) }, try s.frame(arena, 0, 101), &.{s.rx}));
        try check("stale allocation rejected", isErr(j.commit(1, second), .stale_activation));
        try db.exec("CREATE TEMP TRIGGER abort_join BEFORE INSERT ON device_activations " ++
            "BEGIN SELECT RAISE(ABORT, 'test'); END");
        try check("activation failure rolls back session replacement", isErr(j.commit(2, second), .unavailable));
        try check("rollback preserved allocator", (try j.allocation()).next_nwk_addr == 2);
    }
    var db = try support.openDb(tmp.path);
    defer db.close();
    const j: Join = .{ .arena = arena, .db = &db };
    try check("replay after restart leaves committed session intact", is(j.commit(2, first), .already_committed));
    const session = try ok("load joined session", store.loadSession(&db, arena, s.alpha, first.activation_id));
    try check("replay preserved accepted uplink counter and allocation", session.version.eql(s.revision(2)) and (try j.allocation()).next_nwk_addr == 2);
    try check("rejected joins and replay added no join events", std.mem.eql(u8, try j.events(), "1,100,'11';"));
    try check("second join replaces activation", is(j.commit(2, second), .installed));
    try check("superseded join cannot reinstall old activation", isErr(j.commit(3, first), .stale_activation));
    try check("second join shares the sequence with the uplink", std.mem.eql(u8, try j.events(), "1,100,'11';3,100,'12';"));
    try db.exec("UPDATE tenant_dev_addr_state SET next_nwk_addr = 33554431 WHERE " ++
        "tenant_id = 'alpha'");
    const wrapped = try j.allocation();
    try check("allocation reports occupied addresses across wraparound", wrapped.active_dev_addrs.len == 1 and wrapped.active_dev_addrs[0].eql(second.dev_addr));
}

// PORT STATUS
// source: test/lns_store/schema_test.ml (lines 904-998)
// todos: 0    confidence: medium
