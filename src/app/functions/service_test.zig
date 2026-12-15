const std = @import("std");

const app_mod = @import("../../app.zig");
const uv_mod = @import("../../lib/uv.zig");
const deferred_mod = @import("../../lib/http/deferred.zig");
const service_mod = @import("service.zig");
const response_mod = @import("../../lib/http/response.zig");
const functions = @import("functions");

const testing = std.testing;
const time_mod = @import("../../lib/time.zig");

pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    directory: [:0]u8,
    tenant_directory: []u8,
    app: app_mod.App,
    loop: uv_mod.Loop,
    service: *service_mod.Service,
    overrides: Overrides = .{},

    fn init(fixture: *Fixture) !void {
        return fixture.initWith(.{});
    }

    pub const Overrides = struct {
        worker_sources: ?@import("../workers/source.zig").Factory = null,
        worker_options: @import("../workers/runner.zig").Options = .{},
        relay_max_attempts: i64 = 5,
        debug_snapshot_limit_bytes: u64 = functions.debug.run.default_snapshot_limit_bytes,
        debug_sessions: @import("../debug/sessions.zig").Config = .{},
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

const hello_source =
    \\import { kv } from "tagline:data";
    \\export async function handler(event, context) {
    \\  const count = await kv.increment("hello-count", 1);
    \\  return { statusCode: 201, headers: { "x-greeting": "hi", "content-type": "application/vnd.test+json" },
    \\           body: { message: `Hello ${event.name}`, count, trigger: context.trigger, identity: context.identity } };
    \\}
;

const hello_manifest = "{\"grants\":{\"kv\":{\"write\":true}}}";

test "deploy and invoke over HTTP with a deferred response" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    const deployed = try fixture.service.deploy("acme", "hello", hello_manifest, hello_source);
    try testing.expectEqual(@as(i64, 1), deployed.version);

    var first = try fixture.invokeHttp("acme", "hello", "{\"name\":\"World\"}");
    try testing.expectEqual(@as(u16, 201), first.status);
    try testing.expectEqualStrings("{\"message\":\"Hello World\",\"count\":1,\"trigger\":\"http\",\"identity\":\"admin\"}", first.text());
    try testing.expectEqualStrings("application/vnd.test+json", first.content_type[0..first.content_type_len]);
    var second = try fixture.invokeHttp("acme", "hello", "{\"name\":\"again\"}");
    try testing.expect(std.mem.find(u8, second.text(), "\"count\":2") != null);

    // A new version takes over; errors map to HTTP statuses.
    _ = try fixture.service.deploy("acme", "hello", hello_manifest, "export function handler() { throw new Error('broken'); }");
    var broken = try fixture.invokeHttp("acme", "hello", "{}");
    try testing.expectEqual(@as(u16, 500), broken.status);
    try testing.expect(std.mem.find(u8, broken.text(), "Error: broken") != null);
    try testing.expect(std.mem.find(u8, broken.text(), "\"invocationId\":\"") != null);

    // A public trigger's caller gets no error details (ADR-0012 Errors).
    _ = try fixture.service.deploy("acme", "open", "{\"triggers\":[{\"type\":\"http\",\"auth\":\"none\"}]}", "function inner(e) { return e.secret.field; }\nexport function handler(e) { return inner(e); }");
    var hidden = try fixture.invokeHttp("acme", "open", "{}");
    try testing.expectEqual(@as(u16, 500), hidden.status);
    try testing.expect(std.mem.startsWith(u8, hidden.text(), "{\"error\":\"exception\",\"message\":\"the function failed\",\"invocationId\":\""));
    for ([_][]const u8{ "TypeError", "secret", "inner", "open.js" }) |leak| {
        try testing.expect(std.mem.find(u8, hidden.text(), leak) == null);
    }

    try testing.expectError(error.FunctionNotFound, fixture.service.startHttp("acme", "missing", "{}", null));
    _ = try fixture.service.deploy("acme", "quiet", "{\"triggers\":[]}", "export const handler = () => 1;");
    try testing.expectError(error.NoHttpTrigger, fixture.service.startHttp("acme", "quiet", "{}", null));
    try testing.expectError(error.InvalidName, fixture.service.deploy("Acme", "hello", "{}", "x"));
    try testing.expectError(error.UnsupportedTrigger, fixture.service.deploy("acme", "hello", "{\"triggers\":[{\"type\":\"mqtt\"}]}", "x"));
}

test "http triggers carry their options; a prepared invocation can be cancelled" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "api", "{\"triggers\":[{\"type\":\"http\",\"event\":\"request\",\"auth\":\"none\"}]}", "export const handler = (e) => e.method;");
    const invocation = try fixture.service.prepareHttp("acme", "api");
    try testing.expectEqual(functions.manifest.HttpTrigger{ .event = .request, .auth = .none }, invocation.trigger);
    fixture.service.cancelHttp(invocation);
    try testing.expectEqual(functions.manifest.HttpTrigger{ .event = .request, .auth = .none }, (try fixture.service.httpTriggerOf("acme", "api")).?);
    _ = try fixture.service.deploy("acme", "quiet", "{\"triggers\":[]}", "export const handler = () => 1;");
    try testing.expectEqual(@as(?functions.manifest.HttpTrigger, null), try fixture.service.httpTriggerOf("acme", "quiet"));
    try testing.expectError(error.NoHttpTrigger, fixture.service.prepareHttp("acme", "quiet"));
}

