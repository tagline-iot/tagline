//! Foreground `lns serve` coordinator for the currently ported runtime layers.

const std = @import("std");
const Allocator = std.mem.Allocator;
const c = @import("uv_c");
const uv = @import("../../../lib/uv.zig");
const UvRuntime = @import("../../../lib/async/uv_runtime.zig");
const core = @import("../../../lib/async/async_core.zig");
const Actors = @import("../../../lib/loop_actor.zig");
const time = @import("../../../lib/time.zig");
const logger = @import("../../../lib/logger.zig");
const observability = @import("../../../lib/observability.zig");
const GwmpUdp = @import("../../../lib/lorawan/gwmp/udp_listener.zig");
const Systemd = @import("../lorawan_cli/systemd.zig");
const CliConfig = @import("config.zig");
const Station = @import("../station_server.zig");
const StationListener = @import("../station_listener.zig");
const LnsRuntime = @import("../runtime.zig");
const StationRuntime = @import("../runtime/station_runtime.zig");
const ClassCDispatch = @import("../runtime/class_c_dispatch.zig");
const ClassADispatch = @import("../runtime/class_a_dispatch.zig");
const ClassBDispatch = @import("../runtime/class_b_dispatch.zig");
const StationTxOutcome = @import("../runtime/station_tx_outcome.zig");
const TxSchedule = @import("../runtime/tx_schedule.zig");
const ClassB = @import("../runtime/class_b.zig");
const AttemptExpiry = @import("../runtime/attempt_expiry.zig");
const EventRetention = @import("event_retention.zig");
const Domain = @import("../domain.zig");

const CachedReservation = struct { gateway: @import("../domain.zig").Eui64, tenant: @import("../domain.zig").TenantId, interval: TxSchedule.Interval };
const GatewayTenant = struct { gateway: @import("../domain.zig").Eui64, tenant: @import("../domain.zig").TenantId };
const Store = @import("../store.zig");
const Rpc = @import("../rpc.zig");
const RpcServer = @import("../rpc/server.zig");

