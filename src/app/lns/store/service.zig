//! Run blocking SQLite operations off the loop thread (OCaml
//! `lib/lns_store/service.ml`). One writer thread owns the writer
//! connection; `reader_count` threads each own a query-only connection.
//! Call the service from the loop thread that started it. Jobs run on a
//! worker thread and must use their connection only during the call and
//! finish any transaction before returning; their completion runs on the
//! loop thread through a `uv_async_t`.
//!
//! Port shape (PORTING.md §9, storage domain): `Domain_manager.run` and the
//! executor pool → `std.Thread`s; the Eio streams → intrusive FIFOs under
//! one `std.Io.Mutex` (the repo's worker pattern, `outbox/relay.zig`); the
//! awaited promise → the job's `complete` callback. `with_service` →
//! `start` … `shutdown` + `destroy`. A job's Zig error is delivered to its
//! completion (OCaml re-raised the job's exception in the waiting caller).

const std = @import("std");
const Allocator = std.mem.Allocator;
const uv = @import("uv");
const Db = @import("../../../lib/db/lns_storage.zig").Db;
const Result = @import("compat").Result;
const schema = @import("schema.zig");

pub const Priority = enum { deadline, normal };

/// OCaml `'e error`.
pub fn Error(comptime E: type) type {
    return union(enum) { overloaded, unavailable, job_error: E };
}

/// An admission failure: the job is not queued and never completes.
pub const Rejected = error{ Overloaded, Unavailable };

/// An intrusive job. `run` executes on a worker thread with its
/// connection; `complete` then runs on the loop thread. The job must stay
/// alive until `complete`; cancelling a wait does not undo an accepted job.
pub const Job = struct {
    run: *const fn (*Job, *Db) void,
    complete: *const fn (*Job) void,
    next: ?*Job = null,
};

const Queue = struct {
    head: ?*Job = null,
    tail: ?*Job = null,
    len: usize = 0,
    capacity: usize,

    fn push(q: *Queue, job: *Job) void {
        job.next = null;
        if (q.tail) |t| t.next = job else q.head = job;
        q.tail = job;
        q.len += 1;
    }

    fn pop(q: *Queue) ?*Job {
        const job = q.head orelse return null;
        q.head = job.next;
        if (q.head == null) q.tail = null;
        q.len -= 1;
        job.next = null;
        return job;
    }
};

pub const Config = struct {
    path: []const u8,
    deadline_capacity: usize,
    normal_capacity: usize,
    read_capacity: usize,
    reader_count: usize,
};

