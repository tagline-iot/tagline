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
        var tenants = db.query("SELECT tenant_id FROM tenants ORDER BY tenant_id", &.{}) catch return .{ .err = .unavailable };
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
