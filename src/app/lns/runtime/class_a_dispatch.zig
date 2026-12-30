//! Class A RX1 claim, airtime reservation, durable attempt and gateway handoff.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const ClassA = @import("class_a.zig");
const TxSchedule = @import("tx_schedule.zig");
const Station = @import("../station_server.zig").Service;
const Clock = @import("async").Clock;
const Bridge = @import("../gateway_bridge.zig").Bridge;
const GatewayCore = @import("lorawan").gateway_core;
const Mac = @import("lorawan").codec.MacCommand;

const PrepareOp = Store.Service.Op(*Dispatch, bool, Store.Error);
const CommitOp = Store.Service.Op(*Dispatch, void, Store.Error);
const FinishOp = Store.Service.Op(*Dispatch, void, Store.Error);
pub const Completion = struct { context: *anyopaque, call: *const fn (*anyopaque) void };

const Dispatch = struct {
    gpa: Allocator,
    service: *Store.Service.Service,
    bridge: ?*Bridge,
    station: ?*Station,
    clock: Clock,
    wall_now: *const fn () f64,
    station_sender: ?Station.Sender = null,
    schedule: *TxSchedule.Schedule,
    completion: Completion,
    counted: bool = false,
    candidate: Domain.Resolution.Candidate,
    reception: Domain.Dedup.Reception,
    plans: [Domain.Dedup.max_observations]Plan = undefined,
    plan_len: usize = 0,
    plan_index: usize = 0,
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
    answers: []const Mac.Downlink,
    uplink_id: i64,
    retry_after_release: bool = false,

    const Plan = struct { reception: Domain.Dedup.Reception, radio: Domain.Rx1Plan };

    fn answerFopts(self: *Dispatch, has_port: bool, payload_length: usize, initial: []const u8) ![]const u8 {
        var buffer: [15]u8 = undefined;
        if (initial.len > buffer.len) return error.TooManyMacAnswers;
        @memcpy(buffer[0..initial.len], initial);
        var used = initial.len;
        // A MAC-only claim already contains the packed answers used to
        // create it. Do not append the same answer commands a second time.
        if (initial.len != 0) return self.arena.allocator().dupe(u8, initial);
        for (self.answers) |answer| {
            var encoded: [Mac.max_command_bytes]u8 = undefined;
            const bytes = Mac.encodeDownlink(&.{answer}, &encoded);
            if (!ClassA.fits(self.radio.data_rate, has_port, @intCast(payload_length), @intCast(used + bytes.len))) break;
            @memcpy(buffer[used .. used + bytes.len], bytes);
            used += bytes.len;
        }
        return self.arena.allocator().dupe(u8, buffer[0..used]);
    }

    fn runPrepare(self: *Dispatch, db: *Store.T) anyerror!@import("compat").Result(bool, Store.Error) {
        const now_ns: i64 = @intCast(self.clock.now());
        self.now_ns = now_ns;
        self.now_ms = @intFromFloat(self.wall_now() * 1000.0);
        if (self.radio.feasible(Domain.Rx1Plan.default_guard_ns, now_ns, self.reception.received_mono_ns) == .missed_window) return .{ .ok = false };
        const session = switch (Store.loadSession(db, self.arena.allocator(), self.candidate.tenant_id, self.candidate.activation_id)) {
            .ok => |value| value,
            .err => |err| return .{ .err = err },
        };
        const rx1_mono_ms = @divTrunc(self.rx1_mono_ns, std.time.ns_per_ms);
        const mac_fopts = try self.answerFopts(false, 0, "");
        const mac_only: ?Store.DownlinkTx.MacOnly = if (mac_fopts.len == 0) null else .{ .uplink_id = self.uplink_id, .fopts = mac_fopts, .handoff_deadline_ms = @divTrunc(self.rx1_mono_ns -% Domain.Rx1Plan.default_guard_ns, std.time.ns_per_ms) };
        const claimed = switch (Store.DownlinkTx.claimNext(db, self.arena.allocator(), mac_only, rx1_mono_ms, self.candidate.tenant_id, self.candidate.activation_id, self.now_ms)) {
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
        const fopts = try self.answerFopts(self.claim.?.fport != null, self.claim.?.payload.len, self.claim.?.fopts);
        const encoded = switch (try ClassA.frame(self.arena.allocator(), self.claim.?, self.radio.data_rate, fopts, session.candidate.dev_addr, next_counter, keys.network_session_key, keys.application_session_key)) {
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
        if (decision == .busy) return self.enqueueRelease(true);
        self.reservation_held = decision == .reserved;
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
                if (!ready) {
                    _ = self.beginNext();
                    return;
                }
                const claim = self.claim orelse return self.destroy();
                const phy = self.phy_payload orelse return self.destroy();
                const guard_us = @divTrunc(Domain.Rx1Plan.default_guard_ns, std.time.ns_per_us);
                const tx_us = @divTrunc(self.rx1_mono_ns, std.time.ns_per_us);
                const interval = TxSchedule.interval(tx_us -% guard_us, guard_us *% 2, self.radio.data_rate, @intCast(phy.len), .{ .tenant = self.candidate.tenant_id, .attempt = claim.id });
                self.schedule.reserve(self.gateway, interval, .{ .context = self, .call = onPrepared });
            },
        }
    }

    fn runCommit(self: *Dispatch, db: *Store.T) anyerror!@import("compat").Result(void, Store.Error) {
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
        self.now_ns = @intCast(self.clock.now());
        self.now_ms = @intFromFloat(self.wall_now() * 1000.0);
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
            self.enqueueRelease(false);
            return;
        };
        switch (result) {
            .err => self.enqueueRelease(false),
            .ok => {
                const phy = self.phy_payload orelse return self.destroy();
                const claim = self.claim orelse return self.destroy();
                const timing: GatewayCore.Timing = switch (self.radio.timing) {
                    .tmst => |counter| .{ .concentrator = .{ .tmst = .{ .counter_us = counter, .rx_rf_chain = null } } },
                    .xtime => |x| .{ .concentrator = .{ .xtime = .{ .xtime = x.xtime, .rctx = x.rctx } } },
                };
                const downlink: GatewayCore.Downlink = .{ .gateway = self.gateway.bits, .phy_payload = phy, .frequency_hz = self.radio.frequency_hz, .data_rate = self.radio.data_rate, .timing = timing };
                self.now_ns = @intCast(self.clock.now());
                self.now_ms = @intFromFloat(self.wall_now() * 1000.0);
                switch (self.radio.timing) {
                    .tmst => {
                        const bridge = self.bridge orelse return self.enqueueMiss();
                        bridge.sendData(self.now_ns, self.handoff_deadline_ms, 14, downlink, .{ .data = .{ .tenant = self.candidate.tenant_id, .attempt_id = self.attempt_id.? } }) catch return self.enqueueMiss();
                    },
                    .xtime => |x| {
                        const sender = self.station_sender orelse return self.enqueueMiss();
                        const encoded = GatewayCore.Station.toDnmsg(self.arena.allocator(), .{ .data_rates = sender.dataRates(), .dev_eui = self.candidate.dev_eui.bits, .diid = self.attempt_id.?, .priority = 0, .fsk_bitrate = 50_000, .class_a = .{ .window = .rx1, .rx_delay = x.rx_delay_s } }, downlink) catch return self.enqueueMiss();
                        if (encoded != .ok) return self.enqueueMiss();
                        sender.send(.{ .handoff_deadline_mono_ms = self.handoff_deadline_ms, .expires_mono_ms = self.outcome_deadline_ms }, .{ .downlink = .{ .diid = self.attempt_id.?, .message = encoded.ok } }) catch return self.enqueueMiss();
                    },
                }
                _ = claim;
                self.keep_reservation = true;
                const handoff = self.gpa.create(FinishOp) catch return self.destroy();
                self.finish_op = handoff;
                handoff.* = .{ .context = self, .operation = runHandoff, .done = doneFinish };
                if (handoff.write(self.service, .deadline) != null) self.destroy();
            },
        }
    }

    fn runHandoff(self: *Dispatch, db: *Store.T) anyerror!@import("compat").Result(void, Store.Error) {
        return switch (Store.DownlinkTx.recordHandoff(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.now_ms, @divTrunc(self.now_ns, std.time.ns_per_ms))) {
            .ok => .{ .ok = {} },
            .err => |err| .{ .err = err },
        };
    }

    fn runMiss(self: *Dispatch, db: *Store.T) anyerror!@import("compat").Result(void, Store.Error) {
        return switch (Store.DownlinkTx.missRx1(db, self.arena.allocator(), self.candidate.tenant_id, self.attempt_id.?, self.now_ms)) {
            .ok => .{ .ok = {} },
            .err => |err| .{ .err = err },
        };
    }

    fn runRelease(self: *Dispatch, db: *Store.T) anyerror!@import("compat").Result(void, Store.Error) {
        if (self.claim) |claim| return switch (Store.DownlinkTx.releaseClaim(db, self.arena.allocator(), self.candidate.tenant_id, claim.id)) {
            .ok => .{ .ok = {} },
            .err => |err| .{ .err = err },
        };
        return .{ .ok = {} };
    }

    fn doneFinish(self: *Dispatch, outcome: FinishOp.Outcome) void {
        if (self.retry_after_release) {
            const result = outcome catch return self.destroy();
            if (result == .err) return self.destroy();
            self.retry_after_release = false;
            _ = self.beginNext();
            return;
        }
        if (finishFailure(outcome)) |failure|
            std.log.warn("Class A downlink bookkeeping failed: {s}", .{failure});
        self.destroy();
    }

    /// The name of what went wrong with a finishing write, or null.
    fn finishFailure(outcome: FinishOp.Outcome) ?[]const u8 {
        const result = outcome catch |err| return @errorName(err);
        return switch (result) {
            .ok => null,
            .err => |err| switch (err) {
                .job_error => |job| @tagName(job),
                else => @tagName(err),
            },
        };
    }

    fn enqueueMiss(self: *Dispatch) void {
        const op = self.gpa.create(FinishOp) catch return self.destroy();
        self.finish_op = op;
        op.* = .{ .context = self, .operation = runMiss, .done = doneFinish };
        if (op.write(self.service, .deadline) != null) self.destroy();
    }

    fn enqueueRelease(self: *Dispatch, retry: bool) void {
        if (self.reservation_held) {
            self.schedule.release(self.gateway, .{ .tenant = self.candidate.tenant_id, .attempt = self.claim.?.id });
            self.reservation_held = false;
        }
        const op = self.gpa.create(FinishOp) catch return self.destroy();
        self.finish_op = op;
        self.retry_after_release = retry;
        op.* = .{ .context = self, .operation = runRelease, .done = doneFinish };
        if (op.write(self.service, .normal) != null) self.destroy();
    }

    fn beginNext(self: *Dispatch) bool {
        if (self.claim_payload) |bytes| {
            self.gpa.free(bytes);
            self.claim_payload = null;
        }
        self.claim = null;
        self.activation_version = null;
        self.phy_payload = null;
        self.attempt_id = null;
        self.reservation_held = false;
        self.keep_reservation = false;
        while (self.plan_index < self.plan_len) : (self.plan_index += 1) {
            const candidate_plan = self.plans[self.plan_index];
            const now_ns: i64 = @intCast(self.clock.now());
            if (candidate_plan.radio.feasible(Domain.Rx1Plan.default_guard_ns, now_ns, candidate_plan.reception.received_mono_ns) == .missed_window) continue;
            self.station_sender = null;
            if (candidate_plan.radio.timing == .xtime) {
                const station = self.station orelse continue;
                self.station_sender = station.sender(candidate_plan.reception.uplink.gateway) orelse continue;
            } else if (self.bridge == null) continue;
            self.reception = candidate_plan.reception;
            self.radio = candidate_plan.radio;
            self.gateway = .{ .bits = candidate_plan.reception.uplink.gateway };
            self.rx1_mono_ns = candidate_plan.reception.received_mono_ns +% candidate_plan.radio.delay_ns;
            self.plan_index += 1;
            const op = self.gpa.create(PrepareOp) catch {
                self.destroy();
                return false;
            };
            self.prepare_op = op;
            op.* = .{ .context = self, .operation = runPrepare, .done = donePrepare };
            if (op.write(self.service, .normal) != null) {
                self.prepare_op = null;
                self.gpa.destroy(op);
                continue;
            }
            return true;
        }
        self.destroy();
        return false;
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

fn makeAnswers(arena: Allocator, decrypted: @import("data_frame.zig").Frame.Decrypted, reception: Domain.Dedup.Reception, gps_anchor: ?@import("class_b.zig").Anchor) Allocator.Error![]const Mac.Downlink {
    var answers: std.ArrayList(Mac.Downlink) = .empty;
    const gps = if (reception.uplink.gps_time_us) |us|
        Domain.ClassB.GpsTime.ofUs(us)
    else if (gps_anchor) |anchor|
        Domain.ClassB.GpsTime.ofUs(anchor.gps_us.toUs() +% @divTrunc(reception.received_mono_ns -% anchor.mono_ns, 1_000))
    else
        null;
    const commands = decrypted.fopts.commands.items();
    for (commands) |command| switch (command) {
        .device_time_req => if (gps) |time_value| try answers.append(arena, Domain.ClassB.deviceTimeAns(time_value)),
        .ping_slot_info_req => try answers.append(arena, .ping_slot_info_ans),
        else => {},
    };
    if (decrypted.port0) |port0| for (port0.commands.items()) |command| switch (command) {
        .device_time_req => if (gps) |time_value| try answers.append(arena, Domain.ClassB.deviceTimeAns(time_value)),
        .ping_slot_info_req => try answers.append(arena, .ping_slot_info_ans),
        else => {},
    };
    return answers.toOwnedSlice(arena);
}

pub fn start(gpa: Allocator, service: *Store.Service.Service, bridge: ?*Bridge, station: ?*Station, clock: Clock, wall_now: *const fn () f64, schedule: *TxSchedule.Schedule, completion: Completion, candidate: Domain.Resolution.Candidate, receptions: []const Domain.Dedup.Reception, decrypted: @import("data_frame.zig").Frame.Decrypted, gps_anchor: ?@import("class_b.zig").Anchor, uplink_id: i64, now_ms: i64) bool {
    if (receptions.len == 0) return false;
    const dispatch = gpa.create(Dispatch) catch return false;
    const now_ns: i64 = @intCast(clock.now());
    var plans: [Domain.Dedup.max_observations]Dispatch.Plan = undefined;
    var plan_len: usize = 0;
    for (receptions) |reception| {
        const radio = Domain.Rx1Plan.plan(.data, reception.uplink) catch continue;
        if (radio.timing == .xtime and station == null) continue;
        if (radio.timing == .tmst and bridge == null) continue;
        plans[plan_len] = .{ .reception = reception, .radio = radio };
        plan_len += 1;
    }
    if (plan_len == 0) {
        gpa.destroy(dispatch);
        return false;
    }
    const reception = plans[0].reception;
    const radio = plans[0].radio;
    const rx1_mono_ns = reception.received_mono_ns +% radio.delay_ns;
    var arena = std.heap.ArenaAllocator.init(gpa);
    const answers = makeAnswers(arena.allocator(), decrypted, reception, gps_anchor) catch {
        arena.deinit();
        gpa.destroy(dispatch);
        return false;
    };
    dispatch.* = .{ .gpa = gpa, .service = service, .bridge = bridge, .station = station, .clock = clock, .wall_now = wall_now, .schedule = schedule, .completion = completion, .candidate = candidate, .reception = reception, .plans = plans, .plan_len = plan_len, .plan_index = 0, .gateway = .{ .bits = reception.uplink.gateway }, .radio = radio, .rx1_mono_ns = rx1_mono_ns, .now_ms = now_ms, .now_ns = now_ns, .arena = arena, .prepare_op = null, .answers = answers, .uplink_id = uplink_id };
    if (!dispatch.beginNext()) return false;
    dispatch.counted = true;
    return true;
}
