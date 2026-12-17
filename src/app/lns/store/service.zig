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
const uv = @import("../../../lib/uv.zig");
const Db = @import("../../../lib/db/lns_storage.zig").Db;
const Result = @import("../../../lib/result.zig").Result;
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

const AsyncBox = struct {
    handle: uv.c.uv_async_t,
    gpa: Allocator,
    service: ?*Service,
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
    box: *AsyncBox,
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
        const box = try gpa.create(AsyncBox);
        errdefer gpa.destroy(box);
        box.* = .{ .handle = undefined, .gpa = gpa, .service = self };
        self.* = .{
            .gpa = gpa,
            .io_backend = std.Io.Threaded.init(gpa, .{}),
            .path = path,
            .deadline = .{ .capacity = config.deadline_capacity },
            .normal = .{ .capacity = config.normal_capacity },
            .maintenance = .{ .capacity = 1 },
            .reads = .{ .capacity = config.read_capacity },
            .readers = readers,
            .box = box,
            .async_handle = undefined,
        };
        errdefer self.io_backend.deinit();
        self.async_handle = try uv.Async.init(&box.handle, loop, onAsync);
        self.async_handle.setData(box);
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
        const box = handle.getData(AsyncBox) orelse return;
        if (box.service) |self| self.deliver();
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
        self.box.service = null;
        self.async_handle.close(onClosed);
        self.io_backend.deinit();
        self.gpa.free(self.readers);
        self.gpa.free(self.path);
        self.gpa.destroy(self);
    }

    fn onClosed(raw: ?*uv.c.uv_handle_t) callconv(.c) void {
        const handle: *uv.c.uv_async_t = @ptrCast(@alignCast(raw.?));
        const box: *AsyncBox = @fieldParentPtr("handle", handle);
        box.gpa.destroy(box);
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
