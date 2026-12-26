//! Asynchronous gateway JoinRequest admission, session installation and
//! Class A JoinAccept handoff. Store and JoinService jobs complete on the loop.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Domain = @import("../domain.zig");
const Store = @import("../store.zig");
const Station = @import("../station_server.zig");
const GatewayBridge = @import("../gateway_bridge.zig").Bridge;
const GatewayCore = @import("../../../lib/lorawan/gateway_core.zig");
const GwmpJson = @import("../../../lib/lorawan/gwmp/gwmp_json.zig");
const Handoff = @import("station_join_handoff.zig");
const JC = @import("../join_client.zig");
const Join = JC.Join;
const TxSchedule = @import("tx_schedule.zig");
const Clock = @import("../../../lib/async/async_core.zig").Clock;
const Result = @import("../../../lib/result.zig").Result;
const Phy = @import("../../../lib/lorawan/codec/phy_payload.zig");

pub const Coordinator = struct {
    gpa: Allocator,
    store: *Store.Service.Service,
    client: *JC.Client,
    station: ?*Station.Service,
    gateway: ?*GatewayBridge,
    clock: Clock,
    schedule: *TxSchedule.Schedule,
    guard_us: i64,
    stopping: bool = false,
    pending: usize = 0,
    head: ?*Flight = null,
    recoveries: ?*Recovery = null,
    recovered_ids: [64][128]u8 = undefined,
    recovered_lens: [64]u8 = @splat(0),
    recovered_count: usize = 0,

    pub fn recover(self: *Coordinator) void {
        if (!self.stopping) RecoveryPage.start(self, null);
    }

    pub fn recoverGateway(self: *Coordinator, gateway: u64) void {
        if (self.stopping) return;
        if (self.gateway) |bridge| {
            if (bridge.hasGatewayPath(@intCast(self.clock.now()), gateway)) RecoveryPage.start(self, null);
        }
        if (self.station) |station| {
            if (station.sender(gateway) != null) RecoveryPage.start(self, null);
        }
    }

    fn wasRecovered(self: *const Coordinator, id: []const u8) bool {
        for (self.recovered_ids[0..self.recovered_count], self.recovered_lens[0..self.recovered_count]) |bytes, len| {
            if (std.mem.eql(u8, bytes[0..len], id)) return true;
        }
        return false;
    }

    fn markRecovered(self: *Coordinator, id: []const u8) void {
        if (self.recovered_count == self.recovered_ids.len or id.len > self.recovered_ids[0].len or self.wasRecovered(id)) return;
        @memcpy(self.recovered_ids[self.recovered_count][0..id.len], id);
        self.recovered_lens[self.recovered_count] = @intCast(id.len);
        self.recovered_count += 1;
    }

    pub fn start(self: *Coordinator, logical: Domain.Dedup.LogicalUplink, correlation_id: Domain.CorrelationId) void {
        if (self.stopping or self.pending >= 128) return;
        const decoded = Phy.decode(null, logical.phy_payload);
        if (decoded != .ok or decoded.ok.payload != .join_request) return;
        const identity = decoded.ok.payload.join_request;
        const flight = self.gpa.create(Flight) catch return;
        flight.* = .{ .owner = self, .arena = std.heap.ArenaAllocator.init(self.gpa), .logical = logical, .dev = .{ .bits = identity.dev_eui }, .join_eui = .{ .bits = identity.join_eui }, .correlation = correlation_id, .next = self.head };
        self.head = flight;
        self.pending += 1;
        flight.logical.phy_payload = flight.arena.allocator().dupe(u8, logical.phy_payload) catch return flight.finish();
        for (flight.logical.receptions.items[0..flight.logical.receptions.len]) |*reception| reception.uplink.phy_payload = flight.logical.phy_payload;
        flight.logical.best.uplink.phy_payload = flight.logical.phy_payload;
        flight.resolve_op = .{ .context = flight, .operation = Flight.resolve, .done = Flight.resolved };
        if (flight.resolve_op.read(self.store) != null) flight.finish();
    }
};

