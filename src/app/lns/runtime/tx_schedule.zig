//! The airtime reserved on each gateway, so that two downlinks never overlap.
//! OCaml `lib/lns_runtime/tx_schedule.ml`.
//!
//! Only the loop thread uses it and no call waits, so every call is atomic
//! and answers at once. It is a cache of the downlink attempts in SQLite:
//! after a restart, `restore` puts back what they still hold.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("async");
const Domain = @import("../domain.zig");
const GatewayCore = @import("lorawan").gateway_core;
const Airtime = @import("lorawan").region.Airtime;

pub const Decision = enum { reserved, busy };
pub const Interval = Domain.TxReservation.Interval;
pub const Tag = Domain.TxReservation.Tag;
const Reservations = Domain.TxReservation;
const max_reservations = 1024;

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

pub const Schedule = struct {
    gpa: Allocator,
    clock: core.Clock,
    gateways: std.AutoArrayHashMapUnmanaged(Domain.Eui64, Reservations) = .empty,

    pub fn init(gpa: Allocator, clock: core.Clock) Schedule {
        return .{ .gpa = gpa, .clock = clock };
    }

    pub fn deinit(self: *Schedule) void {
        for (self.gateways.values()) |*reservations| reservations.deinit(self.gpa);
        self.gateways.deinit(self.gpa);
        self.* = undefined;
    }

    /// Holds `value` on the gateway until it ends or is released. `busy`
    /// when it overlaps another reservation or cannot be held.
    pub fn reserve(self: *Schedule, gateway: Domain.Eui64, value: Interval) Allocator.Error!Decision {
        const now = self.nowUs();
        const reservations = try self.reservationsOf(gateway, now);
        reservations.prune(now);
        return if (reservations.reserve(value) == null) .reserved else .busy;
    }

    pub fn release(self: *Schedule, gateway: Domain.Eui64, tag: Tag) void {
        if (self.gateways.getPtr(gateway)) |reservations| reservations.release(tag);
    }

    /// The first time at or after `not_before` when the gateway is free for
    /// `duration`, in microseconds.
    pub fn earliestFit(self: *Schedule, gateway: Domain.Eui64, not_before: i64, duration: i64) ?i64 {
        const reservations = self.gateways.getPtr(gateway) orelse return not_before;
        return reservations.earliestFit(not_before, duration);
    }

    /// Puts back a reservation of an attempt stored before a restart. One
    /// that conflicts with those already there is left out with a warning:
    /// it must not keep the server from starting.
    pub fn restore(self: *Schedule, gateway: Domain.Eui64, value: Interval) Allocator.Error!void {
        const now = self.nowUs();
        if (value.stop <= now) return;
        const reservations = try self.reservationsOf(gateway, now);
        if (reservations.reserve(value)) |conflict|
            std.log.warn("airtime of downlink {d} on gateway {x:0>16} not restored: {s}", .{ value.tag.attempt, gateway.bits, @tagName(conflict) });
    }

    fn nowUs(self: *const Schedule) i64 {
        return @intCast(self.clock.now() / std.time.ns_per_us);
    }

    fn reservationsOf(self: *Schedule, gateway: Domain.Eui64, now: i64) Allocator.Error!*Reservations {
        if (self.gateways.getPtr(gateway)) |reservations| return reservations;
        self.dropIdle(now);
        try self.gateways.ensureUnusedCapacity(self.gpa, 1);
        const reservations = Reservations.empty(self.gpa, max_reservations) catch |err| switch (err) {
            error.InvalidArgument => unreachable, // The capacity is positive.
            error.OutOfMemory => |e| return e,
        };
        const entry = self.gateways.getOrPutAssumeCapacity(gateway);
        entry.value_ptr.* = reservations;
        return entry.value_ptr;
    }

    /// Forgets the gateways that hold nothing any more. Runs only when a
    /// gateway is added, which is the only time the map grows.
    fn dropIdle(self: *Schedule, now: i64) void {
        var index = self.gateways.count();
        while (index > 0) {
            index -= 1;
            const reservations = &self.gateways.values()[index];
            reservations.prune(now);
            if (reservations.len > 0) continue;
            reservations.deinit(self.gpa);
            self.gateways.swapRemoveAt(index);
        }
    }
};

const testing = std.testing;

const TestSchedule = struct {
    queue: core.RunQueue = .{},
    mock: core.MockClock = undefined,
    schedule: Schedule = undefined,
    tenant: Domain.TenantId = undefined,

    /// `self` must not move afterwards.
    fn init(self: *TestSchedule) !void {
        self.* = .{};
        self.mock = .init(&self.queue);
        self.schedule = .init(testing.allocator, self.mock.clock());
        self.tenant = try Domain.TenantId.ofString("alpha");
    }

    fn at(self: *const TestSchedule, start: i64, stop: i64, attempt: i64) Interval {
        return .{ .start = start, .stop = stop, .tag = .{ .tenant = self.tenant, .attempt = attempt } };
    }
};

