//! Class B ping-slot queue, reservation, commit and UDP handoff lifecycle.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const ClassB = @import("class_b.zig");
const ClassA = @import("class_a.zig");
const TxSchedule = @import("tx_schedule.zig");
const Bridge = @import("../gateway_bridge.zig").Bridge;
const StationService = @import("../station_server/service.zig");
const GatewayCore = @import("../../../lib/lorawan/gateway_core.zig");
const core = @import("../../../lib/async/async_core.zig");

const PrepareOp = Store.Service.Op(*Dispatch, bool, Store.Error);
const CommitOp = Store.Service.Op(*Dispatch, void, Store.Error);
const HandoffOp = Store.Service.Op(*Dispatch, void, Store.Error);
pub const Completion = struct { context: *anyopaque, call: *const fn (*anyopaque) void };

pub fn stationMessage(arena: Allocator, sender: StationService.Sender, dev_eui: Domain.Eui64, diid: i64, downlink: GatewayCore.Downlink) Allocator.Error!@import("../../../lib/result.zig").Result(@import("../../../lib/lorawan/basic_station.zig").Dnmsg, GatewayCore.Station.Error) {
    return GatewayCore.Station.toDnmsg(arena, .{ .fsk_bitrate = 50_000, .data_rates = sender.dataRates(), .dev_eui = dev_eui.bits, .diid = diid, .priority = 0 }, downlink);
}

