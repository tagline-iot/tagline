//! Station outcome completion against the real per-gateway schedule actor.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const core = @import("../../../lib/async/async_core.zig");
const Actors = @import("../../../lib/loop_actor.zig");
const Harness = @import("../../../lib/loop_actor/test/harness.zig");
const Domain = @import("../domain.zig");
const TxSchedule = @import("tx_schedule.zig");
const StationTxOutcome = @import("station_tx_outcome.zig");

const gpa = testing.allocator;

fn now(context: *anyopaque) i64 {
    const loop: *Harness.Loop = @ptrCast(@alignCast(context));
    return @intCast(loop.mock.now_ns / std.time.ns_per_us);
}

fn rebuild(_: *anyopaque, _: Allocator, _: Domain.Eui64, _: Domain.TenantId) anyerror![]const TxSchedule.Interval {
    return &.{};
}

const Reservation = struct {
    schedule: *TxSchedule.Schedule,

    fn release(context: *anyopaque, gateway: Domain.Eui64, tenant: Domain.TenantId, downlink_id: i64) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.schedule.release(gateway, .{ .tenant = tenant, .attempt = downlink_id });
    }
};

const ReserveProbe = struct {
    called: bool = false,
    decision: ?TxSchedule.Decision = null,

    fn complete(context: *anyopaque, decision: TxSchedule.Decision) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.called = true;
        self.decision = decision;
    }
};

fn reserve(loop: *Harness.Loop, schedule: *TxSchedule.Schedule, gateway: Domain.Eui64, interval: TxSchedule.Interval) !TxSchedule.Decision {
    var probe: ReserveProbe = .{};
    schedule.reserve(gateway, interval, .{ .context = &probe, .call = ReserveProbe.complete });
    loop.settle();
    if (!probe.called) return error.ReservationCallbackMissing;
    return probe.decision orelse error.ReservationDecisionMissing;
}

const Shutdown = struct {
    waiter: core.Promise(Actors.ActorSystem.Report).Waiter = .{ .task = .{ .run = done } },
    report: ?Actors.ActorSystem.Report = null,

    fn begin(self: *@This(), system: *Actors.ActorSystem.System) !void {
        self.report = try system.shutdown(null, &self.waiter);
    }

    fn done(task: *core.Task) void {
        const waiter: *core.Promise(Actors.ActorSystem.Report).Waiter = @fieldParentPtr("task", task);
        const self: *@This() = @fieldParentPtr("waiter", waiter);
        self.report = waiter.value;
    }
};

test "Station outcomes release or retain real TxSchedule reservations" {
    var loop: Harness.Loop = undefined;
    loop.init();
    var system = try Actors.ActorSystem.System.create(gpa, &loop.queue, &loop.scope, loop.clock(), .{ .name = "station-outcome-test", .max_children = 4 });
    var schedule_storage: ?TxSchedule.Schedule = null;
    defer {
        var shutdown: Shutdown = .{};
        shutdown.begin(system) catch @panic("actor system shutdown failed");
        loop.settle();
        if (shutdown.report == null) @panic("actor system shutdown did not complete");
        system.destroy();
        if (schedule_storage) |*schedule| schedule.deinit();
    }
    schedule_storage = try TxSchedule.Schedule.create(gpa, system, loop.clock(), 4, .{ .context = &loop, .call = now }, .{ .context = &loop, .call = rebuild });
    const schedule = &schedule_storage.?;
    const gateway: Domain.Eui64 = .{ .bits = 1 };
    const tenant = try Domain.TenantId.ofString("alpha");
    var reservation: Reservation = .{ .schedule = schedule };

    const confirmed_interval: TxSchedule.Interval = .{ .start = 1_000_000, .stop = 1_001_000, .tag = .{ .tenant = tenant, .attempt = 73 } };
    try testing.expectEqual(TxSchedule.Decision.reserved, try reserve(&loop, schedule, gateway, confirmed_interval));
    StationTxOutcome.complete(.accepted, .{ .tenant = tenant, .downlink_id = 73 }, gateway, .{ .context = &reservation, .call = Reservation.release });
    loop.settle();
    try testing.expectEqual(TxSchedule.Decision.busy, try reserve(&loop, schedule, gateway, .{ .start = confirmed_interval.start, .stop = confirmed_interval.stop, .tag = .{ .tenant = tenant, .attempt = 74 } }));

    const failed_interval: TxSchedule.Interval = .{ .start = 2_000_000, .stop = 2_001_000, .tag = .{ .tenant = tenant, .attempt = 75 } };
    try testing.expectEqual(TxSchedule.Decision.reserved, try reserve(&loop, schedule, gateway, failed_interval));
    StationTxOutcome.complete(.{ .rejected = .{ .unknown = "STATION_FAILED" } }, .{ .tenant = tenant, .downlink_id = 75 }, gateway, .{ .context = &reservation, .call = Reservation.release });
    loop.settle();
    try testing.expectEqual(TxSchedule.Decision.reserved, try reserve(&loop, schedule, gateway, .{ .start = failed_interval.start, .stop = failed_interval.stop, .tag = .{ .tenant = tenant, .attempt = 76 } }));
}
