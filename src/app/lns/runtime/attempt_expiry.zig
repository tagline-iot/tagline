//! Periodic expiry of persisted downlink attempts and their airtime reservations.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const ClassB = @import("class_b.zig");
const TxSchedule = @import("tx_schedule.zig");

const interval_ns = 100 * std.time.ns_per_ms;
const ExpiredSchedule = struct { tenant: Domain.TenantId, gateway: Domain.Eui64, queue_id: i64 };

const Request = struct {
    sweep: *Sweep,
    op: *Operation,
    arena: std.heap.ArenaAllocator,
    now_ms: i64,
    now_mono_ms: i64,
};
const Operation = Store.Service.Op(*Request, []const ExpiredSchedule, Store.Error);

/// Call `poll` from the runtime's periodic coordinator tick. Store work runs
/// on its worker; matching schedule reservations are released on completion.
pub const Sweep = struct {
    gpa: Allocator = undefined,
    service: *Store.Service.Service = undefined,
    schedule: *TxSchedule.Schedule = undefined,
    initialized: bool = false,
    pending: bool = false,
    last_poll_ns: i64 = 0,

    pub fn init(self: *Sweep, gpa: Allocator, service: *Store.Service.Service, schedule: *TxSchedule.Schedule) void {
        self.* = .{ .gpa = gpa, .service = service, .schedule = schedule, .initialized = true };
    }

    pub fn poll(self: *Sweep, now_ns: i64, now_ms: i64) void {
        if (!self.initialized or self.pending) return;
        if (now_ns >= self.last_poll_ns and now_ns -% self.last_poll_ns < interval_ns) return;
        self.last_poll_ns = now_ns;
        const op = self.gpa.create(Operation) catch {
            std.log.err("could not allocate downlink expiry operation", .{});
            return;
        };
        const request = self.gpa.create(Request) catch {
            self.gpa.destroy(op);
            std.log.err("could not allocate downlink expiry request", .{});
            return;
        };
        request.* = .{ .sweep = self, .op = op, .arena = std.heap.ArenaAllocator.init(self.gpa), .now_ms = now_ms, .now_mono_ms = @divTrunc(now_ns, std.time.ns_per_ms) };
        op.* = .{ .context = request, .operation = run, .done = done };
        self.pending = true;
        if (op.write(self.service, .deadline) != null) {
            self.pending = false;
            request.arena.deinit();
            self.gpa.destroy(request);
            self.gpa.destroy(op);
        }
    }

    fn run(request: *Request, db: *Store.T) anyerror!@import("../../../lib/result.zig").Result([]const ExpiredSchedule, Store.Error) {
        var tenants = db.query(
            "SELECT tenant_id FROM downlink_queue WHERE status IN ('queued','claimed','scheduled') AND expires_at_ms<=?1 " ++
                "UNION SELECT tenant_id FROM downlink_queue WHERE status IN ('queued','claimed','scheduled') AND ack_expires_at_ms<=?1 " ++
                "UNION SELECT tenant_id FROM downlink_queue WHERE status IN ('queued','claimed','scheduled') AND mac_deadline_monotonic_ms<=?2 " ++
                "UNION SELECT a.tenant_id FROM downlink_attempts a JOIN downlink_queue q " ++
                "ON q.tenant_id=a.tenant_id AND q.id=a.downlink_id WHERE a.status='planned' " ++
                "AND a.handoff_deadline_monotonic_ms<=?2 AND q.status='scheduled' " ++
                "UNION SELECT tenant_id FROM downlink_attempts WHERE status='submitted' AND deadline_monotonic_ms<=?2 " ++
                "UNION SELECT q.tenant_id FROM downlink_queue q WHERE q.status='queued' " ++
                "AND q.fport IS NOT NULL AND q.ack_required=1 AND NOT EXISTS " ++
                "(SELECT 1 FROM device_activations d WHERE d.tenant_id=q.tenant_id " ++
                "AND d.activation_id=q.activation_id AND d.ended_at IS NULL)",
            &.{ .{ .int = request.now_ms }, .{ .int = request.now_mono_ms } },
        ) catch return .{ .err = .unavailable };
        defer tenants.deinit();
        var expired: std.ArrayList(ExpiredSchedule) = .empty;
        while (tenants.next() catch return .{ .err = .unavailable }) {
            const tenant = Domain.TenantId.ofString(tenants.columnText(0)) catch return .{ .err = .unavailable };
            const due = switch (ClassB.expiring(request.arena.allocator(), db, tenant, request.now_ms, request.now_mono_ms)) {
                .ok => |items| items,
                .err => return .{ .err = .unavailable },
            };
            const transitions = switch (Store.DownlinkTx.expireDue(db, request.arena.allocator(), tenant, request.now_ms, request.now_mono_ms)) {
                .ok => |count| count,
                .err => return .{ .err = .unavailable },
            };
            if (transitions > 0) for (due) |item| try expired.append(request.arena.allocator(), .{ .tenant = tenant, .gateway = item.gateway, .queue_id = item.queue_id });
        }
        return .{ .ok = try expired.toOwnedSlice(request.arena.allocator()) };
    }

    fn done(request: *Request, outcome: Operation.Outcome) void {
        const self = request.sweep;
        self.pending = false;
        if (outcome) |result| switch (result) {
            .ok => |expired| for (expired) |item| self.schedule.release(item.gateway, .{ .tenant = item.tenant, .attempt = item.queue_id }),
            .err => std.log.err("downlink attempt expiry sweep failed", .{}),
        } else |_| std.log.err("downlink attempt expiry sweep failed", .{});
        self.gpa.destroy(request.op);
        request.arena.deinit();
        self.gpa.destroy(request);
    }
};
