//! Port of `test/lns_join/client_test.ml`: `lns_join_client` over a Unix
//! socket and in process, timeouts, and Station handoff recovery.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const uv = @import("../../../../lib/uv.zig");
const wire = @import("../../../../lib/thrift/wire.zig");
const transport = @import("../../../../lib/thrift/transport.zig");
const core = @import("../../../../lib/async/async_core.zig");
const uv_runtime = @import("../../../../lib/async/uv_runtime.zig");
const crypto = @import("../../../../lib/lorawan/crypto.zig");
const O = @import("../../../../lib/observability.zig");
const Db = @import("../../../../lib/db/lns_storage.zig").Db;
const Result = @import("../../../../lib/result.zig").Result;
const domain = @import("../../domain.zig");
const join = @import("../../join.zig");
const JC = @import("../../join_client.zig");
const C = join.Commissioning;
const Join = join.Join;
const support = @import("support.zig");
const check = support.check;
const ok = support.ok;

const limits = wire.default_limits;
const tenant = "tenant-a";
const dev_eui = "87654321fedcba98";
const join_eui = "123456789abcdef0";
const app_key: [16]u8 = @splat(0x42);
const boot_id = "client-test";
const fixed_now: i64 = 100;
const empty: O.Context = .empty;
const second_ns = std.time.ns_per_s;

const Env = struct {
    loop_storage: uv.Loop.Storage = undefined,
    loop: uv.Loop = undefined,
    rt: uv_runtime.Runtime = undefined,
    mock: core.MockClock = undefined,

    fn init(self: *Env) !void {
        self.loop = try uv.Loop.init(&self.loop_storage);
        try self.rt.init(self.loop);
        self.mock = .init(&self.rt.queue);
    }

    fn turn(self: *Env) void {
        self.loop.run(.nowait) catch {};
        _ = self.rt.queue.drain();
    }

    fn spin(self: *Env, state: anytype, comptime done: fn (@TypeOf(state)) bool) !void {
        var i: usize = 0;
        while (!done(state)) : (i += 1) {
            if (i > 50_000) return error.TestTimeout;
            self.turn();
            _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 100_000 }, null);
        }
    }

    fn settle(self: *Env) void {
        for (0..50) |_| {
            self.turn();
            _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 100_000 }, null);
        }
    }

    fn deinit(self: *Env) void {
        self.rt.close(null);
        self.loop.run(.default) catch {};
        self.loop.close() catch {};
    }
};

fn Slot(comptime V: type, comptime E: type) type {
    return struct {
        value: ?Result(V, E) = null,

        fn done(context: ?*anyopaque, r: Result(V, E)) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.value = r;
        }

        fn finished(self: *const @This()) bool {
            return self.value != null;
        }
    };
}

