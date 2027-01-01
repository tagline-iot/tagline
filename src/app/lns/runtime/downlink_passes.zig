//! Decides when to look for Class B and C downlinks to send.
//!
//! Such a device can be reached without an uplink, so its queue is looked at
//! whenever that could help: a downlink was queued, a gateway connected, the
//! last downlink ended, the device was heard, or a busy gateway is free
//! again. Each of these only wakes the device. One pass at a time then reads
//! what SQLite has for it and hands it to the dispatcher of its class.
//!
//! Every function runs on the loop thread.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("async");
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const ClassB = @import("class_b.zig");
const ClassC = @import("class_c.zig");
const ClassBDispatch = @import("class_b_dispatch.zig");
const ClassCDispatch = @import("class_c_dispatch.zig");
const Shared = @import("downlink_dispatch.zig");
const logger = @import("../../../lib/logger.zig");

pub const Key = struct { tenant: Domain.TenantId, dev_eui: Domain.Eui64 };

/// The bytes after the text of a tenant ID are undefined.
const KeyContext = struct {
    pub fn hash(_: KeyContext, key: Key) u32 {
        return @truncate(std.hash.Wyhash.hash(key.dev_eui.bits, key.tenant.toString()));
    }

    pub fn eql(_: KeyContext, a: Key, b: Key, _: usize) bool {
        return a.dev_eui.bits == b.dev_eui.bits and a.tenant.eql(b.tenant);
    }
};

/// The GPS time now, or null when it is not known.
pub const GpsClock = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque) ?ClassB.Anchor,
};

pub const Passes = struct {
    link: Shared.Link,
    class_b: ClassB.Config,
    class_c: ClassC.Config,
    gps: GpsClock,
    /// Devices with a pass that runs or is due.
    devices: std.ArrayHashMapUnmanaged(Key, *Device, KeyContext, true) = .empty,
    scans: usize = 0,
    stopping: bool = false,

    pub fn deinit(self: *Passes) void {
        std.debug.assert(self.drained());
        self.devices.deinit(self.link.gpa);
        self.* = undefined;
    }

    /// Looks at the queue of a device as soon as possible.
    pub fn wake(self: *Passes, key: Key) void {
        const device = self.deviceOf(key) orelse return;
        device.request(self.link.nowNs());
    }

    /// The device was heard: it is listening for the answer in RX1, so
    /// nothing else is sent until that window has passed.
    pub fn heard(self: *Passes, key: Key, received_mono_ns: i64) void {
        const device = self.deviceOf(key) orelse return;
        const rx1 = ClassC.hold(self.class_c, .{
            .received_us = @divTrunc(received_mono_ns, std.time.ns_per_us),
            .rx1_delay_us = Domain.JoinPolicy.rx_delay * std.time.us_per_s,
            .rx1_airtime_us = null,
        });
        device.hold_until_ns = @max(device.hold_until_ns, rx1.stop *| std.time.ns_per_us);
        device.request(self.link.nowNs());
    }

    /// An answer to the device is on the air in RX1 until `until_us`, so
    /// nothing else is sent before that.
    pub fn answering(self: *Passes, key: Key, until_us: i64) void {
        const device = self.deviceOf(key) orelse return;
        device.hold_until_ns = @max(device.hold_until_ns, until_us *| std.time.ns_per_us);
        device.request(self.link.nowNs());
    }

    /// The ping slot planned for the device was withdrawn in SQLite.
    pub fn withdrawn(self: *Passes, key: Key, slot: Store.DownlinkTx.Withdrawn) void {
        self.link.schedule.release(slot.gateway, .{ .tenant = key.tenant, .attempt = slot.downlink_id });
        const device = self.devices.get(key) orelse return;
        device.request(self.link.nowNs());
        if (device.class_b) |class_b| class_b.withdraw();
    }

    /// Wakes the devices that this gateway heard last.
    pub fn gatewayReady(self: *Passes, gateway: Domain.Eui64) void {
        Scan.start(self, gateway);
    }

    /// Takes up the ping slots planned before a restart. Queued downlinks
    /// need nothing here: they are looked at when their gateway connects.
    pub fn recover(self: *Passes) void {
        Scan.start(self, null);
    }

    /// Ends what waits. A planned ping slot stays planned in SQLite, for
    /// `recover`. Keep running the loop until `drained`.
    pub fn stop(self: *Passes) void {
        self.stopping = true;
        // Only the entry at `index` can go away, and the last one, which has
        // been seen, takes its place.
        var index = self.devices.count();
        while (index > 0) {
            index -= 1;
            self.devices.values()[index].abandon();
        }
    }

    pub fn drained(self: *const Passes) bool {
        return self.devices.count() == 0 and self.scans == 0;
    }

    fn deviceOf(self: *Passes, key: Key) ?*Device {
        if (self.stopping) return null;
        if (self.devices.get(key)) |device| return device;
        const gpa = self.link.gpa;
        const device = gpa.create(Device) catch return self.outOfMemory();
        device.* = .{ .passes = self, .key = key };
        self.devices.put(gpa, key, device) catch {
            gpa.destroy(device);
            return self.outOfMemory();
        };
        return device;
    }

    fn outOfMemory(_: *Passes) ?*Device {
        logger.warn("lns.downlink", "pass_dropped", "no memory to look for downlinks; the next event of the device tries again", .{});
        return null;
    }
};