const Dispatch = struct {
    gpa: Allocator,
    service: *Store.Service.Service,
    bridge: *Bridge,
    station: ?*StationService,
    schedule: *TxSchedule.Schedule,
    completion: Completion,
    counted: bool = false,
    candidate: Domain.Resolution.Candidate,
    receptions: [Domain.Dedup.max_observations]Domain.Dedup.Reception,
    reception_len: usize,
    anchor: ClassB.Anchor,
    cfg: ClassB.Config,
    arena: std.heap.ArenaAllocator,
    prepare_op: ?*PrepareOp = null,
    commit_op: ?*CommitOp = null,
    handoff_op: ?*HandoffOp = null,
    work: ?ClassB.Work = null,
    session: ?Store.Session = null,
    slots: []const ClassB.Slot = &.{},
    slot_index: usize = 0,
    gateway_index: usize = 0,
    gateway: ?Domain.Eui64 = null,
    frame_counter: i64 = 0,
    phy_payload: ?[]const u8 = null,
    attempt_id: ?i64 = null,
    now_ms: i64,
    reservation_held: bool = false,
    timer: core.Clock.Timer = .{ .task = .{ .run = onArm } },
    downlink: ?GatewayCore.Downlink = null,
    slot: ?ClassB.Slot = null,
    handoff_done: bool = false,
    reserve_in_progress: bool = false,
    synchronous_decision: ?TxSchedule.Decision = null,

    fn receptionFor(self: *Dispatch, gateway: Domain.Eui64) ?Domain.Dedup.Reception {
        for (self.receptions[0..self.reception_len]) |reception| {
            if (reception.uplink.gateway != gateway.bits) continue;
            if (reception.uplink.counter) |counter| if (counter == .tmst) return reception;
        }
        return null;
    }

    fn runPrepare(self: *Dispatch, db: *Store.T) anyerror!@import("../../../lib/result.zig").Result(bool, Store.Error) {
        self.now_ms = @intFromFloat(self.bridge.runtime.wall_now() * 1000.0);
        const readiness = switch (ClassB.queued(self.arena.allocator(), db, self.candidate.tenant_id, self.candidate.dev_eui, self.candidate.activation_id, self.now_ms)) {
            .ok => |value| value,
            .err => |err| return .{ .err = err },
        };
        if (readiness == .inactive) return .{ .ok = false };
        const work = readiness.queued;
        if (work.gateways.len == 0) return .{ .ok = false };
        const session = switch (Store.loadSession(db, self.arena.allocator(), self.candidate.tenant_id, self.candidate.activation_id)) {
            .ok => |value| value,
            .err => |err| return .{ .err = err },
        };
        const slots = try ClassB.slots(self.arena.allocator(), self.cfg, self.anchor, @intCast(self.bridge.listener.clock.now()), work.remaining_ms, session.candidate.dev_addr, work.periodicity);
        if (slots.len == 0) return .{ .ok = false };
        const keys = switch (Store.loadSessionKeys(db, self.arena.allocator(), self.candidate.tenant_id, self.candidate.activation_id)) {
            .ok => |value| value,
            .err => |err| return .{ .err = err },
        };
        defer {
            std.crypto.secureZero(u8, @constCast(keys.network_session_key));
            std.crypto.secureZero(u8, @constCast(keys.application_session_key));
        }
        const counter = std.math.add(i64, session.a_fcnt_down, 1) catch return .{ .err = .counter_exhausted };
        const framed = switch (try ClassA.frame(self.arena.allocator(), work.claim, ClassB.data_rate, "", session.candidate.dev_addr, counter, keys.network_session_key, keys.application_session_key)) {
            .ok => |value| value,
            .err => |err| return .{ .err = err },
        };
        self.work = work;
        self.session = session;
        self.slots = slots;
        self.phy_payload = framed;
        self.frame_counter = counter;
        return .{ .ok = true };
    }

    fn donePrepare(self: *Dispatch, outcome: PrepareOp.Outcome) void {
        const op = self.prepare_op.?;
        self.prepare_op = null;
        self.gpa.destroy(op);
        const result = outcome catch return self.destroy();
        switch (result) {
            .err => self.destroy(),
            .ok => |ready| if (!ready) self.destroy() else self.trySlot(),
        }
    }

    fn trySlot(self: *Dispatch) void {
        const work = self.work orelse return self.destroy();
        while (self.slot_index < self.slots.len) {
            const slot = self.slots[self.slot_index];
            if (work.previous_tx_ms) |previous| if (@divTrunc(slot.udp_mono_us, std.time.us_per_ms) <= previous) {
                self.slot_index += 1;
                self.gateway_index = 0;
                continue;
            };
            while (self.gateway_index < work.gateways.len) {
                const gateway = work.gateways[self.gateway_index];
                self.gateway_index += 1;
                if (self.receptionFor(gateway) == null) continue;
                const guard = self.cfg.guard_us +% (slot.udp_mono_us -% slot.mono_us);
                const interval = TxSchedule.interval(slot.mono_us, guard, ClassB.data_rate, @intCast(self.phy_payload.?.len), .{ .tenant = self.candidate.tenant_id, .attempt = work.claim.id });
                self.slot = slot;
                self.gateway = gateway;
                self.reserve_in_progress = true;
                self.schedule.reserve(gateway, interval, .{ .context = self, .call = onReserved });
                self.reserve_in_progress = false;
                if (self.synchronous_decision) |decision| {
                    self.synchronous_decision = null;
                    if (decision == .reserved) {
                        self.handleReserved(decision);
                        return;
                    }
                    continue;
                }
                return;
            }
            self.slot_index += 1;
            self.gateway_index = 0;
        }
        self.destroy();
    }

    fn onReserved(context: *anyopaque, decision: TxSchedule.Decision) void {
        const self: *Dispatch = @ptrCast(@alignCast(context));
        if (self.reserve_in_progress) {
            self.synchronous_decision = decision;
            return;
        }
        self.handleReserved(decision);
    }

    fn handleReserved(self: *Dispatch, decision: TxSchedule.Decision) void {
        if (decision == .busy or decision == .unavailable) return self.trySlot();
        self.reservation_held = true;
        const op = self.gpa.create(CommitOp) catch return self.destroy();
        self.commit_op = op;
        op.* = .{ .context = self, .operation = runCommit, .done = doneCommit };
        if (op.write(self.service, .normal) != null) self.destroy();
    }

    fn runCommit(self: *Dispatch, db: *Store.T) anyerror!@import("../../../lib/result.zig").Result(void, Store.Error) {
        const work = self.work orelse return .{ .err = .invalid_frame };
        const session = self.session orelse return .{ .err = .stale_activation };
        const slot = self.slot orelse return .{ .err = .invalid_frame };
        const gateway = self.gateway orelse return .{ .err = .invalid_frame };
        const radio: Store.DownlinkTx.Radio = .{ .gateway = gateway, .frequency_hz = ClassB.frequency_hz, .data_rate = ClassB.data_rate, .coding_rate = "4/5", .power_dbm = 16, .handoff_deadline_ms = slot.handoff_ms, .outcome_deadline_ms = slot.outcome_ms };
        self.now_ms = @intFromFloat(self.bridge.runtime.wall_now() * 1000.0);
        const committed = Store.DownlinkTx.commitGps(db, self.arena.allocator(), self.candidate.tenant_id, work.claim.id, .{ .id = self.candidate.activation_id, .expected_version = session.version }, self.frame_counter, self.phy_payload.?, slot.gps, radio, self.now_ms, @divTrunc(@as(i64, @intCast(self.bridge.listener.clock.now())), std.time.ns_per_ms));
        return switch (committed) {
            .ok => |value| blk: {
                self.attempt_id = value.attempt_id;
                break :blk .{ .ok = {} };
            },
            .err => |err| .{ .err = err },
        };
    }

    fn doneCommit(self: *Dispatch, outcome: CommitOp.Outcome) void {
        const op = self.commit_op.?;
        self.commit_op = null;
        self.gpa.destroy(op);
        const result = outcome catch return self.releaseAndDestroy();
        switch (result) {
            .err => self.releaseAndDestroy(),
            .ok => {
                const slot = self.slot orelse return self.releaseAndDestroy();
                self.bridge.listener.clock.sleepUntil(&self.timer, @intCast(@max(slot.arm_us *% 1_000, 0)));
            },
        }
    }

    fn onArm(task: *core.Task) void {
        const timer: *core.Clock.Timer = @fieldParentPtr("task", task);
        const self: *Dispatch = @fieldParentPtr("timer", timer);
        const slot = self.slot orelse return self.destroy();
        const gateway = self.gateway orelse return self.destroy();
        const now_ns: i64 = @intCast(self.bridge.listener.clock.now());
        const now_us = @divTrunc(now_ns, std.time.ns_per_us);
        const downlink: GatewayCore.Downlink = .{ .gateway = gateway.bits, .phy_payload = self.phy_payload.?, .frequency_hz = ClassB.frequency_hz, .data_rate = ClassB.data_rate, .timing = .{ .gps = slot.gps.toUs() } };
        if (@divTrunc(now_us, std.time.us_per_ms) >= slot.handoff_ms) return self.enqueueMiss();
        self.downlink = downlink;
        const op = self.gpa.create(HandoffOp) catch return self.destroy();
        self.handoff_op = op;
        op.* = .{ .context = self, .operation = runHandoff, .done = doneHandoff };
        if (op.write(self.service, .deadline) != null) self.destroy();
    }

    fn runHandoff(self: *Dispatch, db: *Store.T) anyerror!@import("../../../lib/result.zig").Result(void, Store.Error) {
        self.now_ms = @intFromFloat(self.bridge.runtime.wall_now() * 1000.0);
        const mode = ClassB.currentMode(db, self.candidate.tenant_id, self.candidate.dev_eui, self.attempt_id.?, self.now_ms);
        const eligible = switch (mode) {
            .ok => |value| value,
            .err => |err| return .{ .err = err },
        };
        if (!eligible) {
            const missed = Store.DownlinkTx.missGps(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.now_ms);
            return switch (missed) {
                .ok => blk: {
                    self.handoff_done = true;
                    break :blk .{ .ok = {} };
                },
                .err => |err| .{ .err = err },
            };
        }
        return switch (Store.DownlinkTx.recordHandoff(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.now_ms, @divTrunc(@as(i64, @intCast(self.bridge.listener.clock.now())), std.time.ns_per_ms))) {
            .ok => .{ .ok = {} },
            .err => |err| .{ .err = err },
        };
    }

    fn runMiss(self: *Dispatch, db: *Store.T) anyerror!@import("../../../lib/result.zig").Result(void, Store.Error) {
        self.now_ms = @intFromFloat(self.bridge.runtime.wall_now() * 1000.0);
        return switch (Store.DownlinkTx.missGps(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.now_ms)) {
            .ok => .{ .ok = {} },
            .err => |err| .{ .err = err },
        };
    }

    fn runSendFailure(self: *Dispatch, db: *Store.T) anyerror!@import("../../../lib/result.zig").Result(void, Store.Error) {
        self.now_ms = @intFromFloat(self.bridge.runtime.wall_now() * 1000.0);
        return switch (Store.DownlinkTx.recordOutcome(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.now_ms, @divTrunc(@as(i64, @intCast(self.bridge.listener.clock.now())), std.time.ns_per_ms), .{ .rejected = .{ .unknown = "SEND_FAILED" } })) {
            .ok => .{ .ok = {} },
            .err => |err| .{ .err = err },
        };
    }

    fn enqueueMiss(self: *Dispatch) void {
        self.handoff_done = true;
        const op = self.gpa.create(HandoffOp) catch return self.destroy();
        self.handoff_op = op;
        op.* = .{ .context = self, .operation = runMiss, .done = doneHandoff };
        if (op.write(self.service, .deadline) != null) self.destroy();
    }

    fn doneHandoff(self: *Dispatch, outcome: HandoffOp.Outcome) void {
        const op = self.handoff_op.?;
        self.handoff_op = null;
        self.gpa.destroy(op);
        const result = outcome catch return self.releaseAndDestroy();
        if (result == .err) return self.releaseAndDestroy();
        if (self.handoff_done) return self.releaseAndDestroy();
        const downlink = self.downlink orelse return self.releaseAndDestroy();
        const slot = self.slot orelse return self.releaseAndDestroy();
        const gateway = self.gateway orelse return self.releaseAndDestroy();
        const now_ns: i64 = @intCast(self.bridge.listener.clock.now());
        if (self.station) |station| if (station.sender(gateway.bits)) |sender| {
            const message = switch (stationMessage(self.arena.allocator(), sender, self.candidate.dev_eui, self.attempt_id.?, downlink) catch return self.enqueueSendFailure()) {
                .ok => |value| value,
                .err => return self.enqueueSendFailure(),
            };
            const guard_ms = @divTrunc(self.cfg.guard_us +% 999, 1_000);
            sender.send(.{ .handoff_deadline_mono_ms = slot.handoff_ms, .expires_mono_ms = slot.handoff_ms +| 5_001 +| guard_ms }, .{ .downlink = .{ .diid = self.attempt_id.?, .message = message } }) catch return self.enqueueSendFailure();
            self.keepReservation();
            return self.destroy();
        };
        if (self.bridge.sendData(now_ns, slot.handoff_ms, null, 16, downlink, .{ .data = .{ .tenant = self.candidate.tenant_id, .attempt_id = self.attempt_id.? } })) |_| {
            self.keepReservation();
            return self.destroy();
        } else |_| {
            self.enqueueSendFailure();
        }
    }

    fn enqueueSendFailure(self: *Dispatch) void {
        self.handoff_done = true;
        const failure = self.gpa.create(HandoffOp) catch return self.releaseAndDestroy();
        self.handoff_op = failure;
        failure.* = .{ .context = self, .operation = runSendFailure, .done = doneHandoff };
        if (failure.write(self.service, .deadline) != null) self.releaseAndDestroy();
    }

    fn keepReservation(self: *Dispatch) void {
        self.reservation_held = false;
    }

    fn releaseAndDestroy(self: *Dispatch) void {
        if (self.reservation_held) {
            self.schedule.release(self.gateway.?, .{ .tenant = self.candidate.tenant_id, .attempt = self.work.?.claim.id });
            self.reservation_held = false;
        }
        self.destroy();
    }

    fn destroy(self: *Dispatch) void {
        if (self.reservation_held) self.schedule.release(self.gateway.?, .{ .tenant = self.candidate.tenant_id, .attempt = self.work.?.claim.id });
        self.bridge.listener.clock.cancel(&self.timer);
        if (self.prepare_op) |op| self.gpa.destroy(op);
        if (self.commit_op) |op| self.gpa.destroy(op);
        if (self.handoff_op) |op| self.gpa.destroy(op);
        self.arena.deinit();
        if (self.counted) self.completion.call(self.completion.context);
        self.gpa.destroy(self);
    }
};

