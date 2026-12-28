//! Foreground `lns serve` coordinator for the currently ported runtime layers.

const std = @import("std");
const StdinWatcher = @import("uv").stdin.Watcher;
const Allocator = std.mem.Allocator;
const uv = @import("uv");
const UvRuntime = @import("uv").runtime;
const core = @import("uv").async_core;
const Actors = @import("../../../lib/actor.zig");
const time = @import("../../../lib/time.zig");
const logger = @import("../../../lib/logger.zig");
const observability = @import("../../../lib/observability.zig");
const GwmpUdp = @import("../../../lib/gwmp/udp_listener.zig");
const Systemd = @import("../lorawan_cli/systemd.zig");
const SdDaemon = @import("../../../lib/sd_daemon.zig");
const CliConfig = @import("config.zig");
const Station = @import("../station_server.zig");
const StationListener = @import("../listeners/station_listener.zig");
const LnsRuntime = @import("../runtime.zig");
const ClassCDispatch = @import("../runtime/class_c_dispatch.zig");
const ClassADispatch = @import("../runtime/class_a_dispatch.zig");
const ClassBDispatch = @import("../runtime/class_b_dispatch.zig");
const JoinDispatch = @import("../runtime/join_dispatch.zig");
const StationTxOutcome = @import("../runtime/station_tx_outcome.zig");
const TxSchedule = @import("../runtime/tx_schedule.zig");
const ClassB = @import("../runtime/class_b.zig");
const AttemptExpiry = @import("../runtime/attempt_expiry.zig");
const EventRetention = @import("event_retention.zig");
const GatewayActivity = @import("../gateway_activity.zig");
const GwmpSession = @import("lorawan").udp_session;
const MetricsListener = @import("../listeners/metrics_listener.zig").Listener;
const StationCredentials = @import("../station_credentials.zig");
const BasicStation = @import("lorawan").basic_station;

fn validateStationCredentials(gpa: Allocator, path: []const u8) anyerror!void {
    const contents = switch (try StationCredentials.readFile(gpa, path, true, StationCredentials.max_bytes)) {
        .ok => |bytes| bytes,
        .err => |message| {
            if (std.mem.indexOf(u8, message, "mode 0600") != null) return error.StationCredentialsPermissions;
            return error.StationCredentialsRead;
        },
    };
    defer gpa.free(contents);
    var gateways: std.ArrayList([]const u8) = .empty;
    defer gateways.deinit(gpa);
    var verifiers: std.ArrayList([]const u8) = .empty;
    defer verifiers.deinit(gpa);
    var lines = std.mem.splitScalar(u8, contents, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const split = std.mem.indexOfScalar(u8, line, ' ') orelse return error.StationCredentialsMalformed;
        if (Domain.Eui64.ofString(line[0..split])) |_| {} else |_| return error.StationCredentialsGateway;
        const verifier = line[split + 1 ..];
        if (verifier.len != 64) return error.StationCredentialsVerifier;
        for (verifier) |ch| if (!std.ascii.isHex(ch)) return error.StationCredentialsVerifier;
        for (gateways.items) |prior| if (std.mem.eql(u8, prior, line[0..split])) return error.StationCredentialsDuplicateGateway;
        for (verifiers.items) |prior| if (std.ascii.eqlIgnoreCase(prior, verifier)) return error.StationCredentialsDuplicateVerifier;
        try gateways.append(gpa, line[0..split]);
        try verifiers.append(gpa, verifier);
    }
    if (gateways.items.len == 0) return error.StationCredentialsMalformed;
    var parsed = try StationCredentials.parse(gpa, contents);
    parsed.deinit(gpa);
}
const Domain = @import("../domain.zig");

const CachedReservation = struct { gateway: @import("../domain.zig").Eui64, tenant: @import("../domain.zig").TenantId, interval: TxSchedule.Interval };
const GatewayTenant = struct { gateway: @import("../domain.zig").Eui64, tenant: @import("../domain.zig").TenantId };
const Store = @import("../store.zig");
const Rpc = @import("../rpc.zig");

