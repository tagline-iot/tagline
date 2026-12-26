//! Port of `test/lns_join/service_test.ml`: the JoinService contract
//! through `tagline-lns-join` (spawned like dune's `%{exe:...}`), and the
//! handoff deadlines against an in-process dispatcher with a fixed clock.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const uv = @import("../../../../lib/uv.zig");
const wire = @import("../../../../lib/thrift/wire.zig");
const transport = @import("../../../../lib/thrift/transport.zig");
const uv_runtime = @import("../../../../lib/async/uv_runtime.zig");
const crypto = @import("../../../../lib/lorawan/crypto.zig");
const O = @import("../../../../lib/observability.zig");
const Db = @import("../../../../lib/db/lns_storage.zig").Db;
const join = @import("../../join.zig");
const C = join.Commissioning;
const Join = join.Join;
const Rpc = Join.JoinService;
const support = @import("support.zig");
const check = support.check;
const ok = support.ok;
const executable: []const u8 = @import("lns_test_paths").lns_join_exe;

const limits = wire.default_limits;
const T = transport.Error;

const tenant = "tenant-a";
const dev_eui = "87654321fedcba98";
const join_eui = "123456789abcdef0";
const app_key: [16]u8 = @splat(0x42);

/// One libuv loop with the real runtime clock.
const Env = struct {
    loop_storage: uv.Loop.Storage = undefined,
    loop: uv.Loop = undefined,
    rt: uv_runtime.Runtime = undefined,

    fn init(self: *Env) !void {
        self.loop = try uv.Loop.init(&self.loop_storage);
        try self.rt.init(self.loop);
    }

    fn turn(self: *Env) void {
        self.loop.run(.nowait) catch {};
        _ = self.rt.queue.drain();
    }

    /// Runs the loop until `done(ctx)` (ten seconds at most, like the
    /// OCaml `Timeout.seconds clock 10.`).
    fn spin(self: *Env, state: anytype, comptime done: fn (@TypeOf(state)) bool) !void {
        var i: usize = 0;
        while (!done(state)) : (i += 1) {
            if (i > 100_000) return error.TestTimeout;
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

/// The generated client's transport: runs the loop until the exchange
/// completes (the fiber's blocking `Thrift_eio.Client.call`).
const Sync = struct {
    env: *Env,
    client: *transport.Client,

    const Waiter = struct {
        exchange: transport.Client.Exchange,
        arena: Allocator,
        result: ?(Allocator.Error!wire.Result([]const u8, T)) = null,

        fn done(exchange: *transport.Client.Exchange, r: wire.Result([]const u8, T)) void {
            const w: *Waiter = @fieldParentPtr("exchange", exchange);
            w.result = switch (r) {
                .ok => |bytes| if (w.arena.dupe(u8, bytes)) |copy| .{ .ok = copy } else |e| e,
                .err => |e| .{ .err = e },
            };
        }

        fn finished(w: *const Waiter) bool {
            return w.result != null;
        }
    };

    pub fn call(self: Sync, a: Allocator, request: []const u8) Allocator.Error!wire.Result([]const u8, T) {
        var w: Waiter = .{ .exchange = .{ .request = request, .on_done = Waiter.done }, .arena = a };
        self.client.call(&w.exchange);
        self.env.spin(&w, Waiter.finished) catch return .{ .err = .timeout };
        return w.result.?;
    }
};

fn ctx(arena: Allocator, request_id: []const u8) !*const Join.RequestContext {
    const value = try arena.create(Join.RequestContext);
    value.* = .{ .request_id = request_id };
    return value;
}

fn box(arena: Allocator, value: anytype) !*const @TypeOf(value) {
    const p = try arena.create(@TypeOf(value));
    p.* = value;
    return p;
}

fn frame(arena: Allocator, nonce: u16) ![]const u8 {
    const key = try ok("fixture key", crypto.Key.ofString(&app_key));
    var message: [19]u8 = @splat(0);
    std.mem.writeInt(u64, message[1..9], 0x1234_5678_9abc_def0, .little);
    std.mem.writeInt(u64, message[9..17], 0x8765_4321_fedc_ba98, .little);
    std.mem.writeInt(u16, message[17..19], nonce, .little);
    const mic = try ok("fixture MIC", crypto.Join.requestMic(&key, &message));
    return std.mem.concat(arena, u8, &.{ &message, &mic });
}

/// The RPCs of the OCaml test over one connection.
const Calls = struct {
    arena: Allocator,
    sync: Sync,

    fn health(self: Calls) !Join.JoinHealth {
        return ok("health RPC", try Rpc.Client.health(T, self.arena, limits, self.sync, false, 1, .{ .ctx = try ctx(self.arena, "health") }));
    }

    fn prepare(self: Calls) !Join.Credential {
        return ok("prepare RPC", try Rpc.Client.prepareCredential(T, self.arena, limits, self.sync, false, 2, .{
            .ctx = try ctx(self.arena, "prepare"),
            .credential = try box(self.arena, Join.CredentialPrepare{ .tenant_id = tenant, .dev_eui = dev_eui, .join_eui = join_eui, .app_key = &app_key }),
        }));
    }

    fn activate(self: Calls, credential_ref: []const u8) !Join.Credential {
        return ok("activate RPC", try Rpc.Client.activateCredential(T, self.arena, limits, self.sync, false, 3, .{
            .ctx = try ctx(self.arena, "activate"),
            .tenant_id = tenant,
            .dev_eui = dev_eui,
            .credential_ref = credential_ref,
        }));
    }

    fn join(self: Calls, credential_ref: []const u8, deadline: i64, net_id: []const u8, nonce: u16) !wire.Result(Join.JoinAccepted, wire.Rpc.ClientError(Rpc.handleJoinRequest_exception, T)) {
        return Rpc.Client.handleJoinRequest(T, self.arena, limits, self.sync, false, 4, .{
            .ctx = try ctx(self.arena, "join"),
            .request = try box(self.arena, Join.JoinRequest{
                .tenant_id = tenant,
                .dev_eui = dev_eui,
                .join_eui = join_eui,
                .credential_ref = credential_ref,
                .phy_payload = try frame(self.arena, nonce),
                .rx1_plan = .{
                    .gateway_eui = "0000000000000003",
                    .concentrator_tmst = 5_000_000,
                    .station_timing = null,
                    .frequency_hz = 868_100_000,
                    .data_rate = "SF7BW125",
                    .coding_rate = "4/5",
                    .power_dbm = 16,
                    .deadline_monotonic_ms = deadline,
                },
                .allocation = .{ .net_id = net_id, .next_nwk_addr = nonce, .active_dev_addrs = &.{} },
                .correlation_id = try std.fmt.allocPrint(self.arena, "uplink-{d}", .{nonce}),
            }),
        });
    }

    fn pending(self: Calls, cursor: ?[]const u8, limit: ?i32) !wire.Result(Join.PendingHandoffPage, wire.Rpc.ClientError(Rpc.listPendingHandoffs_exception, T)) {
        return Rpc.Client.listPendingHandoffs(T, self.arena, limits, self.sync, false, 5, .{
            .ctx = try ctx(self.arena, "pending"),
            .page = try box(self.arena, Join.PageRequest{ .limit = limit, .cursor = cursor }),
        });
    }

    fn outcome(self: Calls, tenant_id: []const u8, tx_ack_code: ?[]const u8, handoff_id: []const u8, status: Join.HandoffStatus) !wire.Result(Join.HandoffState, wire.Rpc.ClientError(Rpc.recordHandoffOutcome_exception, T)) {
        return Rpc.Client.recordHandoffOutcome(T, self.arena, limits, self.sync, false, 7, .{
            .ctx = try ctx(self.arena, "outcome"),
            .outcome = try box(self.arena, Join.HandoffOutcome{ .tenant_id = tenant_id, .handoff_id = handoff_id, .status = status, .tx_ack_code = tx_ack_code }),
        });
    }

    fn expectOutcome(self: Calls, tx_ack_code: ?[]const u8, id: []const u8, reported: Join.HandoffStatus, expected: Join.HandoffStatus, applied: bool) !void {
        const state = try ok("record outcome RPC", try self.outcome(tenant, tx_ack_code, id, reported));
        try check("outcome returns the stored state and applied flag", std.mem.eql(u8, state.handoff_id, id) and state.status == expected and state.applied == applied);
    }

    fn deleteCredential(self: Calls, credential_ref: []const u8) !wire.Result(void, wire.Rpc.ClientError(Rpc.deleteCredential_exception, T)) {
        return Rpc.Client.deleteCredential(T, self.arena, limits, self.sync, false, 6, .{
            .ctx = try ctx(self.arena, "delete"),
            .tenant_id = tenant,
            .dev_eui = dev_eui,
            .credential_ref = credential_ref,
        });
    }
};

fn oneHandoff(page: Join.PendingHandoffPage) !Join.PendingHandoff {
    if (page.handoffs.len != 1) return error.ExpectedOneHandoff;
    return page.handoffs[0];
}

// ------------------------------------------------------------ processes

const Process = struct {
    pid: std.c.pid_t,

    /// fork + execve; everything the child touches is prepared first.
    fn spawn(argv: [*:null]const ?[*:0]const u8, quiet: bool) !Process {
        const pid = std.c.fork();
        if (pid < 0) return error.Fork;
        if (pid == 0) {
            if (quiet) {
                const fd = std.c.open("/dev/null", .{ .ACCMODE = .WRONLY });
                if (fd >= 0) _ = std.c.dup2(fd, std.posix.STDERR_FILENO);
            }
            _ = std.c.execve(argv[0].?, argv, std.c.environ);
            std.c._exit(127);
        }
        return .{ .pid = pid };
    }

    fn exitCode(status: c_int) ?u8 {
        const s: u32 = @bitCast(status);
        return if (s & 0x7f == 0) @intCast((s >> 8) & 0xff) else null;
    }

    /// `Eio.Process.await`: the exit code, or null when signalled.
    fn wait(self: Process) ?u8 {
        var status: c_int = 0;
        while (std.c.waitpid(self.pid, &status, 0) < 0) {}
        return exitCode(status);
    }

    fn exited(self: Process) bool {
        var status: c_int = 0;
        return std.c.waitpid(self.pid, &status, std.c.W.NOHANG) == self.pid;
    }
};

fn permissions(path: [*:0]const u8) ?u32 {
    const linux = std.os.linux;
    var buf: linux.Statx = undefined;
    if (std.c.statx(linux.AT.FDCWD, path, linux.AT.SYMLINK_NOFOLLOW, .{ .MODE = true }, &buf) != 0) return null;
    return buf.mode & 0o777;
}

const Paths = struct {
    tmp: support.TempPath = .{},
    socket: [:0]const u8 = "",
    argv: [6:null]?[*:0]const u8 = @splat(null),

    fn init(self: *Paths, arena: Allocator) !void {
        try self.tmp.init("service");
        self.socket = try std.fmt.allocPrintSentinel(arena, "{s}/join.sock", .{self.tmp.dir}, 0);
        const exe = try arena.dupeSentinel(u8, executable, 0);
        self.argv = .{ exe, "--socket", self.socket, "--db", self.tmp.path, null };
    }

    fn deinit(self: *Paths) void {
        _ = std.c.unlink(self.socket);
        self.tmp.deinit();
    }
};

const Served = struct { env: *Env, client: *transport.Client, process: Process };

/// OCaml `with_server`: spawn, wait for the 0600 socket, connect, run
/// `body`, then SIGTERM with the connection still open.
fn withServer(arena: Allocator, env: *Env, paths: *const Paths, body_ctx: anytype, comptime body: anytype) !void {
    const process = try Process.spawn(&paths.argv, false);
    var waited: usize = 0;
    while (permissions(paths.socket) != 0o600) : (waited += 1) {
        if (process.exited()) return error.JoinServiceExitedBeforeBindingItsSocket;
        if (waited > 10_000) {
            _ = std.c.kill(process.pid, std.posix.SIG.KILL);
            _ = process.wait();
            return error.TestTimeout;
        }
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 1_000_000 }, null);
    }
    const client = try transport.Client.connect(testing.allocator, env.loop, env.rt.clock(), paths.socket, .{ .limits = limits, .timeout_ns = 10 * std.time.ns_per_s });
    const calls: Calls = .{ .arena = arena, .sync = .{ .env = env, .client = client } };
    const result = body(body_ctx, calls);
    // Leave the RPC connection open when sending SIGTERM.
    _ = std.c.kill(process.pid, std.posix.SIG.TERM);
    const code = process.wait();
    client.destroy();
    env.settle();
    try result;
    try check("join service exits cleanly", code != null and code.? == 0);
    try check("SIGTERM removes the socket", permissions(paths.socket) == null);
}

fn markNonReplayable(path: []const u8, expired: []const u8, previous_boot: []const u8) !void {
    var db = try support.openSql(path);
    defer db.close();
    try db.run("UPDATE join_accept_handoffs SET deadline_monotonic_ms = 1 WHERE " ++
        "tenant_id = ? AND id = ?", &.{ Db.text(tenant), Db.text(expired) });
    try db.run("UPDATE join_accept_handoffs SET boot_id = 'previous-boot' WHERE " ++
        "tenant_id = ? AND id = ?", &.{ Db.text(tenant), Db.text(previous_boot) });
}

fn isRejected(result: anytype, reason: Join.JoinRejectReason) bool {
    return result == .err and result.err == .declared and result.err.declared == .rejected and result.err.declared.rejected.reason == reason;
}

fn sameAccept(a: Join.JoinAccepted, b: Join.JoinAccepted) bool {
    const eq = std.mem.eql;
    return eq(u8, a.phy_payload, b.phy_payload) and eq(u8, a.activation_id, b.activation_id) and
        eq(u8, a.dev_addr, b.dev_addr) and eq(u8, a.nwk_s_key, b.nwk_s_key) and eq(u8, a.app_s_key, b.app_s_key) and
        eq(u8, a.handoff_id, b.handoff_id) and a.next_nwk_addr == b.next_nwk_addr and a.replayed == b.replayed;
}

const First = struct {
    credential_ref: []const u8 = "",
    deadline: i64 = 0,
    first: Join.JoinAccepted = undefined,
    second: Join.JoinAccepted = undefined,
    expired: Join.JoinAccepted = undefined,
    previous_boot: Join.JoinAccepted = undefined,
    cursor: []const u8 = "",
    db_path: [:0]const u8 = "",

    fn accept(self: *First, calls: Calls, net_id: []const u8, offset: i64, nonce: u16) !Join.JoinAccepted {
        return ok("join RPC", try calls.join(self.credential_ref, self.deadline + offset, net_id, nonce));
    }

    fn run(self: *First, calls: Calls) !void {
        const health = try calls.health();
        try check("healthy empty database", health.state == .OK and health.storage == .OK and health.server_time > 0 and
            health.monotonic_now_ms > 0 and health.pending_handoffs != null and health.pending_handoffs.? == 0);
        try check("database permissions", permissions(self.db_path) == 0o600);
        self.deadline = health.monotonic_now_ms + 60_000;
        const prepared = try calls.prepare();
        self.credential_ref = prepared.credential_ref;
        try check("prepare returns metadata", prepared.state == .PREPARED);
        try check("prepared credentials cannot join", isRejected(try calls.join(self.credential_ref, self.deadline, "000000", 2), .CREDENTIAL_NOT_ACTIVE));
        try check("activated credential", (try calls.activate(self.credential_ref)).state == .ACTIVE);
        self.expired = try self.accept(calls, "000000", 2, 2);
        self.previous_boot = try self.accept(calls, "000000", 3, 3);
        self.first = try self.accept(calls, "8e1381", 0, 4);
        const key = try ok("fixture key", crypto.Key.ofString(&app_key));
        const expected = try ok("fixture session keys", crypto.Join.deriveSessionKeys(&key, 3, 0x8e1381, 4));
        try check("service derives keys with the configured NetID", std.mem.eql(u8, self.first.nwk_s_key, expected.nwk_s_key.unsafeBytes()) and
            std.mem.eql(u8, self.first.app_s_key, expected.app_s_key.unsafeBytes()));
        self.second = try self.accept(calls, "000000", 1, 5);
        const page = try ok("first pending page", try calls.pending(null, 1));
        try check("pending sorted by deadline", std.mem.eql(u8, (try oneHandoff(page)).handoff_id, self.first.handoff_id));
        self.cursor = page.next_cursor orelse return error.MissingCursor;
    }

    fn restart(self: *First, calls: Calls) !void {
        try check("startup expires old and previous-boot handoffs", (try calls.health()).pending_handoffs == 2);
        try calls.expectOutcome(null, self.expired.handoff_id, .SUBMITTED, .TIMEOUT, false);
        try calls.expectOutcome(null, self.previous_boot.handoff_id, .REJECTED, .TIMEOUT, false);
        const page = try ok("pending handoffs after restart", try calls.pending(null, null));
        try check("pending list excludes expired and previous-boot rows", page.handoffs.len == 2 and
            std.mem.eql(u8, page.handoffs[0].handoff_id, self.first.handoff_id) and
            std.mem.eql(u8, page.handoffs[1].handoff_id, self.second.handoff_id) and page.next_cursor == null);
        const resumed = try ok("cursor survives service restart", try calls.pending(self.cursor, 1));
        const handoff = try oneHandoff(resumed);
        try check("handoff retains the frame and RX1 plan", std.mem.eql(u8, handoff.handoff_id, self.second.handoff_id) and
            std.mem.eql(u8, handoff.phy_payload, self.second.phy_payload) and
            std.mem.eql(u8, handoff.activation_id, self.second.activation_id) and
            std.mem.eql(u8, handoff.tenant_id, tenant) and
            handoff.rx1_plan.deadline_monotonic_ms == self.deadline + 1 and
            handoff.status == .PLANNED and resumed.next_cursor == null);
        const tampered = try calls.pending(try std.mem.concat(calls.arena, u8, &.{ self.cursor, "x" }), 1);
        try check("tampered cursor is rejected", tampered == .err and tampered.err == .declared and tampered.err.declared == .invalid and
            std.mem.eql(u8, tampered.err.declared.invalid.field, "page.cursor"));
        try check("lower nonce is rejected after restart", isRejected(try calls.join(self.credential_ref, self.deadline, "000000", 4), .DEV_NONCE_NOT_INCREASING));
        var replay = try ok("duplicate join after restart", try calls.join(self.credential_ref, self.deadline, "000000", 5));
        const replayed = replay.replayed;
        replay.replayed = false;
        try check("duplicate keeps the committed reply", replayed and sameAccept(replay, self.second));
        const blocked = try calls.deleteCredential(self.credential_ref);
        try check("pending handoffs block deletion", blocked == .err and blocked.err == .declared and blocked.err.declared == .in_use and
            for (blocked.err.declared.in_use.dependents) |r| {
                if (std.mem.eql(u8, r.id, self.first.handoff_id)) break true;
            } else false);
        try calls.expectOutcome(null, self.first.handoff_id, .SUBMITTED, .SUBMITTED, true);
        try calls.expectOutcome("NONE", self.first.handoff_id, .ACCEPTED, .ACCEPTED, true);
        try calls.expectOutcome(null, self.second.handoff_id, .REJECTED, .REJECTED, true);
    }

    fn terminal(self: *First, calls: Calls) !void {
        try check("terminal outcomes survive restart", (try calls.health()).pending_handoffs == 0);
        try calls.expectOutcome("TOO_LATE", self.first.handoff_id, .REJECTED, .ACCEPTED, false);
        try calls.expectOutcome(null, self.second.handoff_id, .TIMEOUT, .REJECTED, false);
        try ok("terminal handoffs release credential deletion", try calls.deleteCredential(self.credential_ref));
    }
};

test "lns_join service: tagline-lns-join process" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var paths: Paths = .{};
    try paths.init(arena);
    defer paths.deinit();
    var env: Env = .{};
    try env.init();
    defer env.deinit();

    _ = std.c.chmod(paths.tmp.dir.ptr, 0o750);
    const refused = try Process.spawn(&paths.argv, true);
    const code = refused.wait();
    try check("refuse a non-private directory", code != null and code.? != 0);
    try check("database open did not change socket directory mode", permissions(paths.tmp.dir.ptr) == 0o750);
    _ = std.c.chmod(paths.tmp.dir.ptr, 0o700);

    var state: First = .{ .db_path = paths.tmp.path };
    try withServer(arena, &env, &paths, &state, First.run);
    try markNonReplayable(paths.tmp.path, state.expired.handoff_id, state.previous_boot.handoff_id);
    try withServer(arena, &env, &paths, &state, First.restart);
    try withServer(arena, &env, &paths, &state, First.terminal);
}

