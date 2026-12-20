//! Batched application-event retention worker (OCaml `bin/lns/event_retention.ml`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");

pub const batch_size: i64 = 500;
const full_batch_delay_ns = 10 * std.time.ns_per_ms;

const Request = struct {
    worker: *Worker,
    op: *Operation,
    arena: std.heap.ArenaAllocator,
    cutoff: f64,
    requested_at_ns: i64,
};
const Operation = Store.Service.Op(*Request, i64, Store.Error);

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
    pending: bool = false,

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
        const op = self.gpa.create(Operation) catch {
            std.log.err("could not allocate event-retention operation", .{});
            return;
        };
        const request = self.gpa.create(Request) catch {
            self.gpa.destroy(op);
            std.log.err("could not allocate event-retention request", .{});
            return;
        };
        request.* = .{ .worker = self, .op = op, .arena = std.heap.ArenaAllocator.init(self.gpa), .cutoff = cutoff, .requested_at_ns = now_ns };
        op.* = .{ .context = request, .operation = run, .done = done };
        self.pending = true;
        if (op.write(self.service, .normal) != null) {
            self.pending = false;
            request.arena.deinit();
            self.gpa.destroy(request);
            self.gpa.destroy(op);
        }
    }

    fn run(request: *Request, db: *Store.T) anyerror!@import("../../../lib/result.zig").Result(i64, Store.Error) {
        return Store.pruneApplicationEvents(db, request.arena.allocator(), request.cutoff, batch_size) catch .{ .err = .unavailable };
    }

    fn done(request: *Request, outcome: Operation.Outcome) void {
        const self = request.worker;
        self.pending = false;
        var delay = self.interval_ns;
        if (outcome) |result| switch (result) {
            .ok => |deleted| if (deleted == batch_size) {
                delay = full_batch_delay_ns;
            },
            .err => std.log.err("application-event retention sweep failed", .{}),
        } else |_| std.log.err("application-event retention sweep failed", .{});
        self.next_poll_ns = request.requested_at_ns +| delay;
        self.gpa.destroy(request.op);
        request.arena.deinit();
        self.gpa.destroy(request);
    }
};

// PORT STATUS
// source: bin/lns/event_retention.ml
// todos: 0    confidence: medium
// note: Eio loop becomes the serve coordinator tick; pruning uses the async Store worker.