const Serve = struct {
    const StationOutcomeRequest = struct {
        serve: *Serve,
        op: *StationOutcomeOp,
        gateway: Domain.Eui64,
        attempt_id: i64,
        outcome: Domain.Attempt.Outcome,
        complete: ?Station.Service.Confirm,
        arena: std.heap.ArenaAllocator,
    };
    const StationOutcomeOp = Store.Service.Op(*StationOutcomeRequest, ?Store.DownlinkTx.GatewayAttempt, Store.Error);
    gpa: Allocator,
    config: CliConfig.Config,
    notifier: Systemd.Notifier = .{},
    ready_notified: bool = false,
    loop_storage: uv.Loop.Storage = undefined,
    loop: uv.Loop = undefined,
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
    gateway_activity: GatewayActivity.Recorder = .{},
    reservation_snapshot: []CachedReservation = &.{},
    signal_storage: [2]uv.Signal.Storage = undefined,
    signals: [2]uv.Signal = undefined,
    signals_initialized: usize = 0,
    stdin: StdinWatcher = .{},
    drain_deadline_ns: ?i64 = null,
    drain_cancelled: bool = false,
    poll_storage: uv.Timer.Storage = undefined,
    poll_timer: ?uv.Timer = null,
    station_loaded: ?StationListener.Loaded = null,
    lns: ?*LnsRuntime.Runtime = null,
    join_runtime: LnsRuntime.JoinClientRuntime = undefined,
    join_ready: bool = false,
    station_joins: ?JoinDispatch.Coordinator = null,
    dependencies: Rpc.RuntimeDependencies.Runtime = undefined,
    dependencies_ready: bool = false,
    system_config: ?Rpc.SystemService.Config = null,
    owner: Rpc.ServiceOwner.Owner = undefined,
    owner_ready: bool = false,
    rpc_servers: Rpc.ServerSet = undefined,
    rpc_servers_ready: bool = false,
    metrics_listener: MetricsListener = undefined,
    metrics_listener_ready: bool = false,
    class_c_pending: usize = 0,
    gps_anchor: ?ClassB.Anchor = null,
    gps_anchor_sampled_mono_ns: i64 = 0,
    gps_anchor_skew_warned: bool = false,
    stopping: bool = false,
    released: bool = false,
    exit_code: u8 = 0,

    fn run(gpa: Allocator, config: CliConfig.Config) u8 {
        var self: Serve = .{ .gpa = gpa, .config = config };
        self.notifier = Systemd.Notifier.initPreservingEnvironment();
        defer self.notifier.deinit();
        self.loop = uv.Loop.init(&self.loop_storage) catch return 1;
        defer self.loop.close() catch {};
        self.uv_runtime.init(self.loop) catch return 1;
        self.uv_runtime_initialized = true;
        self.setupLoopHandles() catch {
            self.closeLoopHandles();
            self.loop.run(.default) catch {};
            return 1;
        };
        if (!self.stopping) self.startServices() catch |err| {
            self.logStartupFailure(err);
            self.exit_code = 1;
            self.requestStop();
        };
        if (!self.stopping and self.config.stop_on_stdin_eof) self.watchStdin();
        self.loop.run(.default) catch {};
        if (!self.released) {
            // A loop exit with live owners is a lifecycle bug; clean up only
            // resources whose callbacks have already drained.
            self.exit_code = 1;
        }
        return self.exit_code;
    }

    fn setupLoopHandles(self: *Serve) !void {
        for (&self.signals, &self.signal_storage, [_]c_int{ @backingInt(std.posix.SIG.INT), @backingInt(std.posix.SIG.TERM) }) |*signal, *storage, signum| {
            signal.* = try uv.Signal.init(storage, self.loop);
            self.signals_initialized += 1;
            signal.setData(self);
            try signal.start(onSignal, signum);
        }
        const poll_timer = try uv.Timer.init(&self.poll_storage, self.loop);
        self.poll_timer = poll_timer;
        poll_timer.setData(self);
        try poll_timer.start(onPoll, 10, 10);
    }

    fn watchStdin(self: *Serve) void {
        self.stdin.start(self.loop, Serve, self, requestStop) catch self.requestStop();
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

    fn observeUplink(context: *anyopaque, uplink: @import("lorawan").gateway_core.Uplink, received_mono_ns: i64) void {
        const self: *Serve = @ptrCast(@alignCast(context));
        self.gateway_activity.received(@bitCast(uplink.gateway), time.milliTimestamp());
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

    fn observePacket(context: *anyopaque, observed: GwmpSession.Observed) void {
        const self: *Serve = @ptrCast(@alignCast(context));
        self.gateway_activity.seen(observed, time.milliTimestamp());
    }

    fn observeTransmit(context: *anyopaque, gateway: u64, accepted: bool) void {
        const self: *Serve = @ptrCast(@alignCast(context));
        self.gateway_activity.transmitted(gateway, accepted, time.milliTimestamp());
    }

    fn startServices(self: *Serve) anyerror!void {
        const clock = self.uv_runtime.clock();
        var db = switch (Store.openDb(self.gpa, self.config.db)) {
            .ok => |opened| opened,
            .err => return error.DatabaseOpen,
        };
        db.close();
        if (self.config.station) |station_config| {
            if (station_config.credentials) |path| try validateStationCredentials(self.gpa, path);
            var diagnostic: ?StationListener.Diagnostic = null;
            self.station_loaded = StationListener.loadWithDiagnostic(self.gpa, station_config, &diagnostic) catch |err| {
                if (diagnostic) |detail| {
                    logger.err("lns.station", "invalid_configuration", "invalid station configuration", .{
                        .option = detail.option,
                        .reason = detail.message,
                    });
                    return error.StartupReported;
                }
                return err;
            };
        }
        const lns_config: LnsRuntime.Config = .{
            .store = .{
                .path = self.config.db,
                .deadline_capacity = 256,
                .normal_capacity = 1024,
                .read_capacity = 1024,
                .reader_count = 2,
            },
            .station = null,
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
        station_callbacks.message_context = self;
        station_callbacks.on_message = onStationMessage;
        station_callbacks.outcome_context = self;
        station_callbacks.on_outcome = onStationOutcome;
        station_callbacks.on_confirmed_async = onStationConfirmed;
        self.lns = LnsRuntime.Runtime.create(self.gpa, self.loop, lns_config, station_callbacks) catch return error.LnsRuntimeCreate;
        logger.info("lns.store", "started", "storage service started", .{ .db_path = self.config.db });
        self.event_retention.init(self.gpa, self.lns.?.storeService(), self.config.event_retention) catch return error.EventRetentionInit;
        self.gateway_activity.init(self.gpa, self.lns.?.storeService()) catch return error.GatewayActivityInit;

        self.join_runtime.init(
            self.gpa,
            self.loop,
            clock,
            self.config.join,
            self.config.join_timeout,
            observability.noop,
        ) catch return error.JoinClientInit;
        self.join_ready = true;
        switch (self.config.join) {
            .socket => |path| {
                if (!joinSocketReady(path)) {
                    logger.err("lns.join", "unavailable", "the join service is not reachable; is tagline-lns-join running?", .{ .socket = path });
                    return error.StartupReported;
                }
                logger.info("lns.join", "ready", "join service reachable", .{ .mode = "socket", .socket = path });
            },
            .in_process => logger.info("lns.join", "ready", "join service runs in-process; AppKeys are handled inside the LNS process", .{ .mode = "in_process" }),
        }
        self.dependencies.init(self.gpa, self.loop, clock, self.lns.?.storeService(), observability.noop, .{}) catch return error.DependenciesInit;
        self.dependencies_ready = true;
        self.dependencies.bindJoinRuntime(&self.join_runtime);

        self.system_config = self.dependencies.systemConfig(
            &.{},
            null,
            clock.now(),
            .{ .context = self, .snapshot = listenerSnapshot },
        ) catch return error.SystemConfig;
        const owner_dependencies = self.dependencies.serviceDependenciesWithJoin(
            &self.system_config.?,
            &self.join_runtime,
            .ignore,
        );
        self.owner.init(owner_dependencies, @import("../../../lib/thrift/wire.zig").default_limits);
        self.owner_ready = true;
        if (self.config.udp != null or self.config.station != null) {
            self.setupTxSchedule() catch return error.TxScheduleSetup;
            logger.info("lns.actors", "started", "actor runtime started", .{});
        }
        self.rpc_servers.init(self.gpa, self.loop, self.config.rpc, &self.owner, 64) catch |err| {
            const message = switch (err) {
                error.UnsafeDirectory => "RPC socket directory must be owned by the current user with mode 0700",
                error.PrivateKeyPermissions => "RPC TLS private key must be private (mode 0600 or stricter)",
                else => "could not configure the RPC listeners",
            };
            logger.err("lns.rpc", "listener_failed", message, .{ .error_name = @errorName(err) });
            return error.StartupReported;
        };
        self.rpc_servers_ready = true;
        self.rpc_servers.start(self.loop, clock, .{
            .max_connections = self.config.rpc_max_connections,
            .idle_timeout_ns = 60 * std.time.ns_per_s,
            .request_timeout_ns = 10 * std.time.ns_per_s,
            .auth_failures = .{ .max_failures = 10, .window = 60 },
        }, null) catch |err| {
            logger.err("lns.rpc", "listener_failed", "could not start the RPC listeners; is the address in use?", .{ .error_name = @errorName(err) });
            return error.StartupReported;
        };
        for (self.config.rpc) |listener| logRpcListenerStarted(listener);

        if (self.config.metrics_listen) |endpoint| {
            var host_buf: [64]u8 = undefined;
            const host = hostString(&host_buf, endpoint.host);
            self.metrics_listener.start(self.gpa, self.loop, endpoint, .{
                .context = self.lns.?,
                .write = renderRuntimeMetrics,
            }) catch |err| {
                logger.err("lns.metrics", "listener_failed", "could not start the metrics listener; is the port in use?", .{
                    .bind_address = host,
                    .port = endpoint.port,
                    .error_name = @errorName(err),
                });
                return error.StartupReported;
            };
            self.metrics_listener_ready = true;
            logger.info("lns.metrics", "listener_started", "metrics listener started", .{
                .bind_address = host,
                .port = endpoint.port,
            });
        }

        if (self.config.udp) |udp| {
            var host_buf: [64]u8 = undefined;
            self.attachUdp() catch |err| {
                switch (udp) {
                    .bind => |endpoint| logger.err("lns.udp", "listener_failed", "could not start the GWMP udp listener; is the port in use?", .{
                        .bind_address = hostString(&host_buf, endpoint.host),
                        .port = endpoint.port,
                        .error_name = @errorName(err),
                    }),
                    .fd => |name| logger.err("lns.udp", "listener_failed", "could not start the GWMP udp listener on the inherited socket", .{
                        .fd_name = name,
                        .error_name = @errorName(err),
                    }),
                }
                return error.StartupReported;
            };
            switch (udp) {
                .bind => |endpoint| logger.info("lns.udp", "listener_started", "GWMP udp listener started", .{
                    .bind_address = hostString(&host_buf, endpoint.host),
                    .port = endpoint.port,
                }),
                .fd => |name| logger.info("lns.udp", "listener_started", "GWMP udp listener started on the inherited socket", .{
                    .fd_name = name,
                }),
            }
        }

        if (self.station_loaded) |loaded| {
            const options: Station.Service.Options = .{
                .queue = &self.uv_runtime.queue,
                .clock = clock,
                .wall_now = stationWallNow,
                .utc_gps_offset_s = self.config.utc_gps_offset_s,
            };
            self.lns.?.attachStation(loaded.config, options) catch |err| {
                logger.err("lns.station", "listener_failed", "could not start the Basic Station listener; is the port in use?", .{
                    .bind_address = loaded.config.bind_address,
                    .port = loaded.config.bind_port,
                    .error_name = @errorName(err),
                });
                return error.StartupReported;
            };
            logger.info("lns.station", "listener_started", "Basic Station listener started", .{
                .bind_address = loaded.config.bind_address,
                .port = loaded.config.bind_port,
            });
        }
        if (self.config.udp != null or self.station_loaded != null) {
            self.station_joins = .{ .gpa = self.gpa, .store = self.lns.?.storeService(), .client = self.join_runtime.client, .station = self.lns.?.stationService(), .gateway = self.lns.?.gateway, .clock = clock, .schedule = &self.tx_schedule, .guard_us = self.config.class_b_guard_ms * std.time.us_per_ms };
            self.station_joins.?.recover();
        }
        self.notifier.notifyStatus(&.{SdDaemon.ready}, "active");
        self.ready_notified = true;
    }

    fn joinSocketReady(path: []const u8) bool {
        if (path.len == 0 or path.len >= 108) return false;
        const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM | std.c.SOCK.CLOEXEC, 0);
        if (fd < 0) return false;
        defer _ = std.c.close(fd);
        var address: std.c.sockaddr.un = .{ .family = std.c.AF.UNIX, .path = @splat(0) };
        @memcpy(address.path[0..path.len], path);
        const length: std.c.socklen_t = @intCast(@offsetOf(std.c.sockaddr.un, "path") + path.len + 1);
        return std.c.connect(fd, @ptrCast(&address), length) == 0;
    }

    fn hostString(buf: *[64]u8, host: CliConfig.IpAddress) []const u8 {
        return std.fmt.bufPrint(buf, "{f}", .{host}) catch "?";
    }

    fn logRpcListenerStarted(listener: CliConfig.Rpc) void {
        var host_buf: [64]u8 = undefined;
        switch (listener) {
            .unix => |path| logger.info("lns.rpc", "listener_started", "RPC listener started", .{ .transport = "unix", .socket = path }),
            .tcp => |endpoint| logger.info("lns.rpc", "listener_started", "RPC listener started", .{
                .transport = "tcp",
                .bind_address = hostString(&host_buf, endpoint.host),
                .port = endpoint.port,
            }),
            .tls => |value| logger.info("lns.rpc", "listener_started", "RPC listener started", .{
                .transport = "tls",
                .bind_address = hostString(&host_buf, value.endpoint.host),
                .port = value.endpoint.port,
            }),
        }
    }

    /// Logs a startup failure that its call site has not already logged.
    fn logStartupFailure(self: *Serve, err: anyerror) void {
        const message = switch (err) {
            error.StartupReported => return,
            error.DatabaseOpen => {
                logger.err("lns", "startup_failed", "cannot open the LNS database", .{ .db_path = self.config.db });
                return;
            },
            error.StationCredentialsPermissions => "station credentials must be owned by the effective user and private (mode 0600 or stricter)",
            error.StationCredentialsGateway => "invalid gateway EUI in station credentials",
            error.StationCredentialsVerifier => "invalid SHA-256 verifier in station credentials",
            error.StationCredentialsDuplicateGateway => "duplicate gateway EUI in station credentials",
            error.StationCredentialsDuplicateVerifier => "duplicate verifier in station credentials",
            else => "startup failed",
        };
        logger.err("lns", "startup_failed", message, .{ .error_name = @errorName(err) });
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
        const callbacks: @import("../gateway_bridge.zig").Callbacks = .{ .context = self, .observe_uplink = observeUplink, .observe_packet = observePacket, .observe_transmit = observeTransmit, .transmit_ready = onGatewayTransmitReady };
        switch (udp_config) {
            .bind => |endpoint| try self.lns.?.attachUdpEndpoint(listener_config, endpoint, callbacks),
            .fd => |name| {
                const inherited = switch (Systemd.takeListenFdPreservingEnvironment(name)) {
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
        if (self.ready_notified) self.notifier.notifyStatus(&.{SdDaemon.stopping}, "draining");
        logger.info("lns", "stopping", "stopping: draining listeners, actors, the join link and storage", .{ .drain_timeout_s = self.config.drain_timeout });
        const now: i64 = @intCast(self.uv_runtime.clock().now());
        const budget_f = self.config.drain_timeout * @as(f64, @floatFromInt(std.time.ns_per_s));
        const budget: i64 = if (budget_f >= @as(f64, @floatFromInt(std.math.maxInt(i64)))) std.math.maxInt(i64) else @intFromFloat(budget_f);
        self.drain_deadline_ns = std.math.add(i64, now, budget) catch std.math.maxInt(i64);
        self.stdin.stop();
        if (self.rpc_servers_ready) self.rpc_servers.stop();
        if (self.station_joins) |*joins| joins.stopping = true;
        if (self.lns) |lns| lns.stop();
        self.gateway_activity.flush();
    }

    fn poll(self: *Serve) void {
        if (!self.stopping) {
            const now_ns: i64 = @intCast(self.uv_runtime.clock().now());
            _ = self.currentGpsAnchor(now_ns);
            if (self.tx_schedule_initialized) self.attempt_expiry.poll(now_ns, time.milliTimestamp());
            self.gateway_activity.poll(now_ns);
            self.event_retention.poll(now_ns, @as(f64, @floatFromInt(time.milliTimestamp())) / 1000.0);
            return;
        }
        if (!self.stopping or self.released) return;
        if (!self.drain_cancelled) if (self.drain_deadline_ns) |deadline| {
            if (@as(i64, @intCast(self.uv_runtime.clock().now())) >= deadline) {
                self.drain_cancelled = true;
                if (self.rpc_servers_ready) self.rpc_servers.cancel();
            }
        };
        const rpc_drained = !self.rpc_servers_ready or self.rpc_servers.drained();
        const lns_drained = if (self.lns) |lns| lns.drained() else true;
        const attempts_pending = self.tx_schedule_initialized and self.attempt_expiry.pending;
        if (self.station_joins) |*joins| if (joins.pending != 0) return;
        if (!rpc_drained or !lns_drained or self.class_c_pending != 0 or attempts_pending or self.event_retention.pending or self.gateway_activity.pending) return;
        if (self.join_ready) {
            self.join_runtime.deinit();
            self.join_ready = false;
        }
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
        if (self.metrics_listener_ready) self.metrics_listener.close();
        if (self.system_config) |*system_config| system_config.deinit();
        if (self.dependencies_ready) self.dependencies.deinit();
        if (self.join_ready) self.join_runtime.deinit();
        if (self.lns) |lns| {
            lns.destroy();
            self.lns = null;
        }
        self.gateway_activity.deinit();
        if (self.station_loaded) |*loaded| loaded.deinit();
        self.gpa.free(self.reservation_snapshot);
        self.reservation_snapshot = &.{};
        self.closeLoopHandles();
    }

    fn closeLoopHandles(self: *Serve) void {
        self.stdin.close();
        if (self.poll_timer) |timer| timer.close(null);
        self.poll_timer = null;
        for (self.signals[0..self.signals_initialized]) |signal| signal.close(null);
        self.signals_initialized = 0;
        if (self.uv_runtime_initialized) {
            self.uv_runtime.close(null);
            self.uv_runtime_initialized = false;
        }
    }

    fn metadata(context: *anyopaque, arena: Allocator, _: @import("../domain.zig").Dedup.LogicalUplink) anyerror!@import("../runtime/uplink_ingress.zig").Metadata {
        const self: *Serve = @ptrCast(@alignCast(context));
        _ = self;
        var random: u64 = 0;
        while (random == 0) {
            std.c.arc4random_buf(@ptrCast(&random), @sizeOf(u64));
            random &= std.math.maxInt(i64);
        }
        const correlation = try Domain.CorrelationId.ofInt64(@intCast(random));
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
        if (outcome == .join_requested) {
            if (self.station_joins) |*joins| {
                joins.recoverGateway(outcome.join_requested.logical.best.uplink.gateway);
                joins.start(outcome.join_requested.logical, outcome.join_requested.correlation_id);
            }
            return;
        }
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
            const bridge = gateway_runtime.gateway;
            if (!self.tx_schedule_initialized) return;
            self.class_c_pending += 1;
            const anchor = self.currentGpsAnchor(@intCast(self.uv_runtime.clock().now())) orelse discovered.accepted.gps_anchor;
            if (!ClassADispatch.start(self.gpa, gateway_runtime.storeService(), bridge, gateway_runtime.stationService(), self.uv_runtime.clock(), stationWallNow, &self.tx_schedule, .{ .context = self, .call = classCComplete }, discovered.accepted.candidate, discovered.accepted.receptions, discovered.accepted.decrypted, anchor, discovered.accepted.persisted.uplink_id, time.milliTimestamp())) self.class_c_pending -= 1;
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

    fn runStationOutcome(request: *StationOutcomeRequest, db: *Store.T) anyerror!@import("compat").Result(?Store.DownlinkTx.GatewayAttempt, Store.Error) {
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
        const complete = request.complete;
        serve.gpa.destroy(request.op);
        request.arena.deinit();
        serve.gpa.destroy(request);
        if (complete) |callback| callback.run(callback.context);
    }

    fn releaseStationReservation(context: *anyopaque, gateway: Domain.Eui64, tenant: Domain.TenantId, downlink_id: i64) void {
        const self: *Serve = @ptrCast(@alignCast(context));
        if (self.tx_schedule_initialized) self.tx_schedule.release(gateway, .{ .tenant = tenant, .attempt = downlink_id });
    }

    fn onStationOutcome(context: *anyopaque, router: u64, diid: i64, outcome: Station.Outcome) void {
        const self: *Serve = @ptrCast(@alignCast(context));
        _ = self.queueStationOutcome(router, diid, outcome, null);
    }

    fn onStationConfirmed(context: *anyopaque, router: u64, diid: i64, outcome: Station.Outcome, complete: Station.Service.Confirm) void {
        const self: *Serve = @ptrCast(@alignCast(context));
        if (!self.queueStationOutcome(router, diid, outcome, complete)) complete.run(complete.context);
    }

    fn queueStationOutcome(self: *Serve, router: u64, diid: i64, outcome: Station.Outcome, complete: ?Station.Service.Confirm) bool {
        if (diid < 0) return false;
        const runtime = self.lns orelse return false;
        const op = self.gpa.create(StationOutcomeOp) catch return false;
        const request = self.gpa.create(StationOutcomeRequest) catch {
            self.gpa.destroy(op);
            return false;
        };
        request.* = .{
            .serve = self,
            .op = op,
            .gateway = .{ .bits = router },
            .attempt_id = diid,
            .outcome = StationTxOutcome.fromStation(outcome),
            .complete = complete,
            .arena = std.heap.ArenaAllocator.init(self.gpa),
        };
        op.* = .{ .context = request, .operation = runStationOutcome, .done = doneStationOutcome };
        if (op.write(runtime.storeService(), .deadline) != null) {
            request.arena.deinit();
            self.gpa.destroy(request);
            self.gpa.destroy(op);
            return false;
        }
        return true;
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
            .on_message = onStationMessage,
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
    fn onStationMessage(context: *anyopaque, router: u64, _: BasicStation.Incoming) void {
        const self: *Serve = @ptrCast(@alignCast(context));
        if (self.station_joins) |*joins| joins.recoverGateway(router);
    }
    fn onGatewayTransmitReady(context: *anyopaque, gateway: u64) void {
        const self: *Serve = @ptrCast(@alignCast(context));
        if (self.station_joins) |*joins| joins.recoverGateway(gateway);
    }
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

    fn onSignal(signal: *uv.Signal, _: c_int) void {
        signal.getData(Serve).?.requestStop();
    }

    fn onPoll(timer: *uv.Timer) void {
        timer.getData(Serve).?.poll();
    }
};

fn renderRuntimeMetrics(context: *anyopaque, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const runtime: *LnsRuntime.Runtime = @ptrCast(@alignCast(context));
    try runtime.renderMetrics(writer);
}

pub fn run(gpa: Allocator, config: CliConfig.Config) u8 {
    return Serve.run(gpa, config);
}