const Selection = struct {
    tenant: Domain.TenantId,
    credential_ref: []const u8,
    allocation: Store.JoinTx.Allocation,
    reception: Domain.Dedup.Reception,
    plan: Domain.Rx1Plan,
    transport: Store.Rows.Gateways.Transport,
};
const ResolveOp = Store.Service.Op(*Flight, ?Selection, Store.Error);
const CommitOp = Store.Service.Op(*Flight, Store.JoinTx.Committed, Store.Error);

const Flight = struct {
    owner: *Coordinator,
    arena: std.heap.ArenaAllocator,
    next: ?*Flight,
    logical: Domain.Dedup.LogicalUplink,
    dev: Domain.Eui64,
    join_eui: Domain.Eui64,
    correlation: Domain.CorrelationId,
    resolve_op: ResolveOp = undefined,
    commit_op: CommitOp = undefined,
    selection: ?Selection = null,
    sender: ?Station.Service.Sender = null,
    deadline_ms: i64 = undefined,
    reservation: bool = false,
    reply: ?Join.JoinAccepted = null,
    activation: Domain.ActivationId = undefined,
    dev_addr: Domain.DevAddr = undefined,

    fn resolve(self: *Flight, db: *Store.T) anyerror!Result(?Selection, Store.Error) {
        const arena = self.arena.allocator();
        const device = switch (Store.resolveJoinIdentity(db, arena, self.join_eui, self.dev)) {
            .ok => |value| value,
            .err => |err| return .{ .err = err },
        };
        for (self.logical.receptions.slice()) |reception| {
            const gateway = switch (Store.resolveGateway(db, arena, .{ .bits = reception.uplink.gateway })) {
                .ok => |value| value,
                .err => continue,
            };
            if (!gateway.tenant_id.eql(device.tenant_id)) continue;
            const plan = Domain.Rx1Plan.plan(.join_accept, reception.uplink) catch continue;
            switch (gateway.transport) {
                .basic_station => if (plan.timing != .xtime) continue,
                .semtech_udp => if (plan.timing != .tmst) continue,
            }
            const allocation = switch (Store.JoinTx.loadAllocation(db, arena, device.tenant_id, self.dev)) {
                .ok => |value| value,
                .err => |err| return .{ .err = err },
            };
            return .{ .ok = .{ .tenant = device.tenant_id, .credential_ref = device.join_credential_ref, .allocation = allocation, .reception = reception, .plan = plan, .transport = gateway.transport } };
        }
        return .{ .ok = null };
    }

    fn nowMs(self: *Flight) i64 {
        return @intCast(self.owner.clock.now() / std.time.ns_per_ms);
    }

    fn tag(self: *Flight) TxSchedule.Tag {
        return .{ .tenant = self.selection.?.tenant, .attempt = -self.correlation.toInt64() };
    }

    fn resolved(self: *Flight, outcome: ResolveOp.Outcome) void {
        const result = outcome catch return self.finish();
        const selected = if (result == .ok) result.ok orelse {
            std.log.warn("Station join has no eligible RX1 reception", .{});
            return self.finish();
        } else {
            std.log.warn("Station join resolution failed: {s}", .{@tagName(result.err)});
            return self.finish();
        };
        if (self.owner.stopping) return self.finish();
        var cursor = self.owner.head;
        while (cursor) |other| : (cursor = other.next) {
            if (other != self and other.selection != null and other.selection.?.tenant.eql(selected.tenant)) return self.finish();
        }
        switch (selected.transport) {
            .basic_station => self.sender = (self.owner.station orelse return self.finish()).sender(selected.reception.uplink.gateway) orelse return self.finish(),
            .semtech_udp => if (self.owner.gateway == null) return self.finish(),
        }
        const now: i64 = @intCast(self.owner.clock.now());
        if (selected.plan.feasible(null, now, selected.reception.received_mono_ns) != .feasible) return self.finish();
        self.selection = selected;
        const tx_ns = selected.reception.received_mono_ns + selected.plan.delay_ns;
        self.deadline_ms = @divTrunc(tx_ns - Domain.Rx1Plan.default_guard_ns, std.time.ns_per_ms);
        const interval = TxSchedule.interval(@divTrunc(tx_ns, std.time.ns_per_us), self.owner.guard_us, selected.plan.data_rate, 33, self.tag());
        self.owner.schedule.reserve(.{ .bits = selected.reception.uplink.gateway }, interval, .{ .context = self, .call = reserved });
    }

    fn reserved(context: *anyopaque, decision: TxSchedule.Decision) void {
        const self: *Flight = @ptrCast(@alignCast(context));
        self.reservation = decision == .reserved;
        if (decision == .busy or self.owner.stopping or self.nowMs() >= self.deadline_ms) return self.finish();
        self.exchange() catch |err| {
            std.log.warn("Station join exchange setup failed: {s}", .{@errorName(err)});
            self.finish();
        };
    }

    fn exchange(self: *Flight) Allocator.Error!void {
        const arena = self.arena.allocator();
        const selected = self.selection.?;
        const concentrator_tmst, const station_timing: ?*Join.StationRx1Timing = switch (selected.plan.timing) {
            .tmst => |tmst| .{ tmst, null },
            .xtime => |timing| blk: {
                const station = try arena.create(Join.StationRx1Timing);
                station.* = .{ .xtime = timing.xtime, .rctx = timing.rctx, .rx_delay_s = @intCast(timing.rx_delay_s) };
                break :blk .{ -1, station };
            },
        };
        const rate = switch (selected.plan.data_rate) {
            .lora => |lora| try std.fmt.allocPrint(arena, "SF{d}BW{d}", .{ lora.spreading_factor, @divTrunc(lora.bandwidth_hz, 1000) }),
            .fsk => |fsk| try std.fmt.allocPrint(arena, "{d}", .{fsk.bitrate}),
        };
        const addrs = try arena.alloc([]const u8, selected.allocation.active_dev_addrs.len);
        for (selected.allocation.active_dev_addrs, addrs) |addr, *text| text.* = try arena.dupe(u8, &addr.toString());
        var correlation_buf: [19]u8 = undefined;
        const correlation = try arena.dupe(u8, self.correlation.toString(&correlation_buf));
        const request: Join.JoinRequest = .{
            .tenant_id = try arena.dupe(u8, selected.tenant.toString()),
            .dev_eui = try arena.dupe(u8, &self.dev.toString()),
            .join_eui = try arena.dupe(u8, &self.join_eui.toString()),
            .credential_ref = selected.credential_ref,
            .phy_payload = self.logical.phy_payload,
            .rx1_plan = .{ .gateway_eui = try std.fmt.allocPrint(arena, "{x:0>16}", .{selected.reception.uplink.gateway}), .concentrator_tmst = concentrator_tmst, .frequency_hz = selected.plan.frequency_hz, .data_rate = rate, .coding_rate = if (selected.plan.data_rate == .lora) "4/5" else null, .power_dbm = 16, .deadline_monotonic_ms = self.deadline_ms, .station_timing = station_timing },
            .allocation = .{ .net_id = try std.fmt.allocPrint(arena, "{x:0>6}", .{@as(u32, @intCast(selected.allocation.net_id))}), .next_nwk_addr = selected.allocation.next_nwk_addr, .active_dev_addrs = addrs },
            .correlation_id = correlation,
        };
        self.owner.client.handleJoinRequest(arena, "lns-join", .empty, request, self, joined);
    }

    fn joined(context: ?*anyopaque, result: Result(Join.JoinAccepted, JC.Error)) void {
        const self: *Flight = @ptrCast(@alignCast(context.?));
        if (result != .ok) {
            switch (result.err) {
                .rejected => |reason| std.log.warn("Station join rejected: {s}", .{@tagName(reason)}),
                else => std.log.warn("Station join service failed: {s}", .{@tagName(result.err)}),
            }
            return self.finish();
        }
        self.reply = result.ok;
        if (result.ok.replayed or self.nowMs() >= self.deadline_ms or self.owner.stopping) return self.finish();
        self.activation = Domain.ActivationId.ofString(result.ok.activation_id) catch return self.finish();
        self.dev_addr = Domain.DevAddr.ofString(result.ok.dev_addr) catch return self.finish();
        self.commit_op = .{ .context = self, .operation = commit, .done = committed };
        if (self.commit_op.write(self.owner.store, .deadline) != null) self.finish();
    }

    fn commit(self: *Flight, db: *Store.T) anyerror!Result(Store.JoinTx.Committed, Store.Error) {
        const selected = self.selection.?;
        const reply = self.reply.?;
        var fingerprint: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(self.logical.phy_payload, &fingerprint, .{});
        return Store.JoinTx.commit(db, self.arena.allocator(), selected.tenant, self.dev, self.join_eui, selected.credential_ref, selected.allocation.next_nwk_addr, self.correlation, .{ .activation_id = self.activation, .dev_addr = self.dev_addr, .keys = .{ .network_session_key = reply.nwk_s_key, .application_session_key = reply.app_s_key }, .next_nwk_addr = reply.next_nwk_addr, .fingerprint = &fingerprint, .join_accept_payload = reply.phy_payload });
    }

    fn committed(self: *Flight, outcome: CommitOp.Outcome) void {
        const result = outcome catch return self.finish();
        if (result != .ok or result.ok != .installed) {
            std.log.warn("Station join session was not installed", .{});
            return self.finish();
        }
        const selected = self.selection.?;
        const sent = if (self.owner.stopping) false else blk: {
            switch (selected.plan.timing) {
                .xtime => {
                    const sender = self.sender orelse break :blk false;
                    Handoff.sendVia(self.owner.gpa, sender, .{ .router = selected.reception.uplink.gateway, .dev_eui = self.dev.bits, .activation_id = self.activation, .payload = self.reply.?.phy_payload, .rx1 = selected.plan, .handoff_deadline_mono_ms = self.deadline_ms }, self.nowMs()) catch break :blk false;
                },
                .tmst => |tmst| {
                    const bridge = self.owner.gateway orelse break :blk false;
                    const downlink: GatewayCore.Downlink = .{ .gateway = selected.reception.uplink.gateway, .phy_payload = self.reply.?.phy_payload, .frequency_hz = selected.plan.frequency_hz, .data_rate = selected.plan.data_rate, .timing = .{ .concentrator = .{ .tmst = .{ .counter_us = tmst, .rx_rf_chain = null } } } };
                    const coding_rate: ?GwmpJson.CodingRate = if (selected.plan.data_rate == .lora) .cr4_5 else null;
                    if (!bridge.hasGatewayPath(@intCast(self.owner.clock.now()), selected.reception.uplink.gateway)) break :blk false;
                    bridge.sendJoin(@intCast(self.owner.clock.now()), coding_rate, 16, downlink) catch break :blk false;
                },
            }
            break :blk true;
        };
        if (sent) self.reservation = false; // Keep the reservation until it expires.
        self.owner.client.recordHandoffOutcome(self.arena.allocator(), .empty, "lns-join-handoff", .{ .tenant_id = selected.tenant.toString(), .handoff_id = self.reply.?.handoff_id, .status = if (sent) .SUBMITTED else .REJECTED, .tx_ack_code = null }, self, recorded);
    }

    fn recorded(context: ?*anyopaque, _: Result(Join.HandoffState, JC.CommissioningError)) void {
        const self: *Flight = @ptrCast(@alignCast(context.?));
        self.finish();
    }

    fn finish(self: *Flight) void {
        const owner = self.owner;
        if (self.reservation) owner.schedule.release(.{ .bits = self.selection.?.reception.uplink.gateway }, self.tag());
        if (self.reply) |reply| {
            std.crypto.secureZero(u8, @constCast(reply.nwk_s_key));
            std.crypto.secureZero(u8, @constCast(reply.app_s_key));
        }
        var link = &owner.head;
        while (link.* != self) link = &link.*.?.next;
        link.* = self.next;
        owner.pending -= 1;
        self.arena.deinit();
        owner.gpa.destroy(self);
    }
};