test "a gateway's airtime is held until it is released or ends" {
    var t: TestSchedule = undefined;
    try t.init();
    defer t.schedule.deinit();
    const one: Domain.Eui64 = .{ .bits = 1 };
    const two: Domain.Eui64 = .{ .bits = 2 };

    try testing.expectEqual(Decision.reserved, try t.schedule.reserve(one, t.at(1_000, 2_000, 1)));
    try testing.expectEqual(Decision.busy, try t.schedule.reserve(one, t.at(1_999, 3_000, 2)));
    try testing.expectEqual(Decision.reserved, try t.schedule.reserve(one, t.at(2_000, 3_000, 3)));
    try testing.expectEqual(Decision.reserved, try t.schedule.reserve(two, t.at(1_000, 2_000, 4)));

    t.schedule.release(two, .{ .tenant = t.tenant, .attempt = 1 });
    try testing.expectEqual(Decision.busy, try t.schedule.reserve(one, t.at(1_000, 2_000, 5)));
    t.schedule.release(one, .{ .tenant = t.tenant, .attempt = 1 });
    try testing.expectEqual(Decision.reserved, try t.schedule.reserve(one, t.at(1_000, 2_000, 5)));

    // The same downlink can reserve again once its interval has ended.
    t.mock.set(2_000 * std.time.ns_per_us);
    try testing.expectEqual(Decision.reserved, try t.schedule.reserve(one, t.at(4_000, 5_000, 5)));
}

test "the first free time of a gateway comes after what it holds" {
    var t: TestSchedule = undefined;
    try t.init();
    defer t.schedule.deinit();
    const gateway: Domain.Eui64 = .{ .bits = 1 };
    try testing.expectEqual(1_000, t.schedule.earliestFit(gateway, 1_000, 500));

    _ = try t.schedule.reserve(gateway, t.at(1_200, 2_000, 1));
    _ = try t.schedule.reserve(gateway, t.at(2_300, 3_000, 2));
    try testing.expectEqual(1_000, t.schedule.earliestFit(gateway, 1_000, 200));
    try testing.expectEqual(2_000, t.schedule.earliestFit(gateway, 1_000, 300));
    try testing.expectEqual(3_000, t.schedule.earliestFit(gateway, 1_000, 500));
}

test "any number of gateways hold airtime, and idle ones are forgotten" {
    var t: TestSchedule = undefined;
    try t.init();
    defer t.schedule.deinit();
    for (0..1_000) |bits|
        try testing.expectEqual(Decision.reserved, try t.schedule.reserve(.{ .bits = bits }, t.at(1_000, 2_000, 1)));
    for (0..1_000) |bits|
        try testing.expectEqual(Decision.busy, try t.schedule.reserve(.{ .bits = bits }, t.at(1_000, 2_000, 2)));
    try testing.expectEqual(Decision.reserved, try t.schedule.reserve(.{ .bits = 7 }, t.at(2_000, 3_000, 3)));

    t.mock.set(2_000 * std.time.ns_per_us);
    try testing.expectEqual(Decision.reserved, try t.schedule.reserve(.{ .bits = 5_000 }, t.at(3_000, 4_000, 1)));
    try testing.expectEqual(@as(usize, 2), t.schedule.gateways.count());
    try testing.expectEqual(Decision.busy, try t.schedule.reserve(.{ .bits = 7 }, t.at(2_500, 3_500, 4)));
}

test "restored airtime is held; ended and conflicting reservations are left out" {
    var t: TestSchedule = undefined;
    try t.init();
    defer t.schedule.deinit();
    t.mock.set(1_000 * std.time.ns_per_us);
    const gateway: Domain.Eui64 = .{ .bits = 1 };

    try t.schedule.restore(gateway, t.at(0, 1_000, 1));
    try testing.expectEqual(@as(usize, 0), t.schedule.gateways.count());
    try t.schedule.restore(gateway, t.at(500, 2_000, 2));
    try t.schedule.restore(gateway, t.at(1_500, 2_500, 3));

    try testing.expectEqual(Decision.busy, try t.schedule.reserve(gateway, t.at(1_900, 2_100, 4)));
    try testing.expectEqual(Decision.reserved, try t.schedule.reserve(gateway, t.at(2_000, 2_500, 4)));
    t.schedule.release(gateway, .{ .tenant = t.tenant, .attempt = 2 });
    try testing.expectEqual(Decision.reserved, try t.schedule.reserve(gateway, t.at(1_500, 2_000, 5)));
}

test "running out of memory reserves nothing and leaks nothing" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var queue: core.RunQueue = .{};
            var mock: core.MockClock = .init(&queue);
            var schedule: Schedule = .init(gpa, mock.clock());
            defer schedule.deinit();
            const tenant = try Domain.TenantId.ofString("alpha");
            _ = try schedule.reserve(.{ .bits = 1 }, .{ .start = 1, .stop = 2, .tag = .{ .tenant = tenant, .attempt = 1 } });
        }
    }.run, .{});
}