const Found = union(enum) {
    nothing,
    class_b: Domain.Resolution.Candidate,
    planned: struct { candidate: Domain.Resolution.Candidate, slot: ClassB.Armed },
    class_c: struct { candidate: Domain.Resolution.Candidate, work: ClassC.Work },
};

const Device = struct {
    passes: *Passes,
    key: Key,
    timer: core.Clock.Timer = .{ .task = .{ .run = onDue } },
    /// Null while a pass runs.
    due_ns: ?i64 = null,
    running: bool = false,
    /// Asked for while a pass runs: the time of the next one.
    again_ns: ?i64 = null,
    hold_until_ns: i64 = 0,
    arena: std.heap.ArenaAllocator = undefined,
    lookup: LookupOp = undefined,
    class_b: ?*ClassBDispatch.Dispatch = null,

    const LookupOp = Store.Service.Op(*Device, Found);

    fn request(self: *Device, at_ns: i64) void {
        if (self.running) {
            self.again_ns = @min(self.again_ns orelse at_ns, at_ns);
            return;
        }
        const clock = self.passes.link.clock;
        const wanted = if (self.due_ns) |due| @min(due, at_ns) else at_ns;
        clock.cancel(&self.timer);
        self.due_ns = @max(wanted, self.hold_until_ns);
        clock.sleepUntil(&self.timer, @intCast(@max(self.due_ns.?, 0)));
    }

    fn onDue(task: *core.Task) void {
        const timer: *core.Clock.Timer = @fieldParentPtr("task", task);
        const self: *Device = @fieldParentPtr("timer", timer);
        self.due_ns = null;
        self.running = true;
        self.arena = .init(self.passes.link.gpa);
        self.lookup = .{ .context = self, .operation = find, .done = found };
        self.lookup.read(self.passes.link.store) catch {
            self.arena.deinit();
            self.finish(self.passes.link.soon());
        };
    }

    fn find(self: *Device, db: *Store.T) anyerror!Found {
        const arena = self.arena.allocator();
        const tenant, const dev_eui = .{ self.key.tenant, self.key.dev_eui };
        const candidate = try ClassB.active(db, tenant, dev_eui) orelse return .nothing;
        switch (try ClassC.profileClass(arena, db, tenant, dev_eui) orelse return .nothing) {
            .a => return .nothing,
            .b => {
                const slot = try ClassB.armed(arena, db, tenant, dev_eui) orelse return .{ .class_b = candidate };
                return .{ .planned = .{ .candidate = candidate, .slot = slot } };
            },
            .c => {
                const work = try ClassC.queued(arena, db, tenant, dev_eui, candidate.activation_id, self.passes.link.wallMs()) orelse return .nothing;
                return .{ .class_c = .{ .candidate = candidate, .work = work } };
            },
        }
    }

    fn found(self: *Device, outcome: LookupOp.Outcome) void {
        const next = self.dispatch(outcome);
        self.arena.deinit();
        if (next) |value| self.finish(value);
    }

    /// Null when a dispatcher has taken over; it reports to `ended`.
    fn dispatch(self: *Device, outcome: LookupOp.Outcome) ?Shared.Next {
        const passes = self.passes;
        const link = &passes.link;
        const work = outcome catch |err| {
            logger.warn("lns.downlink", "lookup_failed", "could not look for a queued downlink; trying again", .{ .error_name = @errorName(err) });
            return link.soon();
        };
        if (passes.stopping) return .wait;
        const report: Shared.Report = .{ .context = self, .call = ended };
        switch (work) {
            .nothing => return .wait,
            .class_b => |candidate| {
                const gps = passes.gps.call(passes.gps.context) orelse return .wait;
                self.class_b = ClassBDispatch.start(link, report, candidate, gps, passes.class_b) catch return link.soon();
                return null;
            },
            .planned => |planned| {
                const gps = passes.gps.call(passes.gps.context) orelse return .wait;
                self.class_b = ClassBDispatch.restart(link, report, planned.candidate, planned.slot, gps, passes.class_b) catch return link.soon();
                return null;
            },
            .class_c => |value| return ClassCDispatch.start(link, report, passes.class_c, value.candidate, value.work),
        }
    }

    fn ended(context: *anyopaque, next: Shared.Next) void {
        const self: *Device = @ptrCast(@alignCast(context));
        self.class_b = null;
        self.finish(next);
    }

    fn finish(self: *Device, next: Shared.Next) void {
        self.running = false;
        const again = self.again_ns;
        self.again_ns = null;
        if (self.passes.stopping) return self.destroy();
        const at_ns: ?i64 = switch (next) {
            .wait => again,
            .at_ns => |at| if (again) |sooner| @min(at, sooner) else at,
        };
        self.request(at_ns orelse return self.destroy());
    }

    fn abandon(self: *Device) void {
        if (!self.running) return self.destroy();
        if (self.class_b) |class_b| class_b.abandon();
    }

    fn destroy(self: *Device) void {
        const passes = self.passes;
        passes.link.clock.cancel(&self.timer);
        _ = passes.devices.swapRemove(self.key);
        passes.link.gpa.destroy(self);
    }
};

