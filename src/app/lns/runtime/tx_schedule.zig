//! Per-gateway airtime reservation actors.
//! OCaml `lib/lns_runtime/tx_schedule.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("../../../lib/result.zig").Result;
const core = @import("../../../lib/async/async_core.zig");
const Actors = @import("../../../lib/loop_actor.zig");
const Domain = @import("../domain.zig");
const GatewayCore = @import("../../../lib/lorawan/gateway_core.zig");
const Airtime = @import("../../../lib/lorawan/region/airtime.zig");

pub const Decision = enum { reserved, busy, unavailable };
pub const Interval = Domain.TxReservation.Interval;
pub const Tag = Domain.TxReservation.Tag;
const Reservations = Domain.TxReservation;
const max_reservations = 1024;
const ActorNamePrefix = "airtime/";
const idle_us: i64 = 300_000_000;
const ask_timeout_seconds = 0.05;

pub fn airtimeUs(data_rate: GatewayCore.DataRate, payload_length: i64) i64 {
    const preamble: i64, const crc: bool = switch (data_rate) {
        .lora => .{ 8, false },
        .fsk => .{ 5, true },
    };
    return Airtime.timeOnAirUs(.{
        .data_rate = data_rate,
        .coding_rate = 5,
        .preamble = preamble,
        .header = .explicit,
        .crc = crc,
        .payload_length = payload_length,
    }) orelse 0;
}

pub fn interval(start: i64, guard: i64, data_rate: GatewayCore.DataRate, payload_length: i64, tag: Tag) Interval {
    return .{ .start = start, .stop = start +% (airtimeUs(data_rate, payload_length) +% guard), .tag = tag };
}

pub const Rebuild = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, Allocator, Domain.Eui64, Domain.TenantId) anyerror![]const Interval,
};
pub const Now = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque) i64,
};
pub const ReserveCallback = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, Decision) void,
};
pub const EarliestCallback = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, ?i64) void,
};

const ReserveReply = Actors.Ask.ReplyTo(Decision);
const EarliestReply = Actors.Ask.ReplyTo(?i64);
const IdleCheck = enum { idle_check };
const Message = union(enum) {
    reserve: struct { interval: Interval, deadline: i64, reply: ReserveReply },
    earliest: struct { not_before: i64, duration: i64, reply: EarliestReply },
    release: Tag,
    idle_check: IdleCheck,
};
const WorkerState = struct { reservations: Reservations, last_use: i64 };

const GatewayActor = struct {
    gpa: Allocator,
    gateway: Domain.Eui64,
    tenant: Domain.TenantId,
    now: Now,
    rebuild: Rebuild,
    held: [max_reservations]Interval = undefined,
    held_len: usize = 0,

    const Ctx = Actors.Actor.Actor(Message).Ctx;
    pub const State = *WorkerState;
    const Transition = Actors.Behavior.Transition(State, void);

    pub const Msg = Message;

    pub fn init(self: *GatewayActor, ctx: *Ctx, out: *State) anyerror!Actors.Actor.Completion {
        const timer = try ctx.startTimer("idle", .{ .fixed_delay = 5.0 }, 300.0, .{ .idle_check = .idle_check });
        if (timer == .err) return error.TimerInvariant;
        const restored = try self.rebuild.call(self.rebuild.context, self.gpa, self.gateway, self.tenant);
        defer self.gpa.free(restored);
        const now = self.now.call(self.now.context);
        var merged: std.ArrayList(Interval) = .empty;
        defer merged.deinit(self.gpa);
        for (self.held[0..self.held_len]) |saved| if (saved.stop > now) try merged.append(self.gpa, saved);
        for (restored) |saved| {
            if (saved.stop <= now or containsTag(merged.items, saved.tag)) continue;
            try merged.append(self.gpa, saved);
        }
        var reservations = try Reservations.ofList(self.gpa, @intCast(max_reservations), merged.items);
        if (reservations == .err) return error.RebuildInvalid;
        errdefer reservations.ok.deinit(self.gpa);
        const state = try self.gpa.create(WorkerState);
        state.* = .{ .reservations = reservations.ok, .last_use = now };
        out.* = state;
        return .done;
    }

    fn containsTag(items: []const Interval, tag: Tag) bool {
        for (items) |item| if (item.tag.eql(tag)) return true;
        return false;
    }

    pub fn handle(self: *GatewayActor, state: State, msg: Message) anyerror!Transition {
        switch (msg) {
            .idle_check => {
                const now = self.now.call(self.now.context);
                state.reservations.prune(now);
                if (now -% state.last_use >= idle_us and state.reservations.len == 0) return .{ .stop = "idle airtime actor" };
            },
            .earliest => |request| {
                const now = self.now.call(self.now.context);
                state.reservations.prune(now);
                request.reply.reply(state.reservations.earliestFit(@max(now, request.not_before), request.duration));
            },
            .release => |tag| state.reservations.release(tag),
            .reserve => |request| {
                const now = self.now.call(self.now.context);
                if (now >= request.deadline) {
                    request.reply.reply(.unavailable);
                } else {
                    state.reservations.prune(now);
                    const err = state.reservations.reserve(request.interval);
                    if (err == null) {
                        request.reply.reply(.reserved);
                        state.last_use = now;
                    } else request.reply.reply(.busy);
                }
            },
        }
        return .{ .@"continue" = state };
    }

    pub fn onStop(self: *GatewayActor, _: *Ctx, maybe_state: ?State, _: Actors.Actor.ExitReason) anyerror!void {
        if (maybe_state) |state| {
            self.held_len = @min(state.reservations.len, self.held.len);
            @memcpy(self.held[0..self.held_len], state.reservations.toList()[0..self.held_len]);
            state.reservations.deinit(self.gpa);
            self.gpa.destroy(state);
        }
    }
};

