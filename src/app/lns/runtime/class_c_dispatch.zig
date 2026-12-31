//! Durable Class C downlink claim, attempt commit and gateway handoff.

const std = @import("std");
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const ClassC = @import("class_c.zig");
const TxSchedule = @import("tx_schedule.zig");
const Shared = @import("downlink_dispatch.zig");
const GatewayCore = @import("lorawan").gateway_core;

const WriteOp = Store.Service.Op(*Dispatch, void);
const power_dbm = 14;

const Dispatch = struct {
    link: *const Shared.Link,
    report: Shared.Report,
    airtime: Shared.Airtime,
    candidate: Domain.Resolution.Candidate,
    claim: Store.DownlinkTx.Claimed,
    gateway: Domain.Eui64,
    arena: std.heap.ArenaAllocator,
    /// The one job in flight, assigned just before it is queued.
    write_op: WriteOp = undefined,
    /// Why the gateway did not get the frame.
    rejection: Domain.Attempt.Rejection = .too_late,
    attempt_id: i64 = undefined,
    /// When the gateway must have the frame, and its outcome be known.
    handoff_deadline_ms: i64,
    outcome_deadline_ms: i64,
    downlink: GatewayCore.Downlink = undefined,

    fn runCommit(self: *Dispatch, db: *Store.T) anyerror!void {
        const arena = self.arena.allocator();
        const candidate = self.candidate;
        const session = try Store.loadSession(db, arena, candidate.tenant_id, candidate.activation_id);
        const counter = std.math.add(i64, session.a_fcnt_down, 1) catch return error.CounterExhausted;
        const encoded = try Shared.frame(db, arena, session, self.claim, ClassC.data_rate, "", counter);
        const committed = try Store.DownlinkTx.commitImmediate(db, arena, candidate.tenant_id, self.claim.id, .{ .id = candidate.activation_id, .expected_version = session.version }, counter, encoded, .{
            .gateway = self.gateway,
            .frequency_hz = ClassC.frequency_hz,
            .data_rate = ClassC.data_rate,
            .coding_rate = "4/5",
            .power_dbm = power_dbm,
            .handoff_deadline_ms = self.handoff_deadline_ms,
            .outcome_deadline_ms = self.outcome_deadline_ms,
        }, self.link.wallMs(), self.link.nowMs());
        self.attempt_id = committed.attempt_id;
        self.downlink = .{ .gateway = self.gateway.bits, .phy_payload = encoded, .frequency_hz = ClassC.frequency_hz, .data_rate = ClassC.data_rate, .timing = .immediate };
    }

    /// Records the handoff before the frame is sent, so that a frame on the
    /// air is never recorded as missed.
    fn doneCommit(self: *Dispatch, outcome: WriteOp.Outcome) void {
        outcome catch |err| return self.end(self.link.after(err));
        self.enqueue(runHandoff, doneHandoff);
    }

    fn doneHandoff(self: *Dispatch, outcome: WriteOp.Outcome) void {
        outcome catch return self.enqueue(runMiss, doneFailed);
        self.send() catch |err| {
            self.rejection = if (err == error.late or err == error.TooLate) .too_late else .{ .unknown = "SEND_FAILED" };
            return self.enqueue(runRejected, doneFailed);
        };
        self.airtime.keep();
        // The outcome of the attempt wakes the device again.
        self.end(.wait);
    }

    fn send(self: *Dispatch) !void {
        if (self.link.station) |station| if (station.sender(self.gateway.bits)) |sender| {
            const message = switch (try Shared.stationMessage(self.arena.allocator(), sender, self.candidate.dev_eui, self.attempt_id, self.downlink)) {
                .ok => |value| value,
                .err => return error.invalid,
            };
            return sender.send(.{ .handoff_deadline_mono_ms = self.handoff_deadline_ms, .expires_mono_ms = self.outcome_deadline_ms }, .{ .downlink = .{ .diid = self.attempt_id, .message = message } });
        };
        const bridge = self.link.bridge orelse return error.unavailable;
        return bridge.sendImmediateData(self.link.nowNs(), self.handoff_deadline_ms, power_dbm, self.downlink, .{ .data = .{ .tenant = self.candidate.tenant_id, .attempt_id = self.attempt_id } });
    }

    fn doneFailed(self: *Dispatch, outcome: WriteOp.Outcome) void {
        // The expiry sweep ends an attempt that could not be ended here.
        outcome catch |err| std.log.warn("Class C downlink bookkeeping failed: {s}", .{@errorName(err)});
        self.end(self.link.soon());
    }

    fn enqueue(self: *Dispatch, operation: *const fn (*Dispatch, *Store.T) anyerror!void, done: *const fn (*Dispatch, WriteOp.Outcome) void) void {
        self.write_op = .{ .context = self, .operation = operation, .done = done };
        self.write_op.write(self.link.store, .deadline) catch self.end(self.link.soon());
    }

    fn runHandoff(self: *Dispatch, db: *Store.T) anyerror!void {
        try Store.DownlinkTx.recordHandoff(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id, self.link.wallMs(), self.link.nowMs());
    }

    fn runMiss(self: *Dispatch, db: *Store.T) anyerror!void {
        _ = try Store.DownlinkTx.missImmediate(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id, self.link.wallMs());
    }

    fn runRejected(self: *Dispatch, db: *Store.T) anyerror!void {
        _ = try Store.DownlinkTx.recordOutcome(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id, self.link.wallMs(), self.link.nowMs(), .{ .rejected = self.rejection });
    }

    fn end(self: *Dispatch, next: Shared.Next) void {
        const report = self.report;
        self.airtime.release();
        self.arena.deinit();
        self.link.gpa.destroy(self);
        report.call(report.context, next);
    }
};