pub const Service = struct {
    gpa: Allocator,
    io_backend: std.Io.Threaded,
    path: []const u8,
    mutex: std.Io.Mutex = .init,
    writer_wake: std.Io.Condition = .init,
    reader_wake: std.Io.Condition = .init,
    ready_cond: std.Io.Condition = .init,
    deadline: Queue,
    normal: Queue,
    maintenance: Queue,
    reads: Queue,
    completed: Queue = .{ .capacity = std.math.maxInt(usize) },
    stopping: bool = false,
    shut_down: bool = false,
    writer_ready: ?bool = null,
    readers_ready: usize = 0,
    readers_failed: usize = 0,
    writer: ?std.Thread = null,
    readers: []?std.Thread,
    async_handle: uv.Async,

    fn io(self: *Service) std.Io {
        return self.io_backend.io();
    }

    fn lock(self: *Service) void {
        self.mutex.lockUncancelable(self.io());
    }

    fn unlock(self: *Service) void {
        self.mutex.unlock(self.io());
    }

    /// Open the writer, apply migrations and start `reader_count`
    /// query-only connections. Blocks the caller until every connection is
    /// open (OCaml awaited the same promises before calling `use`).
    /// Database initialization failure is `error.Unavailable`; a zero
    /// capacity or reader count is `error.InvalidArgument`. Use a private
    /// state directory for `path`.
    pub fn start(gpa: Allocator, loop: uv.Loop, config: Config) !*Service {
        if (config.deadline_capacity == 0 or config.normal_capacity == 0 or
            config.read_capacity == 0 or config.reader_count == 0) return error.InvalidArgument;
        const self = try create(gpa, loop, config);
        if (self.startWorkers()) return self;
        self.destroy();
        return error.Unavailable;
    }

    fn create(gpa: Allocator, loop: uv.Loop, config: Config) !*Service {
        const self = try gpa.create(Service);
        errdefer gpa.destroy(self);
        const readers = try gpa.alloc(?std.Thread, config.reader_count);
        errdefer gpa.free(readers);
        @memset(readers, null);
        const path = try gpa.dupe(u8, config.path);
        errdefer gpa.free(path);
        self.* = .{
            .gpa = gpa,
            .io_backend = std.Io.Threaded.init(gpa, .{}),
            .path = path,
            .deadline = .{ .capacity = config.deadline_capacity },
            .normal = .{ .capacity = config.normal_capacity },
            .maintenance = .{ .capacity = 1 },
            .reads = .{ .capacity = config.read_capacity },
            .readers = readers,
            .async_handle = undefined,
        };
        errdefer self.io_backend.deinit();
        self.async_handle = try uv.Async.create(gpa, loop, onAsync);
        self.async_handle.setData(self);
        return self;
    }

    /// Start the writer, then the readers once the writer's connection is
    /// open; true when every connection opened.
    fn startWorkers(self: *Service) bool {
        self.writer = std.Thread.spawn(.{}, writerMain, .{self}) catch return false;
        self.lock();
        while (self.writer_ready == null) self.ready_cond.waitUncancelable(self.io(), &self.mutex);
        const writer_ok = self.writer_ready.?;
        self.unlock();
        if (!writer_ok) return false;
        var started: usize = 0;
        for (self.readers) |*slot| {
            slot.* = std.Thread.spawn(.{}, readerMain, .{self}) catch break;
            started += 1;
        }
        self.lock();
        while (self.readers_ready + self.readers_failed < started) self.ready_cond.waitUncancelable(self.io(), &self.mutex);
        const active = self.readers_ready;
        self.unlock();
        return active == self.readers.len;
    }

    fn openConnection(self: *Service, query_only: bool) ?Db {
        var db = switch (schema.openDb(self.gpa, self.path)) {
            .ok => |db| db,
            .err => return null,
        };
        if (query_only) db.exec("PRAGMA query_only=ON") catch {
            db.close();
            return null;
        };
        return db;
    }

    fn writerMain(self: *Service) void {
        var db = self.openConnection(false);
        self.lock();
        self.writer_ready = db != null;
        self.ready_cond.broadcast(self.io());
        self.unlock();
        var conn = &(db orelse return);
        defer conn.close();
        while (true) {
            self.lock();
            const job = while (true) {
                if (self.deadline.pop()) |j| break j;
                if (self.normal.pop()) |j| break j;
                if (self.maintenance.pop()) |j| break j;
                if (self.stopping) break null;
                self.writer_wake.waitUncancelable(self.io(), &self.mutex);
            };
            self.unlock();
            const j = job orelse return;
            j.run(j, conn);
            self.finish(j);
        }
    }

    fn readerMain(self: *Service) void {
        var db = self.openConnection(true);
        self.lock();
        if (db != null) self.readers_ready += 1 else self.readers_failed += 1;
        self.ready_cond.broadcast(self.io());
        self.unlock();
        var conn = &(db orelse return);
        defer conn.close();
        while (true) {
            self.lock();
            const job = while (true) {
                if (self.reads.pop()) |j| break j;
                if (self.stopping) break null;
                self.reader_wake.waitUncancelable(self.io(), &self.mutex);
            };
            self.unlock();
            const j = job orelse return;
            j.run(j, conn);
            self.finish(j);
        }
    }

    /// Hand a finished job back to the loop thread.
    fn finish(self: *Service, job: *Job) void {
        self.lock();
        self.completed.push(job);
        self.unlock();
        self.async_handle.send() catch {};
    }

    fn onAsync(handle: *uv.Async) void {
        if (handle.getData(Service)) |self| self.deliver();
    }

    /// Run the completions of finished jobs on the loop thread.
    fn deliver(self: *Service) void {
        while (true) {
            self.lock();
            const job = self.completed.pop();
            self.unlock();
            const j = job orelse return;
            j.complete(j);
        }
    }

    fn admitWrite(self: *Service, queue: *Queue, job: *Job) Rejected!void {
        self.lock();
        defer self.unlock();
        if (self.stopping) return error.Unavailable;
        if (queue.len >= queue.capacity) return error.Overloaded;
        queue.push(job);
        self.writer_wake.signal(self.io());
    }

    /// Queue a write on the single writer connection. The writer selects
    /// deadline work first and processes each queue in FIFO order. Running
    /// jobs do not count against capacity and are not preempted. A full
    /// queue rejects immediately with `error.Overloaded`.
    pub fn write(self: *Service, priority: Priority, job: *Job) Rejected!void {
        return self.admitWrite(switch (priority) {
            .deadline => &self.deadline,
            .normal => &self.normal,
        }, job);
    }

    /// Submit one bounded maintenance job. The single-slot queue is
    /// selected only when both foreground queues are empty.
    pub fn writeMaintenance(self: *Service, job: *Job) Rejected!void {
        return self.admitWrite(&self.maintenance, job);
    }

    /// Queue a read on a query-only connection. Admission follows `write`.
    pub fn read(self: *Service, job: *Job) Rejected!void {
        self.lock();
        defer self.unlock();
        if (self.stopping) return error.Unavailable;
        if (self.reads.len >= self.reads.capacity) return error.Overloaded;
        self.reads.push(job);
        self.reader_wake.signal(self.io());
    }

    /// Stop admission without waiting: later submissions return
    /// `error.Unavailable` and the workers exit once their queues drain.
    pub fn stop(self: *Service) void {
        self.lock();
        self.stopping = true;
        self.writer_wake.broadcast(self.io());
        self.reader_wake.broadcast(self.io());
        self.ready_cond.broadcast(self.io());
        self.unlock();
    }

    fn stopAndJoin(self: *Service) void {
        self.stop();
        if (self.writer) |t| t.join();
        self.writer = null;
        for (self.readers) |*slot| if (slot.*) |t| {
            t.join();
            slot.* = null;
        };
    }

    /// Stop admission, drain accepted reads and writes, run their
    /// completions and close all connections. Safe to call repeatedly.
    /// Later submissions return `error.Unavailable`. Blocks the loop thread
    /// while the workers drain.
    pub fn shutdown(self: *Service) void {
        if (self.shut_down) return;
        self.shut_down = true;
        self.stopAndJoin();
        self.deliver();
    }

    /// Shut down and free the service. The async handle closes on the
    /// loop, which frees it afterwards.
    pub fn destroy(self: *Service) void {
        self.shutdown();
        self.async_handle.destroy();
        self.io_backend.deinit();
        self.gpa.free(self.readers);
        self.gpa.free(self.path);
        self.gpa.destroy(self);
    }
};