/// The blocking calls of the OCaml test: start, then run the loop until
/// the callback ran.
const Api = struct {
    env: *Env,
    client: *JC.Client,
    arena: Allocator,

    fn wait(self: Api, slot: anytype) !@TypeOf(slot.value.?) {
        try self.env.spin(slot, @TypeOf(slot.*).finished);
        return slot.value.?;
    }

    fn submit(self: Api, join_request: Join.JoinRequest) !Result(Join.JoinAccepted, JC.Error) {
        var slot: Slot(Join.JoinAccepted, JC.Error) = .{};
        self.client.handleJoinRequest(self.arena, "join", empty, join_request, &slot, @TypeOf(slot).done);
        return self.wait(&slot);
    }

    fn prepare(self: Api, tenant_id: domain.TenantId, dev: domain.Eui64, join_e: domain.Eui64, key: []const u8) !Result(Join.Credential, JC.CommissioningError) {
        var slot: Slot(Join.Credential, JC.CommissioningError) = .{};
        self.client.prepareCredential(self.arena, empty, "client-prepare", tenant_id, dev, join_e, key, &slot, @TypeOf(slot).done);
        return self.wait(&slot);
    }

    fn activate(self: Api, tenant_id: domain.TenantId, dev: domain.Eui64, credential_ref: []const u8) !Result(Join.Credential, JC.CommissioningError) {
        var slot: Slot(Join.Credential, JC.CommissioningError) = .{};
        self.client.activateCredential(self.arena, empty, "client-activate", tenant_id, dev, credential_ref, &slot, @TypeOf(slot).done);
        return self.wait(&slot);
    }

    fn update(self: Api, tenant_id: domain.TenantId, dev: domain.Eui64, credential_ref: []const u8, join_e: domain.Eui64) !Result(Join.Credential, JC.CommissioningError) {
        var slot: Slot(Join.Credential, JC.CommissioningError) = .{};
        self.client.updateCredentialJoinEui(self.arena, empty, "client-update", tenant_id, dev, credential_ref, join_e, &slot, @TypeOf(slot).done);
        return self.wait(&slot);
    }

    fn deleteDevice(self: Api, request_id: []const u8, tenant_id: domain.TenantId, dev: domain.Eui64, credential_ref: []const u8) !Result(void, JC.CommissioningError) {
        var slot: Slot(void, JC.CommissioningError) = .{};
        self.client.deleteDeviceCredential(self.arena, empty, request_id, tenant_id, dev, credential_ref, &slot, @TypeOf(slot).done);
        return self.wait(&slot);
    }

    fn pending(self: Api, request_id: []const u8, page: Join.PageRequest) !Result(Join.PendingHandoffPage, JC.CommissioningError) {
        var slot: Slot(Join.PendingHandoffPage, JC.CommissioningError) = .{};
        self.client.listPendingHandoffs(self.arena, empty, request_id, page, &slot, @TypeOf(slot).done);
        return self.wait(&slot);
    }

    fn record(self: Api, outcome: Join.HandoffOutcome) !Result(Join.HandoffState, JC.CommissioningError) {
        var slot: Slot(Join.HandoffState, JC.CommissioningError) = .{};
        self.client.recordHandoffOutcome(self.arena, empty, "submitted", outcome, &slot, @TypeOf(slot).done);
        return self.wait(&slot);
    }
};

fn parse(comptime T: type, text: []const u8) T {
    return T.ofString(text) catch unreachable;
}

fn provision(db: *Db, arena: Allocator) ![]const u8 {
    const tenant_id = parse(domain.TenantId, tenant);
    const dev = parse(domain.Eui64, dev_eui);
    const credential = try ok("prepare", C.prepareCredential(db, arena, "prepare", tenant_id, dev, parse(domain.Eui64, join_eui), &app_key));
    _ = try ok("activate", C.activateCredential(db, arena, "activate", tenant_id, dev, credential.credential_ref));
    return credential.credential_ref;
}

fn frame(arena: Allocator, nonce: u16) ![]const u8 {
    const key = try ok("fixture key", crypto.Key.ofString(&app_key));
    var body: [19]u8 = @splat(0);
    std.mem.writeInt(u64, body[1..9], 0x1234_5678_9abc_def0, .little);
    std.mem.writeInt(u64, body[9..17], 0x8765_4321_fedc_ba98, .little);
    std.mem.writeInt(u16, body[17..19], nonce, .little);
    const mic = try ok("fixture MIC", crypto.Join.requestMic(&key, &body));
    return std.mem.concat(arena, u8, &.{ &body, &mic });
}

fn request(arena: Allocator, credential_ref: []const u8, nonce: u16) !Join.JoinRequest {
    return .{
        .tenant_id = tenant,
        .dev_eui = dev_eui,
        .join_eui = join_eui,
        .credential_ref = credential_ref,
        .phy_payload = try frame(arena, nonce),
        .rx1_plan = .{
            .gateway_eui = "0000000000000003",
            .concentrator_tmst = 5_000_000,
            .station_timing = null,
            .frequency_hz = 868_100_000,
            .data_rate = "SF7BW125",
            .coding_rate = "4/5",
            .power_dbm = 16,
            .deadline_monotonic_ms = 500,
        },
        .allocation = .{ .net_id = "000000", .next_nwk_addr = 1, .active_dev_addrs = &.{} },
        .correlation_id = try std.fmt.allocPrint(arena, "uplink-{d}", .{nonce}),
    };
}

fn isRejected(result: Result(Join.JoinAccepted, JC.Error), reason: Join.JoinRejectReason) bool {
    return result == .err and result.err == .rejected and result.err.rejected == reason;
}