/// Sends `work` through the first of its gateways that can be reached and is
/// free. Null when that has begun: `report` is then called once, later.
/// Otherwise nothing was claimed, and the result says when to try again.
pub fn start(link: *const Shared.Link, report: Shared.Report, cfg: ClassC.Config, candidate: Domain.Resolution.Candidate, work: ClassC.Work) ?Shared.Next {
    const now_ms = link.nowMs();
    const airtime_us = TxSchedule.airtimeUs(ClassC.data_rate, @intCast(work.claim.payload.len + 13));
    const plan = ClassC.plan(cfg, @divTrunc(link.nowNs(), std.time.ns_per_us), airtime_us, .{ .tenant = candidate.tenant_id, .attempt = work.claim.id });
    const handoff_deadline_ms = @min(plan.handoff_deadline_ms, now_ms +| work.remaining_ms);
    if (handoff_deadline_ms <= now_ms) return .wait; // It expires.

    var free_at_us: ?i64 = null;
    var airtime: Shared.Airtime = .{ .schedule = link.schedule };
    const gateway = for (work.gateways) |gateway| {
        if (!link.reaches(gateway)) continue;
        if (airtime.reserve(gateway, plan.interval)) break gateway;
        const at = link.schedule.earliestFit(gateway, plan.interval.start, plan.interval.stop - plan.interval.start) orelse continue;
        free_at_us = @min(free_at_us orelse at, at);
    } else {
        // Without a gateway to send through, one that connects wakes the device.
        const at = free_at_us orelse return .wait;
        return .{ .at_ns = @max(at *| std.time.ns_per_us, link.soon().at_ns) };
    };

    const self = link.gpa.create(Dispatch) catch {
        airtime.release();
        return link.soon();
    };
    self.* = .{
        .link = link,
        .report = report,
        .airtime = airtime,
        .candidate = candidate,
        .claim = work.claim,
        .gateway = gateway,
        .arena = .init(link.gpa),
        .handoff_deadline_ms = handoff_deadline_ms,
        .outcome_deadline_ms = @max(plan.outcome_deadline_ms, handoff_deadline_ms + 1),
    };
    self.write_op = .{ .context = self, .operation = Dispatch.runCommit, .done = Dispatch.doneCommit };
    if (self.arena.allocator().dupe(u8, work.claim.payload)) |payload| {
        self.claim.payload = payload;
        if (self.write_op.write(link.store, .normal)) |_| return null else |_| {}
    } else |_| {}
    self.airtime.release();
    self.arena.deinit();
    link.gpa.destroy(self);
    return link.soon();
}