pub fn start(gpa: Allocator, service: *Store.Service.Service, bridge: *Bridge, station: ?*StationService, schedule: *TxSchedule.Schedule, completion: Completion, candidate: Domain.Resolution.Candidate, receptions: []const Domain.Dedup.Reception, anchor: ClassB.Anchor, cfg: ClassB.Config, now_ms: i64) bool {
    if (receptions.len == 0 or receptions.len > Domain.Dedup.max_observations) return false;
    const self = gpa.create(Dispatch) catch return false;
    const op = gpa.create(PrepareOp) catch {
        gpa.destroy(self);
        return false;
    };
    const arena = std.heap.ArenaAllocator.init(gpa);
    var saved: [Domain.Dedup.max_observations]Domain.Dedup.Reception = undefined;
    @memcpy(saved[0..receptions.len], receptions);
    self.* = .{ .gpa = gpa, .service = service, .bridge = bridge, .station = station, .schedule = schedule, .completion = completion, .candidate = candidate, .receptions = saved, .reception_len = receptions.len, .anchor = anchor, .cfg = cfg, .arena = arena, .prepare_op = op, .now_ms = now_ms };
    op.* = .{ .context = self, .operation = Dispatch.runPrepare, .done = Dispatch.donePrepare };
    if (op.read(service)) |_| {
        self.destroy();
        return false;
    }
    self.counted = true;
    return true;
}