/// OCaml record `=` on `joinAccepted`.
fn sameAccept(a: Join.JoinAccepted, b: Join.JoinAccepted) bool {
    const eq = std.mem.eql;
    return eq(u8, a.phy_payload, b.phy_payload) and eq(u8, a.activation_id, b.activation_id) and
        eq(u8, a.dev_addr, b.dev_addr) and eq(u8, a.nwk_s_key, b.nwk_s_key) and eq(u8, a.app_s_key, b.app_s_key) and
        eq(u8, a.handoff_id, b.handoff_id) and a.next_nwk_addr == b.next_nwk_addr and a.replayed == b.replayed;
}

fn expectReplay(first: Join.JoinAccepted, reply: Join.JoinAccepted) !void {
    var copy = reply;
    copy.replayed = false;
    try check("duplicate retains original response bytes and identity", reply.replayed and sameAccept(copy, first));
}

fn pendingIs(db: *Db, expected: i64) bool {
    return switch (C.pendingCount(db)) {
        .ok => |n| n == expected,
        .err => false,
    };
}

const Pair = struct { first: Join.JoinAccepted, later: Join.JoinAccepted };

fn scenarios(api: Api, db: *Db, credential_ref: []const u8) !Pair {
    const first = try request(api.arena, credential_ref, 7);
    var bad = first;
    const bad_frame = try api.arena.dupe(u8, first.phy_payload);
    bad_frame[22] ^= 1;
    bad.phy_payload = bad_frame;
    try check("bad MIC", isRejected(try api.submit(bad), .BAD_MIC));
    try check("bad MIC created no handoff", pendingIs(db, 0));
    var addresses: [32][]const u8 = undefined;
    for (&addresses, 1..) |*a, i| a.* = try std.fmt.allocPrint(api.arena, "{x:0>8}", .{i});
    var full = first;
    full.allocation.active_dev_addrs = &addresses;
    try check("address exhaustion", isRejected(try api.submit(full), .ADDRESS_EXHAUSTED));
    try check("address exhaustion created no handoff", pendingIs(db, 0));
    const accepted = try ok("same nonce succeeds on first authenticated free join", try api.submit(first));
    try check("first join allocated first address", !accepted.replayed and std.mem.eql(u8, accepted.dev_addr, "00000001"));
    const activation = try domain.ActivationId.ofString(accepted.activation_id);
    var buf: [@import("../../domain/positive_int64.zig").max_text_length]u8 = undefined;
    try check("activation ID is canonical", std.mem.eql(u8, activation.toString(&buf), accepted.activation_id));
    const page = try ok("list pending handoffs", try api.pending("pending", .{ .limit = 1, .cursor = null }));
    if (page.handoffs.len != 1) return error.ExpectedOnePendingHandoff;
    try check("pending handoff has the join activation ID", std.mem.eql(u8, page.handoffs[0].activation_id, accepted.activation_id));
    const submitted = try ok("record submitted handoff", try api.record(.{ .tenant_id = tenant, .handoff_id = accepted.handoff_id, .status = .SUBMITTED, .tx_ack_code = null }));
    try check("submitted handoff was applied", submitted.applied);
    var retry = first;
    retry.allocation.next_nwk_addr = 32;
    try expectReplay(accepted, try ok("duplicate", try api.submit(retry)));
    try check("lower nonce", isRejected(try api.submit(try request(api.arena, credential_ref, 6)), .DEV_NONCE_NOT_INCREASING));
    const later = try ok("higher nonce", try api.submit(try request(api.arena, credential_ref, 8)));
    try check("previously accepted nonce", isRejected(try api.submit(first), .DEV_NONCE_NOT_INCREASING));
    try check("only fresh joins created handoffs", pendingIs(db, 2));
    return .{ .first = accepted, .later = later };
}

