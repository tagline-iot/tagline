//! LNS routing adapter around the generic Semtech UDP listener.
//! Port of `bin/lns/gateway_bridge.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../../lib/async/async_core.zig");
const uv = @import("../../lib/uv.zig");
const GatewayCore = @import("../../lib/lorawan/gateway_core.zig");
const Gwmp = @import("../../lib/lorawan/gwmp/gwmp.zig");
const Json = @import("../../lib/lorawan/gwmp/gwmp_json.zig");
const ListenerMod = @import("../../lib/lorawan/gwmp/udp_listener.zig");
const Session = @import("../../lib/lorawan/gwmp/udp_session.zig");
const Route = @import("gateway_route.zig");
const Domain = @import("domain.zig");
const logger = @import("../../lib/logger.zig");
const StationRuntime = @import("runtime/station_runtime.zig");
const Store = @import("store.zig");
const UplinkStream = core.Stream(ListenerMod.QueuedUplink);

pub const Callbacks = struct {
    context: *anyopaque,
    tx_ack: ?*const fn (*anyopaque, Domain.TenantId, attempt_id: i64, Domain.Attempt.Outcome) void = null,
    transmit_ready: ?*const fn (*anyopaque, u64) void = null,
    observe_uplink: ?*const fn (*anyopaque, GatewayCore.Uplink, received_mono_ns: i64) void = null,
    /// Every packet accepted from a gateway, keepalives included.
    observe_packet: ?*const fn (*anyopaque, Session.Observed) void = null,
    /// A gateway's answer to a downlink this bridge sent.
    observe_transmit: ?*const fn (*anyopaque, gateway: u64, accepted: bool) void = null,
};

pub const Error = error{ wrong_timing, late, no_listener, no_path, invalid, send_failed };

pub const Counters = struct {
    push_data_undecodable: u64 = 0,
    rxpk_rejected: u64 = 0,
    uplinks_submitted: u64 = 0,
    downlinks_sent: u64 = 0,
    downlinks_refused: u64 = 0,
    tx_acks_applied: u64 = 0,
    tx_acks_ignored: u64 = 0,
};