const RecoveryPage = struct {
    owner: *Coordinator,
    arena: std.heap.ArenaAllocator,
    cursor: ?[]const u8,

    fn start(owner: *Coordinator, cursor: ?[]const u8) void {
        const page = owner.gpa.create(RecoveryPage) catch return;
        page.* = .{ .owner = owner, .arena = std.heap.ArenaAllocator.init(owner.gpa), .cursor = null };
        if (cursor) |value| page.cursor = page.arena.allocator().dupe(u8, value) catch {
            page.arena.deinit();
            owner.gpa.destroy(page);
            return;
        };
        owner.pending += 1;
        owner.client.listPendingHandoffs(page.arena.allocator(), .empty, "lns-join-recovery", .{ .limit = 100, .cursor = page.cursor }, page, done);
    }

    fn done(context: ?*anyopaque, result: Result(Join.PendingHandoffPage, JC.CommissioningError)) void {
        const self: *RecoveryPage = @ptrCast(@alignCast(context.?));
        if (result == .ok) {
            for (result.ok.handoffs) |handoff| Recovery.start(self.owner, handoff);
            if (result.ok.next_cursor) |cursor| RecoveryPage.start(self.owner, cursor);
        } else std.log.warn("Join handoff recovery listing failed: {s}", .{@tagName(result.err)});
        self.owner.pending -= 1;
        if (self.cursor) |cursor| self.owner.gpa.free(cursor);
        self.arena.deinit();
        self.owner.gpa.destroy(self);
    }
};