/// A typed job: `operation(context, db)` on the worker, then
/// `done(context, outcome)` on the loop thread. A Zig error from the
/// operation reaches `done` as an error (OCaml re-raised the exception).
pub fn Op(comptime Ctx: type, comptime T: type, comptime E: type) type {
    return struct {
        const Self = @This();
        pub const Outcome = anyerror!Result(T, Error(E));

        job: Job = .{ .run = runJob, .complete = completeJob },
        context: Ctx,
        operation: *const fn (Ctx, *Db) anyerror!Result(T, E),
        done: *const fn (Ctx, Outcome) void,
        outcome: Outcome = error.Pending,

        fn runJob(job: *Job, db: *Db) void {
            const self: *Self = @fieldParentPtr("job", job);
            self.outcome = if (self.operation(self.context, db)) |r| switch (r) {
                .ok => |v| .{ .ok = v },
                .err => |e| .{ .err = .{ .job_error = e } },
            } else |e| e;
        }

        fn completeJob(job: *Job) void {
            const self: *Self = @fieldParentPtr("job", job);
            self.done(self.context, self.outcome);
        }

        fn admitted(self: *Self, admission: Rejected!void) ?Error(E) {
            admission catch |e| return switch (e) {
                error.Overloaded => .overloaded,
                error.Unavailable => .unavailable,
            };
            _ = self;
            return null;
        }

        /// Queue as a write. A non-null result is an immediate rejection
        /// and `done` is never called.
        pub fn write(self: *Self, service: *Service, priority: Priority) ?Error(E) {
            return self.admitted(service.write(priority, &self.job));
        }

        pub fn writeMaintenance(self: *Self, service: *Service) ?Error(E) {
            return self.admitted(service.writeMaintenance(&self.job));
        }

        pub fn read(self: *Self, service: *Service) ?Error(E) {
            return self.admitted(service.read(&self.job));
        }
    };
}

// PORT STATUS
// source: lib/lns_store/service.ml (+ .mli)
// todos: 0    confidence: medium
// note: domains → std.Thread; streams → intrusive FIFOs under a
//       std.Io.Mutex; promises → `Job.complete` on the loop via uv_async;
//       `with_service` → `start`/`shutdown`/`destroy` (start and shutdown
//       block the loop thread while workers open or drain; `stop` is the
//       non-blocking half of shutdown); job errors
//       reach the completion instead of being re-raised

