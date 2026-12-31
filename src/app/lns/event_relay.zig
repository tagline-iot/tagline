//! Tails the LNS tenant event RPC and delivers each event to the tenant's
//! `lns-payload-stream` Lambda. Cursors advance only after enqueue succeeds.

const std = @import("std");
const uv = @import("uv");
const rpc = @import("../lns_rpc_client.zig");
const FunctionService = @import("../functions/service.zig").Service;
const logger = @import("../../lib/logger.zig");
const Common = @import("../lns/rpc/common.zig").Common;

const TenantCursor = struct {
    id: []u8,
    cursor: []u8,
    pending: bool = false,
};

pub const Relay = struct {
    allocator: std.mem.Allocator,
    connection: *rpc.Connection,
    functions: *FunctionService,
    api_key: []const u8,
    timer: uv.Timer,
    tenants: std.ArrayList(TenantCursor) = .empty,
    tenant_page_cursor: ?[]u8 = null,
    discovering: bool = false,
    ticks: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, loop: uv.Loop, connection: *rpc.Connection, functions: *FunctionService, api_key: []const u8) !*Relay {
        const self = try allocator.create(Relay);
        errdefer allocator.destroy(self);
        const timer = try uv.Timer.create(allocator, loop);
        errdefer timer.destroy();
        self.* = .{ .allocator = allocator, .connection = connection, .functions = functions, .api_key = api_key, .timer = timer };
        self.timer.start(0, 100, self, onTimer);
        return self;
    }

    pub fn deinit(self: *Relay) void {
        self.timer.destroy();
        for (self.tenants.items) |tenant| {
            self.allocator.free(tenant.id);
            self.allocator.free(tenant.cursor);
        }
        self.tenants.deinit(self.allocator);
        if (self.tenant_page_cursor) |cursor| self.allocator.free(cursor);
        self.allocator.destroy(self);
    }

    /// Starts relaying the events of `tenant_id`, from the beginning.
    fn subscribe(self: *Relay, tenant_id: []const u8) error{OutOfMemory}!void {
        const id = try self.allocator.dupe(u8, tenant_id);
        errdefer self.allocator.free(id);
        const cursor = try self.allocator.dupe(u8, "");
        errdefer self.allocator.free(cursor);
        try self.tenants.append(self.allocator, .{ .id = id, .cursor = cursor });
    }

    fn onTimer(self: *Relay, _: uv.Timer) void {
        self.ticks += 1;
        if (self.ticks == 1) logger.info("lns_event_relay", "started", "LNS tenant event relay started", .{});
        if (self.ticks % 240 == 1 and !self.discovering) self.discover(null);
        for (self.tenants.items) |*tenant| if (!tenant.pending) self.poll(tenant);
    }

    const Request = struct {
        relay: *Relay,
        tenant: ?*TenantCursor = null,
        arena: std.heap.ArenaAllocator,
        fn create(relay: *Relay, tenant: ?*TenantCursor) !*Request {
            const request = try relay.allocator.create(Request);
            request.* = .{ .relay = relay, .tenant = tenant, .arena = std.heap.ArenaAllocator.init(relay.allocator) };
            return request;
        }
        fn destroy(self: *Request) void {
            const allocator = self.relay.allocator;
            self.arena.deinit();
            allocator.destroy(self);
        }
    };

    fn discover(self: *Relay, cursor: ?[]const u8) void {
        self.discovering = true;
        const request = Request.create(self, null) catch {
            self.discovering = false;
            return;
        };
        const page: Common.PageRequest = .{ .limit = 100, .cursor = cursor };
        self.connection.listTenants(request.arena.allocator(), self.api_key, "lns-event-relay", page, request, onTenants) catch {
            request.destroy();
            self.discovering = false;
        };
    }

    fn onTenants(raw: ?*anyopaque, result: std.mem.Allocator.Error!rpc.TenantPageResult) void {
        const request: *Request = @ptrCast(@alignCast(raw.?));
        const self = request.relay;
        defer request.destroy();
        const response = result catch |err| {
            logger.warn("lns_event_relay", "tenant_discovery_failed", "LNS tenant event relay could not list tenants", .{ .error_name = @errorName(err) });
            std.log.warn("LNS event relay tenant discovery transport failure: {s}", .{@errorName(err)});
            self.discovering = false;
            return;
        };
        switch (response) {
            .err => |err| {
                logger.warn("lns_event_relay", "tenant_discovery_rejected", "LNS tenant event relay tenant listing was rejected", .{ .error_name = @tagName(err) });
                std.log.warn("LNS event relay tenant discovery rejected: {s}", .{@tagName(err)});
                self.discovering = false;
                return;
            },
            .ok => |page| {
                for (page.tenants) |tenant| {
                    var found = false;
                    for (self.tenants.items) |current| if (std.mem.eql(u8, current.id, tenant.id)) {
                        found = true;
                        break;
                    };
                    if (!found and (self.functions.httpTriggerOf(tenant.id, "lns-payload-stream") catch null) != null) {
                        // Out of memory, the tenant is subscribed on a later discovery.
                        self.subscribe(tenant.id) catch |err| switch (err) {
                            error.OutOfMemory => continue,
                        };
                        logger.info("lns_event_relay", "tenant_subscribed", "LNS tenant event relay subscribed a tenant", .{ .tenant_id = tenant.id });
                    }
                }
                if (page.next_cursor) |next| {
                    const copy = self.allocator.dupe(u8, next) catch {
                        self.discovering = false;
                        return;
                    };
                    if (self.tenant_page_cursor) |old| self.allocator.free(old);
                    self.tenant_page_cursor = copy;
                    self.discovering = false;
                    self.discover(copy);
                } else {
                    if (self.tenant_page_cursor) |old| self.allocator.free(old);
                    self.tenant_page_cursor = null;
                    self.discovering = false;
                }
            },
        }
    }

    fn poll(self: *Relay, tenant: *TenantCursor) void {
        tenant.pending = true;
        const request = Request.create(self, tenant) catch {
            tenant.pending = false;
            return;
        };
        self.connection.pollEvents(request.arena.allocator(), self.api_key, tenant.id, tenant.cursor, "lns-event-relay", 0, request, onEvents) catch {
            request.destroy();
            tenant.pending = false;
        };
    }

    fn onEvents(raw: ?*anyopaque, result: std.mem.Allocator.Error!rpc.EventBatchResult) void {
        const request: *Request = @ptrCast(@alignCast(raw.?));
        const self = request.relay;
        const tenant = request.tenant.?;
        defer request.destroy();
        defer tenant.pending = false;
        const response = result catch |err| {
            logger.warn("lns_event_relay", "poll_failed", "LNS tenant event relay poll failed", .{ .tenant_id = tenant.id, .error_name = @errorName(err) });
            return;
        };
        const batch = switch (response) {
            .ok => |value| value,
            .err => |err| {
                if (tenant.cursor.len > 0 and refusesCursor(err)) {
                    // The LNS no longer knows this position, and never will.
                    logger.warn("lns_event_relay", "cursor_refused", "LNS refused the tenant's event position; relaying again from the oldest retained event", .{ .tenant_id = tenant.id });
                    const start = self.allocator.dupe(u8, "") catch return;
                    self.allocator.free(tenant.cursor);
                    tenant.cursor = start;
                    return;
                }
                logger.warn("lns_event_relay", "poll_rejected", "LNS tenant event relay poll was rejected", .{ .tenant_id = tenant.id, .error_name = @tagName(err) });
                return;
            },
        };
        for (batch.events) |event| {
            if (event.event_type == .APPLICATION_UPLINK) {
                const json = std.json.Stringify.valueAlloc(request.arena.allocator(), event, .{}) catch return;
                _ = self.functions.enqueue(tenant.id, "lns-payload-stream", "lns.event", json, null) catch |err| {
                    logger.warn("lns_event_relay", "enqueue_failed", "Could not enqueue an LNS uplink for Lambda", .{ .tenant_id = tenant.id, .error_name = @errorName(err) });
                    return;
                };
                logger.info("lns_event_relay", "uplink_enqueued", "LNS uplink enqueued for tenant Lambda", .{ .tenant_id = tenant.id, .event_id = event.event_id });
            }
            const next = self.allocator.dupe(u8, event.cursor) catch return;
            self.allocator.free(tenant.cursor);
            tenant.cursor = next;
        }
        if (batch.events.len == 0) {
            const next = self.allocator.dupe(u8, batch.next_cursor) catch return;
            self.allocator.free(tenant.cursor);
            tenant.cursor = next;
        }
    }
};

const PollError = @FieldType(rpc.EventBatchResult, "err");

fn refusesCursor(err: PollError) bool {
    return err == .declared and err.declared == .invalid and
        std.mem.eql(u8, err.declared.invalid.field, "after_cursor");
}

test "lns event relay: only a refused position restarts the relay" {
    const testing = std.testing;
    try testing.expect(refusesCursor(.{ .declared = .{ .invalid = .{ .field = "after_cursor", .reason = "malformed" } } }));
    try testing.expect(!refusesCursor(.{ .declared = .{ .invalid = .{ .field = "max_events", .reason = "out_of_range" } } }));
    try testing.expect(!refusesCursor(.{ .declared = .{ .overloaded = .{ .retry_after_ms = 100 } } }));
}
