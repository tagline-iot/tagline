//! Durable Class C downlink claim, attempt commit and gateway handoff.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const ClassC = @import("class_c.zig");
const ClassA = @import("class_a.zig");
const TxSchedule = @import("tx_schedule.zig");
const Bridge = @import("../gateway_bridge.zig").Bridge;
const Route = @import("../gateway_route.zig");
const GatewayCore = @import("../../../lib/lorawan/gateway_core.zig");

const DispatchOp = Store.Service.Op(*Dispatch, void, Store.Error);
const HandoffOp = Store.Service.Op(*Dispatch, void, Store.Error);
pub const Completion = struct { context: *anyopaque, call: *const fn (*anyopaque) void };

const Dispatch = struct {
    gpa: Allocator,
    service: *Store.Service.Service,
    bridge: *Bridge,
    completion: Completion,
    counted: bool = false,
    candidate: Domain.Resolution.Candidate,
    claim: Store.DownlinkTx.Claimed,
    claim_payload: []u8,
    gateway: Domain.Eui64,
    now_ms: i64,
    now_ns: i64,
    expires_in_ms: i64,
    arena: std.heap.ArenaAllocator,
    op: *DispatchOp,
    op_destroyed: bool = false,
    handoff_op: ?*HandoffOp = null,
    handoff_is_miss: bool = false,
    attempt_id: ?i64 = null,
    deadline_mono_ms: i64 = 0,
    downlink: ?GatewayCore.Downlink = null,

    fn run(self: *Dispatch, db: *Store.T) anyerror!@import("../../../lib/result.zig").Result(void, Store.Error) {
        const now_ns: i64 = @intCast(self.bridge.listener.clock.now());
        const elapsed_ms = @divTrunc(now_ns -% self.now_ns, std.time.ns_per_ms);
        const expires_in_ms = self.expires_in_ms -| elapsed_ms;
        self.now_ms = @intFromFloat(self.bridge.runtime.wall_now() * 1000.0);
        const session = switch (Store.loadSession(db, self.arena.allocator(), self.candidate.tenant_id, self.candidate.activation_id)) {
            .ok => |value| value,
            .err => |err| return .{ .err = err },
        };
        const claimed = self.claim;
        if (claimed.fport == null or claimed.ack_required) return .{ .err = .invalid_frame };
        const next_counter = std.math.add(i64, session.a_fcnt_down, 1) catch return .{ .err = .counter_exhausted };
        const keys = switch (Store.loadSessionKeys(db, self.arena.allocator(), self.candidate.tenant_id, self.candidate.activation_id)) {
            .ok => |value| value,
            .err => |err| return .{ .err = err },
        };
        defer {
            std.crypto.secureZero(u8, @constCast(keys.network_session_key));
            std.crypto.secureZero(u8, @constCast(keys.application_session_key));
        }
        const encoded = switch (try ClassA.frame(self.arena.allocator(), claimed, ClassC.data_rate, "", session.candidate.dev_addr, next_counter, keys.network_session_key, keys.application_session_key)) {
            .ok => |value| value,
            .err => |err| return .{ .err = err },
        };
        const mono_ms = @divTrunc(now_ns, std.time.ns_per_ms);
        if (expires_in_ms <= 0) return .{ .err = .deadline_passed };
        const cfg = ClassC.config(ClassC.default_immediate_slack_us, ClassC.default_rx1_hold_us, 100_000) catch unreachable;
        const airtime = TxSchedule.airtimeUs(ClassC.data_rate, @intCast(encoded.len));
        const tag: Domain.TxReservation.Tag = .{ .tenant = self.candidate.tenant_id, .attempt = claimed.id };
        const plan = ClassC.plan(cfg, @divTrunc(now_ns, std.time.ns_per_us), airtime, tag);
        const deadline = @min(plan.handoff_deadline_ms, std.math.add(i64, mono_ms, expires_in_ms) catch std.math.maxInt(i64));
        if (deadline <= mono_ms) return .{ .err = .deadline_passed };
        const outcome_deadline = @max(plan.outcome_deadline_ms, deadline +| 1);
        const radio: Store.DownlinkTx.Radio = .{
            .gateway = self.gateway,
            .frequency_hz = ClassC.frequency_hz,
            .data_rate = ClassC.data_rate,
            .coding_rate = "4/5",
            .power_dbm = 14,
            .handoff_deadline_ms = deadline,
            .outcome_deadline_ms = outcome_deadline,
        };
        const committed = switch (Store.DownlinkTx.commitImmediate(db, self.arena.allocator(), self.candidate.tenant_id, claimed.id, .{ .id = self.candidate.activation_id, .expected_version = session.version }, next_counter, encoded, radio, self.now_ms, mono_ms)) {
            .ok => |value| value,
            .err => |err| return .{ .err = err },
        };
        self.attempt_id = committed.attempt_id;
        self.deadline_mono_ms = deadline;
        self.downlink = .{ .gateway = self.gateway.bits, .phy_payload = encoded, .frequency_hz = ClassC.frequency_hz, .data_rate = ClassC.data_rate, .timing = .immediate };
        return .{ .ok = {} };
    }

    fn done(self: *Dispatch, outcome: DispatchOp.Outcome) void {
        self.gpa.destroy(self.op);
        self.op_destroyed = true;
        const result = outcome catch {
            self.destroy();
            return;
        };
        switch (result) {
            .err => self.destroy(),
            .ok => {
                const downlink = self.downlink orelse {
                    self.destroy();
                    return;
                };
                const attempt = self.attempt_id orelse {
                    self.destroy();
                    return;
                };
                const now_ns: i64 = @intCast(self.bridge.listener.clock.now());
                self.now_ms = @intFromFloat(self.bridge.runtime.wall_now() * 1000.0);
                self.bridge.sendImmediateData(now_ns, self.deadline_mono_ms, null, 14, downlink, .{ .data = .{ .tenant = self.candidate.tenant_id, .attempt_id = attempt } }) catch {
                    self.enqueueMiss(attempt);
                    return;
                };
                const op = self.gpa.create(HandoffOp) catch {
                    self.destroy();
                    return;
                };
                self.handoff_op = op;
                op.* = .{ .context = self, .operation = runHandoff, .done = doneHandoff };
                if (op.write(self.service, .deadline) != null) self.destroy();
            },
        }
    }

    fn enqueueMiss(self: *Dispatch, attempt: i64) void {
        const op = self.gpa.create(HandoffOp) catch {
            self.destroy();
            return;
        };
        self.handoff_op = op;
        self.handoff_is_miss = true;
        op.* = .{ .context = self, .operation = runMiss, .done = doneHandoff };
        self.attempt_id = attempt;
        if (op.write(self.service, .deadline) != null) self.destroy();
    }

    fn runHandoff(self: *Dispatch, db: *Store.T) anyerror!@import("../../../lib/result.zig").Result(void, Store.Error) {
        const now_ns: i64 = @intCast(self.bridge.listener.clock.now());
        return switch (Store.DownlinkTx.recordHandoff(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.now_ms, @divTrunc(now_ns, std.time.ns_per_ms))) {
            .ok => .{ .ok = {} },
            .err => |err| .{ .err = err },
        };
    }

    fn runMiss(self: *Dispatch, db: *Store.T) anyerror!@import("../../../lib/result.zig").Result(void, Store.Error) {
        return switch (Store.DownlinkTx.missImmediate(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.now_ms)) {
            .ok => .{ .ok = {} },
            .err => |err| .{ .err = err },
        };
    }

    fn doneHandoff(self: *Dispatch, outcome: HandoffOp.Outcome) void {
        const result = outcome catch {
            if (!self.handoff_is_miss) return self.retryMiss();
            self.destroy();
            return;
        };
        if (result == .err and !self.handoff_is_miss) return self.retryMiss();
        self.destroy();
    }

    fn retryMiss(self: *Dispatch) void {
        if (self.handoff_op) |op| self.gpa.destroy(op);
        self.handoff_op = null;
        self.enqueueMiss(self.attempt_id.?);
    }

    fn destroy(self: *Dispatch) void {
        const gpa = self.gpa;
        self.arena.deinit();
        gpa.free(self.claim_payload);
        if (self.handoff_op) |op| gpa.destroy(op);
        if (!self.op_destroyed) gpa.destroy(self.op);
        if (self.counted) self.completion.call(self.completion.context);
        gpa.destroy(self);
    }
};