test "responses can set several cookies and a base64 body" {
    var res = response_mod.Response.init(testing.allocator);
    defer res.deinit();
    var outcome = functions.Outcome{ .allocator = testing.allocator, .failure = null, .body = try testing.allocator.dupe(u8,
        \\{"statusCode":200,"headers":{"content-type":"image/gif"},"cookies":["a=1; Path=/","b=2; HttpOnly",7,"bad\nvalue"],
        \\ "body":"R0lGODlh","isBase64Encoded":true}
    ) };
    defer outcome.deinit();
    try service_mod.writeResponse(&res, &outcome, "id", false);
    var cookies: usize = 0;
    for (res.headers.items) |header| if (std.mem.eql(u8, header.name, "Set-Cookie")) {
        cookies += 1;
        try testing.expectEqualStrings(if (cookies == 1) "a=1; Path=/" else "b=2; HttpOnly", header.value);
    };
    try testing.expectEqual(@as(usize, 2), cookies);
    try testing.expectEqualStrings("GIF89a", res.body);
    try testing.expectEqualStrings("image/gif", res.content_type.?);
}

test "failure responses hide details unless the caller may see them" {
    var outcome = functions.Outcome{ .allocator = testing.allocator, .failure = .timeout, .body = try testing.allocator.dupe(u8, "invocation timed out after 5000 ms") };
    defer outcome.deinit();
    for ([_]bool{ false, true }) |detail| {
        var res = response_mod.Response.init(testing.allocator);
        defer res.deinit();
        try service_mod.writeResponse(&res, &outcome, "inv-7", detail);
        try testing.expectEqual(@as(u16, 504), res.status.code());
        try testing.expectEqualStrings(if (detail)
            "{\"error\":\"timeout\",\"message\":\"invocation timed out after 5000 ms\",\"invocationId\":\"inv-7\"}"
        else
            "{\"error\":\"timeout\",\"message\":\"the function timed out\",\"invocationId\":\"inv-7\"}", res.body);
    }
}

const RecordCount = struct {
    fixture: *Fixture,
    filter: service_mod.InvocationFilter,
    expected: usize,

    fn done(self: *RecordCount) bool {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const records = self.fixture.service.listInvocations(arena.allocator(), "acme", self.filter) catch return false;
        return records.len >= self.expected;
    }
};

test "every invocation leaves a record with its error and log lines" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const service = fixture.service;

    _ = try service.deploy("acme", "pay", "{}",
        \\import { log } from "tagline:log";
        \\export function handler(event) {
        \\  log.child({ order: "o-1" }).info("paying", { amount: 5 });
        \\  console.log("plain");
        \\  if (event.fail) return event.missing.field;
        \\  return { paid: true };
        \\}
    );
    _ = try fixture.invokeHttp("acme", "pay", "{}");
    _ = try fixture.invokeHttp("acme", "pay", "{\"fail\":true}");
    // An asynchronous attempt that fails, then succeeds on its retry.
    _ = try service.deploy("acme", "flaky", "{\"triggers\":[]}",
        \\export function handler(event, context) { if (context.attempt < 2) throw new RangeError("not yet"); }
    );
    _ = try service.enqueue("acme", "flaky", "event", "{}", null);
    var retried = RecordCount{ .fixture = &fixture, .filter = .{ .function = "flaky" }, .expected = 2 };
    try fixture.runUntil(&retried, RecordCount.done);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pay = try service.listInvocations(a, "acme", .{ .function = "pay" });
    try testing.expectEqual(@as(usize, 2), pay.len);
    try testing.expectEqualStrings("exception", pay[0].status);
    try testing.expectEqualStrings("ok", pay[1].status);
    try testing.expectEqualStrings("http", pay[0].trigger);
    try testing.expectEqualStrings("TypeError", pay[0].error_name.?);

    const failed = (try service.getInvocation(a, "acme", pay[0].id)).?;
    try testing.expect(std.mem.find(u8, failed.error_stack.?, "at handler (pay.js:5:") != null);
    try testing.expect(std.mem.find(u8, failed.logs, "\"message\":\"paying\",\"attrs\":{\"order\":\"o-1\",\"amount\":5}}") != null);
    try testing.expect(std.mem.find(u8, failed.logs, "\"message\":\"plain\"}") != null);
    try testing.expectEqual(@as(i64, 0), failed.logs_dropped);

    // The retry kept the invocation ID; `get` returns the latest attempt.
    const flaky = try service.listInvocations(a, "acme", .{ .function = "flaky", .after = 0 });
    try testing.expectEqualStrings(flaky[0].id, flaky[1].id);
    try testing.expectEqualStrings("RangeError", flaky[0].error_name.?);
    try testing.expectEqual(@as(i64, 2), flaky[1].attempt);
    try testing.expectEqualStrings("ok", (try service.getInvocation(a, "acme", flaky[0].id)).?.status);

    try testing.expectEqual(@as(usize, 2), (try service.listInvocations(a, "acme", .{ .status = .failed })).len);
    try testing.expectError(error.TenantNotFound, service.listInvocations(a, "nobody", .{}));
}

