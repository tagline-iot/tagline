//! LNS routing adapter around the generic Semtech UDP listener.
//! Port of `bin/lns/gateway_bridge.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../../lib/async/async_core.zig");
const uv_c = @import("uv_c");
const GatewayCore = @import("../../lib/lorawan/gateway_core.zig");
const Gwmp = @import("../../lib/lorawan/gwmp/gwmp.zig");
const Json = @import("../../lib/lorawan/gwmp/gwmp_json.zig");
const ListenerMod = @import("../../lib/lorawan/gwmp/udp_listener.zig");
const Session = @import("../../lib/lorawan/gwmp/udp_session.zig");
const Route = @import("gateway_route.zig");
const Domain = @import("domain.zig");
const logger = @import("../../lib/logger.zig");
const StationRuntime = @import("runtime/station_runtime.zig");

pub const Callbacks = struct {
    context: *anyopaque,
    tx_ack: ?*const fn (*anyopaque, Domain.TenantId, attempt_id: i64, Domain.Attempt.Outcome) void = null,
    transmit_ready: ?*const fn (*anyopaque, u64) void = null,
};

pub const Error = enum { wrong_timing, late, no_listener, no_path, invalid, send_failed };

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

    /// Create and start a bound Semtech listener. The listener and its queue
    /// stay owned by this bridge until `destroy`.
    pub fn create(
        gpa: Allocator,
        loop: *uv_c.uv_loop_t,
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
        }, address);
        errdefer listener.destroy();
        self.* = .{ .gpa = gpa, .listener = listener, .runtime = runtime, .callbacks = callbacks };
        try listener.run();
        return self;
    }

    /// Serve an already bound systemd datagram socket. The generic listener
    /// duplicates the descriptor, preserving ownership of the caller's fd.
    pub fn ofSocket(
        gpa: Allocator,
        loop: *uv_c.uv_loop_t,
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
        }, null, fd);
        errdefer listener.destroy();
        self.* = .{ .gpa = gpa, .listener = listener, .runtime = runtime, .callbacks = callbacks };
        try listener.run();
        return self;
    }

    pub fn destroy(self: *Bridge) void {
        const gpa = self.gpa;
        self.listener.destroy();
        gpa.destroy(self);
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
                    switch (self.runtime.ingress.ingest(uplink, received_at, self.runtime.adapter.completion)) {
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
        switch (target) {
            .join => self.counters.tx_acks_ignored += 1,
            .data => |data| {
                var arena_state = std.heap.ArenaAllocator.init(self.gpa);
                defer arena_state.deinit();
                const outcome = Route.txAckOutcome(arena_state.allocator(), json) catch {
                    self.counters.tx_acks_ignored += 1;
                    return;
                };
                switch (outcome) {
                    .err => self.counters.tx_acks_ignored += 1,
                    .ok => |value| {
                        if (self.callbacks.tx_ack) |callback| {
                            callback(self.callbacks.context, data.tenant, data.attempt_id, value);
                            self.counters.tx_acks_applied += 1;
                        } else self.counters.tx_acks_ignored += 1;
                    },
                }
            },
        }
    }

    pub fn sendData(self: *Bridge, now_ns: i64, deadline_mono_ms: i64, coding_rate: ?Json.CodingRate, power_dbm: i64, downlink: GatewayCore.Downlink, target: Route.Target) Error!void {
        switch (downlink.timing) {
            .concentrator => |counter| if (counter != .tmst) return error.wrong_timing,
            .immediate, .gps => return error.wrong_timing,
        }
        if (@divTrunc(now_ns, 1_000_000) >= deadline_mono_ms) return error.late;
        return self.send(now_ns, coding_rate, power_dbm, downlink, target);
    }

    pub fn sendJoin(self: *Bridge, now_ns: i64, coding_rate: ?Json.CodingRate, power_dbm: i64, downlink: GatewayCore.Downlink) Error!void {
        switch (downlink.timing) {
            .concentrator => |counter| if (counter == .xtime) return error.wrong_timing,
            .immediate, .gps => {},
        }
        return self.send(now_ns, coding_rate, power_dbm, downlink, .join);
    }

    fn send(self: *Bridge, now_ns: i64, coding_rate: ?Json.CodingRate, power_dbm: i64, downlink: GatewayCore.Downlink, target: Route.Target) Error!void {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const txpk = switch (Route.txpk(arena_state.allocator(), downlink, coding_rate, power_dbm) catch return error.invalid) {
            .ok => |value| value,
            .err => return error.invalid,
        };
        const json = Json.encodePullResp(arena_state.allocator(), txpk) catch return error.invalid;
        const token = self.listener.session.next_token;
        self.pending.add(now_ns, downlink.gateway, token, target);
        switch (self.listener.sendDownlink(Route.gatewayEui(@bitCast(downlink.gateway)), json)) {
            .ok => self.counters.downlinks_sent += 1,
            .err => |err| {
                _ = self.pending.take(now_ns, downlink.gateway, token);
                self.counters.downlinks_refused += 1;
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
};

// PORT STATUS
// source: bin/lns/gateway_bridge.ml
// status: active UDP receive, uplink callbacks, downlink send/token tracking,
//         and TX_ACK routing ported; runtime tx outcome callbacks are injected.