const RecoveryOp = Store.Service.Op(*Recovery, bool, Store.Error);
const Recovery = struct {
    owner: *Coordinator,
    arena: std.heap.ArenaAllocator,
    next: ?*Recovery = null,
    handoff: Join.PendingHandoff,
    op: RecoveryOp = undefined,
    tenant: ?Domain.TenantId = null,
    dev: ?Domain.Eui64 = null,
    activation: ?Domain.ActivationId = null,
    gateway: ?Domain.Eui64 = null,
    plan: ?Domain.Rx1Plan = null,
    tag_value: ?TxSchedule.Tag = null,
    reserved: bool = false,

    fn start(owner: *Coordinator, input: Join.PendingHandoff) void {
        if (owner.wasRecovered(input.handoff_id)) return;
        var active = owner.recoveries;
        while (active) |item| : (active = item.next) {
            if (std.mem.eql(u8, item.handoff.handoff_id, input.handoff_id)) return;
        }
        const self = owner.gpa.create(Recovery) catch return;
        self.* = .{ .owner = owner, .arena = std.heap.ArenaAllocator.init(owner.gpa), .next = owner.recoveries, .handoff = input };
        owner.recoveries = self;
        owner.pending += 1;
        const a = self.arena.allocator();
        self.handoff.handoff_id = a.dupe(u8, input.handoff_id) catch return self.finish();
        self.handoff.tenant_id = a.dupe(u8, input.tenant_id) catch return self.finish();
        self.handoff.dev_eui = a.dupe(u8, input.dev_eui) catch return self.finish();
        self.handoff.activation_id = a.dupe(u8, input.activation_id) catch return self.finish();
        self.handoff.correlation_id = a.dupe(u8, input.correlation_id) catch return self.finish();
        self.handoff.phy_payload = a.dupe(u8, input.phy_payload) catch return self.finish();
        self.handoff.rx1_plan.gateway_eui = a.dupe(u8, input.rx1_plan.gateway_eui) catch return self.finish();
        self.handoff.rx1_plan.data_rate = a.dupe(u8, input.rx1_plan.data_rate) catch return self.finish();
        if (input.rx1_plan.coding_rate) |cr| self.handoff.rx1_plan.coding_rate = a.dupe(u8, cr) catch return self.finish();
        if (input.rx1_plan.station_timing) |station| {
            const timing = a.create(Join.StationRx1Timing) catch return self.finish();
            timing.* = station.*;
            self.handoff.rx1_plan.station_timing = timing;
        }
        self.op = .{ .context = self, .operation = validate, .done = validated };
        if (self.op.read(owner.store) != null) self.finish();
    }

    fn validate(self: *Recovery, db: *Store.T) anyerror!Result(bool, Store.Error) {
        self.tenant = Domain.TenantId.ofString(self.handoff.tenant_id) catch return .{ .ok = false };
        self.dev = Domain.Eui64.ofString(self.handoff.dev_eui) catch return .{ .ok = false };
        self.activation = Domain.ActivationId.ofString(self.handoff.activation_id) catch return .{ .ok = false };
        self.gateway = Domain.Eui64.ofString(self.handoff.rx1_plan.gateway_eui) catch return .{ .ok = false };
        const session = switch (Store.loadSession(db, self.arena.allocator(), self.tenant.?, self.activation.?)) {
            .ok => |value| value,
            .err => |err| return .{ .err = err },
        };
        const gateway = switch (Store.resolveGateway(db, self.arena.allocator(), self.gateway.?)) {
            .ok => |value| value,
            .err => |err| return .{ .err = err },
        };
        const timing_ok = if (self.handoff.rx1_plan.station_timing != null) gateway.transport == .basic_station else gateway.transport == .semtech_udp;
        return .{ .ok = session.candidate.dev_eui.eql(self.dev.?) and gateway.tenant_id.eql(self.tenant.?) and timing_ok };
    }

    fn dataRate(self: *Recovery) ?GatewayCore.DataRate {
        const text = self.handoff.rx1_plan.data_rate;
        inline for (7..13) |sf| inline for (.{ 125, 250, 500 }) |bw| {
            const expected = std.fmt.allocPrint(self.arena.allocator(), "SF{d}BW{d}", .{ sf, bw }) catch return null;
            if (std.mem.eql(u8, expected, text)) return .{ .lora = .{ .spreading_factor = sf, .bandwidth_hz = bw * 1000 } };
        };
        const bitrate = std.fmt.parseInt(i64, text, 10) catch return null;
        if (bitrate <= 0) return null;
        return .{ .fsk = .{ .bitrate = bitrate } };
    }

    fn validated(self: *Recovery, outcome: RecoveryOp.Outcome) void {
        const result = outcome catch {
            self.record(.REJECTED);
            return;
        };
        if (result != .ok or !result.ok) {
            self.record(.REJECTED);
            return;
        }
        if (self.nowMs() >= self.handoff.rx1_plan.deadline_monotonic_ms) return self.finish();
        if (self.handoff.rx1_plan.station_timing != null) {
            const station = self.owner.station orelse return self.finish();
            if (station.sender(self.gateway.?.bits) == null) return self.finish();
        } else {
            const bridge = self.owner.gateway orelse return self.finish();
            if (!bridge.hasGatewayPath(@intCast(self.owner.clock.now()), self.gateway.?.bits)) return self.finish();
        }
        const timing: Domain.Rx1Plan.Timing = if (self.handoff.rx1_plan.station_timing) |station|
            .{ .xtime = .{ .xtime = station.xtime, .rctx = station.rctx, .rx_delay_s = station.rx_delay_s } }
        else
            .{ .tmst = self.handoff.rx1_plan.concentrator_tmst };
        self.plan = .{ .timing = timing, .frequency_hz = self.handoff.rx1_plan.frequency_hz, .data_rate = self.dataRate() orelse return self.record(.REJECTED), .delay_ns = 5 * std.time.ns_per_s };
        const correlation = std.fmt.parseInt(i64, self.handoff.correlation_id, 10) catch 1;
        const positive_id: i64 = if (correlation > 0) correlation else 1;
        self.tag_value = .{ .tenant = self.tenant.?, .attempt = 0 -% positive_id };
        const deadline_us = std.math.mul(i64, self.handoff.rx1_plan.deadline_monotonic_ms, std.time.us_per_ms) catch return self.record(.REJECTED);
        const start_us = std.math.add(i64, deadline_us, @divTrunc(Domain.Rx1Plan.default_guard_ns, std.time.ns_per_us)) catch return self.record(.REJECTED);
        const interval = TxSchedule.interval(start_us, self.owner.guard_us, self.plan.?.data_rate, @intCast(self.handoff.phy_payload.len), self.tag_value.?);
        self.owner.schedule.reserve(self.gateway.?, interval, .{ .context = self, .call = onReserved });
    }

    fn onReserved(context: *anyopaque, decision: TxSchedule.Decision) void {
        const self: *Recovery = @ptrCast(@alignCast(context));
        self.reserved = decision == .reserved;
        if (decision == .busy or self.owner.stopping) return self.record(.REJECTED);
        const plan = self.plan.?;
        var sent = false;
        if (self.handoff.rx1_plan.station_timing) |station| {
            _ = station;
            if (self.owner.station) |service| if (service.sender(self.gateway.?.bits)) |sender| {
                sent = blk: {
                    Handoff.sendVia(self.owner.gpa, sender, .{ .router = self.gateway.?.bits, .dev_eui = self.dev.?.bits, .activation_id = self.activation.?, .payload = self.handoff.phy_payload, .rx1 = plan, .handoff_deadline_mono_ms = self.handoff.rx1_plan.deadline_monotonic_ms }, self.nowMs()) catch |err| {
                        if (err == error.Offline) return self.finish();
                        break :blk false;
                    };
                    break :blk true;
                };
            };
        } else if (self.owner.gateway) |bridge| {
            const downlink: GatewayCore.Downlink = .{ .gateway = self.gateway.?.bits, .phy_payload = self.handoff.phy_payload, .frequency_hz = plan.frequency_hz, .data_rate = plan.data_rate, .timing = .{ .concentrator = .{ .tmst = .{ .counter_us = plan.timing.tmst, .rx_rf_chain = null } } } };
            const coding_rate: ?GwmpJson.CodingRate = if (plan.data_rate == .lora) .cr4_5 else null;
            sent = blk: {
                bridge.sendJoin(@intCast(self.owner.clock.now()), coding_rate, self.handoff.rx1_plan.power_dbm, downlink) catch |err| {
                    if (err == error.no_path) return self.finish();
                    break :blk false;
                };
                break :blk true;
            };
        }
        if (sent) self.reserved = false;
        self.record(if (sent) .SUBMITTED else .REJECTED);
    }

    fn nowMs(self: *Recovery) i64 {
        return @intCast(self.owner.clock.now() / std.time.ns_per_ms);
    }

    fn record(self: *Recovery, status: Join.HandoffStatus) void {
        if (status == .SUBMITTED) self.owner.markRecovered(self.handoff.handoff_id);
        self.owner.client.recordHandoffOutcome(self.arena.allocator(), .empty, "lns-join-recovery", .{ .tenant_id = self.handoff.tenant_id, .handoff_id = self.handoff.handoff_id, .status = status, .tx_ack_code = null }, self, recorded);
    }

    fn recorded(context: ?*anyopaque, _: Result(Join.HandoffState, JC.CommissioningError)) void {
        const self: *Recovery = @ptrCast(@alignCast(context.?));
        self.finish();
    }

    fn finish(self: *Recovery) void {
        if (self.reserved) self.owner.schedule.release(self.gateway orelse return self.cleanup(), self.tag_value orelse return self.cleanup());
        self.cleanup();
    }

    fn cleanup(self: *Recovery) void {
        var link = &self.owner.recoveries;
        while (link.*) |item| {
            if (item == self) {
                link.* = item.next;
                break;
            }
            link = &item.next;
        }
        self.owner.pending -= 1;
        self.arena.deinit();
        self.owner.gpa.destroy(self);
    }
};
