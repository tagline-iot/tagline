//! Asynchronous Basic Station JoinRequest admission, session installation and
//! Class A JoinAccept handoff. Store and JoinService jobs complete on the loop.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Domain = @import("../domain.zig");
const Store = @import("../store.zig");
const Station = @import("../station_server.zig");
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
    station: *Station.Service,
    clock: Clock,
    schedule: *TxSchedule.Schedule,
    guard_us: i64,
    stopping: bool = false,
    pending: usize = 0,
    head: ?*Flight = null,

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
    sender: Station.Service.Sender = undefined,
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
            if (!gateway.tenant_id.eql(device.tenant_id) or gateway.transport != .basic_station) continue;
            const plan = Domain.Rx1Plan.plan(.join_accept, reception.uplink) catch continue;
            if (plan.timing != .xtime) continue;
            const allocation = switch (Store.JoinTx.loadAllocation(db, arena, device.tenant_id, self.dev)) {
                .ok => |value| value,
                .err => |err| return .{ .err = err },
            };
            return .{ .ok = .{ .tenant = device.tenant_id, .credential_ref = device.join_credential_ref, .allocation = allocation, .reception = reception, .plan = plan } };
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
        self.sender = self.owner.station.sender(selected.reception.uplink.gateway) orelse return self.finish();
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
        const timing = selected.plan.timing.xtime;
        const station_timing = try arena.create(Join.StationRx1Timing);
        station_timing.* = .{ .xtime = timing.xtime, .rctx = timing.rctx, .rx_delay_s = @intCast(timing.rx_delay_s) };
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
            .rx1_plan = .{ .gateway_eui = try std.fmt.allocPrint(arena, "{x:0>16}", .{selected.reception.uplink.gateway}), .concentrator_tmst = -1, .frequency_hz = selected.plan.frequency_hz, .data_rate = rate, .coding_rate = if (selected.plan.data_rate == .lora) "4/5" else null, .power_dbm = 16, .deadline_monotonic_ms = self.deadline_ms, .station_timing = station_timing },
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
            Handoff.sendVia(self.owner.gpa, self.sender, .{ .router = selected.reception.uplink.gateway, .dev_eui = self.dev.bits, .activation_id = self.activation, .payload = self.reply.?.phy_payload, .rx1 = selected.plan, .handoff_deadline_mono_ms = self.deadline_ms }, self.nowMs()) catch break :blk false;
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