pub const Schedule = struct {
    gpa: Allocator,
    system: *Actors.ActorSystem.System,
    clock: core.Clock,
    now: Now,
    rebuild: Rebuild,
    supervisor: *Actors.Supervisor.Supervisor,
    max_gateways: usize,
    children: std.ArrayList(*Child),

    const Child = struct { gateway: Domain.Eui64, actor: *GatewayActor, handle: *Actors.Supervisor.Child(GatewayActor) };

    pub const Error = Allocator.Error || error{ InvalidArgument, Canceled, SupervisorCapacity };

    pub fn create(gpa: Allocator, system: *Actors.ActorSystem.System, clock: core.Clock, max_gateways: usize, now: Now, rebuild: Rebuild) Error!Schedule {
        if (max_gateways == 0) return error.InvalidArgument;
        const created = try system.supervisor(null, "tx-schedule", max_gateways);
        const supervisor = switch (created) {
            .ok => |value| value,
            .err => return error.SupervisorCapacity,
        };
        return .{ .gpa = gpa, .system = system, .clock = clock, .now = now, .rebuild = rebuild, .supervisor = supervisor, .max_gateways = max_gateways, .children = .empty };
    }

    /// Begin an asynchronous reservation request. The callback runs on the
    /// loop after the actor replies or the 50 ms ask times out.
    pub fn reserve(self: *Schedule, gateway: Domain.Eui64, value: Interval, callback: ReserveCallback) void {
        const child = self.find(gateway, value.tag.tenant) catch {
            callback.call(callback.context, .unavailable);
            return;
        } orelse {
            callback.call(callback.context, .unavailable);
            return;
        };
        const pending = self.gpa.create(Pending(Decision)) catch {
            callback.call(callback.context, .unavailable);
            return;
        };
        pending.* = .{ .gpa = self.gpa, .schedule = self, .reserve_callback = callback, .gateway = gateway, .tag = value.tag };
        pending.call.done = &pending.task;
        const reply = switch (pending.call.begin(Message, child.handle.ref())) {
            .ok => |value_reply| value_reply,
            .err => {
                self.gpa.destroy(pending);
                callback.call(callback.context, .unavailable);
                return;
            },
        };
        const sample = self.clock.now() / 1000;
        const msg: Message = .{ .reserve = .{ .interval = value, .deadline = @as(i64, @intCast(sample)) +% 50_000, .reply = reply } };
        const immediate = pending.call.send(Message, self.clock, self.system.queue, ask_timeout_seconds, child.handle.ref(), msg) catch {
            pending.call.abandon();
            self.gpa.destroy(pending);
            callback.call(callback.context, .unavailable);
            return;
        };
        if (immediate) |result| self.finishPending(pending, result);
    }

    fn finishPending(self: *Schedule, pending: *Pending(Decision), result: Actors.Ask.AskResult(Decision)) void {
        if (result == .err) {
            self.release(pending.gateway, pending.tag);
            pending.reserve_callback.call(pending.reserve_callback.context, .unavailable);
        } else pending.reserve_callback.call(pending.reserve_callback.context, result.ok);
        self.gpa.destroy(pending);
    }

    pub fn earliestFit(self: *Schedule, gateway: Domain.Eui64, tenant: Domain.TenantId, not_before: i64, duration: i64, callback: EarliestCallback) void {
        const child = self.find(gateway, tenant) catch {
            callback.call(callback.context, null);
            return;
        } orelse {
            callback.call(callback.context, null);
            return;
        };
        const pending = self.gpa.create(Pending(?i64)) catch {
            callback.call(callback.context, null);
            return;
        };
        pending.* = .{ .gpa = self.gpa, .schedule = self, .earliest_callback = callback };
        pending.call.done = &pending.task;
        const reply = switch (pending.call.begin(Message, child.handle.ref())) {
            .ok => |value_reply| value_reply,
            .err => {
                self.gpa.destroy(pending);
                callback.call(callback.context, null);
                return;
            },
        };
        const msg: Message = .{ .earliest = .{ .not_before = not_before, .duration = duration, .reply = reply } };
        const immediate = pending.call.send(Message, self.clock, self.system.queue, ask_timeout_seconds, child.handle.ref(), msg) catch {
            pending.call.abandon();
            self.gpa.destroy(pending);
            callback.call(callback.context, null);
            return;
        };
        if (immediate) |result| self.finishEarliest(pending, result);
    }

    fn finishEarliest(self: *Schedule, pending: *Pending(?i64), result: Actors.Ask.AskResult(?i64)) void {
        _ = self;
        pending.earliest_callback.call(pending.earliest_callback.context, if (result == .ok) result.ok else null);
        pending.gpa.destroy(pending);
    }

    pub fn release(self: *Schedule, gateway: Domain.Eui64, tag: Tag) void {
        for (self.children.items) |child| if (child.gateway.eql(gateway)) {
            _ = child.handle.ref().send(.{ .release = tag });
            return;
        };
    }

    fn find(self: *Schedule, gateway: Domain.Eui64, tenant: Domain.TenantId) (Allocator.Error || error{InvalidArgument})!?*Child {
        for (self.children.items, 0..) |child, index| {
            if (child.gateway.eql(gateway)) {
                if (child.handle.exitReason() == null) return child;
                _ = self.children.orderedRemove(index);
                self.gpa.destroy(child.actor);
                self.gpa.destroy(child);
                break;
            }
        }
        const actor = try self.gpa.create(GatewayActor);
        errdefer self.gpa.destroy(actor);
        actor.* = .{ .gpa = self.gpa, .gateway = gateway, .tenant = tenant, .now = self.now, .rebuild = self.rebuild };
        const child = try self.gpa.create(Child);
        errdefer self.gpa.destroy(child);
        var name_buf: [64]u8 = undefined;
        const name = std.fmt.bufPrint(&name_buf, "{s}{x:0>16}", .{ ActorNamePrefix, gateway.bits }) catch unreachable;
        try self.children.ensureUnusedCapacity(self.gpa, 1);
        const started = self.system.startChild(GatewayActor, actor, self.supervisor, .{ .strategy = .restart, .on_limit = .stop }, .{ .name = name, .capacity = 128, .max_pending_asks = 128, .max_timers = 1 }) catch {
            self.gpa.destroy(actor);
            self.gpa.destroy(child);
            return null;
        };
        const handle = switch (started) {
            .ok => |value| value,
            .err => {
                self.gpa.destroy(actor);
                self.gpa.destroy(child);
                return null;
            },
        };
        child.* = .{ .gateway = gateway, .actor = actor, .handle = handle };
        self.children.appendAssumeCapacity(child);
        return child;
    }

    /// Call after the owning actor system has shut down and been destroyed.
    pub fn deinit(self: *Schedule) void {
        for (self.children.items) |child| {
            self.gpa.destroy(child.actor);
            self.gpa.destroy(child);
        }
        self.children.deinit(self.gpa);
        self.* = undefined;
    }
};

fn Pending(comptime Reply: type) type {
    return struct {
        gpa: Allocator,
        schedule: *Schedule = undefined,
        call: Actors.Ask.Call(Reply) = .{},
        task: core.Task = .{ .run = onDone },
        reserve_callback: ReserveCallback = undefined,
        earliest_callback: EarliestCallback = undefined,
        gateway: Domain.Eui64 = undefined,
        tag: Tag = undefined,

        fn onDone(task: *core.Task) void {
            const self: *@This() = @fieldParentPtr("task", task);
            if (Reply == Decision) {
                self.schedule.finishPending(self, self.call.result.?);
            } else {
                self.schedule.finishEarliest(self, self.call.result.?);
            }
        }
    };
}

// PORT STATUS
// source: lib/lns_runtime/tx_schedule.ml
// status: airtime calculation, per-gateway actors, async reservation queries,
// restoration, pruning, idle shutdown and release ported.
