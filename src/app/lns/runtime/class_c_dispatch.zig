//! Durable Class C downlink claim, attempt commit and gateway handoff.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const ClassC = @import("class_c.zig");
const ClassA = @import("class_a.zig");
const TxSchedule = @import("tx_schedule.zig");
const Bridge = @import("../gateway_bridge.zig").Bridge;
const GatewayCore = @import("lorawan").gateway_core;

const WriteOp = Store.Service.Op(*Dispatch, void);
pub const Completion = struct { context: *anyopaque, call: *const fn (*anyopaque) void };

const Dispatch = struct {
    gpa: Allocator,
    service: *Store.Service.Service,
    bridge: *Bridge,
    schedule: *TxSchedule.Schedule,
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
    /// The one job in flight, assigned just before it is queued.
    write_op: WriteOp = undefined,
    handoff_is_miss: bool = false,
    reservation_held: bool = false,
    keep_reservation: bool = false,
    attempt_id: ?i64 = null,
    deadline_mono_ms: i64 = 0,
    plan: ClassC.Plan,
    downlink: ?GatewayCore.Downlink = null,

    fn run(self: *Dispatch, db: *Store.T) anyerror!void {
        const now_ns: i64 = @intCast(self.bridge.listener.clock.now());
        const elapsed_ms = @divTrunc(now_ns -% self.now_ns, std.time.ns_per_ms);
        const expires_in_ms = self.expires_in_ms -| elapsed_ms;
        self.now_ms = @intFromFloat(self.bridge.runtime.wall_now() * 1000.0);
        const session = try Store.loadSession(db, self.arena.allocator(), self.candidate.tenant_id, self.candidate.activation_id);
        const claimed = self.claim;
        if (claimed.fport == null or claimed.ack_required) return error.InvalidFrame;
        const next_counter = std.math.add(i64, session.a_fcnt_down, 1) catch return error.CounterExhausted;
        const keys = try Store.loadSessionKeys(db, self.arena.allocator(), self.candidate.tenant_id, self.candidate.activation_id);
        defer {
            std.crypto.secureZero(u8, @constCast(keys.network_session_key));
            std.crypto.secureZero(u8, @constCast(keys.application_session_key));
        }
        const encoded = try ClassA.frame(self.arena.allocator(), claimed, ClassC.data_rate, "", session.candidate.dev_addr, next_counter, keys.network_session_key, keys.application_session_key);
        const mono_ms = @divTrunc(now_ns, std.time.ns_per_ms);
        if (expires_in_ms <= 0) return error.DeadlinePassed;
        const deadline = self.deadline_mono_ms;
        if (deadline <= mono_ms) return error.DeadlinePassed;
        const outcome_deadline = @max(self.plan.outcome_deadline_ms, deadline +| 1);
        const radio: Store.DownlinkTx.Radio = .{
            .gateway = self.gateway,
            .frequency_hz = ClassC.frequency_hz,
            .data_rate = ClassC.data_rate,
            .coding_rate = "4/5",
            .power_dbm = 14,
            .handoff_deadline_ms = deadline,
            .outcome_deadline_ms = outcome_deadline,
        };
        const committed = try Store.DownlinkTx.commitImmediate(db, self.arena.allocator(), self.candidate.tenant_id, claimed.id, .{ .id = self.candidate.activation_id, .expected_version = session.version }, next_counter, encoded, radio, self.now_ms, mono_ms);
        self.attempt_id = committed.attempt_id;
        self.deadline_mono_ms = deadline;
        self.downlink = .{ .gateway = self.gateway.bits, .phy_payload = encoded, .frequency_hz = ClassC.frequency_hz, .data_rate = ClassC.data_rate, .timing = .immediate };
    }

    fn done(self: *Dispatch, outcome: WriteOp.Outcome) void {
        outcome catch return self.destroy();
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
        self.bridge.sendImmediateData(now_ns, self.deadline_mono_ms, 14, downlink, .{ .data = .{ .tenant = self.candidate.tenant_id, .attempt_id = attempt } }) catch {
            self.enqueueMiss();
            return;
        };
        self.keep_reservation = true;
        self.write_op = .{ .context = self, .operation = runHandoff, .done = doneHandoff };
        self.write_op.write(self.service, .deadline) catch self.destroy();
    }

    fn enqueueMiss(self: *Dispatch) void {
        self.handoff_is_miss = true;
        self.write_op = .{ .context = self, .operation = runMiss, .done = doneHandoff };
        self.write_op.write(self.service, .deadline) catch self.destroy();
    }

    fn runHandoff(self: *Dispatch, db: *Store.T) anyerror!void {
        const now_ns: i64 = @intCast(self.bridge.listener.clock.now());
        try Store.DownlinkTx.recordHandoff(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.now_ms, @divTrunc(now_ns, std.time.ns_per_ms));
    }

    fn runMiss(self: *Dispatch, db: *Store.T) anyerror!void {
        _ = try Store.DownlinkTx.missImmediate(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.now_ms);
    }

    fn doneHandoff(self: *Dispatch, outcome: WriteOp.Outcome) void {
        outcome catch if (!self.handoff_is_miss) return self.enqueueMiss();
        self.destroy();
    }

    fn destroy(self: *Dispatch) void {
        const gpa = self.gpa;
        if (self.reservation_held and !self.keep_reservation) self.schedule.release(self.gateway, .{ .tenant = self.candidate.tenant_id, .attempt = self.claim.id });
        self.arena.deinit();
        gpa.free(self.claim_payload);
        if (self.counted) self.completion.call(self.completion.context);
        gpa.destroy(self);
    }
};