test "a function that captures events keeps them redacted in its records" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const service = fixture.service;

    _ = try service.deploy("acme", "login", "{\"debug\":{\"capture_events\":true}}",
        \\export function handler(event) { return event.user; }
    );
    _ = try service.deploy("acme", "plain", "{}",
        \\export function handler(event) { return event.user; }
    );
    _ = try service.deploy("acme", "later", "{\"triggers\":[],\"debug\":{\"capture_events\":true}}",
        \\export function handler() {}
    );
    _ = try fixture.invokeHttp("acme", "login", "{\"user\":\"ada\",\"password\":\"pw\"}");
    _ = try fixture.invokeHttp("acme", "plain", "{\"user\":\"ada\",\"password\":\"pw\"}");
    _ = try service.enqueue("acme", "later", "event", "{\"token\":\"t\",\"n\":1}", null);
    var delivered = RecordCount{ .fixture = &fixture, .filter = .{ .function = "later" }, .expected = 1 };
    try fixture.runUntil(&delivered, RecordCount.done);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const login = (try service.listInvocations(a, "acme", .{ .function = "login" }))[0];
    try testing.expectEqualStrings("{\"user\":\"ada\",\"password\":\"[redacted]\"}", (try service.getInvocation(a, "acme", login.id)).?.event.?);
    const plain = (try service.listInvocations(a, "acme", .{ .function = "plain" }))[0];
    try testing.expect((try service.getInvocation(a, "acme", plain.id)).?.event == null);
    const later = (try service.listInvocations(a, "acme", .{ .function = "later" }))[0];
    try testing.expectEqualStrings("{\"token\":\"[redacted]\",\"n\":1}", (try service.getInvocation(a, "acme", later.id)).?.event.?);
}

test "a trace follows an HTTP request through the functions it starts" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const service = fixture.service;

    _ = try service.deploy("acme", "first", "{\"grants\":{\"kv\":{\"write\":true},\"publish\":[\"function:second\"]}}",
        \\import { transaction } from "tagline:data";
        \\export function handler() { transaction((tx) => tx.publish("function:second", "go", {})); return "ok"; }
    );
    _ = try service.deploy("acme", "second", "{\"triggers\":[],\"grants\":{\"kv\":{\"write\":true},\"publish\":[\"function:third\"]}}",
        \\import { transaction } from "tagline:data";
        \\export function handler() { transaction((tx) => tx.publish("function:third", "go", {})); }
    );
    _ = try service.deploy("acme", "third", "{\"triggers\":[],\"grants\":{\"kv\":{\"write\":true}}}",
        \\import { kv } from "tagline:data";
        \\export async function handler(event, context) { await kv.put("seen", { trace: context.traceId, parent: context.parentInvocationId !== null }); }
    );
    const trace_id = "4bf92f3577b34da6a3ce929d0e0e4736";
    var first = try fixture.invokeHttpFrom("acme", "first", "{}", .{ .traceparent = "00-" ++ trace_id ++ "-00f067aa0ba902b7-01", .request_id = "req-1" });
    try testing.expectEqual(@as(u16, 200), first.status);
    try testing.expect(std.mem.startsWith(u8, &first.traceparent, "00-" ++ trace_id ++ "-"));
    var seen = KvCheck{ .fixture = &fixture, .key = "seen", .expected = "{\"trace\":\"" ++ trace_id ++ "\",\"parent\":true}" };
    try fixture.runUntil(&seen, KvCheck.done);
    var chain = RecordCount{ .fixture = &fixture, .filter = .{ .trace_id = trace_id }, .expected = 3 };
    try fixture.runUntil(&chain, RecordCount.done);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const records = try service.listInvocations(arena.allocator(), "acme", .{ .trace_id = trace_id, .after = 0 });
    try testing.expectEqual(@as(usize, 3), records.len);
    try testing.expectEqualStrings("first", records[0].function);
    try testing.expect(records[0].parent_id == null);
    try testing.expectEqualStrings("second", records[1].function);
    try testing.expectEqualStrings(records[0].id, records[1].parent_id.?);
    try testing.expectEqualStrings("third", records[2].function);
    try testing.expectEqualStrings(records[1].id, records[2].parent_id.?);
    // Host calls are kept with the full record, not in lists.
    try testing.expect(records[2].host_calls == null);
    const third = (try service.getInvocation(arena.allocator(), "acme", records[2].id)).?;
    try testing.expect(std.mem.startsWith(u8, third.host_calls.?, "{\"kv\":{\"calls\":1,\"ms\":"));
    const second = (try service.getInvocation(arena.allocator(), "acme", records[1].id)).?;
    try testing.expect(std.mem.find(u8, second.host_calls.?, "\"transactions\":{\"calls\":2,") != null);
    // The response's span is the first invocation.
    try testing.expectEqualStrings(records[0].id[0..16], first.traceparent[36..52]);

    // An invalid traceparent starts a new trace; so does a request without one.
    var fresh = try fixture.invokeHttpFrom("acme", "first", "{}", .{ .traceparent = "00-zz-00f067aa0ba902b7-01" });
    try testing.expect(!std.mem.startsWith(u8, &fresh.traceparent, "00-" ++ trace_id));
    try testing.expect(functions.trace.parseTraceparent(&fresh.traceparent) != null);
}

