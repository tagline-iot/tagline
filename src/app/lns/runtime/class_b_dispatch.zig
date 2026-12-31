//! Class B ping-slot queue, reservation, commit and gateway handoff lifecycle.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const ClassB = @import("class_b.zig");
const TxSchedule = @import("tx_schedule.zig");
const Shared = @import("downlink_dispatch.zig");
const StationService = @import("../station_server/service.zig");
const GatewayCore = @import("lorawan").gateway_core;
const core = @import("async");
const Bs = @import("lorawan").basic_station;
const Result = @import("compat").Result;

const PrepareOp = Store.Service.Op(*Dispatch, bool);
const WriteOp = Store.Service.Op(*Dispatch, void);

pub fn stationMessage(arena: Allocator, sender: StationService.Sender, dev_eui: Domain.Eui64, diid: i64, downlink: GatewayCore.Downlink) Allocator.Error!Result(Bs.Dnmsg, GatewayCore.Station.Error) {
    return GatewayCore.Station.toDnmsg(arena, .{ .fsk_bitrate = 50_000, .data_rates = sender.dataRates(), .dev_eui = dev_eui.bits, .diid = diid, .priority = 0 }, downlink);
}

pub const Dispatch = struct {
    link: *const Shared.Link,
    report: Shared.Report,
    airtime: Shared.Airtime,
    candidate: Domain.Resolution.Candidate,
    anchor: ClassB.Anchor,
    cfg: ClassB.Config,
    arena: std.heap.ArenaAllocator,
    // One job is in flight at a time; each is assigned just before it is queued.
    prepare_op: PrepareOp = undefined,
    write_op: WriteOp = undefined,
    work: ?ClassB.Work = null,
    session: ?Store.Session = null,
    slots: []const ClassB.Slot = &.{},
    slot_index: usize = 0,
    gateway_index: usize = 0,
    gateway: ?Domain.Eui64 = null,
    frame_counter: i64 = 0,
    phy_payload: ?[]const u8 = null,
    attempt_id: ?i64 = null,
    timer: core.Clock.Timer = .{ .task = .{ .run = onArm } },
    downlink: ?GatewayCore.Downlink = null,
    slot: ?ClassB.Slot = null,
    /// The attempt has ended without a transmission.
    failed: bool = false,
    /// Waiting for the time to hand the frame over.
    armed: bool = false,
    abandoned: bool = false,

    fn runPrepare(self: *Dispatch, db: *Store.T) anyerror!bool {
        const readiness = try ClassB.queued(self.arena.allocator(), db, self.candidate.tenant_id, self.candidate.dev_eui, self.candidate.activation_id, self.link.wallMs());
        if (readiness == .inactive) return false;
        const work = readiness.queued;
        if (work.gateways.len == 0) return false;
        const session = try Store.loadSession(db, self.arena.allocator(), self.candidate.tenant_id, self.candidate.activation_id);
        const slots = try ClassB.slots(self.arena.allocator(), self.cfg, self.anchor, self.link.nowNs(), work.remaining_ms, session.candidate.dev_addr, work.periodicity);
        if (slots.len == 0) return false;
        const counter = std.math.add(i64, session.a_fcnt_down, 1) catch return error.CounterExhausted;
        const framed = try Shared.frame(db, self.arena.allocator(), session, work.claim, ClassB.data_rate, "", counter);
        self.work = work;
        self.session = session;
        self.slots = slots;
        self.phy_payload = framed;
        self.frame_counter = counter;
        return true;
    }

    fn donePrepare(self: *Dispatch, outcome: PrepareOp.Outcome) void {
        const ready = outcome catch |err| return self.end(self.link.after(err));
        if (ready) self.trySlot() else self.end(.wait);
    }

    fn trySlot(self: *Dispatch) void {
        const work = self.work.?;
        if (self.abandoned) return self.end(.wait);
        // Without a gateway to send through, one that connects wakes the device.
        for (work.gateways) |gateway| {
            if (self.link.reaches(gateway)) break;
        } else return self.end(.wait);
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
                if (!self.link.reaches(gateway)) continue;
                const guard = self.cfg.guard_us +% (slot.udp_mono_us -% slot.mono_us);
                const interval = TxSchedule.interval(slot.mono_us, guard, ClassB.data_rate, @intCast(self.phy_payload.?.len), .{ .tenant = self.candidate.tenant_id, .attempt = work.claim.id });
                self.slot = slot;
                self.gateway = gateway;
                if (!self.airtime.reserve(gateway, interval)) continue;
                return self.commit();
            }
            self.slot_index += 1;
            self.gateway_index = 0;
        }
        // Every slot is taken: look again when there are new ones.
        self.end(.{ .at_ns = self.link.nowNs() +| Domain.ClassB.beacon_period_us * std.time.ns_per_us });
    }

    fn commit(self: *Dispatch) void {
        self.write_op = .{ .context = self, .operation = runCommit, .done = doneCommit };
        self.write_op.write(self.link.store, .normal) catch self.end(self.link.soon());
    }

    fn runCommit(self: *Dispatch, db: *Store.T) anyerror!void {
        const work = self.work orelse return error.InvalidFrame;
        const session = self.session orelse return error.StaleActivation;
        const slot = self.slot orelse return error.InvalidFrame;
        const gateway = self.gateway orelse return error.InvalidFrame;
        const radio: Store.DownlinkTx.Radio = .{ .gateway = gateway, .frequency_hz = ClassB.frequency_hz, .data_rate = ClassB.data_rate, .coding_rate = "4/5", .power_dbm = 16, .handoff_deadline_ms = slot.handoff_ms, .outcome_deadline_ms = slot.outcome_ms };
        const committed = try Store.DownlinkTx.commitGps(db, self.arena.allocator(), self.candidate.tenant_id, work.claim.id, .{ .id = self.candidate.activation_id, .expected_version = session.version }, self.frame_counter, self.phy_payload.?, slot.gps, radio, self.link.wallMs(), self.link.nowMs());
        self.attempt_id = committed.attempt_id;
    }

    fn doneCommit(self: *Dispatch, outcome: WriteOp.Outcome) void {
        outcome catch |err| return self.end(self.link.after(err));
        self.arm();
    }

    fn arm(self: *Dispatch) void {
        if (self.abandoned) return self.end(.wait);
        self.armed = true;
        self.link.clock.sleepUntil(&self.timer, @intCast(@max(self.slot.?.arm_us *% 1_000, 0)));
    }

    /// Ends the dispatch unless it is handing the frame over. An attempt
    /// that is stored stays planned.
    pub fn abandon(self: *Dispatch) void {
        self.abandoned = true;
        if (self.armed) self.end(.wait);
    }

    fn onArm(task: *core.Task) void {
        const timer: *core.Clock.Timer = @fieldParentPtr("task", task);
        const self: *Dispatch = @fieldParentPtr("timer", timer);
        self.armed = false;
        const slot = self.slot.?;
        const gateway = self.gateway.?;
        const downlink: GatewayCore.Downlink = .{ .gateway = gateway.bits, .phy_payload = self.phy_payload.?, .frequency_hz = ClassB.frequency_hz, .data_rate = ClassB.data_rate, .timing = .{ .gps = slot.gps.toUs() } };
        if (self.link.nowMs() >= slot.handoff_ms) return self.enqueueMiss();
        self.downlink = downlink;
        self.write_op = .{ .context = self, .operation = runHandoff, .done = doneHandoff };
        self.write_op.write(self.link.store, .deadline) catch self.end(self.link.soon());
    }

    fn runHandoff(self: *Dispatch, db: *Store.T) anyerror!void {
        if (!try ClassB.currentMode(db, self.candidate.tenant_id, self.candidate.dev_eui, self.attempt_id.?, self.link.wallMs())) {
            _ = try Store.DownlinkTx.missGps(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.link.wallMs());
            self.failed = true;
            return;
        }
        try Store.DownlinkTx.recordHandoff(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.link.wallMs(), self.link.nowMs());
    }

    fn runMiss(self: *Dispatch, db: *Store.T) anyerror!void {
        _ = try Store.DownlinkTx.missGps(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.link.wallMs());
    }

    fn runSendFailure(self: *Dispatch, db: *Store.T) anyerror!void {
        _ = try Store.DownlinkTx.recordOutcome(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.link.wallMs(), self.link.nowMs(), .{ .rejected = .{ .unknown = "SEND_FAILED" } });
    }

    fn enqueueMiss(self: *Dispatch) void {
        self.failed = true;
        self.write_op = .{ .context = self, .operation = runMiss, .done = doneHandoff };
        self.write_op.write(self.link.store, .deadline) catch self.end(self.link.soon());
    }

    fn doneHandoff(self: *Dispatch, outcome: WriteOp.Outcome) void {
        outcome catch return self.end(self.link.soon());
        if (self.failed) return self.end(self.link.soon());
        const downlink = self.downlink.?;
        const slot = self.slot.?;
        const gateway = self.gateway.?;
        if (self.link.station) |station| if (station.sender(gateway.bits)) |sender| {
            const message = switch (stationMessage(self.arena.allocator(), sender, self.candidate.dev_eui, self.attempt_id.?, downlink) catch return self.enqueueSendFailure()) {
                .ok => |value| value,
                .err => return self.enqueueSendFailure(),
            };
            const guard_ms = @divTrunc(self.cfg.guard_us +% 999, 1_000);
            sender.send(.{ .handoff_deadline_mono_ms = slot.handoff_ms, .expires_mono_ms = slot.handoff_ms +| 5_001 +| guard_ms }, .{ .downlink = .{ .diid = self.attempt_id.?, .message = message } }) catch return self.enqueueSendFailure();
            self.airtime.keep();
            // The outcome of the attempt wakes the device again.
            return self.end(.wait);
        };
        const bridge = self.link.bridge orelse return self.enqueueSendFailure();
        // The UDP protocol carries whole milliseconds, and slots start on a half.
        var rounded = downlink;
        rounded.timing.gps +%= ClassB.udpRoundingUs(downlink.timing.gps);
        if (bridge.sendData(self.link.nowNs(), slot.handoff_ms, 16, rounded, .{ .data = .{ .tenant = self.candidate.tenant_id, .attempt_id = self.attempt_id.? } })) |_| {
            self.airtime.keep();
            return self.end(.wait);
        } else |_| {
            self.enqueueSendFailure();
        }
    }

    fn enqueueSendFailure(self: *Dispatch) void {
        self.failed = true;
        self.write_op = .{ .context = self, .operation = runSendFailure, .done = doneHandoff };
        self.write_op.write(self.link.store, .deadline) catch self.end(self.link.soon());
    }

    fn end(self: *Dispatch, next: Shared.Next) void {
        const report = self.report;
        const link = self.link;
        self.airtime.release();
        link.clock.cancel(&self.timer);
        self.arena.deinit();
        link.gpa.destroy(self);
        report.call(report.context, next);
    }
};