/// Finds devices to wake: those of a gateway that can now be reached, or
/// those with a ping slot planned before a restart.
const Scan = struct {
    passes: *Passes,
    gateway: ?Domain.Eui64,
    arena: std.heap.ArenaAllocator,
    op: Op = undefined,

    const Op = Store.Service.Op(*Scan, []const Key);

    fn start(passes: *Passes, gateway: ?Domain.Eui64) void {
        if (passes.stopping) return;
        const gpa = passes.link.gpa;
        const self = gpa.create(Scan) catch return failed(error.OutOfMemory);
        self.* = .{ .passes = passes, .gateway = gateway, .arena = .init(gpa) };
        self.op = .{ .context = self, .operation = run, .done = done };
        self.op.read(passes.link.store) catch |err| {
            failed(err);
            gpa.destroy(self);
            return;
        };
        passes.scans += 1;
    }

    fn run(self: *Scan, db: *Store.T) anyerror![]const Key {
        const arena = self.arena.allocator();
        var keys: std.ArrayList(Key) = .empty;
        if (self.gateway) |eui| {
            const gateway = Store.resolveGateway(db, arena, eui) catch |err| switch (err) {
                error.NotFound => return &.{},
                else => return err,
            };
            for (try ClassC.ready(arena, db, gateway.tenant_id, eui, self.passes.link.wallMs())) |device|
                try keys.append(arena, .{ .tenant = device.tenant_id, .dev_eui = device.dev_eui });
        } else for (try ClassB.recover(arena, db)) |device|
            try keys.append(arena, .{ .tenant = device.tenant, .dev_eui = device.dev_eui });
        return keys.items;
    }

    fn done(self: *Scan, outcome: Op.Outcome) void {
        const passes = self.passes;
        passes.scans -= 1;
        if (outcome) |keys| {
            for (keys) |key| passes.wake(key);
        } else |err| failed(err);
        self.arena.deinit();
        passes.link.gpa.destroy(self);
    }

    fn failed(err: anyerror) void {
        logger.warn("lns.downlink", "scan_failed", "could not look for devices with queued downlinks", .{ .error_name = @errorName(err) });
    }
};