const KvCheck = struct {
    fixture: *Fixture,
    key: []const u8,
    expected: []const u8,

    fn done(self: *KvCheck) bool {
        const value = self.fixture.kvGet("acme", self.key) catch return false;
        defer if (value) |bytes| testing.allocator.free(bytes);
        return value != null and std.mem.eql(u8, value.?, self.expected);
    }
};

test "asynchronous invocations run from the tenant outbox, including chained functions" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    _ = try fixture.service.deploy("acme", "audit", "{\"triggers\":[],\"grants\":{\"kv\":{\"write\":true}}}",
        \\import { kv } from "tagline:data";
        \\export async function handler(event, context) {
        \\  await kv.put("audit/" + event.order, { trigger: context.trigger, attempt: context.attempt });
        \\}
    );
    _ = try fixture.service.deploy("acme", "orders", "{\"grants\":{\"kv\":{\"write\":true},\"publish\":[\"function:audit\"]}}",
        \\import { transaction } from "tagline:data";
        \\export function handler(event) {
        \\  transaction((tx) => {
        \\    tx.put("order/" + event.id, event);
        \\    tx.publish("function:audit", "order.created", { order: event.id });
        \\  });
        \\}
    );
    const id = try fixture.service.enqueue("acme", "orders", "http", "{\"id\":\"o-1\",\"total\":5}", null);
    try testing.expectEqual(@as(usize, 32), id.len);

    var order = KvCheck{ .fixture = &fixture, .key = "order/o-1", .expected = "{\"id\":\"o-1\",\"total\":5}" };
    try fixture.runUntil(&order, KvCheck.done);
    var audit = KvCheck{ .fixture = &fixture, .key = "audit/o-1", .expected = "{\"trigger\":\"event\",\"attempt\":1}" };
    try fixture.runUntil(&audit, KvCheck.done);
    try testing.expectError(error.FunctionNotFound, fixture.service.enqueue("acme", "missing", "http", "{}", null));
}

test "failed asynchronous invocations are retried with the same invocation ID" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    _ = try fixture.service.deploy("acme", "flaky", "{\"grants\":{\"kv\":{\"write\":true}}}",
        \\import { kv } from "tagline:data";
        \\export async function handler(event, context) {
        \\  const seen = await kv.increment("attempts:" + context.invocationId);
        \\  if (context.attempt < 2) throw new Error("try again");
        \\  await kv.put("done", { seen, attempt: context.attempt });
        \\}
    );
    _ = try fixture.service.enqueue("acme", "flaky", "http", "{}", null);
    var done = KvCheck{ .fixture = &fixture, .key = "done", .expected = "{\"seen\":2,\"attempt\":2}" };
    try fixture.runUntil(&done, KvCheck.done);
}

test "schedules enqueue one invocation per slot" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    _ = try fixture.service.deploy("acme", "tick", "{\"triggers\":[{\"type\":\"schedule\",\"every_seconds\":60}],\"grants\":{\"kv\":{\"write\":true}}}",
        \\import { kv } from "tagline:data";
        \\export async function handler(event, context) {
        \\  await kv.increment("ticks");
        \\  await kv.put("last", { at: event.scheduledAtMs, trigger: context.trigger });
        \\}
    );
    const minute: i64 = 60_000;
    try fixture.service.runSchedules(100 * minute + 5);
    try fixture.service.runSchedules(100 * minute + 30_000); // same slot
    var first = KvCheck{ .fixture = &fixture, .key = "last", .expected = "{\"at\":6000000,\"trigger\":\"schedule\"}" };
    try fixture.runUntil(&first, KvCheck.done);
    try fixture.service.runSchedules(101 * minute);
    var second = KvCheck{ .fixture = &fixture, .key = "ticks", .expected = "2" };
    try fixture.runUntil(&second, KvCheck.done);
    // A redeploy reloads schedules without re-running the current slot.
    _ = try fixture.service.deploy("acme", "tick", "{\"triggers\":[{\"type\":\"schedule\",\"every_seconds\":60}],\"grants\":{\"kv\":{\"write\":true}}}",
        \\import { kv } from "tagline:data";
        \\export const handler = () => kv.increment("ticks");
    );
    try fixture.service.runSchedules(101 * minute + 1);
    for (0..50) |_| {
        try fixture.loop.run(.nowait);
        sleepMs(2);
    }
    const ticks = (try fixture.kvGet("acme", "ticks")).?;
    defer testing.allocator.free(ticks);
    try testing.expectEqualStrings("2", ticks);
}