const Serve = struct {
    const StationOutcomeRequest = struct {
        serve: *Serve,
        op: *StationOutcomeOp,
        gateway: Domain.Eui64,
        attempt_id: i64,
        outcome: Domain.Attempt.Outcome,
        arena: std.heap.ArenaAllocator,
    };
    const StationOutcomeOp = Store.Service.Op(*StationOutcomeRequest, ?Store.DownlinkTx.GatewayAttempt, Store.Error);
    gpa: Allocator,
    config: CliConfig.Config,
    loop: c.uv_loop_t = undefined,
    loop_initialized: bool = false,
    uv_runtime: UvRuntime.Runtime = undefined,
    uv_runtime_initialized: bool = false,
    actor_scope: Actors.Scope = undefined,
    actor_system: *Actors.ActorSystem.System = undefined,
    actor_system_initialized: bool = false,
    actor_shutdown_started: bool = false,
    actor_shutdown_complete: bool = false,
    actor_shutdown_waiter: core.Promise(Actors.ActorSystem.Report).Waiter = .{ .task = .{ .run = onActorShutdown } },
    tx_schedule: TxSchedule.Schedule = undefined,
    tx_schedule_initialized: bool = false,
    attempt_expiry: AttemptExpiry.Sweep = .{},
    event_retention: EventRetention.Worker = .{},
    reservation_snapshot: []CachedReservation = &.{},
    signals: [2]c.uv_signal_t = undefined,
    signals_initialized: usize = 0,
    poll_timer: c.uv_timer_t = undefined,
    poll_initialized: bool = false,
    poll_started: bool = false,
    station_loaded: ?StationListener.Loaded = null,
    lns: ?*LnsRuntime.Runtime = null,
    join_runtime: LnsRuntime.JoinClientRuntime = undefined,
    join_ready: bool = false,
    dependencies: Rpc.RuntimeDependencies.Runtime = undefined,
    dependencies_ready: bool = false,
    system_config: ?Rpc.SystemService.Config = null,
    owner: Rpc.ServiceOwner.Owner = undefined,
    owner_ready: bool = false,
    rpc_servers: Rpc.ServerSet = undefined,
    rpc_servers_ready: bool = false,
    correlation_id: i64 = 0,
    class_c_pending: usize = 0,
    gps_anchor: ?ClassB.Anchor = null,
    gps_anchor_sampled_mono_ns: i64 = 0,
    gps_anchor_skew_warned: bool = false,
    stopping: bool = false,
    released: bool = false,
    exit_code: u8 = 0,

    fn run(gpa: Allocator, config: CliConfig.Config) u8 {
        var self: Serve = .{ .gpa = gpa, .config = config };
        if (c.uv_loop_init(&self.loop) != 0) return 1;
        self.loop_initialized = true;
        self.uv_runtime.init(&self.loop) catch {
            _ = c.uv_loop_close(&self.loop);
            return 1;
        };
        self.uv_runtime_initialized = true;
        self.setupLoopHandles() catch {
            self.closeLoopHandles();
            _ = c.uv_run(&self.loop, c.UV_RUN_DEFAULT);
            _ = c.uv_loop_close(&self.loop);
            return 1;
        };
        if (!self.stopping) self.startServices() catch |err| {
            self.report("startup failed: {s}", .{@errorName(err)});
            self.exit_code = 1;
            self.requestStop();
        };
        _ = c.uv_run(&self.loop, c.UV_RUN_DEFAULT);
        if (!self.released) {
            // A loop exit with live owners is a lifecycle bug; clean up only
            // resources whose callbacks have already drained.
            self.exit_code = 1;
        }
        _ = c.uv_loop_close(&self.loop);
        return self.exit_code;
    }

    fn setupLoopHandles(self: *Serve) error{Uv}!void {
        for (&self.signals, [_]c_int{ @backingInt(std.posix.SIG.INT), @backingInt(std.posix.SIG.TERM) }) |*signal, signum| {
            if (c.uv_signal_init(&self.loop, signal) != 0) return error.Uv;
            self.signals_initialized += 1;
            signal.data = self;
            if (c.uv_signal_start(signal, onSignal, signum) != 0) return error.Uv;
        }
        if (c.uv_timer_init(&self.loop, &self.poll_timer) != 0) return error.Uv;
        self.poll_initialized = true;
        self.poll_timer.data = self;
        if (c.uv_timer_start(&self.poll_timer, onPoll, 10, 10) != 0) return error.Uv;
        self.poll_started = true;
    }

    fn sampleGpsAnchor(self: *Serve, mono_ns: i64) ?ClassB.Anchor {
        const wall_ms = time.milliTimestamp();
        const offset_ms = std.math.mul(i64, self.config.utc_gps_offset_s, std.time.ms_per_s) catch return null;
        const since_epoch_ms = std.math.sub(i64, wall_ms, 315_964_800_000) catch return null;
        const gps_ms = std.math.add(i64, since_epoch_ms, offset_ms) catch return null;
        const gps_us = std.math.mul(i64, gps_ms, std.time.us_per_ms) catch return null;
        return .{ .gps_us = Domain.ClassB.GpsTime.ofUs(gps_us) orelse return null, .mono_ns = mono_ns };
    }

    fn currentGpsAnchor(self: *Serve, mono_ns: i64) ?ClassB.Anchor {
        const refresh_ns = std.math.mul(i64, self.config.gps_anchor_refresh_s, std.time.ns_per_s) catch return self.gps_anchor;
        const elapsed = mono_ns -% self.gps_anchor_sampled_mono_ns;
        if (self.gps_anchor == null or elapsed < 0 or elapsed >= refresh_ns) {
            self.gps_anchor = self.sampleGpsAnchor(mono_ns) orelse self.gps_anchor;
            self.gps_anchor_sampled_mono_ns = mono_ns;
        }
        return self.gps_anchor;
    }

    fn observeUplink(context: *anyopaque, uplink: @import("../../../lib/lorawan/gateway_core.zig").Uplink, received_mono_ns: i64) void {
        const self: *Serve = @ptrCast(@alignCast(context));
        const gateway_gps_us = uplink.gps_time_us orelse return;
        const anchor = self.currentGpsAnchor(received_mono_ns) orelse return;
        const expected = anchor.gps_us.toUs() +% @divTrunc(received_mono_ns -% anchor.mono_ns, std.time.ns_per_us);
        const skew = gateway_gps_us -% expected;
        const maximum = std.math.mul(i64, self.config.gps_anchor_max_skew_ms, std.time.us_per_ms) catch std.math.maxInt(i64);
        if (!self.gps_anchor_skew_warned and (skew > maximum or skew < -maximum)) {
            self.gps_anchor_skew_warned = true;
            logger.warn("lns.gps", "anchor_skew", "gateway GPS time differs from host GPS anchor", .{});
        }
    }

    fn startServices(self: *Serve) anyerror!void {
        const clock = self.uv_runtime.clock();
        const uv_loop: uv.Loop = .{ .handle = &self.loop };
        if (self.config.station) |station_config| self.station_loaded = try StationListener.load(self.gpa, station_config);
        const lns_config: LnsRuntime.Config = .{
            .store = .{
                .path = self.config.db,
                .deadline_capacity = 256,
                .normal_capacity = 1024,
                .read_capacity = 1024,
                .reader_count = 2,
            },
            .station = if (self.station_loaded) |loaded| loaded.config else null,
            .station_options = .{
                .queue = &self.uv_runtime.queue,
                .clock = clock,
                .wall_now = stationWallNow,
                .utc_gps_offset_s = self.config.utc_gps_offset_s,
            },
            .ingress = .{
                .max_pending_uplinks = 4096,
                .metadata = .{ .context = self, .call = metadata },
                .completion = .{ .context = self, .call = ingressDone },
            },
        };
        var station_callbacks = if (self.station_loaded) |*loaded| loaded.callbacks() else nullStationCallbacks(self);
        station_callbacks.outcome_context = self;
        station_callbacks.on_outcome = onStationOutcome;
        self.lns = try LnsRuntime.Runtime.create(self.gpa, uv_loop, lns_config, station_callbacks);
        try self.event_retention.init(self.gpa, self.lns.?.storeService(), self.config.event_retention);
        if (self.config.udp != null) try self.setupTxSchedule();
        try self.attachUdp();

        try self.join_runtime.init(
            self.gpa,
            &self.loop,
            clock,
            self.config.join,
            self.config.join_timeout,
            observability.noop,
        );
        self.join_ready = true;
        try self.dependencies.init(self.gpa, &self.loop, clock, self.lns.?.storeService(), observability.noop, .{});
        self.dependencies_ready = true;

        self.system_config = try self.dependencies.systemConfig(
            &.{},
            null,
            clock.now(),
            .{ .context = self, .snapshot = listenerSnapshot },
        );
        const owner_dependencies = self.dependencies.serviceDependenciesWithJoin(
            &self.system_config.?,
            &self.join_runtime,
            .ignore,
        );
        self.owner.init(owner_dependencies, @import("../../../lib/thrift/wire.zig").default_limits);
        self.owner_ready = true;
        try self.rpc_servers.init(self.gpa, &self.loop, self.config.rpc, &self.owner, 64);
        self.rpc_servers_ready = true;
        try self.rpc_servers.start(&self.loop, clock, .{
            .max_connections = 64,
            .idle_timeout_ns = 60 * std.time.ns_per_s,
            .request_timeout_ns = 10 * std.time.ns_per_s,
            .auth_failures = .{ .max_failures = 10, .window = 60 },
        }, null);
    }

    fn setupTxSchedule(self: *Serve) anyerror!void {
        try self.loadReservationSnapshot();
        const clock = self.uv_runtime.clock();
        self.actor_scope = Actors.Scope.init(&self.uv_runtime.queue);
        self.actor_system = try Actors.ActorSystem.System.create(self.gpa, &self.uv_runtime.queue, &self.actor_scope, clock, .{ .name = "lns-serve", .max_children = 256 });
        self.actor_system_initialized = true;
        self.tx_schedule = try TxSchedule.Schedule.create(self.gpa, self.actor_system, clock, 256, .{ .context = self, .call = scheduleNow }, .{ .context = self, .call = rebuildReservations });
        self.tx_schedule_initialized = true;
        self.attempt_expiry.init(self.gpa, self.lns.?.storeService(), &self.tx_schedule);
    }

    fn loadReservationSnapshot(self: *Serve) anyerror!void {
        var db = switch (Store.openDb(self.gpa, self.config.db)) {
            .ok => |value| value,
            .err => return error.StoreUnavailable,
        };
        defer db.close();
        const now_ms = @divTrunc(@as(i64, @intCast(self.uv_runtime.clock().now())), std.time.ns_per_ms);
        const keys = blk: {
            var rows = try db.query("SELECT DISTINCT a.tenant_id,a.gateway_eui FROM downlink_attempts a " ++
                "JOIN downlink_queue q ON q.tenant_id=a.tenant_id AND q.id=a.downlink_id " ++
                "WHERE ((a.status='planned' AND q.status='scheduled') OR (a.status='submitted' AND q.status='sent') OR " ++
                "(a.status='accepted' AND a.deadline_monotonic_ms>?1)) " ++
                "ORDER BY a.tenant_id,a.gateway_eui", &.{.{ .int = now_ms }});
            defer rows.deinit();
            var items: std.ArrayList(GatewayTenant) = .empty;
            defer items.deinit(self.gpa);
            while (try rows.next()) {
                const tenant = @import("../domain.zig").TenantId.ofString(rows.columnText(0)) catch return error.InvalidReservation;
                const gateway = @import("../domain.zig").Eui64.ofString(rows.columnText(1)) catch return error.InvalidReservation;
                try items.append(self.gpa, .{ .gateway = gateway, .tenant = tenant });
            }
            break :blk try items.toOwnedSlice(self.gpa);
        };
        defer self.gpa.free(keys);
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        var snapshot: std.ArrayList(CachedReservation) = .empty;
        defer snapshot.deinit(self.gpa);
        const immediate: ClassB.ImmediateConfig = .{ .immediate_slack_us = 500_000, .guard_us = 100_000 };
        for (keys) |key| {
            const reservations = switch (ClassB.reservations(arena_state.allocator(), &db, key.gateway, key.tenant, null, immediate.guard_us, immediate, now_ms)) {
                .ok => |value| value,
                .err => return error.StoreUnavailable,
            };
            for (reservations) |interval| try snapshot.append(self.gpa, .{ .gateway = key.gateway, .tenant = key.tenant, .interval = interval });
        }
        self.reservation_snapshot = try snapshot.toOwnedSlice(self.gpa);
    }

    fn scheduleNow(context: *anyopaque) i64 {
        const self: *Serve = @ptrCast(@alignCast(context));
        return @intCast(self.uv_runtime.clock().now() / std.time.ns_per_us);
    }

    fn rebuildReservations(context: *anyopaque, arena: Allocator, gateway: @import("../domain.zig").Eui64, _: @import("../domain.zig").TenantId) anyerror![]const TxSchedule.Interval {
        const self: *Serve = @ptrCast(@alignCast(context));
        var intervals: std.ArrayList(TxSchedule.Interval) = .empty;
        for (self.reservation_snapshot) |saved| {
            if (saved.gateway.eql(gateway)) try intervals.append(arena, saved.interval);
        }
        return intervals.toOwnedSlice(arena);
    }

    fn attachUdp(self: *Serve) !void {
        const udp_config = self.config.udp orelse return;
        const listener_config = GwmpUdp.default_config;
        const callbacks: @import("../gateway_bridge.zig").Callbacks = .{ .context = self, .observe_uplink = observeUplink };
        switch (udp_config) {
            .bind => |endpoint| try self.lns.?.attachUdpEndpoint(listener_config, endpoint, callbacks),
            .fd => |name| {
                const inherited = switch (Systemd.takeListenFd(name)) {
                    .ok => |value| value,
                    .err => return error.InheritedSocketUnavailable,
                };
                defer _ = std.c.close(inherited.fd);
                try self.lns.?.attachUdpSocket(listener_config, @intCast(inherited.fd), callbacks);
            },
        }
    }

    fn requestStop(self: *Serve) void {
        if (self.stopping) return;
        self.stopping = true;
        if (self.rpc_servers_ready) self.rpc_servers.stop();
        if (self.lns) |lns| lns.stop();
    }

    fn poll(self: *Serve) void {
        if (!self.stopping) {
            const now_ns: i64 = @intCast(self.uv_runtime.clock().now());
            _ = self.currentGpsAnchor(now_ns);
            self.attempt_expiry.poll(now_ns, time.milliTimestamp());
            self.event_retention.poll(now_ns, @as(f64, @floatFromInt(time.milliTimestamp())) / 1000.0);
            return;
        }
        if (!self.stopping or self.released) return;
        const rpc_drained = !self.rpc_servers_ready or self.rpc_servers.drained();
        const lns_drained = if (self.lns) |lns| lns.drained() else true;
        if (!rpc_drained or !lns_drained or self.class_c_pending != 0 or self.attempt_expiry.pending or self.event_retention.pending) return;
        if (self.actor_system_initialized) {
            if (!self.actor_shutdown_started) {
                self.actor_shutdown_started = true;
                const shutdown_report = self.actor_system.shutdown(null, &self.actor_shutdown_waiter) catch {
                    self.actor_shutdown_complete = true;
                    return;
                };
                if (shutdown_report != null) self.actor_shutdown_complete = true;
                return;
            }
            if (!self.actor_shutdown_complete) return;
            self.actor_system.destroy();
            self.actor_system_initialized = false;
            if (self.tx_schedule_initialized) {
                self.tx_schedule.deinit();
                self.tx_schedule_initialized = false;
            }
        }
        self.release();
    }

    fn onActorShutdown(task: *core.Task) void {
        const waiter: *core.Promise(Actors.ActorSystem.Report).Waiter = @fieldParentPtr("task", task);
        const self: *Serve = @fieldParentPtr("actor_shutdown_waiter", waiter);
        self.actor_shutdown_complete = true;
    }

    fn release(self: *Serve) void {
        if (self.released) return;
        self.released = true;
        if (self.rpc_servers_ready) self.rpc_servers.deinit();
        if (self.system_config) |*system_config| system_config.deinit();
        if (self.dependencies_ready) self.dependencies.deinit();
        if (self.join_ready) self.join_runtime.deinit();
        if (self.lns) |lns| {
            lns.destroy();
            self.lns = null;
        }
        if (self.station_loaded) |*loaded| loaded.deinit();
        self.gpa.free(self.reservation_snapshot);
        self.reservation_snapshot = &.{};
        self.closeLoopHandles();
    }

    fn closeLoopHandles(self: *Serve) void {
        if (self.poll_initialized) {
            if (self.poll_started) _ = c.uv_timer_stop(&self.poll_timer);
            c.uv_close(@ptrCast(&self.poll_timer), null);
            self.poll_initialized = false;
        }
        for (self.signals[0..self.signals_initialized]) |*signal| {
            _ = c.uv_signal_stop(signal);
            c.uv_close(@ptrCast(signal), null);
        }
        self.signals_initialized = 0;
        if (self.uv_runtime_initialized) {
            self.uv_runtime.close(null);
            self.uv_runtime_initialized = false;
        }
    }

    fn metadata(context: *anyopaque, arena: Allocator, _: @import("../domain.zig").Dedup.LogicalUplink) anyerror!@import("../runtime/uplink_ingress.zig").Metadata {
        const self: *Serve = @ptrCast(@alignCast(context));
        self.correlation_id +%= 1;
        if (self.correlation_id <= 0) self.correlation_id = 1;
        const correlation = try @import("../domain.zig").CorrelationId.ofInt64(self.correlation_id);
        const now_ms = time.milliTimestamp();
        var stamp: [23]u8 = undefined;
        const received_at = try arena.dupe(u8, try @import("../rpc/timestamp.zig").toSql(now_ms, &stamp));
        return .{
            .correlation_id = correlation,
            .received_at = received_at,
            .now_ms = now_ms,
            .ack_expires_at_ms = std.math.add(i64, now_ms, 86_400_000) catch std.math.maxInt(i64),
        };
    }

    fn ingressDone(context: *anyopaque, outcome: @import("../runtime/uplink_ingress.zig").Outcome) void {
        const self: *Serve = @ptrCast(@alignCast(context));
        if (self.stopping) return;
        if (outcome != .class_c_discovered) return;
        const discovered = outcome.class_c_discovered;
        if (discovered.accepted.profile_class == .b) {
            const gateway_runtime = self.lns orelse return;
            const bridge = gateway_runtime.gateway orelse return;
            if (!self.tx_schedule_initialized) return;
            const anchor = self.currentGpsAnchor(@intCast(self.uv_runtime.clock().now())) orelse discovered.accepted.gps_anchor orelse return;
            const min_lead_us = std.math.mul(i64, self.config.class_b_min_lead_ms, std.time.us_per_ms) catch return;
            const handoff_lead_us = std.math.mul(i64, self.config.class_b_handoff_lead_ms, std.time.us_per_ms) catch return;
            const guard_us = std.math.mul(i64, self.config.class_b_guard_ms, std.time.us_per_ms) catch return;
            const cfg = ClassB.config(min_lead_us, handoff_lead_us, guard_us, 2) catch return;
            self.class_c_pending += 1;
            if (!ClassBDispatch.start(self.gpa, gateway_runtime.storeService(), bridge, gateway_runtime.stationService(), &self.tx_schedule, .{ .context = self, .call = classCComplete }, discovered.accepted.candidate, discovered.accepted.receptions, anchor, cfg, time.milliTimestamp())) self.class_c_pending -= 1;
            return;
        }
        if (discovered.accepted.profile_class == .a) {
            const gateway_runtime = self.lns orelse return;
            const bridge = gateway_runtime.gateway orelse return;
            if (!self.tx_schedule_initialized) return;
            self.class_c_pending += 1;
            const anchor = self.currentGpsAnchor(@intCast(self.uv_runtime.clock().now())) orelse discovered.accepted.gps_anchor;
            if (!ClassADispatch.start(self.gpa, gateway_runtime.storeService(), bridge, &self.tx_schedule, .{ .context = self, .call = classCComplete }, discovered.accepted.candidate, discovered.accepted.receptions, discovered.accepted.decrypted, anchor, discovered.accepted.persisted.uplink_id, time.milliTimestamp())) self.class_c_pending -= 1;
            return;
        }
        const work = discovered.work orelse return;
        if (work.gateways.len == 0) return;
        const gateway = self.lns orelse return;
        const bridge = gateway.gateway orelse return;
        if (!self.tx_schedule_initialized) return;
        self.class_c_pending += 1;
        if (!ClassCDispatch.start(self.gpa, gateway.storeService(), bridge, &self.tx_schedule, .{ .context = self, .call = classCComplete }, discovered.accepted.candidate, work.claim, work.gateways[0], work.remaining_ms, time.milliTimestamp())) self.class_c_pending -= 1;
    }

    fn runStationOutcome(request: *StationOutcomeRequest, db: *Store.T) anyerror!@import("../../../lib/result.zig").Result(?Store.DownlinkTx.GatewayAttempt, Store.Error) {
        return Store.DownlinkTx.recordOutcomeFromGateway(db, request.arena.allocator(), request.gateway, request.attempt_id, time.milliTimestamp(), @divTrunc(@as(i64, @intCast(request.serve.uv_runtime.clock().now())), std.time.ns_per_ms), request.outcome);
    }

    fn doneStationOutcome(request: *StationOutcomeRequest, outcome: StationOutcomeOp.Outcome) void {
        const serve = request.serve;
        if (outcome) |result| {
            switch (result) {
                .ok => |recorded| StationTxOutcome.complete(request.outcome, recorded, request.gateway, .{ .context = serve, .call = releaseStationReservation }),
                .err => {},
            }
        } else |_| {}
        serve.gpa.destroy(request.op);
        request.arena.deinit();
        serve.gpa.destroy(request);
    }

    fn releaseStationReservation(context: *anyopaque, gateway: Domain.Eui64, tenant: Domain.TenantId, downlink_id: i64) void {
        const self: *Serve = @ptrCast(@alignCast(context));
        if (self.tx_schedule_initialized) self.tx_schedule.release(gateway, .{ .tenant = tenant, .attempt = downlink_id });
    }

    fn onStationOutcome(context: *anyopaque, router: u64, diid: i64, outcome: Station.Outcome) void {
        const self: *Serve = @ptrCast(@alignCast(context));
        const runtime = self.lns orelse return;
        const op = self.gpa.create(StationOutcomeOp) catch return;
        const request = self.gpa.create(StationOutcomeRequest) catch {
            self.gpa.destroy(op);
            return;
        };
        request.* = .{
            .serve = self,
            .op = op,
            .gateway = .{ .bits = router },
            .attempt_id = diid,
            .outcome = StationTxOutcome.fromStation(outcome),
            .arena = std.heap.ArenaAllocator.init(self.gpa),
        };
        op.* = .{ .context = request, .operation = runStationOutcome, .done = doneStationOutcome };
        if (op.write(runtime.storeService(), .deadline) != null) {
            request.arena.deinit();
            self.gpa.destroy(request);
            self.gpa.destroy(op);
        }
    }

    fn classCComplete(context: *anyopaque) void {
        const self: *Serve = @ptrCast(@alignCast(context));
        std.debug.assert(self.class_c_pending > 0);
        self.class_c_pending -= 1;
    }

    fn stationWallNow() f64 {
        return @as(f64, @floatFromInt(time.milliTimestamp())) / 1000.0;
    }

    fn nullStationCallbacks(self: *Serve) Station.Service.Callbacks {
        return .{
            .context = self,
            .authentication = .bearer,
            .authenticate = noStationAuthentication,
            .router_config = noRouterConfig,
            .submit_uplink = noStationSubmit,
            .on_message = noStationMessage,
            .on_outcome = noStationOutcome,
            .on_close = noStationClose,
        };
    }

    fn noStationAuthentication(_: *anyopaque, _: []const u8) ?u64 {
        return null;
    }
    fn noRouterConfig(_: *anyopaque, _: u64) ?Station.Service.RouterSetup {
        return null;
    }
    fn noStationSubmit(_: *anyopaque, submission: *Station.Service.Submission) void {
        submission.done();
    }
    fn noStationMessage(_: *anyopaque, _: u64, _: @import("../../../lib/lorawan/basic_station.zig").Incoming) void {}
    fn noStationOutcome(_: *anyopaque, _: u64, _: i64, _: Station.Outcome) void {}
    fn noStationClose(_: *anyopaque, _: ?u64, _: Station.Termination) void {}

    fn listenerSnapshot(context: *anyopaque, arena: Allocator) Allocator.Error![]const Rpc.System.ListenerHealth {
        const self: *Serve = @ptrCast(@alignCast(context));
        const has_udp = self.config.udp != null;
        const count = self.config.rpc.len + @as(usize, if (has_udp) 1 else 0);
        const result = try arena.alloc(Rpc.System.ListenerHealth, count);
        var index: usize = 0;
        for (self.config.rpc) |listener| {
            switch (listener) {
                .unix => |path| {
                    result[index] = .{ .kind = .RPC_UNIX, .state = .OK, .endpoint = path, .tls = false };
                },
                .tcp => |endpoint| {
                    result[index] = .{ .kind = .RPC_TCP, .state = .OK, .endpoint = try CliConfig.endpointToString(arena, endpoint), .tls = false };
                },
                .tls => |endpoint| {
                    result[index] = .{ .kind = .RPC_TCP, .state = .OK, .endpoint = try CliConfig.endpointToString(arena, endpoint.endpoint), .tls = true };
                },
            }
            index += 1;
        }
        if (self.config.udp) |udp| {
            const endpoint = switch (udp) {
                .bind => |value| try CliConfig.endpointToString(arena, value),
                .fd => |name| try std.fmt.allocPrint(arena, "fd {s}", .{name}),
            };
            result[index] = .{ .kind = .GATEWAY_UDP, .state = .OK, .endpoint = endpoint, .tls = false };
        }
        return result;
    }

    fn report(self: *Serve, comptime format: []const u8, args: anytype) void {
        _ = self;
        var buf: [512]u8 = undefined;
        const message = std.fmt.bufPrint(&buf, "lns: " ++ format ++ "\n", args) catch "lns: error\n";
        _ = std.c.write(std.posix.STDERR_FILENO, message.ptr, message.len);
    }

    fn onSignal(raw: ?*c.uv_signal_t, _: c_int) callconv(.c) void {
        const self: *Serve = @ptrCast(@alignCast(raw.?.data));
        self.requestStop();
    }

    fn onPoll(raw: ?*c.uv_timer_t) callconv(.c) void {
        const self: *Serve = @ptrCast(@alignCast(raw.?.data));
        self.poll();
    }
};

pub fn run(gpa: Allocator, config: CliConfig.Config) u8 {
    return Serve.run(gpa, config);
}
