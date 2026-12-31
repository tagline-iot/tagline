//! Durable Class C downlink claim, attempt commit and gateway handoff.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const ClassC = @import("class_c.zig");
const TxSchedule = @import("tx_schedule.zig");
const Shared = @import("downlink_dispatch.zig");
const Bridge = @import("../gateway_bridge.zig").Bridge;
const GatewayCore = @import("lorawan").gateway_core;

const WriteOp = Store.Service.Op(*Dispatch, void);

const Dispatch = struct {
    gpa: Allocator,
    service: *Store.Service.Service,
    bridge: *Bridge,
    airtime: Shared.Airtime,
    /// Set once the dispatch has started.
    completion: ?Shared.Completion = null,
    candidate: Domain.Resolution.Candidate,
    claim: Store.DownlinkTx.Claimed,
    gateway: Domain.Eui64,
    now_ms: i64,
    now_ns: i64,
    expires_in_ms: i64,
    arena: std.heap.ArenaAllocator,
    /// The one job in flight, assigned just before it is queued.
    write_op: WriteOp = undefined,
    /// Why the gateway did not get the frame.
    rejection: Domain.Attempt.Rejection = .too_late,
    attempt_id: ?i64 = null,
    deadline_mono_ms: i64 = 0,
    plan: ClassC.Plan,
    downlink: ?GatewayCore.Downlink = null,

    fn runCommit(self: *Dispatch, db: *Store.T) anyerror!void {
        const now_ns: i64 = @intCast(self.bridge.listener.clock.now());
        const elapsed_ms = @divTrunc(now_ns -% self.now_ns, std.time.ns_per_ms);
        const expires_in_ms = self.expires_in_ms -| elapsed_ms;
        self.now_ms = @intFromFloat(self.bridge.runtime.wall_now() * 1000.0);
        const session = try Store.loadSession(db, self.arena.allocator(), self.candidate.tenant_id, self.candidate.activation_id);
        const claimed = self.claim;
        if (claimed.fport == null or claimed.ack_required) return error.InvalidFrame;
        const next_counter = std.math.add(i64, session.a_fcnt_down, 1) catch return error.CounterExhausted;
        const encoded = try Shared.frame(db, self.arena.allocator(), session, claimed, ClassC.data_rate, "", next_counter);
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

    /// Records the handoff before the frame is sent, so that a frame on the
    /// air is never recorded as missed.
    fn doneCommit(self: *Dispatch, outcome: WriteOp.Outcome) void {
        outcome catch return self.destroy();
        self.enqueue(runHandoff, doneHandoff);
    }

    fn doneHandoff(self: *Dispatch, outcome: WriteOp.Outcome) void {
        outcome catch return self.enqueue(runMiss, doneFinish);
        const now_ns: i64 = @intCast(self.bridge.listener.clock.now());
        self.bridge.sendImmediateData(now_ns, self.deadline_mono_ms, 14, self.downlink.?, .{ .data = .{ .tenant = self.candidate.tenant_id, .attempt_id = self.attempt_id.? } }) catch |err| {
            self.rejection = if (err == error.late) .too_late else .{ .unknown = "SEND_FAILED" };
            return self.enqueue(runRejected, doneFinish);
        };
        self.airtime.keep();
        self.destroy();
    }

    fn doneFinish(self: *Dispatch, outcome: WriteOp.Outcome) void {
        // The expiry sweep ends an attempt that could not be ended here.
        outcome catch |err| std.log.warn("Class C downlink bookkeeping failed: {s}", .{@errorName(err)});
        self.destroy();
    }

    fn enqueue(self: *Dispatch, operation: *const fn (*Dispatch, *Store.T) anyerror!void, done: *const fn (*Dispatch, WriteOp.Outcome) void) void {
        self.write_op = .{ .context = self, .operation = operation, .done = done };
        self.write_op.write(self.service, .deadline) catch self.destroy();
    }

    fn wallMs(self: *Dispatch) i64 {
        return @intFromFloat(self.bridge.runtime.wall_now() * 1000.0);
    }

    fn monoMs(self: *Dispatch) i64 {
        return @intCast(@divTrunc(self.bridge.listener.clock.now(), std.time.ns_per_ms));
    }

    fn runHandoff(self: *Dispatch, db: *Store.T) anyerror!void {
        try Store.DownlinkTx.recordHandoff(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.wallMs(), self.monoMs());
    }

    fn runMiss(self: *Dispatch, db: *Store.T) anyerror!void {
        _ = try Store.DownlinkTx.missImmediate(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.wallMs());
    }

    fn runRejected(self: *Dispatch, db: *Store.T) anyerror!void {
        _ = try Store.DownlinkTx.recordOutcome(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.wallMs(), self.monoMs(), .{ .rejected = self.rejection });
    }

    fn destroy(self: *Dispatch) void {
        const gpa = self.gpa;
        self.airtime.release();
        self.arena.deinit();
        if (self.completion) |completion| completion.run();
        gpa.destroy(self);
    }
};

pub fn start(gpa: Allocator, service: *Store.Service.Service, bridge: *Bridge, schedule: *TxSchedule.Schedule, completion: Shared.Completion, candidate: Domain.Resolution.Candidate, claim: Store.DownlinkTx.Claimed, gateway: Domain.Eui64, expires_in_ms: i64, now_ms: i64) bool {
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
    var arena = std.heap.ArenaAllocator.init(gpa);
    const payload = arena.allocator().dupe(u8, claim.payload) catch {
        arena.deinit();
        gpa.destroy(dispatch);
        return false;
    };
    dispatch.* = .{ .gpa = gpa, .service = service, .bridge = bridge, .airtime = .{ .schedule = schedule }, .candidate = candidate, .claim = .{ .id = claim.id, .fport = claim.fport, .payload = payload, .ack_required = claim.ack_required }, .gateway = gateway, .now_ms = now_ms, .now_ns = now_ns, .expires_in_ms = expires_in_ms, .arena = arena, .deadline_mono_ms = deadline, .plan = plan };
    dispatch.write_op = .{ .context = dispatch, .operation = Dispatch.runCommit, .done = Dispatch.doneCommit };
    if (!dispatch.airtime.reserve(gateway, plan.interval)) {
        dispatch.destroy();
        return false;
    }
    dispatch.write_op.write(service, .normal) catch {
        dispatch.destroy();
        return false;
    };
    dispatch.completion = completion;
    return true;
}