pub fn start(gpa: Allocator, service: *Store.Service.Service, bridge: *Bridge, completion: Completion, candidate: Domain.Resolution.Candidate, claim: Store.DownlinkTx.Claimed, gateway: Domain.Eui64, expires_in_ms: i64, now_ms: i64) bool {
    const dispatch = gpa.create(Dispatch) catch return false;
    const op = gpa.create(DispatchOp) catch {
        gpa.destroy(dispatch);
        return false;
    };
    const now_ns: i64 = @intCast(bridge.listener.clock.now());
    const claim_payload = gpa.dupe(u8, claim.payload) catch {
        gpa.destroy(op);
        gpa.destroy(dispatch);
        return false;
    };
    dispatch.* = .{ .gpa = gpa, .service = service, .bridge = bridge, .completion = completion, .candidate = candidate, .claim = .{ .id = claim.id, .fport = claim.fport, .payload = claim_payload, .ack_required = claim.ack_required }, .claim_payload = claim_payload, .gateway = gateway, .now_ms = now_ms, .now_ns = now_ns, .expires_in_ms = expires_in_ms, .arena = std.heap.ArenaAllocator.init(gpa), .op = op };
    op.* = .{ .context = dispatch, .operation = Dispatch.run, .done = Dispatch.done };
    if (op.write(service, .normal) != null) {
        dispatch.destroy();
        return false;
    }
    dispatch.counted = true;
    return true;
}
