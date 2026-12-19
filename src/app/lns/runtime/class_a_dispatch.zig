//! Class A RX1 claim, airtime reservation, durable attempt and gateway handoff.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const ClassA = @import("class_a.zig");
const TxSchedule = @import("tx_schedule.zig");
const Bridge = @import("../gateway_bridge.zig").Bridge;
const Route = @import("../gateway_route.zig");
const GatewayCore = @import("../../../lib/lorawan/gateway_core.zig");

const PrepareOp = Store.Service.Op(*Dispatch, bool, Store.Error);
const CommitOp = Store.Service.Op(*Dispatch, void, Store.Error);
const FinishOp = Store.Service.Op(*Dispatch, void, Store.Error);
pub const Completion = struct { context: *anyopaque, call: *const fn (*anyopaque) void };

const Dispatch = struct {
    gpa: Allocator,
    service: *Store.Service.Service,
    bridge: *Bridge,
    schedule: *TxSchedule.Schedule,
    completion: Completion,
    counted: bool = false,
    candidate: Domain.Resolution.Candidate,
    reception: Domain.Dedup.Reception,
    gateway: Domain.Eui64,
    radio: Domain.Rx1Plan,
    rx1_mono_ns: i64,
    now_ms: i64,
    now_ns: i64,
    arena: std.heap.ArenaAllocator,
    prepare_op: ?*PrepareOp = null,
    commit_op: ?*CommitOp = null,
    finish_op: ?*FinishOp = null,
    reservation_held: bool = false,
    keep_reservation: bool = false,
    claim: ?Store.DownlinkTx.Claimed = null,
    claim_payload: ?[]u8 = null,
    activation_version: ?Domain.Revision = null,
    counter: i64 = 0,
    phy_payload: ?[]const u8 = null,
    attempt_id: ?i64 = null,
    handoff_deadline_ms: i64 = 0,
    outcome_deadline_ms: i64 = 0,

    fn runPrepare(self: *Dispatch, db: *Store.T) anyerror!@import("../../../lib/result.zig").Result(bool, Store.Error) {
        const now_ns: i64 = @intCast(self.bridge.listener.clock.now());
        self.now_ns = now_ns;
        self.now_ms = @intFromFloat(self.bridge.runtime.wall_now() * 1000.0);
        if (self.radio.feasible(Domain.Rx1Plan.default_guard_ns, now_ns, self.reception.received_mono_ns) == .missed_window) return .{ .ok = false };
        const session = switch (Store.loadSession(db, self.arena.allocator(), self.candidate.tenant_id, self.candidate.activation_id)) {
            .ok => |value| value,
            .err => |err| return .{ .err = err },
        };
        const rx1_mono_ms = @divTrunc(self.rx1_mono_ns, std.time.ns_per_ms);
        const claimed = switch (Store.DownlinkTx.claimNext(db, self.arena.allocator(), null, rx1_mono_ms, self.candidate.tenant_id, self.candidate.activation_id, self.now_ms)) {
            .ok => |value| value orelse return .{ .ok = false },
            .err => |err| return .{ .err = err },
        };
        self.claim = claimed;
        self.claim_payload = try self.gpa.dupe(u8, claimed.payload);
        self.claim.?.payload = self.claim_payload.?;
        errdefer self.releaseClaim(db);
        const next_counter = std.math.add(i64, if (claimed.fport == null) session.n_fcnt_down else session.a_fcnt_down, 1) catch {
            self.releaseClaim(db);
            return .{ .err = .counter_exhausted };
        };
        const keys = switch (Store.loadSessionKeys(db, self.arena.allocator(), self.candidate.tenant_id, self.candidate.activation_id)) {
            .ok => |value| value,
            .err => |err| {
                self.releaseClaim(db);
                return .{ .err = err };
            },
        };
        defer {
            std.crypto.secureZero(u8, @constCast(keys.network_session_key));
            std.crypto.secureZero(u8, @constCast(keys.application_session_key));
        }
        const encoded = switch (try ClassA.frame(self.arena.allocator(), self.claim.?, self.radio.data_rate, self.claim.?.fopts, session.candidate.dev_addr, next_counter, keys.network_session_key, keys.application_session_key)) {
            .ok => |value| value,
            .err => |err| {
                self.releaseClaim(db);
                return .{ .err = err };
            },
        };
        self.activation_version = session.version;
        self.counter = next_counter;
        self.phy_payload = encoded;
        const tx_ms = @divTrunc(self.rx1_mono_ns, std.time.ns_per_ms);
        self.handoff_deadline_ms = @divTrunc(self.rx1_mono_ns -% Domain.Rx1Plan.default_guard_ns, std.time.ns_per_ms);
        self.outcome_deadline_ms = tx_ms +| 5_000;
        return .{ .ok = true };
    }

    fn releaseClaim(self: *Dispatch, db: *Store.T) void {
        if (self.claim) |claim| _ = Store.DownlinkTx.releaseClaim(db, self.arena.allocator(), self.candidate.tenant_id, claim.id);
    }

    fn onPrepared(context: *anyopaque, decision: TxSchedule.Decision) void {
        const self: *Dispatch = @ptrCast(@alignCast(context));
        if (decision != .reserved) return self.enqueueRelease();
        self.reservation_held = true;
        const op = self.gpa.create(CommitOp) catch return self.destroy();
        self.commit_op = op;
        op.* = .{ .context = self, .operation = runCommit, .done = doneCommit };
        if (op.write(self.service, .normal) != null) self.destroy();
    }

    fn donePrepare(self: *Dispatch, outcome: PrepareOp.Outcome) void {
        const op = self.prepare_op.?;
        self.prepare_op = null;
        self.gpa.destroy(op);
        const result = outcome catch return self.destroy();
        switch (result) {
            .err => self.destroy(),
            .ok => |ready| {
                if (!ready) return self.destroy();
                const claim = self.claim orelse return self.destroy();
                const phy = self.phy_payload orelse return self.destroy();
                const guard_us = @divTrunc(Domain.Rx1Plan.default_guard_ns, std.time.ns_per_us);
                const tx_us = @divTrunc(self.rx1_mono_ns, std.time.ns_per_us);
                const interval = TxSchedule.interval(tx_us -% guard_us, guard_us *% 2, self.radio.data_rate, @intCast(phy.len), .{ .tenant = self.candidate.tenant_id, .attempt = claim.id });
                self.schedule.reserve(self.gateway, interval, .{ .context = self, .call = onPrepared });
            },
        }
    }

    fn runCommit(self: *Dispatch, db: *Store.T) anyerror!@import("../../../lib/result.zig").Result(void, Store.Error) {
        const claim = self.claim orelse return .{ .err = .invalid_frame };
        const phy = self.phy_payload orelse return .{ .err = .invalid_frame };
        const tx_plan: Store.DownlinkTx.Plan = .{
            .gateway = self.gateway,
            .radio = .{ .timing = self.radio.timing, .frequency_hz = self.radio.frequency_hz, .data_rate = self.radio.data_rate, .delay_ns = self.radio.delay_ns },
            .coding_rate = "4/5",
            .power_dbm = 14,
            .handoff_deadline_ms = self.handoff_deadline_ms,
            .outcome_deadline_ms = self.outcome_deadline_ms,
        };
        self.now_ns = @intCast(self.bridge.listener.clock.now());
        self.now_ms = @intFromFloat(self.bridge.runtime.wall_now() * 1000.0);
        const committed = Store.DownlinkTx.commitAttempt(db, self.arena.allocator(), self.candidate.tenant_id, claim.id, .{ .id = self.candidate.activation_id, .expected_version = self.activation_version orelse return .{ .err = .stale_activation } }, self.counter, phy, tx_plan, self.now_ms, @divTrunc(self.now_ns, std.time.ns_per_ms));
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
        const result = outcome catch {
            self.enqueueRelease();
            return;
        };
        switch (result) {
            .err => self.enqueueRelease(),
            .ok => {
                const phy = self.phy_payload orelse return self.destroy();
                const claim = self.claim orelse return self.destroy();
                const timing: GatewayCore.Timing = switch (self.radio.timing) {
                    .tmst => |counter| .{ .concentrator = .{ .tmst = .{ .counter_us = counter, .rx_rf_chain = null } } },
                    .xtime => return self.destroy(),
                };
                const downlink: GatewayCore.Downlink = .{ .gateway = self.gateway.bits, .phy_payload = phy, .frequency_hz = self.radio.frequency_hz, .data_rate = self.radio.data_rate, .timing = timing };
                self.now_ns = @intCast(self.bridge.listener.clock.now());
                self.now_ms = @intFromFloat(self.bridge.runtime.wall_now() * 1000.0);
                self.bridge.sendData(self.now_ns, self.handoff_deadline_ms, null, 14, downlink, .{ .data = .{ .tenant = self.candidate.tenant_id, .attempt_id = self.attempt_id.? } }) catch return self.enqueueMiss();
                _ = claim;
                self.keep_reservation = true;
                const handoff = self.gpa.create(FinishOp) catch return self.destroy();
                self.finish_op = handoff;
                handoff.* = .{ .context = self, .operation = runHandoff, .done = doneFinish };
                if (handoff.write(self.service, .deadline) != null) self.destroy();
            },
        }
    }

    fn runHandoff(self: *Dispatch, db: *Store.T) anyerror!@import("../../../lib/result.zig").Result(void, Store.Error) {
        return switch (Store.DownlinkTx.recordHandoff(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.now_ms, @divTrunc(self.now_ns, std.time.ns_per_ms))) {
            .ok => .{ .ok = {} },
            .err => |err| .{ .err = err },
        };
    }

    fn runMiss(self: *Dispatch, db: *Store.T) anyerror!@import("../../../lib/result.zig").Result(void, Store.Error) {
        return switch (Store.DownlinkTx.missRx1(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.now_ms)) {
            .ok => .{ .ok = {} },
            .err => |err| .{ .err = err },
        };
    }

    fn runRelease(self: *Dispatch, db: *Store.T) anyerror!@import("../../../lib/result.zig").Result(void, Store.Error) {
        if (self.claim) |claim| return switch (Store.DownlinkTx.releaseClaim(db, self.arena.allocator(), self.candidate.tenant_id, claim.id)) {
            .ok => .{ .ok = {} },
            .err => |err| .{ .err = err },
        };
        return .{ .ok = {} };
    }

    fn doneFinish(self: *Dispatch, outcome: FinishOp.Outcome) void {
        _ = outcome catch {};
        self.destroy();
    }

    fn enqueueMiss(self: *Dispatch) void {
        const op = self.gpa.create(FinishOp) catch return self.destroy();
        self.finish_op = op;
        op.* = .{ .context = self, .operation = runMiss, .done = doneFinish };
        if (op.write(self.service, .deadline) != null) self.destroy();
    }

    fn enqueueRelease(self: *Dispatch) void {
        if (self.reservation_held) {
            self.schedule.release(self.gateway, .{ .tenant = self.candidate.tenant_id, .attempt = self.claim.?.id });
            self.reservation_held = false;
        }
        const op = self.gpa.create(FinishOp) catch return self.destroy();
        self.finish_op = op;
        op.* = .{ .context = self, .operation = runRelease, .done = doneFinish };
        if (op.write(self.service, .normal) != null) self.destroy();
    }

    fn destroy(self: *Dispatch) void {
        if (self.reservation_held and !self.keep_reservation) self.schedule.release(self.gateway, .{ .tenant = self.candidate.tenant_id, .attempt = if (self.claim) |c| c.id else 0 });
        if (self.prepare_op) |op| self.gpa.destroy(op);
        if (self.commit_op) |op| self.gpa.destroy(op);
        if (self.finish_op) |op| self.gpa.destroy(op);
        if (self.claim_payload) |bytes| self.gpa.free(bytes);
        self.arena.deinit();
        if (self.counted) self.completion.call(self.completion.context);
        self.gpa.destroy(self);
    }
};

