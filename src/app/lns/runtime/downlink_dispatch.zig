//! What the Class A, B and C downlink dispatchers share: the airtime they
//! hold, the frame they encode and how they report that they have ended.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const ClassA = @import("class_a.zig");
const TxSchedule = @import("tx_schedule.zig");
const DataRate = @import("lorawan").gateway_core.DataRate;

/// Called on the loop when a started dispatch has ended. A dispatcher whose
/// `start` returned false never calls it, and `start` itself never does.
pub const Completion = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque) void,

    pub fn run(self: Completion) void {
        self.call(self.context);
    }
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
