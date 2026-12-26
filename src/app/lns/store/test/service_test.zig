//! Port of `test/lns_store/service_test.ml`: write priority and ordering,
//! admission limits, query-only readers on distinct threads, draining on
//! shutdown and startup failure.
//!
//! The OCaml test blocks jobs on Eio promises and observes the caller's
//! fibers; here jobs block on atomics, completions arrive on a private uv
//! loop, and "the caller kept running" is the loop thread making progress
//! while a job waits. OCaml's cancelled wait and callback exception both
//! end with the service dropping its caller; here that is `destroy` with
//! an accepted job still running, which must drain it.

const std = @import("std");
const testing = std.testing;
const uv = @import("../../../../lib/uv.zig");
const Db = @import("../../../../lib/db/lns_storage.zig").Db;
const Result = @import("../../../../lib/result.zig").Result;
const service_mod = @import("../service.zig");
const Service = service_mod.Service;
const support = @import("support.zig");

fn sleepMs(ms: u64) void {
    var remaining: std.c.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    while (std.c.nanosleep(&remaining, &remaining) != 0) {}
}

fn threadId() usize {
    return @intCast(std.Thread.getCurrentId());
}

/// Wait up to five seconds for `flag`.
fn await(flag: *const std.atomic.Value(bool)) !void {
    for (0..5000) |_| {
        if (flag.load(.acquire)) return;
        sleepMs(1);
    }
    return error.Timeout;
}

const Loop = struct {
    storage: uv.Loop.Storage = undefined,
    loop: uv.Loop = undefined,

    fn init(self: *Loop) !void {
        self.loop = try uv.Loop.init(&self.storage);
    }

    fn handle(self: *Loop) uv.Loop {
        return self.loop;
    }

    fn turn(self: *Loop) void {
        self.handle().run(.nowait) catch {};
    }

    /// Run until `flag` is set, delivering completions.
    fn until(self: *Loop, flag: *const std.atomic.Value(bool)) !void {
        for (0..5000) |_| {
            self.turn();
            if (flag.load(.acquire)) return;
            sleepMs(1);
        }
        return error.Timeout;
    }

    fn deinit(self: *Loop) void {
        self.handle().run(.default) catch {};
        self.loop.close() catch {};
    }
};

const Probe = struct {
    started: std.atomic.Value(bool) = .init(false),
    gate: std.atomic.Value(bool) = .init(false),
    finished: std.atomic.Value(bool) = .init(false),
    completed: std.atomic.Value(bool) = .init(false),
    thread: std.atomic.Value(usize) = .init(0),
    ticks: ?*std.atomic.Value(i64) = null,
    label: []const u8 = "",
    value: i64 = 0,
    order: [64]u8 = undefined,
    order_len: usize = 0,
    outcome: ?Outcome = null,
};

const Op = service_mod.Op(*Probe, i64, []const u8);
const Outcome = Op.Outcome;

fn done(probe: *Probe, outcome: Outcome) void {
    probe.outcome = outcome;
    probe.completed.store(true, .release);
}

fn expectOk(probe: *const Probe) !i64 {
    const outcome = probe.outcome orelse return error.NotCompleted;
    const result = outcome catch |e| {
        std.debug.print("unexpected job failure: {s}\n", .{@errorName(e)});
        return error.UnexpectedJobFailure;
    };
    return switch (result) {
        .ok => |v| v,
        .err => |e| {
            std.debug.print("unexpected service error: {s}\n", .{@tagName(e)});
            return error.UnexpectedServiceError;
        },
    };
}

fn gated(probe: *Probe) void {
    probe.thread.store(threadId(), .release);
    probe.started.store(true, .release);
    while (!probe.gate.load(.acquire)) sleepMs(1);
}

fn slowWrite(probe: *Probe, db: *Db) anyerror!Result(i64, []const u8) {
    try db.exec("CREATE TABLE work (kind TEXT)");
    gated(probe);
    return .{ .ok = probe.ticks.?.load(.acquire) };
}

fn insertLabel(probe: *Probe, db: *Db) anyerror!Result(i64, []const u8) {
    try db.run("INSERT INTO work VALUES (?)", &.{Db.text(probe.label)});
    return .{ .ok = 0 };
}

fn unreachableJob(_: *Probe, _: *Db) anyerror!Result(i64, []const u8) {
    @panic("rejected job ran");
}