pub fn start(gpa: Allocator, service: *Store.Service.Service, bridge: *Bridge, schedule: *TxSchedule.Schedule, completion: Completion, candidate: Domain.Resolution.Candidate, claim: Store.DownlinkTx.Claimed, gateway: Domain.Eui64, expires_in_ms: i64, now_ms: i64) bool {
    if (expires_in_ms <= 0) return false;
    const now_ns: i64 = @intCast(bridge.listener.clock.now());
    const cfg = ClassC.config(ClassC.default_immediate_slack_us, ClassC.default_rx1_hold_us, 100_000) catch unreachable;
    const airtime = TxSchedule.airtimeUs(ClassC.data_rate, @intCast(claim.payload.len + 13));
    const tag: Domain.TxReservation.Tag = .{ .tenant = candidate.tenant_id, .attempt = claim.id };
    const plan = ClassC.plan(cfg, @divTrunc(now_ns, std.time.ns_per_us), airtime, tag);
    const mono_ms = @divTrunc(now_ns, std.time.ns_per_ms);
    const deadline = @min(plan.handoff_deadline_ms, std.math.add(i64, mono_ms, expires_in_ms) catch std.math.maxInt(i64));
    if (deadline <= mono_ms) return false;
    const dispatch = gpa.create(Dispatch) catch return false;
    const claim_payload = gpa.dupe(u8, claim.payload) catch {
        gpa.destroy(dispatch);
        return false;
    };
    dispatch.* = .{ .gpa = gpa, .service = service, .bridge = bridge, .schedule = schedule, .completion = completion, .candidate = candidate, .claim = .{ .id = claim.id, .fport = claim.fport, .payload = claim_payload, .ack_required = claim.ack_required }, .claim_payload = claim_payload, .gateway = gateway, .now_ms = now_ms, .now_ns = now_ns, .expires_in_ms = expires_in_ms, .arena = std.heap.ArenaAllocator.init(gpa), .deadline_mono_ms = deadline, .plan = plan };
    dispatch.write_op = .{ .context = dispatch, .operation = Dispatch.run, .done = Dispatch.done };
    dispatch.counted = true;
    // From here on `destroy` reports the completion, so the answer is true.
    const decision = schedule.reserve(gateway, plan.interval) catch .busy;
    dispatch.reservation_held = decision == .reserved;
    if (decision == .busy) dispatch.destroy() else dispatch.write_op.write(service, .normal) catch dispatch.destroy();
    return true;
}