test "document triggers invoke functions for changes after their deploy" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const documents = @import("../../lib/db/kv.zig").documents;

    // Written before any consumer exists: not delivered.
    const store = try fixture.service.documentStore("acme", true);
    _ = try documents.write(store, .{ .create = .{ .collection = "orders", .id = "o0", .data = "{\"total\":1}" } }, .{});

    _ = try fixture.service.deploy("acme", "audit", "{\"triggers\":[{\"type\":\"document\",\"collection\":\"orders\",\"ops\":[\"create\",\"update\"]}],\"grants\":{\"kv\":{\"write\":true}}}",
        \\import { kv } from "tagline:data";
        \\export async function handler(event, context) {
        \\  await kv.increment("seen");
        \\  await kv.put("seen/" + event.id, { op: event.op, total: event.data.total, version: event.version, trigger: context.trigger });
        \\}
    );
    _ = try fixture.service.deploy("acme", "writer", "{\"triggers\":[],\"grants\":{\"documents\":{\"orders\":[\"write\"]}}}",
        \\import { db } from "tagline:data";
        \\export async function handler(event) { await db.create("orders", event.id, { total: event.total }); }
    );

    // A write through the data API is delivered at once.
    _ = try documents.write(store, .{ .create = .{ .collection = "orders", .id = "o1", .data = "{\"total\":5}" } }, .{});
    _ = try documents.write(store, .{ .update = .{ .collection = "orders", .id = "o1", .patch = "{\"total\":6}" } }, .{});
    _ = try documents.write(store, .{ .delete = .{ .collection = "orders", .id = "o1" } }, .{});
    fixture.service.documentsChanged("acme");
    var updated = KvCheck{ .fixture = &fixture, .key = "seen/o1", .expected = "{\"op\":\"update\",\"total\":6,\"version\":2,\"trigger\":\"document\"}" };
    try fixture.runUntil(&updated, KvCheck.done);

    // A write by a function is picked up by the next tick.
    _ = try fixture.service.enqueue("acme", "writer", "http", "{\"id\":\"o2\",\"total\":9}", null);
    const Ticking = struct {
        check: KvCheck,
        fn done(self: *@This()) bool {
            self.check.fixture.service.tick(0);
            return self.check.done();
        }
    };
    var from_function = Ticking{ .check = .{ .fixture = &fixture, .key = "seen/o2", .expected = "{\"op\":\"create\",\"total\":9,\"version\":1,\"trigger\":\"document\"}" } };
    try fixture.runUntil(&from_function, Ticking.done);

    // o0 predates the trigger, and the delete is not a subscribed op: three
    // invocations in all (o1 create, o1 update, o2 create).
    for (0..50) |_| {
        try fixture.loop.run(.nowait);
        sleepMs(2);
    }
    const seen = (try fixture.kvGet("acme", "seen")).?;
    defer testing.allocator.free(seen);
    try testing.expectEqualStrings("3", seen);
}

test "link actions: the relay runs a delete's nullify and cascade work in batches, through chains" {
    var fixture: Fixture = undefined;
    // Two writes per batch, so the work takes several parts.
    try fixture.initWith(.{ .link_batch = 2 });
    defer fixture.deinit();
    const documents = @import("../../lib/db/kv.zig").documents;
    const store = try fixture.service.documentStore("acme", true);
    var tx = try store.beginTransaction();
    try documents.ensureLink(&tx, "comments", "postId", "posts", .cascade, .{});
    try documents.ensureLink(&tx, "replies", "commentId", "comments", .cascade, .{});
    try documents.ensureLink(&tx, "posts", "tagIds", "tags", .nullify, .{});
    try tx.commit();
    var ids: [16]u8 = undefined;
    _ = try documents.write(store, .{ .create = .{ .collection = "tags", .id = "t1", .data = "{}" } }, .{});
    for (1..4) |n| {
        const post = try std.fmt.bufPrint(&ids, "p{d}", .{n});
        _ = try documents.write(store, .{ .create = .{ .collection = "posts", .id = post, .data = "{\"tagIds\":[\"t1\",\"t2\"]}" } }, .{});
    }
    for (1..6) |n| {
        const comment = try std.fmt.bufPrint(&ids, "c{d}", .{n});
        _ = try documents.write(store, .{ .create = .{ .collection = "comments", .id = comment, .data = "{\"postId\":\"p1\"}" } }, .{});
    }
    _ = try documents.write(store, .{ .create = .{ .collection = "replies", .id = "r1", .data = "{\"commentId\":\"c5\"}" } }, .{});

    // Through the data API's path: the write, then documentsChanged.
    _ = try documents.write(store, .{ .delete = .{ .collection = "tags", .id = "t1" } }, .{});
    _ = try documents.write(store, .{ .delete = .{ .collection = "posts", .id = "p1" } }, .{});
    fixture.service.documentsChanged("acme");
    const Gone = struct {
        store: *@import("../../lib/db/kv.zig").Store,
        fn has(self: *@This(), collection: []const u8, id: []const u8) bool {
            var document = (documents.get(self.store, testing.allocator, collection, id, .{}) catch return true) orelse return false;
            document.deinit();
            return true;
        }
        fn tagsOf(self: *@This(), id: []const u8, expected: []const u8) bool {
            var document = (documents.get(self.store, testing.allocator, "posts", id, .{}) catch return false) orelse return false;
            defer document.deinit();
            return std.mem.find(u8, document.data, expected) != null;
        }
        fn done(self: *@This()) bool {
            for ([_][]const u8{ "c1", "c2", "c3", "c4", "c5" }) |comment| if (self.has("comments", comment)) return false;
            return !self.has("replies", "r1") and self.tagsOf("p2", "[\"t2\"]") and self.tagsOf("p3", "[\"t2\"]");
        }
    };
    var gone = Gone{ .store = store };
    try fixture.runUntil(&gone, Gone.done);

    // Each part is an outbox event of its own, delivered.
    var locked = try store.lockConnection();
    defer locked.release();
    const statement = try locked.conn.prepare("SELECT count(*), sum(state = 'delivered') FROM outbox WHERE destination = 'links:on-delete';");
    defer statement.deinit();
    try testing.expect(try statement.next());
    // t1: 2 posts in 1 part; p1: 5 comments in 3 parts; c5: 1 reply; the
    // other comments' events find nothing.
    try testing.expectEqual(statement.readInt64(0), statement.readInt64(1));
    try testing.expect(statement.readInt64(0) >= 1 + 3 + 5);
}