// ------------------------------------------------------------ deadlines

fn onServerDone(_: *transport.Server) void {}

test "lns_join service: handoff deadlines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var paths: Paths = .{};
    try paths.init(arena);
    defer paths.deinit();
    var env: Env = .{};
    try env.init();
    defer env.deinit();

    var db = try support.openDb(paths.tmp.path);
    defer db.close();
    var now: i64 = 100;
    const boot_id = "test-boot";
    var handler: join.Service.Handler = .{ .observer = O.noop, .boot_id = boot_id, .clock = C.Clock.fixed(&now), .db = &db };
    const dispatcher = join.Service.dispatcher(limits, &handler);
    const sync = dispatcher.dispatch();
    const listener = try transport.listenUnix(testing.allocator, env.loop, paths.socket, 4);
    const server = try transport.Server.start(testing.allocator, env.loop, env.rt.clock(), .{ .limits = limits }, listener, .fromSync(&sync));
    defer {
        server.cancel(onServerDone);
        listener.close(null);
        env.settle();
    }
    const client = try transport.Client.connect(testing.allocator, env.loop, env.rt.clock(), paths.socket, .{ .limits = limits });
    defer {
        client.destroy();
        env.settle();
    }
    const calls: Calls = .{ .arena = arena, .sync = .{ .env = &env, .client = client } };

    const credential_ref = (try calls.prepare()).credential_ref;
    _ = try calls.activate(credential_ref);
    const deadline: i64 = 1_000;
    var ids: [4][]const u8 = undefined;
    for (&ids, 1..) |*id, nonce| id.* = (try ok("join RPC", try calls.join(credential_ref, deadline, "000000", @intCast(nonce)))).handoff_id;
    const planned, const submitted, const unanswered, const reported_timeout = ids;

    const foreign = try calls.outcome("tenant-b", null, planned, .SUBMITTED);
    try check("another tenant cannot mutate the handoff", foreign == .err and foreign.err == .declared and foreign.err.declared == .not_found);
    const not_outcome = try calls.outcome(tenant, null, planned, .PLANNED);
    try check("PLANNED is not an outcome", not_outcome == .err and not_outcome.err == .declared and not_outcome.err.declared == .invalid and
        std.mem.eql(u8, not_outcome.err.declared.invalid.field, "outcome.status"));
    const with_code = try calls.outcome(tenant, "NONE", submitted, .SUBMITTED);
    try check("submission cannot carry a TX_ACK code", with_code == .err and with_code.err == .declared and with_code.err.declared == .invalid and
        std.mem.eql(u8, with_code.err.declared.invalid.field, "outcome.tx_ack_code"));
    try calls.expectOutcome(null, reported_timeout, .TIMEOUT, .TIMEOUT, true);
    try calls.expectOutcome(null, reported_timeout, .TIMEOUT, .TIMEOUT, false);
    try calls.expectOutcome(null, planned, .ACCEPTED, .PLANNED, false);
    now = deadline - 1;
    try calls.expectOutcome(null, submitted, .SUBMITTED, .SUBMITTED, true);
    try calls.expectOutcome(null, submitted, .SUBMITTED, .SUBMITTED, false);
    try calls.expectOutcome(null, unanswered, .SUBMITTED, .SUBMITTED, true);
    now = deadline;
    try calls.expectOutcome(null, planned, .SUBMITTED, .TIMEOUT, false);
    const page = try ok("pending page at transmit cutoff", try calls.pending(null, null));
    try check("submitted handoffs awaiting TX_ACK are no longer replayable", page.handoffs.len == 0);
    const ack_deadline = deadline + 5_100;
    now = ack_deadline - 1;
    try ok("expire handoffs", C.expireHandoffs(&db, boot_id, now));
    try check("submitted handoffs remain pending before correlation expiry", (try calls.health()).pending_handoffs == 2);
    try calls.expectOutcome("NONE", submitted, .ACCEPTED, .ACCEPTED, true);
    now = ack_deadline;
    try ok("expire handoffs", C.expireHandoffs(&db, boot_id, now));
    try check("unanswered submission expires at the correlation cutoff", (try calls.health()).pending_handoffs == 0);
    try calls.expectOutcome("NONE", unanswered, .ACCEPTED, .TIMEOUT, false);
}

// PORT STATUS
// source: test/lns_join/service_test.ml
// todos: 0    confidence: medium
// note: Eio processes → fork/execve + waitpid; the executable path comes
//       from the `lns_test_paths` build option (dune `%{exe:...}`); the
//       blocking client call → `Sync`, which runs the loop until the reply