fn create(link: *const Shared.Link, report: Shared.Report, candidate: Domain.Resolution.Candidate, anchor: ClassB.Anchor, cfg: ClassB.Config) Allocator.Error!*Dispatch {
    const self = try link.gpa.create(Dispatch);
    self.* = .{ .link = link, .report = report, .airtime = .{ .schedule = link.schedule }, .candidate = candidate, .anchor = anchor, .cfg = cfg, .arena = .init(link.gpa) };
    return self;
}

/// Plans the next downlink of the device in a free ping slot, and hands it
/// over in time. `report` is called once, later. On an error nothing began.
pub fn start(link: *const Shared.Link, report: Shared.Report, candidate: Domain.Resolution.Candidate, anchor: ClassB.Anchor, cfg: ClassB.Config) (Allocator.Error || Store.Service.Rejected)!*Dispatch {
    const self = try create(link, report, candidate, anchor, cfg);
    errdefer link.gpa.destroy(self);
    self.prepare_op = .{ .context = self, .operation = Dispatch.runPrepare, .done = Dispatch.donePrepare };
    try self.prepare_op.read(link.store);
    return self;
}

/// Takes up a slot that was planned before a restart. Its airtime was put
/// back in the schedule with the other stored attempts.
pub fn restart(link: *const Shared.Link, report: Shared.Report, candidate: Domain.Resolution.Candidate, planned: ClassB.Armed, anchor: ClassB.Anchor, cfg: ClassB.Config) Allocator.Error!*Dispatch {
    const self = try create(link, report, candidate, anchor, cfg);
    errdefer link.gpa.destroy(self);
    self.phy_payload = try self.arena.allocator().dupe(u8, planned.payload);
    self.attempt_id = planned.attempt;
    self.gateway = planned.gateway;
    self.slot = ClassB.slot(cfg, anchor, planned.gps);
    self.airtime.held = .{ .gateway = planned.gateway, .tag = .{ .tenant = candidate.tenant_id, .attempt = planned.queue_id } };
    self.arm();
    return self;
}