fn testCommissioning(api: Api) !void {
    const tenant_id = parse(domain.TenantId, tenant);
    const dev = parse(domain.Eui64, "1111111111111111");
    const join_e = parse(domain.Eui64, join_eui);
    const short = try api.prepare(tenant_id, dev, join_e, "short");
    try check("invalid AppKey reports field", short == .err and short.err == .invalid_argument and
        std.mem.eql(u8, short.err.invalid_argument.field, "credential.app_key"));
    const prepared = try ok("prepare via client", try api.prepare(tenant_id, dev, join_e, &app_key));
    try check("credential is prepared", prepared.state == .PREPARED);
    const credential_ref = prepared.credential_ref;
    const foreign = try api.activate(parse(domain.TenantId, "other"), dev, credential_ref);
    try check("cross-tenant activation must report not found", foreign == .err and foreign.err == .not_found);
    const active = try ok("activate via client", try api.activate(tenant_id, dev, credential_ref));
    try check("credential is active", active.state == .ACTIVE);
    const new_join_eui = parse(domain.Eui64, "2222222222222222");
    const updated = try ok("change JoinEUI", try api.update(tenant_id, dev, credential_ref, new_join_eui));
    try check("update preserves active credential", std.mem.eql(u8, updated.credential_ref, credential_ref) and
        std.mem.eql(u8, updated.join_eui, "2222222222222222") and std.meta.eql(updated.activated_at, active.activated_at));
    const renamed = try ok("replay JoinEUI update", try api.update(tenant_id, dev, credential_ref, new_join_eui));
    try check("JoinEUI replay keeps original result", std.mem.eql(u8, renamed.join_eui, updated.join_eui));
    const reused = try api.update(tenant_id, dev, credential_ref, join_e);
    try check("changed JoinEUI conflicts on request ID reuse", reused == .err and reused.err == .conflict and
        std.mem.eql(u8, reused.err.conflict, "request_id_reused"));
    const replay = try ok("prepare replay", try api.prepare(tenant_id, dev, join_e, &app_key));
    try check("prepare replay keeps original state and credential", std.mem.eql(u8, credential_ref, replay.credential_ref) and
        std.mem.eql(u8, replay.join_eui, join_eui) and replay.state == .PREPARED);
    try ok("delete via client", try api.deleteDevice("client-delete", tenant_id, dev, credential_ref));
    try ok("delete replay", try api.deleteDevice("client-delete", tenant_id, dev, credential_ref));
    const again = try api.deleteDevice("client-delete-again", tenant_id, dev, credential_ref);
    try check("new delete must report not found", again == .err and again.err == .not_found);
}

/// Each database issues its own opaque activation and handoff IDs.
fn checkEquivalent(a: Join.JoinAccepted, b: Join.JoinAccepted) !void {
    var copy = a;
    copy.activation_id = b.activation_id;
    copy.handoff_id = b.handoff_id;
    try check("socket and development replies have the same radio and allocation data", sameAccept(copy, b));
}

var servers_done: usize = 0;

fn onServerDone(_: *transport.Server) void {
    servers_done += 1;
}

fn serversDone(n: usize) bool {
    return servers_done >= n;
}

/// Cancel `server`, wait until it is freed, then close its listener.
fn stopServer(env: *Env, server: *transport.Server, listener: *transport.Listener) void {
    const target = servers_done + 1;
    server.cancel(onServerDone);
    env.spin(target, serversDone) catch {};
    listener.close(null);
    env.settle();
}

/// OCaml `with_server`: the JoinService over `path` for `db` on this loop.
const Served = struct {
    handler: join.Service.Handler,
    dispatcher: join.Service.Dispatcher = undefined,
    sync: wire.Rpc.Dispatch = undefined,
    listener: *transport.Listener = undefined,
    server: *transport.Server = undefined,

    fn start(self: *Served, env: *Env, path: []const u8) !void {
        self.dispatcher = join.Service.dispatcher(limits, &self.handler);
        self.sync = self.dispatcher.dispatch();
        self.listener = try transport.listenUnix(testing.allocator, env.loop, path, 4);
        self.server = try transport.Server.start(testing.allocator, env.loop, env.rt.clock(), .{ .limits = limits }, self.listener, .fromSync(&self.sync));
    }

    fn stop(self: *Served, env: *Env) void {
        stopServer(env, self.server, self.listener);
    }
};