pub fn start(gpa: Allocator, service: *Store.Service.Service, bridge: *Bridge, schedule: *TxSchedule.Schedule, completion: Completion, candidate: Domain.Resolution.Candidate, reception: Domain.Dedup.Reception, now_ms: i64) bool {
    const radio = Domain.Rx1Plan.plan(.data, reception.uplink) catch return false;
    if (reception.uplink.counter == null) return false;
    if (reception.uplink.counter.? != .tmst) return false;
    const dispatch = gpa.create(Dispatch) catch return false;
    const op = gpa.create(PrepareOp) catch {
        gpa.destroy(dispatch);
        return false;
    };
    const now_ns: i64 = @intCast(bridge.listener.clock.now());
    const rx1_mono_ns = reception.received_mono_ns +% radio.delay_ns;
    dispatch.* = .{ .gpa = gpa, .service = service, .bridge = bridge, .schedule = schedule, .completion = completion, .candidate = candidate, .reception = reception, .gateway = .{ .bits = reception.uplink.gateway }, .radio = radio, .rx1_mono_ns = rx1_mono_ns, .now_ms = now_ms, .now_ns = now_ns, .arena = std.heap.ArenaAllocator.init(gpa), .prepare_op = op };
    op.* = .{ .context = dispatch, .operation = Dispatch.runPrepare, .done = Dispatch.donePrepare };
    if (op.write(service, .normal) != null) {
        dispatch.destroy();
        return false;
    }
    dispatch.counted = true;
    return true;
}