test "link actions: a function's delete queues the work; it runs from the outbox" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const documents = @import("../../lib/db/kv.zig").documents;
    const store = try fixture.service.documentStore("acme", true);
    var tx = try store.beginTransaction();
    try documents.ensureLink(&tx, "sessions", "userId", "users", .cascade, .{});
    try tx.commit();
    _ = try documents.write(store, .{ .create = .{ .collection = "users", .id = "u1", .data = "{}" } }, .{});
    _ = try documents.write(store, .{ .create = .{ .collection = "sessions", .id = "s1", .data = "{\"userId\":\"u1\"}" } }, .{});
    _ = try fixture.service.deploy("acme", "remove", "{\"triggers\":[],\"grants\":{\"documents\":{\"users\":[\"write\"]}}}",
        \\import { db } from "tagline:data";
        \\export async function handler(event) { return db.delete("users", event.id); }
    );
    _ = try fixture.service.enqueue("acme", "remove", "http", "{\"id\":\"u1\"}", null);
    const Gone = struct {
        store: *@import("../../lib/db/kv.zig").Store,
        fn done(self: *@This()) bool {
            var document = (documents.get(self.store, testing.allocator, "sessions", "s1", .{}) catch return false) orelse return true;
            document.deinit();
            return false;
        }
    };
    var gone = Gone{ .store = store };
    try fixture.runUntil(&gone, Gone.done);
}

test "link actions: a dead batch is listed and, queued again, runs" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const documents = @import("../../lib/db/kv.zig").documents;
    const store = try fixture.service.documentStore("acme", true);
    var tx = try store.beginTransaction();
    try documents.ensureLink(&tx, "comments", "postId", "posts", .cascade, .{});
    try tx.commit();
    _ = try documents.write(store, .{ .create = .{ .collection = "comments", .id = "c1", .data = "{\"postId\":\"p1\"}" } }, .{});
    {
        // The batch of p1's delete, dead after its attempts.
        var locked = try store.lockConnection();
        defer locked.release();
        try locked.conn.exec("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, attempts, state, available_at_ms, created_at_ms, last_error) " ++
            "VALUES ('acme', 'on-delete:1', 'links:on-delete', 'on-delete', 'posts/p1', CAST('{\"collection\":\"posts\",\"id\":\"p1\",\"seq\":1,\"part\":0}' AS BLOB), 5, 'dead', 0, 0, 'database is locked');");
    }
    const dead = try fixture.service.deadLinkActions(testing.allocator, "acme");
    defer {
        for (dead) |*event| event.deinit(testing.allocator);
        testing.allocator.free(dead);
    }
    try testing.expectEqual(@as(usize, 1), dead.len);
    try testing.expectEqualStrings("on-delete:1", dead[0].event_id);
    try testing.expectEqual(@as(usize, 1), try fixture.service.requeueLinkActions("acme", null));
    const Gone = struct {
        store: *@import("../../lib/db/kv.zig").Store,
        fn done(self: *@This()) bool {
            var document = (documents.get(self.store, testing.allocator, "comments", "c1", .{}) catch return false) orelse return true;
            document.deinit();
            return false;
        }
    };
    var gone = Gone{ .store = store };
    try fixture.runUntil(&gone, Gone.done);
    try testing.expectEqual(@as(usize, 0), try fixture.service.requeueLinkActions("acme", null));
}