fn readOrder(probe: *Probe, db: *Db) anyerror!Result(i64, []const u8) {
    var rows = try db.query("SELECT kind FROM work ORDER BY rowid", &.{});
    defer rows.deinit();
    var w: std.Io.Writer = .fixed(&probe.order);
    var first = true;
    while (try rows.next()) {
        if (!first) try w.writeAll(", ");
        first = false;
        try w.writeAll(rows.columnText(0));
    }
    probe.order_len = w.end;
    return .{ .ok = 0 };
}

fn start(loop: *Loop, path: []const u8) !*Service {
    return Service.start(testing.allocator, loop.handle(), .{
        .path = path,
        .deadline_capacity = 1,
        .normal_capacity = 1,
        .read_capacity = 1,
        .reader_count = 2,
    });
}

fn op(probe: *Probe, operation: *const fn (*Probe, *Db) anyerror!Result(i64, []const u8)) Op {
    return .{ .context = probe, .operation = operation, .done = done };
}

test "lns_store service: write priority, admission and drain" {
    var tmp: support.TempPath = .{};
    try tmp.init("service");
    defer tmp.deinit();
    var loop: Loop = .{};
    try loop.init();
    defer loop.deinit();
    {
        const service = try start(&loop, tmp.path);
        defer service.destroy();
        var ticks: std.atomic.Value(i64) = .init(0);
        var slow_probe: Probe = .{ .ticks = &ticks };
        var slow = op(&slow_probe, slowWrite);
        errdefer slow_probe.gate.store(true, .release);
        try testing.expectEqual(@as(?service_mod.Error([]const u8), null), slow.write(service, .normal));
        try await(&slow_probe.started);
        try testing.expect(slow_probe.thread.load(.acquire) != threadId());

        var maintenance_probe: Probe = .{ .label = "maintenance" };
        var normal_probe: Probe = .{ .label = "normal" };
        var deadline_probe: Probe = .{ .label = "deadline" };
        var maintenance = op(&maintenance_probe, insertLabel);
        var normal = op(&normal_probe, insertLabel);
        var deadline = op(&deadline_probe, insertLabel);
        try testing.expect(maintenance.writeMaintenance(service) == null);
        try testing.expect(normal.write(service, .normal) == null);
        try testing.expect(deadline.write(service, .deadline) == null);

        var rejected_probe: Probe = .{};
        var rejected = op(&rejected_probe, unreachableJob);
        try testing.expect(rejected.write(service, .normal).? == .overloaded);
        try testing.expect(rejected.write(service, .deadline).? == .overloaded);

        // The loop thread keeps running while the writer waits.
        for (0..10) |_| {
            loop.turn();
            _ = ticks.fetchAdd(1, .acq_rel);
        }
        try testing.expect(!slow_probe.completed.load(.acquire));

        service.stop();
        try testing.expect(!slow_probe.completed.load(.acquire));
        try testing.expect(rejected.write(service, .normal).? == .unavailable);

        slow_probe.gate.store(true, .release);
        service.shutdown();
        try testing.expectEqual(@as(i64, 10), try expectOk(&slow_probe));
        _ = try expectOk(&normal_probe);
        _ = try expectOk(&deadline_probe);
        _ = try expectOk(&maintenance_probe);
        try testing.expect(!rejected_probe.completed.load(.acquire));
    }
    {
        const service = try start(&loop, tmp.path);
        defer service.destroy();
        var probe: Probe = .{};
        var read = op(&probe, readOrder);
        try testing.expect(read.read(service) == null);
        try loop.until(&probe.completed);
        _ = try expectOk(&probe);
        try testing.expectEqualStrings("deadline, normal, maintenance", probe.order[0..probe.order_len]);
    }
}

fn forbidden(_: *Probe, db: *Db) anyerror!Result(i64, []const u8) {
    db.exec("CREATE TABLE forbidden (id INTEGER)") catch return .{ .err = "storage" };
    return .{ .ok = 0 };
}

fn gatedRead(probe: *Probe, _: *Db) anyerror!Result(i64, []const u8) {
    gated(probe);
    return .{ .ok = 0 };
}

fn answer(_: *Probe, _: *Db) anyerror!Result(i64, []const u8) {
    return .{ .ok = 42 };
}