pub const Bridge = struct {
    gpa: Allocator,
    listener: *ListenerMod.Listener,
    runtime: *StationRuntime.Runtime,
    callbacks: Callbacks,
    pending: Route.Pending = .{},
    counters: Counters = .{},
    pending_tx_acks: usize = 0,
    running_consumer: bool = false,
    taker: UplinkStream.Taker = .{ .task = .{ .run = onQueueItem } },

    /// Create and start a bound Semtech listener. The listener and its queue
    /// stay owned by this bridge until `destroy`.
    pub fn create(
        gpa: Allocator,
        loop: uv.Loop,
        config: ListenerMod.Config,
        address: Session.Address,
        queue: *core.RunQueue,
        clock: core.Clock,
        runtime: *StationRuntime.Runtime,
        callbacks: Callbacks,
    ) !*Bridge {
        const self = try gpa.create(Bridge);
        errdefer gpa.destroy(self);
        const listener = try ListenerMod.Listener.create(gpa, loop, config, .{
            .queue = queue,
            .clock = clock,
            .on_transmit_ready = .{ .ctx = self, .call = onTransmitReady },
            .on_packet = .{ .ctx = self, .call = onPacket },
        }, address);
        errdefer listener.destroy();
        self.* = .{ .gpa = gpa, .listener = listener, .runtime = runtime, .callbacks = callbacks };
        try listener.run();
        self.startConsumer();
        return self;
    }

    /// Serve an already bound systemd datagram socket. The generic listener
    /// duplicates the descriptor, preserving ownership of the caller's fd.
    pub fn ofSocket(
        gpa: Allocator,
        loop: uv.Loop,
        config: ListenerMod.Config,
        fd: std.posix.socket_t,
        queue: *core.RunQueue,
        clock: core.Clock,
        runtime: *StationRuntime.Runtime,
        callbacks: Callbacks,
    ) !*Bridge {
        const self = try gpa.create(Bridge);
        errdefer gpa.destroy(self);
        const listener = try ListenerMod.Listener.ofSocket(gpa, loop, config, .{
            .queue = queue,
            .clock = clock,
            .on_transmit_ready = .{ .ctx = self, .call = onTransmitReady },
            .on_packet = .{ .ctx = self, .call = onPacket },
        }, null, fd);
        errdefer listener.destroy();
        self.* = .{ .gpa = gpa, .listener = listener, .runtime = runtime, .callbacks = callbacks };
        try listener.run();
        self.startConsumer();
        return self;
    }

    pub fn destroy(self: *Bridge) void {
        const gpa = self.gpa;
        self.stopConsumer();
        self.listener.stop();
        std.debug.assert(self.drained());
        self.listener.destroy();
        gpa.destroy(self);
    }

    pub fn stop(self: *Bridge) void {
        self.stopConsumer();
        self.listener.stop();
    }

    pub fn drained(self: *const Bridge) bool {
        return !self.running_consumer and self.pending_tx_acks == 0;
    }

    /// Begin consuming queued datagrams on the listener's shared RunQueue.
    pub fn startConsumer(self: *Bridge) void {
        if (self.running_consumer) return;
        self.running_consumer = true;
        self.consumeAvailable();
    }

    /// Stop the consumer and discard an item already handed to its taker.
    pub fn stopConsumer(self: *Bridge) void {
        if (!self.running_consumer) return;
        self.running_consumer = false;
        if (self.listener.uplinks.withdrawTaker(&self.taker)) |item| item.deinit(self.gpa);
    }

    fn consumeAvailable(self: *Bridge) void {
        while (self.running_consumer) {
            const item = self.listener.uplinks.take(&self.taker) orelse return;
            self.handle(item, @intCast(self.listener.clock.now()));
        }
    }

    fn onQueueItem(task: *core.Task) void {
        const taker: *UplinkStream.Taker = @fieldParentPtr("task", task);
        const self: *Bridge = @fieldParentPtr("taker", taker);
        if (!self.running_consumer) {
            taker.item.deinit(self.gpa);
            return;
        }
        self.handle(taker.item, @intCast(self.listener.clock.now()));
        self.consumeAvailable();
    }

    pub fn tryTake(self: *Bridge) ?ListenerMod.QueuedUplink {
        return self.listener.uplinks.tryTake();
    }

    /// Route one queued PUSH_DATA or TX_ACK packet. `now_ns` is monotonic.
    pub fn handle(self: *Bridge, item: ListenerMod.QueuedUplink, now_ns: i64) void {
        defer item.deinit(self.gpa);
        switch (item.uplink) {
            .push_data => |packet| self.pushData(packet.gateway, packet.received_at, packet.json),
            .tx_ack => |packet| self.txAck(packet.gateway, packet.token, packet.json, now_ns),
        }
    }

    fn pushData(self: *Bridge, gateway: Gwmp.GatewayEui, received_at: i64, json: []const u8) void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const decoded = Route.pushData(arena_state.allocator(), gateway, json) catch {
            self.counters.push_data_undecodable += 1;
            return;
        };
        switch (decoded) {
            .err => {
                self.counters.push_data_undecodable += 1;
                logger.debug("lns.gateway", "push_data_undecodable", "PUSH_DATA JSON could not be decoded", .{});
            },
            .ok => |data| {
                self.counters.rxpk_rejected += data.rejected;
                for (data.uplinks) |uplink| {
                    if (self.callbacks.observe_uplink) |observe| observe(self.callbacks.context, uplink, received_at);
                    switch (self.runtime.ingest(uplink, received_at)) {
                        .started, .aggregated => self.counters.uplinks_submitted += 1,
                        else => {},
                    }
                }
            },
        }
    }

    fn txAck(self: *Bridge, gateway: Gwmp.GatewayEui, token: Gwmp.Token, json: []const u8, now_ns: i64) void {
        const target = self.pending.take(now_ns, gateway.toU64(), token) orelse {
            self.counters.tx_acks_ignored += 1;
            return;
        };
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const decoded = Route.txAckOutcome(arena_state.allocator(), json) catch {
            self.counters.tx_acks_ignored += 1;
            return;
        };
        const outcome = switch (decoded) {
            .ok => |value| value,
            .err => {
                self.counters.tx_acks_ignored += 1;
                return;
            },
        };
        if (self.callbacks.observe_transmit) |observe| observe(self.callbacks.context, gateway.toU64(), outcome == .accepted);
        switch (target) {
            .join => self.counters.tx_acks_ignored += 1,
            .data => |data| if (self.callbacks.tx_ack) |callback| {
                callback(self.callbacks.context, data.tenant, data.attempt_id, outcome);
                self.counters.tx_acks_applied += 1;
            } else self.recordOutcome(data.tenant, data.attempt_id, outcome, now_ns),
        }
    }

    pub fn sendData(self: *Bridge, now_ns: i64, deadline_mono_ms: i64, power_dbm: i64, downlink: GatewayCore.Downlink, target: Route.Target) Error!void {
        switch (downlink.timing) {
            .concentrator => |counter| if (counter != .tmst) return error.wrong_timing,
            .immediate => return error.wrong_timing,
            .gps => {},
        }
        if (@divTrunc(now_ns, 1_000_000) >= deadline_mono_ms) return error.late;
        return self.send(now_ns, power_dbm, downlink, target);
    }

    /// Send an immediate Class C data downlink through the normal data
    /// acknowledgment route. The monotonic deadline limits how long the
    /// gateway may wait before handoff; the gateway transmits as soon as it
    /// can after accepting the packet.
    pub fn sendImmediateData(self: *Bridge, now_ns: i64, deadline_mono_ms: i64, power_dbm: i64, downlink: GatewayCore.Downlink, target: Route.Target) Error!void {
        switch (downlink.timing) {
            .immediate => {},
            .concentrator, .gps => return error.wrong_timing,
        }
        if (@divTrunc(now_ns, 1_000_000) >= deadline_mono_ms) return error.late;
        return self.send(now_ns, power_dbm, downlink, target);
    }

    pub fn sendJoin(self: *Bridge, now_ns: i64, power_dbm: i64, downlink: GatewayCore.Downlink) Error!void {
        switch (downlink.timing) {
            .concentrator => |counter| if (counter == .xtime) return error.wrong_timing,
            .immediate, .gps => {},
        }
        return self.send(now_ns, power_dbm, downlink, .join);
    }

    /// Whether a gateway has sent a recent PULL_DATA and can receive a
    /// downlink. Restart recovery uses this to leave handoffs pending until
    /// the forwarder reconnects.
    pub fn hasGatewayPath(self: *Bridge, now_ns: i64, gateway: u64) bool {
        return self.listener.session.gatewayAddress(now_ns, Route.gatewayEui(@bitCast(gateway))) != null;
    }

    fn send(self: *Bridge, now_ns: i64, power_dbm: i64, downlink: GatewayCore.Downlink, target: Route.Target) Error!void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const txpk = switch (Route.txpk(arena_state.allocator(), downlink, power_dbm) catch return error.invalid) {
            .ok => |value| value,
            .err => |err| {
                logger.err("lns.gateway", "downlink_invalid", "a downlink could not be encoded for the gateway", .{ .reason = @tagName(err) });
                return error.invalid;
            },
        };
        const json = Json.encodePullResp(arena_state.allocator(), txpk) catch return error.invalid;
        const token = self.listener.session.next_token;
        self.pending.add(now_ns, downlink.gateway, token, target);
        switch (self.listener.sendDownlink(Route.gatewayEui(@bitCast(downlink.gateway)), json)) {
            .ok => self.counters.downlinks_sent += 1,
            .err => |err| {
                _ = self.pending.take(now_ns, downlink.gateway, token);
                self.counters.downlinks_refused += 1;
                logger.warn("lns.gateway", "downlink_refused", "a downlink could not be sent to the gateway", .{ .reason = @tagName(err) });
                return switch (err) {
                    .downlink => error.no_path,
                    .send_failed => error.send_failed,
                };
            },
        }
    }

    fn onTransmitReady(context: ?*anyopaque, gateway: Gwmp.GatewayEui) void {
        const self: *Bridge = @ptrCast(@alignCast(context.?));
        if (self.callbacks.transmit_ready) |callback| callback(self.callbacks.context, gateway.toU64());
    }

    fn onPacket(context: ?*anyopaque, observed: Session.Observed) void {
        const self: *Bridge = @ptrCast(@alignCast(context.?));
        if (self.callbacks.observe_packet) |observe| observe(self.callbacks.context, observed);
    }

    const AckRequest = struct {
        gpa: Allocator,
        bridge: *Bridge,
        tenant: Domain.TenantId,
        attempt_id: i64,
        now_ms: i64,
        now_mono_ms: i64,
        outcome: Domain.Attempt.Outcome,
        unknown_code: ?[]u8,
        operation: *AckOperation,
    };
    const AckOperation = Store.Service.Op(*AckRequest, bool, void);

    fn recordOutcome(self: *Bridge, tenant: Domain.TenantId, attempt_id: i64, outcome: Domain.Attempt.Outcome, now_ns: i64) void {
        const request = self.gpa.create(AckRequest) catch {
            self.counters.tx_acks_ignored += 1;
            return;
        };
        const operation = self.gpa.create(AckOperation) catch {
            self.gpa.destroy(request);
            self.counters.tx_acks_ignored += 1;
            return;
        };
        var owned_outcome = outcome;
        var unknown_code: ?[]u8 = null;
        if (outcome == .rejected and outcome.rejected == .unknown) {
            unknown_code = self.gpa.dupe(u8, outcome.rejected.unknown) catch {
                self.gpa.destroy(operation);
                self.gpa.destroy(request);
                self.counters.tx_acks_ignored += 1;
                return;
            };
            owned_outcome.rejected.unknown = unknown_code.?;
        }
        const wall_ms_f = self.runtime.wall_now() * 1000;
        if (!std.math.isFinite(wall_ms_f) or wall_ms_f < 0 or wall_ms_f >= 0x1p63) {
            if (unknown_code) |code| self.gpa.free(code);
            self.gpa.destroy(operation);
            self.gpa.destroy(request);
            self.counters.tx_acks_ignored += 1;
            return;
        }
        request.* = .{
            .gpa = self.gpa,
            .bridge = self,
            .tenant = tenant,
            .attempt_id = attempt_id,
            .now_ms = @intFromFloat(wall_ms_f),
            .now_mono_ms = @divTrunc(now_ns, 1_000_000),
            .outcome = owned_outcome,
            .unknown_code = unknown_code,
            .operation = operation,
        };
        operation.* = .{ .context = request, .operation = runAck, .done = doneAck };
        self.pending_tx_acks += 1;
        if (operation.write(self.runtime.ingress.store, .deadline) != null) {
            self.pending_tx_acks -= 1;
            self.counters.tx_acks_ignored += 1;
            destroyAck(request);
        }
    }

    fn runAck(request: *AckRequest, db: *Store.T) anyerror!@import("../../lib/result.zig").Result(bool, void) {
        var arena_state = std.heap.ArenaAllocator.init(request.gpa);
        defer arena_state.deinit();
        return switch (Store.DownlinkTx.recordOutcome(db, arena_state.allocator(), request.tenant, request.attempt_id, request.now_ms, request.now_mono_ms, request.outcome)) {
            .ok => |value| .{ .ok = value },
            .err => .{ .err = {} },
        };
    }

    fn doneAck(request: *AckRequest, result: AckOperation.Outcome) void {
        const self = request.bridge;
        self.pending_tx_acks -= 1;
        if (result) |stored| switch (stored) {
            .ok => |applied| if (applied) {
                self.counters.tx_acks_applied += 1;
            } else {
                self.counters.tx_acks_ignored += 1;
            },
            .err => self.counters.tx_acks_ignored += 1,
        } else |_| self.counters.tx_acks_ignored += 1;
        destroyAck(request);
    }

    fn destroyAck(request: *AckRequest) void {
        if (request.unknown_code) |code| request.gpa.free(code);
        request.gpa.destroy(request.operation);
        request.gpa.destroy(request);
    }
};

// PORT STATUS
// source: bin/lns/gateway_bridge.ml
// status: active UDP receive, uplink callbacks, downlink send/token tracking,
//         and TX_ACK routing ported; runtime tx outcome callbacks are injected.