test "document triggers can watch one document or an id prefix" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const documents = @import("../../lib/db/kv.zig").documents;

    _ = try fixture.service.deploy("acme", "watch",
        \\{"triggers":[{"type":"document","collection":"settings","id":"global"},
        \\ {"type":"document","collection":"devices","id_prefix":"sensor-","ops":["create"]}],
        \\ "grants":{"kv":{"write":true}}}
    ,
        \\import { kv } from "tagline:data";
        \\export async function handler(event) {
        \\  const count = await kv.increment("seen");
        \\  await kv.put("last", { n: count, key: event.collection + "/" + event.id + ":" + event.op });
        \\}
    );

    const store = try fixture.service.documentStore("acme", true);
    // Not matched: another settings document, a device without the prefix,
    // and an update to a matching device (only creates are subscribed).
    _ = try documents.write(store, .{ .create = .{ .collection = "settings", .id = "global2", .data = "{}" } }, .{});
    _ = try documents.write(store, .{ .create = .{ .collection = "devices", .id = "gateway-1", .data = "{}" } }, .{});
    _ = try documents.write(store, .{ .create = .{ .collection = "devices", .id = "sensor-1", .data = "{}" } }, .{});
    _ = try documents.write(store, .{ .update = .{ .collection = "devices", .id = "sensor-1", .patch = "{\"a\":1}" } }, .{});
    _ = try documents.write(store, .{ .create = .{ .collection = "settings", .id = "global", .data = "{}" } }, .{});
    _ = try documents.write(store, .{ .delete = .{ .collection = "settings", .id = "global" } }, .{});
    fixture.service.documentsChanged("acme");

    var last = KvCheck{ .fixture = &fixture, .key = "last", .expected = "{\"n\":3,\"key\":\"settings/global:delete\"}" };
    try fixture.runUntil(&last, KvCheck.done);
    for (0..50) |_| {
        try fixture.loop.run(.nowait);
        sleepMs(2);
    }
    const seen = (try fixture.kvGet("acme", "seen")).?;
    defer testing.allocator.free(seen);
    try testing.expectEqualStrings("3", seen);
}

test "functions mint stream tokens that the hub's signer accepts" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();

    _ = try fixture.service.deploy("acme", "board", "{\"grants\":{\"publish\":[\"stream:board\"]}}",
        \\import { streamToken } from "tagline:events";
        \\export function handler() {
        \\  let denied;
        \\  try { streamToken("other"); } catch (e) { denied = e.code; }
        \\  return { token: streamToken("board", { ttlSeconds: 60 }), denied };
        \\}
    );
    var captured = try fixture.invokeHttp("acme", "board", "{}");
    const parsed = try std.json.parseFromSlice(struct { token: []const u8, denied: []const u8 }, testing.allocator, captured.text(), .{});
    defer parsed.deinit();
    try testing.expectEqualStrings("permission-denied", parsed.value.denied);

    const signer = fixture.service.stream_signer;
    const now = time_mod.milliTimestamp();
    try testing.expect(signer.allows(parsed.value.token, "acme", "board", now));
    try testing.expect(!signer.allows(parsed.value.token, "acme", "other", now));
    try testing.expect(!signer.allows(parsed.value.token, "globex", "board", now));
    try testing.expect(!signer.allows(parsed.value.token, "acme", "board", now + 61_000));
    try testing.expect(!(signer.access(parsed.value.token, "acme", "board", now).?.send));
}

// --- debug runs (ADR-0013) -------------------------------------------------------

const Script = functions.debug.channel.Script;

/// Start a debug run, wait for it, and return its invocation ID and failure.
fn debugRun(fixture: *Fixture, script: *Script, target: service_mod.DebugTarget) !struct { id: [38]u8, failure: ?functions.FailureKind } {
    const run = try fixture.service.startDebug("acme", target, script.channel());
    var id: [38]u8 = undefined;
    @memcpy(&id, run.invocationId());
    const failure = run.join();
    return .{ .id = id, .failure = failure };
}

test "a debug run reads real data and keeps none of its writes; its record says debug" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "hello", "{\"grants\":{\"kv\":{\"write\":true},\"publish\":[\"function:hello\"]}}",
        \\import { kv } from "tagline:data";
        \\import { publish } from "tagline:events";
        \\export async function handler(event, context) {
        \\  const count = await kv.increment("hello-count", 1);
        \\  if (context.trigger === "debug") await publish("function:hello", "again", {});
        \\  return { count, trigger: context.trigger };
        \\}
    );
    var real = try fixture.invokeHttp("acme", "hello", "{}");
    try testing.expectEqualStrings("{\"count\":1,\"trigger\":\"http\"}", real.text());

    var script = Script.init(testing.allocator, &.{.{ .send = "{\"id\":1,\"method\":\"Runtime.runIfWaitingForDebugger\"}" }});
    defer script.deinit();
    const result = try debugRun(&fixture, &script, .{ .function = "hello", .event_json = "{}" });
    try testing.expectEqual(@as(?functions.FailureKind, null), result.failure);
    try testing.expect(script.find(&.{ "\"Tagline.runFinished\"", "{\"count\":2,\"trigger\":\"debug\"}" }) != null);

    // The real count is unchanged, and the published event never ran.
    sleepMs(200);
    try fixture.loop.run(.nowait);
    const count = (try fixture.kvGet("acme", "hello-count")).?;
    defer testing.allocator.free(count);
    try testing.expectEqualStrings("1", count);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const record = (try fixture.service.getInvocation(arena.allocator(), "acme", &result.id)).?;
    try testing.expectEqualStrings("debug", record.trigger);
    try testing.expectEqualStrings("hello", record.function);
    const all = try fixture.service.listInvocations(arena.allocator(), "acme", .{});
    try testing.expectEqual(@as(usize, 2), all.len);
}

