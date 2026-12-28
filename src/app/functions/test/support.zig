//! Shared fixture for tests that need a running functions service: an app on
//! temporary databases, a libuv loop and `service.Service`.

const std = @import("std");

const app_mod = @import("../../../app.zig");
const uv_mod = @import("uv");
const deferred_mod = @import("../../../lib/http/deferred.zig");
const service_mod = @import("../service.zig");
const functions = @import("functions");

const testing = std.testing;

pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    directory: [:0]u8,
    tenant_directory: []u8,
    app: app_mod.App,
    loop: uv_mod.Loop,
    service: *service_mod.Service,
    overrides: Overrides = .{},

    pub fn init(fixture: *Fixture) !void {
        return fixture.initWith(.{});
    }

    pub const Overrides = struct {
        worker_sources: ?@import("../../workers/source.zig").Factory = null,
        worker_options: @import("../../workers/runner.zig").Options = .{},
        relay_max_attempts: i64 = 5,
        debug_snapshot_limit_bytes: u64 = functions.debug.run.default_snapshot_limit_bytes,
        debug_sessions: @import("../../debug/sessions.zig").Config = .{},
        link_batch: usize = 100,
        workflow_run_retention_ms: i64 = 30 * 24 * 60 * 60 * 1000,
    };

    pub fn initWith(fixture: *Fixture, overrides: Overrides) !void {
        fixture.tmp = std.testing.tmpDir(.{});
        errdefer fixture.tmp.cleanup();
        fixture.directory = try fixture.tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
        errdefer testing.allocator.free(fixture.directory);
        const path = try std.fs.path.join(testing.allocator, &.{ fixture.directory, "control.db" });
        defer testing.allocator.free(path);
        fixture.tenant_directory = try std.fs.path.join(testing.allocator, &.{ fixture.directory, "tenants" });
        errdefer testing.allocator.free(fixture.tenant_directory);
        fixture.app = try app_mod.App.init(testing.allocator, path);
        errdefer fixture.app.deinit();
        fixture.loop = try uv_mod.Loop.default();
        fixture.overrides = overrides;
        try fixture.createService();
    }

    /// Stop the service and start a new one on the same databases, as a
    /// server restart does.
    pub fn restartService(fixture: *Fixture) !void {
        fixture.service.deinit();
        // Let the loop close the old service's handles.
        try fixture.loop.run(.nowait);
        try fixture.createService();
    }

    fn createService(fixture: *Fixture) !void {
        const overrides = fixture.overrides;
        fixture.service = try service_mod.Service.init(testing.allocator, fixture.app.db(), .{
            .workers = 2,
            .tenant_directory = fixture.tenant_directory,
            .scheduler_interval_ms = 60_000,
            .relay_scan_interval_ms = 10,
            .relay_retry_base_delay_ms = 10,
            .worker_sources = overrides.worker_sources,
            .worker_options = overrides.worker_options,
            .relay_max_attempts = overrides.relay_max_attempts,
            .debug_snapshot_limit_bytes = overrides.debug_snapshot_limit_bytes,
            .debug_sessions = overrides.debug_sessions,
            .link_batch = overrides.link_batch,
            .workflow_run_retention_ms = overrides.workflow_run_retention_ms,
        }, null);
        errdefer fixture.service.deinit();
        try fixture.service.start(fixture.loop);
    }

    pub fn deinit(fixture: *Fixture) void {
        fixture.service.deinit();
        fixture.app.deinit();
        testing.allocator.free(fixture.tenant_directory);
        testing.allocator.free(fixture.directory);
        fixture.tmp.cleanup();
    }

    /// Run the loop until `done` or about five seconds pass.
    pub fn runUntil(fixture: *Fixture, context: anytype, comptime done: fn (@TypeOf(context)) bool) !void {
        for (0..5000) |_| {
            try fixture.loop.run(.nowait);
            if (done(context)) return;
            sleepMs(1);
        }
        return error.TestTimedOut;
    }

    /// Run the loop for about `ms` milliseconds.
    pub fn runFor(fixture: *Fixture, ms: usize) !void {
        for (0..ms) |_| {
            try fixture.loop.run(.nowait);
            sleepMs(1);
        }
    }

    /// Invoke over the HTTP path with a deferred response that captures
    /// what the server would send.
    pub fn invokeHttp(fixture: *Fixture, tenant: []const u8, name: []const u8, event: []const u8) !Captured {
        return fixture.invokeHttpFrom(tenant, name, event, .{});
    }

    pub fn invokeHttpFrom(fixture: *Fixture, tenant: []const u8, name: []const u8, event: []const u8, origin: service_mod.Service.HttpOrigin) !Captured {
        var captured = Captured{};
        const invocation = try fixture.service.prepareHttp(tenant, name);
        try fixture.service.submitHttp(invocation, event, "admin", origin);
        const deferred = try deferred_mod.Deferred.create(testing.allocator);
        deferred.attached = true;
        deferred.connection = &captured;
        deferred.send_fn = Captured.send;
        invocation.deferred = deferred;
        try fixture.runUntil(&captured, Captured.isDone);
        return captured;
    }

    pub fn kvGet(fixture: *Fixture, tenant: []const u8, key: []const u8) !?[]u8 {
        const tenant_path = try std.fmt.allocPrint(testing.allocator, "{s}/{s}.db", .{ fixture.tenant_directory, tenant });
        defer testing.allocator.free(tenant_path);
        var store = try @import("kvstore").Store.open(testing.allocator, tenant_path, &.{});
        defer store.close();
        const scoped = try std.fmt.allocPrint(testing.allocator, "fn.kv/{s}", .{key});
        defer testing.allocator.free(scoped);
        const raw = (try store.getRaw(testing.allocator, scoped)) orelse return null;
        defer testing.allocator.free(raw);
        return try testing.allocator.dupe(u8, raw[1..]);
    }
};

const Captured = struct {
    status: u16 = 0,
    body: [4096]u8 = undefined,
    body_len: usize = 0,
    content_type: [64]u8 = undefined,
    content_type_len: usize = 0,
    traceparent: [55]u8 = undefined,
    done: bool = false,

    fn send(deferred: *deferred_mod.Deferred) void {
        const self: *Captured = @ptrCast(@alignCast(deferred.connection.?));
        const res = deferred.response();
        self.status = res.status.code();
        self.body_len = @min(res.body.len, self.body.len);
        @memcpy(self.body[0..self.body_len], res.body[0..self.body_len]);
        const content_type = res.content_type orelse "";
        self.content_type_len = @min(content_type.len, self.content_type.len);
        @memcpy(self.content_type[0..self.content_type_len], content_type[0..self.content_type_len]);
        for (res.headers.items) |item| if (std.mem.eql(u8, item.name, "traceparent") and item.value.len == 55) @memcpy(&self.traceparent, item.value);
        self.done = true;
    }

    fn isDone(self: *Captured) bool {
        return self.done;
    }

    pub fn text(self: *const Captured) []const u8 {
        return self.body[0..self.body_len];
    }
};

pub fn sleepMs(ms: u64) void {
    var remaining: std.c.timespec = .{ .sec = 0, .nsec = @intCast(ms * std.time.ns_per_ms) };
    while (std.c.nanosleep(&remaining, &remaining) != 0) {}
}