test "lns_join client: Unix socket and in-process development" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root: support.TempPath = .{};
    try root.init("client");
    defer root.deinit();
    const path = try std.fmt.allocPrint(arena, "{s}/join.sock", .{root.dir});
    const db_path = try std.fmt.allocPrint(arena, "{s}/socket.db", .{root.dir});
    const dev_path = try std.fmt.allocPrint(arena, "{s}/development.db", .{root.dir});
    defer for ([_][]const u8{ db_path, dev_path }) |p| {
        for ([_][]const u8{ "", "-wal", "-shm" }) |suffix| {
            const z = std.fmt.allocPrintSentinel(arena, "{s}{s}", .{ p, suffix }, 0) catch continue;
            _ = std.c.unlink(z);
        }
    };
    var env: Env = .{};
    try env.init();
    defer env.deinit();
    const now = C.Clock.fixed(&fixed_now);

    const socket_client = try JC.Client.unixSocket(testing.allocator, env.loop, env.rt.clock(), second_ns, path);
    defer socket_client.destroy();
    const socket_api: Api = .{ .env = &env, .client = socket_client, .arena = arena };

    var credential_ref: []const u8 = undefined;
    var first: Pair = undefined;
    {
        var db = try support.openDb(db_path);
        defer db.close();
        credential_ref = try provision(&db, arena);
        var served: Served = .{ .handler = .{ .observer = O.noop, .boot_id = boot_id, .clock = now, .db = &db } };
        try served.start(&env, path);
        defer served.stop(&env);
        try testCommissioning(socket_api);
        first = try scenarios(socket_api, &db, credential_ref);
    }
    const latest = try request(arena, credential_ref, 8);
    const stopped = try socket_api.submit(latest);
    try check("call with server stopped reports unavailable", stopped == .err and stopped.err == .unavailable);
    {
        var db = try support.openDb(db_path);
        defer db.close();
        var served: Served = .{ .handler = .{ .observer = O.noop, .boot_id = boot_id, .clock = now, .db = &db } };
        try served.start(&env, path);
        defer served.stop(&env);
        try expectReplay(first.later, try ok("same client after server restart", try socket_api.submit(latest)));
    }
    var db = try support.openDb(dev_path);
    defer db.close();
    const dev_ref = try provision(&db, arena);
    const client = try JC.Client.inProcessForDevelopment(testing.allocator, env.rt.clock(), second_ns, O.noop, boot_id, now, &db);
    defer client.destroy();
    const api: Api = .{ .env = &env, .client = client, .arena = arena };
    try testCommissioning(api);
    const other = try scenarios(api, &db, dev_ref);
    try checkEquivalent(first.first, other.first);
    try checkEquivalent(first.later, other.later);
}

/// A server that never answers (OCaml: the mock flow's stalled read).
const Stall = struct {
    arrived: bool = false,

    fn startCall(ctx: *const anyopaque, _: *transport.Call) void {
        const self: *Stall = @ptrCast(@alignCast(@constCast(ctx)));
        self.arrived = true;
    }

    fn isArrived(self: *const Stall) bool {
        return self.arrived;
    }
};

fn testTimeout(during_exchange: bool) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root: support.TempPath = .{};
    try root.init("client-timeout");
    defer root.deinit();
    const path = try std.fmt.allocPrint(arena, "{s}/join.sock", .{root.dir});
    var env: Env = .{};
    try env.init();
    defer env.deinit();

    var stall: Stall = .{};
    var listener: ?*transport.Listener = null;
    var server: ?*transport.Server = null;
    if (during_exchange) {
        listener = try transport.listenUnix(testing.allocator, env.loop, path, 4);
        server = try transport.Server.start(testing.allocator, env.loop, env.rt.clock(), .{ .limits = limits }, listener.?, .{ .ctx = &stall, .start = Stall.startCall });
    }
    defer if (server) |s| stopServer(&env, s, listener.?);
    const client = try JC.Client.unixSocket(testing.allocator, env.loop, env.mock.clock(), 125 * std.time.ns_per_ms, path);
    defer client.destroy();
    var slot: Slot(Join.JoinAccepted, JC.Error) = .{};
    client.handleJoinRequest(arena, "join", empty, try request(arena, "fixture", 7), &slot, @TypeOf(slot).done);
    // Advance once the call is waiting: on the reply, or (no server) before
    // the loop has even reported the connection attempt.
    if (during_exchange) try env.spin(&stall, Stall.isArrived);
    env.mock.advance(125 * std.time.ns_per_ms);
    // Run the budget task before libuv reports anything about the
    // connection: the budget expires while connecting (OCaml: a stalled
    // connect) or while awaiting the reply.
    _ = env.rt.queue.drain();
    try env.spin(&slot, @TypeOf(slot).finished);
    const label = if (during_exchange) "timeout includes waiting for the reply" else "timeout includes connecting";
    try check(label, slot.value.? == .err and slot.value.?.err == .timeout);
    env.settle();
}