test "a paused debug run outlives its timeout; a client that leaves aborts it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "slow", "{\"limits\":{\"timeout_ms\":100}}",
        \\export function handler(event) {
        \\  const n = event.n;
        \\  return n * 2;
        \\}
    );
    var paused = Script.init(testing.allocator, &.{
        .{ .send = "{\"id\":1,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"slow.js\",\"lineNumber\":2}}" },
        .{ .send = "{\"id\":2,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
        .{ .after = "\"Debugger.paused\"", .delay_ms = 300, .send = "{\"id\":3,\"method\":\"Debugger.resume\"}" },
    });
    defer paused.deinit();
    const resumed = try debugRun(&fixture, &paused, .{ .function = "slow", .event_json = "{\"n\":21}" });
    try testing.expectEqual(@as(?functions.FailureKind, null), resumed.failure);
    try testing.expect(paused.find(&.{ "\"Tagline.runFinished\"", "\"result\":42" }) != null);

    var leaving = Script.init(testing.allocator, &.{
        .{ .send = "{\"id\":1,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"slow.js\",\"lineNumber\":2}}" },
        .{ .send = "{\"id\":2,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
        .{ .after = "\"Debugger.paused\"", .close = true, .send = "" },
    });
    defer leaving.deinit();
    const aborted = try debugRun(&fixture, &leaving, .{ .function = "slow", .event_json = "{\"n\":1}" });
    try testing.expectEqual(@as(?functions.FailureKind, .exception), aborted.failure);
}

test "debug targets: a captured invocation, a cron worker, and refusals" {
    var fixture: Fixture = undefined;
    try fixture.initWith(.{ .debug_snapshot_limit_bytes = 1024 * 1024 });
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "echo", "{\"debug\":{\"capture_events\":true}}", "export const handler = (event) => event;");
    var real = try fixture.invokeHttp("acme", "echo", "{\"name\":\"captured\"}");
    try testing.expect(std.mem.find(u8, real.text(), "captured") != null);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const records = try fixture.service.listInvocations(arena.allocator(), "acme", .{});
    try testing.expectEqual(@as(usize, 1), records.len);

    const start = [_]Script.Step{.{ .send = "{\"id\":1,\"method\":\"Runtime.runIfWaitingForDebugger\"}" }};
    var replayed = Script.init(testing.allocator, &start);
    defer replayed.deinit();
    _ = try debugRun(&fixture, &replayed, .{ .invocation_id = records[0].id });
    try testing.expect(replayed.find(&.{ "\"Tagline.runFinished\"", "\"name\":\"captured\"" }) != null);

    _ = try fixture.service.putWorker("acme", "nightly", "{\"function\":\"echo\",\"source\":{\"type\":\"cron\",\"schedule\":\"0 0 1 1 *\"}}");
    var cron = Script.init(testing.allocator, &start);
    defer cron.deinit();
    _ = try debugRun(&fixture, &cron, .{ .worker = "nightly" });
    try testing.expect(cron.find(&.{ "\"Tagline.runFinished\"", "\"worker\":\"nightly\"", "\"topic\":\"0 0 1 1 *\"", "\"scheduledAtMs\":" }) != null);

    var unused = Script.init(testing.allocator, &.{});
    defer unused.deinit();
    try testing.expectError(error.NoDebugTarget, fixture.service.startDebug("acme", .{}, unused.channel()));
    try testing.expectError(error.FunctionNotFound, fixture.service.startDebug("acme", .{ .function = "missing" }, unused.channel()));
    try testing.expectError(error.InvocationNotFound, fixture.service.startDebug("acme", .{ .invocation_id = "nope" }, unused.channel()));
    try testing.expectError(error.WorkerNotFound, fixture.service.startDebug("acme", .{ .worker = "nope" }, unused.channel()));
    try testing.expectError(error.TenantNotFound, fixture.service.startDebug("nobody", .{ .function = "echo" }, unused.channel()));
}

test "a tenant database over the debug snapshot limit is refused" {
    var fixture: Fixture = undefined;
    try fixture.initWith(.{ .debug_snapshot_limit_bytes = 4096 });
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "echo", "{}", "export const handler = (event) => event;");
    var script = Script.init(testing.allocator, &.{});
    defer script.deinit();
    const result = try debugRun(&fixture, &script, .{ .function = "echo" });
    try testing.expectEqual(@as(?functions.FailureKind, .invalid_input), result.failure);
    try testing.expect(script.find(&.{ "\"Tagline.runFinished\"", "snapshot limit" }) != null);
}
