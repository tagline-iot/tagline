//! Batched application-event retention worker (OCaml `bin/lns/event_retention.ml`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");

pub const batch_size: i64 = 500;
const full_batch_delay_ns = 10 * std.time.ns_per_ms;

const Operation = Store.Service.Op(*Worker, i64);

/// Poll from the runtime coordinator. A full batch is followed by a short
/// delay so old events are drained quickly; a short batch waits the bounded
/// retention interval before checking again.
pub const Worker = struct {
    gpa: Allocator = undefined,
    service: *Store.Service.Service = undefined,
    retention_seconds: f64 = 0,
    interval_ns: i64 = 0,
    next_poll_ns: i64 = 0,
    initialized: bool = false,
    /// A sweep is running: the fields below belong to its job.
    pending: bool = false,
    op: Operation = undefined,
    arena: std.heap.ArenaAllocator = undefined,
    cutoff: f64 = 0,
    requested_at_ns: i64 = 0,

    pub fn init(self: *Worker, gpa: Allocator, service: *Store.Service.Service, retention_seconds: f64) error{InvalidArgument}!void {
        if (!std.math.isFinite(retention_seconds) or retention_seconds <= 0) return error.InvalidArgument;
        const interval_seconds = @min(60.0, @max(1.0, retention_seconds));
        self.* = .{
            .gpa = gpa,
            .service = service,
            .retention_seconds = retention_seconds,
            .interval_ns = @intFromFloat(interval_seconds * @as(f64, std.time.ns_per_s)),
            .initialized = true,
        };
    }

    pub fn poll(self: *Worker, now_ns: i64, now_unix_seconds: f64) void {
        if (!self.initialized or self.pending or now_ns < self.next_poll_ns) return;
        const cutoff = now_unix_seconds - self.retention_seconds;
        if (!std.math.isFinite(cutoff)) return;
        self.arena = .init(self.gpa);
        self.cutoff = cutoff;
        self.requested_at_ns = now_ns;
        self.op = .{ .context = self, .operation = run, .done = done };
        self.pending = true;
        self.op.write(self.service, .normal) catch self.finish();
    }

    fn run(self: *Worker, db: *Store.T) anyerror!i64 {
        return Store.pruneApplicationEvents(db, self.arena.allocator(), self.cutoff, batch_size);
    }

    fn done(self: *Worker, outcome: Operation.Outcome) void {
        var delay = self.interval_ns;
        if (outcome) |deleted| {
            if (deleted == batch_size) delay = full_batch_delay_ns;
        } else |err| std.log.err("application-event retention sweep failed: {s}", .{@errorName(err)});
        self.next_poll_ns = self.requested_at_ns +| delay;
        self.finish();
    }

    fn finish(self: *Worker) void {
        self.arena.deinit();
        self.pending = false;
    }
};

// PORT STATUS
// source: bin/lns/event_retention.ml
// todos: 0    confidence: medium
// note: Eio loop becomes the serve coordinator tick; pruning uses the async Store worker.
