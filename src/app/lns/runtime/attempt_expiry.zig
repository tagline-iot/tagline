//! Periodic expiry of persisted downlink attempts and their airtime reservations.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const ClassB = @import("class_b.zig");
const TxSchedule = @import("tx_schedule.zig");

const interval_ns = 100 * std.time.ns_per_ms;
const ExpiredSchedule = struct { tenant: Domain.TenantId, dev_eui: Domain.Eui64, gateway: Domain.Eui64, queue_id: i64 };

const Operation = Store.Service.Op(*Sweep, []const ExpiredSchedule);

pub const Ended = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, Domain.TenantId, Domain.Eui64) void,
};

/// Call `poll` from the runtime's periodic coordinator tick. Store work runs
/// on its worker; matching schedule reservations are released on completion.
pub const Sweep = struct {
    gpa: Allocator = undefined,
    service: *Store.Service.Service = undefined,
    schedule: *TxSchedule.Schedule = undefined,
    /// Told about each device whose attempt has ended.
    ended: ?Ended = null,
    initialized: bool = false,
    last_poll_ns: i64 = 0,
    /// A sweep is running: `op`, `arena` and the two times belong to its job.
    pending: bool = false,
    op: Operation = undefined,
    arena: std.heap.ArenaAllocator = undefined,
    now_ms: i64 = 0,
    now_mono_ms: i64 = 0,

    pub fn init(self: *Sweep, gpa: Allocator, service: *Store.Service.Service, schedule: *TxSchedule.Schedule) void {
        self.* = .{ .gpa = gpa, .service = service, .schedule = schedule, .initialized = true };
    }

    pub fn poll(self: *Sweep, now_ns: i64, now_ms: i64) void {
        if (!self.initialized or self.pending) return;
        if (now_ns >= self.last_poll_ns and now_ns -% self.last_poll_ns < interval_ns) return;
        self.last_poll_ns = now_ns;
        self.arena = .init(self.gpa);
        self.now_ms = now_ms;
        self.now_mono_ms = @divTrunc(now_ns, std.time.ns_per_ms);
        self.op = .{ .context = self, .operation = run, .done = done };
        self.pending = true;
        self.op.write(self.service, .deadline) catch self.finish();
    }

    fn run(self: *Sweep, db: *Store.T) anyerror![]const ExpiredSchedule {
        var tenants = try db.query(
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
            &.{ .{ .int = self.now_ms }, .{ .int = self.now_mono_ms } },
        );
        defer tenants.deinit();
        var expired: std.ArrayList(ExpiredSchedule) = .empty;
        while (try tenants.next()) {
            const tenant = try Domain.TenantId.ofString(tenants.columnText(0));
            const due = try ClassB.expiring(self.arena.allocator(), db, tenant, self.now_ms, self.now_mono_ms);
            const transitions = try Store.DownlinkTx.expireDue(db, self.arena.allocator(), tenant, self.now_ms, self.now_mono_ms);
            if (transitions > 0) for (due) |item| try expired.append(self.arena.allocator(), .{ .tenant = tenant, .dev_eui = item.dev_eui, .gateway = item.gateway, .queue_id = item.queue_id });
        }
        return try expired.toOwnedSlice(self.arena.allocator());
    }

    fn done(self: *Sweep, outcome: Operation.Outcome) void {
        if (outcome) |expired| {
            for (expired) |item| {
                self.schedule.release(item.gateway, .{ .tenant = item.tenant, .attempt = item.queue_id });
                if (self.ended) |ended| ended.call(ended.context, item.tenant, item.dev_eui);
            }
        } else |err| std.log.err("downlink attempt expiry sweep failed: {s}", .{@errorName(err)});
        self.finish();
    }

    fn finish(self: *Sweep) void {
        self.arena.deinit();
        self.pending = false;
    }
};
