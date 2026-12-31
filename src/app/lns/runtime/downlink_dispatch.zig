//! What the Class A, B and C downlink dispatchers share: the airtime they
//! hold, the frame they encode and how they report that they have ended.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const ClassA = @import("class_a.zig");
const TxSchedule = @import("tx_schedule.zig");
const GatewayCore = @import("lorawan").gateway_core;
const DataRate = GatewayCore.DataRate;
const Bs = @import("lorawan").basic_station;
const Result = @import("compat").Result;
const Clock = @import("async").Clock;
const Bridge = @import("../gateway_bridge.zig").Bridge;
const Station = @import("../station_server/service.zig");

/// Called on the loop when a started Class A dispatch has ended. A dispatcher
/// whose `start` returned false never calls it, and `start` itself never does.
pub const Completion = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque) void,

    pub fn run(self: Completion) void {
        self.call(self.context);
    }
};

/// What the Class B and C dispatchers send with.
pub const Link = struct {
    gpa: Allocator,
    store: *Store.Service.Service,
    clock: Clock,
    wall_now: *const fn () f64,
    schedule: *TxSchedule.Schedule,
    bridge: ?*Bridge,
    station: ?*Station,

    pub fn nowNs(self: *const Link) i64 {
        return @intCast(self.clock.now());
    }

    pub fn nowMs(self: *const Link) i64 {
        return @divTrunc(self.nowNs(), std.time.ns_per_ms);
    }

    /// Unix milliseconds.
    pub fn wallMs(self: *const Link) i64 {
        return @intFromFloat(self.wall_now() * 1000.0);
    }

    /// Whether the gateway is connected, over either protocol.
    pub fn reaches(self: *const Link, gateway: Domain.Eui64) bool {
        if (self.station) |station| if (station.sender(gateway.bits) != null) return true;
        const bridge = self.bridge orelse return false;
        return bridge.hasGatewayPath(self.nowNs(), gateway.bits);
    }

    /// Look at the queue again in a second.
    pub fn soon(self: *const Link) Next {
        return .{ .at_ns = self.nowNs() +| std.time.ns_per_s };
    }

    /// What to do after an attempt could not be stored.
    pub fn after(self: *const Link, err: anyerror) Next {
        return switch (err) {
            // Trying again would end the same way.
            error.InvalidFrame, error.CounterExhausted => .wait,
            else => self.soon(),
        };
    }
};

/// What a device needs after a Class B or C dispatch.
pub const Next = union(enum) {
    /// Nothing until something changes: a downlink is queued or ends, or a
    /// gateway connects.
    wait,
    /// Look at its queue again at this monotonic time.
    at_ns: i64,
};

/// Called once on the loop when a Class B or C dispatch that began has ended.
pub const Report = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, Next) void,
};

/// The airtime one dispatch holds on a gateway, at most one interval.
pub const Airtime = struct {
    schedule: *TxSchedule.Schedule,
    held: ?Held = null,

    const Held = struct { gateway: Domain.Eui64, tag: TxSchedule.Tag };

    /// False when the gateway is busy then, or there is no memory for it.
    pub fn reserve(self: *Airtime, gateway: Domain.Eui64, interval: TxSchedule.Interval) bool {
        std.debug.assert(self.held == null);
        const decision = self.schedule.reserve(gateway, interval) catch return false;
        if (decision == .busy) return false;
        self.held = .{ .gateway = gateway, .tag = interval.tag };
        return true;
    }

    /// The gateway has the frame: the airtime stays reserved until it ends
    /// or the outcome of the attempt releases it.
    pub fn keep(self: *Airtime) void {
        self.held = null;
    }

    pub fn release(self: *Airtime) void {
        const held = self.held orelse return;
        self.schedule.release(held.gateway, held.tag);
        self.held = null;
    }
};

/// A Class B or C downlink as the gateway's Basic Station takes it.
pub fn stationMessage(arena: Allocator, sender: Station.Sender, dev_eui: Domain.Eui64, diid: i64, downlink: GatewayCore.Downlink) Allocator.Error!Result(Bs.Dnmsg, GatewayCore.Station.Error) {
    return GatewayCore.Station.toDnmsg(arena, .{ .fsk_bitrate = 50_000, .data_rates = sender.dataRates(), .dev_eui = dev_eui.bits, .diid = diid, .priority = 0 }, downlink);
}

/// Encodes a claimed downlink with the keys of its session. The bytes belong
/// to `arena`; the keys are wiped before returning.
pub fn frame(db: *Store.T, arena: Allocator, session: Store.Session, claim: Store.DownlinkTx.Claimed, data_rate: DataRate, fopts: []const u8, counter: i64) ![]const u8 {
    const candidate = session.candidate;
    const keys = try Store.loadSessionKeys(db, arena, candidate.tenant_id, candidate.activation_id);
    defer {
        std.crypto.secureZero(u8, @constCast(keys.network_session_key));
        std.crypto.secureZero(u8, @constCast(keys.application_session_key));
    }
    return ClassA.frame(arena, claim, data_rate, fopts, candidate.dev_addr, counter, keys.network_session_key, keys.application_session_key);
}

const testing = std.testing;
const core = @import("async");

test "airtime is given back unless the gateway has the frame" {
    var queue: core.RunQueue = .{};
    var mock = core.MockClock.init(&queue);
    var schedule = TxSchedule.Schedule.init(testing.allocator, mock.clock());
    defer schedule.deinit();
    const gateway: Domain.Eui64 = .{ .bits = 1 };
    const tenant = try Domain.TenantId.ofString("tenant");
    const interval: TxSchedule.Interval = .{ .start = 1_000, .stop = 2_000, .tag = .{ .tenant = tenant, .attempt = 1 } };
    var first: Airtime = .{ .schedule = &schedule };
    var second: Airtime = .{ .schedule = &schedule };

    try testing.expect(first.reserve(gateway, interval));
    try testing.expect(!second.reserve(gateway, .{ .start = 1_000, .stop = 2_000, .tag = .{ .tenant = tenant, .attempt = 2 } }));
    second.release(); // holds nothing, so the first one keeps its airtime
    try testing.expect(!second.reserve(gateway, .{ .start = 1_000, .stop = 2_000, .tag = .{ .tenant = tenant, .attempt = 2 } }));

    first.release();
    try testing.expect(first.reserve(gateway, interval));
    first.keep();
    first.release();
    try testing.expect(!second.reserve(gateway, .{ .start = 1_000, .stop = 2_000, .tag = .{ .tenant = tenant, .attempt = 2 } }));
}