test "lns_store service: query-only readers on distinct threads" {
    var tmp: support.TempPath = .{};
    try tmp.init("service");
    defer tmp.deinit();
    var loop: Loop = .{};
    try loop.init();
    defer loop.deinit();
    const service = try start(&loop, tmp.path);
    defer service.destroy();

    var forbidden_probe: Probe = .{};
    var write_attempt = op(&forbidden_probe, forbidden);
    try testing.expect(write_attempt.read(service) == null);
    try loop.until(&forbidden_probe.completed);
    const result = try (forbidden_probe.outcome.?);
    try testing.expect(result == .err and result.err == .job_error);

    var one_probe: Probe = .{};
    var two_probe: Probe = .{};
    errdefer {
        one_probe.gate.store(true, .release);
        two_probe.gate.store(true, .release);
    }
    var one = op(&one_probe, gatedRead);
    var two = op(&two_probe, gatedRead);
    try testing.expect(one.read(service) == null);
    try await(&one_probe.started);
    try testing.expect(two.read(service) == null);
    try await(&two_probe.started);
    const first = one_probe.thread.load(.acquire);
    const second = two_probe.thread.load(.acquire);
    try testing.expect(first != second and first != threadId() and second != threadId());

    var pending_probe: Probe = .{};
    var pending = op(&pending_probe, answer);
    try testing.expect(pending.read(service) == null);
    var rejected_probe: Probe = .{};
    var rejected = op(&rejected_probe, unreachableJob);
    try testing.expect(rejected.read(service).? == .overloaded);

    service.stop();
    try testing.expect(!pending_probe.completed.load(.acquire));
    one_probe.gate.store(true, .release);
    two_probe.gate.store(true, .release);
    service.shutdown();
    _ = try expectOk(&one_probe);
    _ = try expectOk(&two_probe);
    try testing.expectEqual(@as(i64, 42), try expectOk(&pending_probe));
}

fn failingJob(_: *Probe, _: *Db) anyerror!Result(i64, []const u8) {
    return error.JobFailed;
}

fn gatedDrain(probe: *Probe, db: *Db) anyerror!Result(i64, []const u8) {
    gated(probe);
    try db.exec("CREATE TABLE drained (id INTEGER)");
    probe.finished.store(true, .release);
    return .{ .ok = 0 };
}

test "lns_store service: job errors reach the caller and destroy drains accepted work" {
    var tmp: support.TempPath = .{};
    try tmp.init("service");
    defer tmp.deinit();
    var loop: Loop = .{};
    try loop.init();
    defer loop.deinit();
    var drain_probe: Probe = .{};
    {
        const service = try start(&loop, tmp.path);
        defer service.destroy();
        var failing_probe: Probe = .{};
        var failing = op(&failing_probe, failingJob);
        try testing.expect(failing.write(service, .normal) == null);
        try loop.until(&failing_probe.completed);
        try testing.expectError(error.JobFailed, failing_probe.outcome.?);

        var drain = op(&drain_probe, gatedDrain);
        try testing.expect(drain.write(service, .normal) == null);
        try await(&drain_probe.started);
        // The caller abandons the wait (OCaml: cancellation or a callback
        // exception). Release the gate from another thread while
        // `destroy` drains.
        try testing.expect(!drain_probe.finished.load(.acquire));
        const releaser = try std.Thread.spawn(.{}, struct {
            fn run(p: *Probe) void {
                sleepMs(20);
                p.gate.store(true, .release);
            }
        }.run, .{&drain_probe});
        defer releaser.join();
    }
    try testing.expect(drain_probe.finished.load(.acquire));
    try testing.expect(drain_probe.completed.load(.acquire));
}

test "lns_store service: an invalid database path fails startup" {
    var tmp: support.TempPath = .{};
    try tmp.init("service");
    defer tmp.deinit();
    var loop: Loop = .{};
    try loop.init();
    defer loop.deinit();
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/missing/lns.sqlite", .{tmp.path});
    try testing.expectError(error.Unavailable, Service.start(testing.allocator, loop.handle(), .{
        .path = path,
        .deadline_capacity = 1,
        .normal_capacity = 1,
        .read_capacity = 1,
        .reader_count = 1,
    }));
    try testing.expectError(error.InvalidArgument, Service.start(testing.allocator, loop.handle(), .{
        .path = tmp.path,
        .deadline_capacity = 1,
        .normal_capacity = 1,
        .read_capacity = 1,
        .reader_count = 0,
    }));
}

// PORT STATUS
// source: test/lns_store/service_test.ml
// todos: 0    confidence: medium
// note: Eio promises → atomics + a private uv loop; cancelled_wait_test and
//       exception_test merge into the destroy-drains test (Zig has no
//       cancellation of a plain wait); the job exception → a Zig error
//       delivered to the completion
