//! Cron source for workers (ADR-0008): one message per scheduled time, in
//! UTC. A tick needs no acknowledgement; once its batch is stored, the
//! relay delivers it with retries like any worker batch.
//!
//! Times missed while the worker is stopped, paused or throttled are not
//! replayed: after a gap the next tick is the latest missed time, once,
//! then the schedule continues.

const std = @import("std");
const functions = @import("functions");
const time_mod = @import("../../lib/time.zig");
const source_mod = @import("source.zig");

const Cron = functions.worker.Cron;

pub const Clock = *const fn () i64;

pub const CronSource = struct {
    allocator: std.mem.Allocator,
    cron: Cron,
    clock: Clock,
    /// The next time to fire; null until `connect`.
    due_ms: ?i64 = null,

    /// `cron` is borrowed from the runner's spec, which outlives the source.
    pub fn create(allocator: std.mem.Allocator, cron: Cron, clock: ?Clock) !*CronSource {
        const self = try allocator.create(CronSource);
        self.* = .{ .allocator = allocator, .cron = cron, .clock = clock orelse time_mod.milliTimestamp };
        return self;
    }

    pub fn source(self: *CronSource) source_mod.Source {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable = source_mod.Source.VTable{ .connect = connect, .next = next, .ack = ack, .keepalive = keepalive, .destroy = destroy };

    fn from(ptr: *anyopaque) *CronSource {
        return @ptrCast(@alignCast(ptr));
    }

    fn connect(ptr: *anyopaque) anyerror!void {
        const self = from(ptr);
        self.due_ms = self.cron.parsed.next(self.clock()) orelse return error.ScheduleNeverFires;
    }

    fn next(ptr: *anyopaque, timeout_ms: u32) anyerror!?source_mod.Message {
        const self = from(ptr);
        const due = self.due_ms.?;
        const now = self.clock();
        if (now < due) {
            sleepMs(@intCast(@min(due - now, timeout_ms)));
            if (self.clock() < due) return null;
        }
        // Skip times already past, firing once for the latest of them.
        var fire = due;
        const later = self.clock();
        while (self.cron.parsed.next(fire)) |following| {
            if (following > later) {
                self.due_ms = following;
                break;
            }
            fire = following;
        } else return error.ScheduleNeverFires;
        return .{ .topic = self.cron.schedule, .payload = "", .scheduled_at_ms = fire };
    }

    fn ack(_: *anyopaque, _: u64) anyerror!void {}

    fn keepalive(_: *anyopaque) anyerror!void {}

    fn destroy(ptr: *anyopaque) void {
        const self = from(ptr);
        self.allocator.destroy(self);
    }
};

fn sleepMs(ms: u32) void {
    if (ms == 0) return;
    var request: std.c.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast(@as(u64, ms % 1000) * std.time.ns_per_ms) };
    _ = std.c.nanosleep(&request, null);
}

var test_now: i64 = 0;

fn testClock() i64 {
    return test_now;
}

test "ticks fire at scheduled times and skip missed ones" {
    var spec = try functions.worker.parse(std.testing.allocator, "{\"function\":\"f\",\"source\":{\"type\":\"cron\",\"schedule\":\"*/5 * * * *\"}}");
    defer spec.deinit();
    const minute = std.time.ms_per_min;
    test_now = 1_000 * minute + 1_000;
    const cron = try CronSource.create(std.testing.allocator, spec.source.cron, testClock);
    const source = cron.source();
    defer source.destroy();
    try source.connect();
    try std.testing.expectEqual(@as(?i64, 1_005 * minute), cron.due_ms);

    // Not due: waits at most the timeout, then reports nothing.
    try std.testing.expectEqual(@as(?source_mod.Message, null), try source.next(1));

    test_now = 1_005 * minute;
    const tick = (try source.next(1)).?;
    try std.testing.expectEqual(@as(?i64, 1_005 * minute), tick.scheduled_at_ms);
    try std.testing.expectEqualStrings("*/5 * * * *", tick.topic);
    try std.testing.expectEqual(@as(?u64, null), tick.ack_token);

    // Twelve minutes late: one tick for the latest missed time (1015).
    test_now = 1_017 * minute;
    try std.testing.expectEqual(@as(?i64, 1_015 * minute), (try source.next(1)).?.scheduled_at_ms);
    try std.testing.expectEqual(@as(?i64, 1_020 * minute), cron.due_ms);
    try std.testing.expectEqual(@as(?source_mod.Message, null), try source.next(1));
}