// Port of `test/lns_store/service_test.ml`: write priority and ordering,
// admission limits, query-only readers on distinct threads, draining on
// shutdown and startup failure.
//
// The OCaml test blocks jobs on Eio promises and observes the caller's
// fibers; here jobs block on atomics, completions arrive on a private uv
// loop, and "the caller kept running" is the loop thread making progress
// while a job waits. OCaml's cancelled wait and callback exception both
// end with the service dropping its caller; here that is `destroy` with
// an accepted job still running, which must drain it.
const testing = std.testing;
const test_Db = @import("../../../lib/db/lns_storage.zig").Db;
const test_Service = Service;
const support = @import("test/support.zig");
const test_Op = Op(*Probe, i64, []const u8);
const test_Outcome = test_Op.Outcome;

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
    outcome: ?test_Outcome = null,
};

fn test_done(probe: *Probe, outcome: test_Outcome) void {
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

fn slowWrite(probe: *Probe, db: *test_Db) anyerror!Result(i64, []const u8) {
    try db.exec("CREATE TABLE work (kind TEXT)");
    gated(probe);
    return .{ .ok = probe.ticks.?.load(.acquire) };
}

fn insertLabel(probe: *Probe, db: *test_Db) anyerror!Result(i64, []const u8) {
    try db.run("INSERT INTO work VALUES (?)", &.{test_Db.text(probe.label)});
    return .{ .ok = 0 };
}

fn unreachableJob(_: *Probe, _: *test_Db) anyerror!Result(i64, []const u8) {
    @panic("rejected job ran");
}

fn readOrder(probe: *Probe, db: *test_Db) anyerror!Result(i64, []const u8) {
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

fn test_start(loop: *Loop, path: []const u8) !*test_Service {
    return test_Service.start(testing.allocator, loop.handle(), .{
        .path = path,
        .deadline_capacity = 1,
        .normal_capacity = 1,
        .read_capacity = 1,
        .reader_count = 2,
    });
}

fn op(probe: *Probe, operation: *const fn (*Probe, *test_Db) anyerror!Result(i64, []const u8)) test_Op {
    return .{ .context = probe, .operation = operation, .done = test_done };
}

test "lns_store service: write priority, admission and drain" {
    var tmp: support.TempPath = .{};
    try tmp.init("service");
    defer tmp.deinit();
    var loop: Loop = .{};
    try loop.init();
    defer loop.deinit();
    {
        const service = try test_start(&loop, tmp.path);
        defer service.destroy();
        var ticks: std.atomic.Value(i64) = .init(0);
        var slow_probe: Probe = .{ .ticks = &ticks };
        var slow = op(&slow_probe, slowWrite);
        errdefer slow_probe.gate.store(true, .release);
        try testing.expectEqual(@as(?Error([]const u8), null), slow.write(service, .normal));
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
        const service = try test_start(&loop, tmp.path);
        defer service.destroy();
        var probe: Probe = .{};
        var read = op(&probe, readOrder);
        try testing.expect(read.read(service) == null);
        try loop.until(&probe.completed);
        _ = try expectOk(&probe);
        try testing.expectEqualStrings("deadline, normal, maintenance", probe.order[0..probe.order_len]);
    }
}

fn forbidden(_: *Probe, db: *test_Db) anyerror!Result(i64, []const u8) {
    db.exec("CREATE TABLE forbidden (id INTEGER)") catch return .{ .err = "storage" };
    return .{ .ok = 0 };
}

fn gatedRead(probe: *Probe, _: *test_Db) anyerror!Result(i64, []const u8) {
    gated(probe);
    return .{ .ok = 0 };
}

fn answer(_: *Probe, _: *test_Db) anyerror!Result(i64, []const u8) {
    return .{ .ok = 42 };
}

test "lns_store service: query-only readers on distinct threads" {
    var tmp: support.TempPath = .{};
    try tmp.init("service");
    defer tmp.deinit();
    var loop: Loop = .{};
    try loop.init();
    defer loop.deinit();
    const service = try test_start(&loop, tmp.path);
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

fn failingJob(_: *Probe, _: *test_Db) anyerror!Result(i64, []const u8) {
    return error.JobFailed;
}

fn gatedDrain(probe: *Probe, db: *test_Db) anyerror!Result(i64, []const u8) {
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
        const service = try test_start(&loop, tmp.path);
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
    try testing.expectError(error.Unavailable, test_Service.start(testing.allocator, loop.handle(), .{
        .path = path,
        .deadline_capacity = 1,
        .normal_capacity = 1,
        .read_capacity = 1,
        .reader_count = 1,
    }));
    try testing.expectError(error.InvalidArgument, test_Service.start(testing.allocator, loop.handle(), .{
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