test "lns_join client: timeout includes connecting" {
    try testTimeout(false);
}

test "lns_join client: timeout includes waiting for the reply" {
    try testTimeout(true);
}

test "lns_join client: Station handoff survives restart" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp: support.TempPath = .{};
    try tmp.init("client-station");
    defer tmp.deinit();
    var env: Env = .{};
    try env.init();
    defer env.deinit();
    const now = C.Clock.fixed(&fixed_now);

    const station_timing = try arena.create(Join.StationRx1Timing);
    station_timing.* = .{ .xtime = std.math.maxInt(i64), .rctx = std.math.minInt(i64), .rx_delay_s = 5 };
    var plan: Join.Rx1Plan = undefined;
    var accepted: Join.JoinAccepted = undefined;
    {
        var db = try support.openDb(tmp.path);
        defer db.close();
        const client = try JC.Client.inProcessForDevelopment(testing.allocator, env.mock.clock(), second_ns, O.noop, boot_id, now, &db);
        defer client.destroy();
        const api: Api = .{ .env = &env, .client = client, .arena = arena };
        const first = try request(arena, try provision(&db, arena), 7);
        plan = first.rx1_plan;
        plan.concentrator_tmst = -1;
        plan.station_timing = station_timing;
        const short_delay = try arena.create(Join.StationRx1Timing);
        short_delay.* = station_timing.*;
        short_delay.rx_delay_s = 1;
        var conflicting = plan;
        conflicting.concentrator_tmst = 42;
        var missing = plan;
        missing.station_timing = null;
        var delayed = plan;
        delayed.station_timing = short_delay;
        for ([_]Join.Rx1Plan{ conflicting, missing, delayed }) |rx1_plan| {
            var invalid = first;
            invalid.rx1_plan = rx1_plan;
            try check("invalid Station timing is rejected before committing", (try api.submit(invalid)) == .err and pendingIs(&db, 0));
        }
        var station = first;
        station.rx1_plan = plan;
        accepted = try ok("accept Station join", try api.submit(station));
    }
    var db = try support.openDb(tmp.path);
    defer db.close();
    const client = try JC.Client.inProcessForDevelopment(testing.allocator, env.mock.clock(), second_ns, O.noop, boot_id, now, &db);
    defer client.destroy();
    const api: Api = .{ .env = &env, .client = client, .arena = arena };
    const page = try ok("recover Station handoff using the join RPC", try api.pending("station-recovery", .{ .limit = 1, .cursor = null }));
    if (page.handoffs.len != 1) return error.ExpectedOnePendingStationHandoff;
    const handoff = page.handoffs[0];
    const got = handoff.rx1_plan;
    const timing = got.station_timing orelse return error.MissingStationTiming;
    try check("Station handoff retains the committed timing, bytes and ID", std.mem.eql(u8, got.gateway_eui, plan.gateway_eui) and
        got.concentrator_tmst == plan.concentrator_tmst and got.frequency_hz == plan.frequency_hz and
        std.mem.eql(u8, got.data_rate, plan.data_rate) and std.mem.eql(u8, got.coding_rate.?, plan.coding_rate.?) and
        got.power_dbm == plan.power_dbm and got.deadline_monotonic_ms == plan.deadline_monotonic_ms and
        std.meta.eql(timing.*, station_timing.*) and
        std.mem.eql(u8, handoff.phy_payload, accepted.phy_payload) and std.mem.eql(u8, handoff.handoff_id, accepted.handoff_id));
}

// PORT STATUS
// source: test/lns_join/client_test.ml
// todos: 0    confidence: medium
// note: Eio_mock net → a real Unix socket (no listener for the connect
//       case; a server that never answers for the exchange case) with the
//       client on a `core.MockClock`; blocking calls → `Api`, which runs
//       the loop until the callback ran
