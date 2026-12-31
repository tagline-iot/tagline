//! Workers end to end (ADR-0008) with an in-memory source: messages reach
//! the function in batches, are acknowledged only after they are stored,
//! and pausing, resuming, failures and deletion behave.

const std = @import("std");
const fn_support = @import("../functions/test/support.zig");
const service_mod = @import("../functions/service.zig");
const source_mod = @import("source.zig");
const runner = @import("runner.zig");
const time = @import("../../lib/time.zig");
const cron_source = @import("cron_source.zig");

const testing = std.testing;
const Fixture = fn_support.Fixture;

/// Shared state of every source the fake factory creates.
const Fake = struct {
    mutex: std.atomic.Mutex = .unlocked,
    queue: std.ArrayList(Item) = .empty,
    acked: std.ArrayList(u64) = .empty,
    next_token: u64 = 1,
    connects: u32 = 0,
    /// Connect attempts still to fail.
    fail_connects: u32 = 0,
    live: u32 = 0,

    const Item = struct { topic: []u8, payload: []u8, token: u64 };

    fn lock(self: *Fake) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn push(self: *Fake, topic: []const u8, payload: []const u8) !void {
        self.lock();
        defer self.mutex.unlock();
        const owned_topic = try testing.allocator.dupe(u8, topic);
        errdefer testing.allocator.free(owned_topic);
        const owned_payload = try testing.allocator.dupe(u8, payload);
        errdefer testing.allocator.free(owned_payload);
        try self.queue.append(testing.allocator, .{ .topic = owned_topic, .payload = owned_payload, .token = self.next_token });
        self.next_token += 1;
    }

    fn ackedCount(self: *Fake) usize {
        self.lock();
        defer self.mutex.unlock();
        return self.acked.items.len;
    }

    fn liveSources(self: *Fake) u32 {
        self.lock();
        defer self.mutex.unlock();
        return self.live;
    }

    fn deinit(self: *Fake) void {
        for (self.queue.items) |item| freeItem(item);
        self.queue.deinit(testing.allocator);
        self.acked.deinit(testing.allocator);
    }

    fn factory(self: *Fake) source_mod.Factory {
        return .{ .context = self, .create = create };
    }

    fn create(context: ?*anyopaque, allocator: std.mem.Allocator, target: source_mod.Target) anyerror!source_mod.Source {
        _ = target;
        const shared: *Fake = @ptrCast(@alignCast(context.?));
        const source = try allocator.create(FakeSource);
        source.* = .{ .allocator = allocator, .shared = shared };
        shared.lock();
        shared.live += 1;
        shared.mutex.unlock();
        return .{ .ptr = source, .vtable = &FakeSource.vtable };
    }
};

fn freeItem(item: Fake.Item) void {
    testing.allocator.free(item.topic);
    testing.allocator.free(item.payload);
}

const FakeSource = struct {
    allocator: std.mem.Allocator,
    shared: *Fake,
    /// The message last returned by `next`; freed by the following call.
    held: ?Fake.Item = null,

    const vtable = source_mod.Source.VTable{ .connect = connect, .next = next, .ack = ack, .keepalive = keepalive, .destroy = destroy };

    fn from(ptr: *anyopaque) *FakeSource {
        return @ptrCast(@alignCast(ptr));
    }

    fn connect(ptr: *anyopaque) anyerror!void {
        const shared = from(ptr).shared;
        shared.lock();
        defer shared.mutex.unlock();
        shared.connects += 1;
        if (shared.fail_connects > 0) {
            shared.fail_connects -= 1;
            return error.ConnectionRefused;
        }
    }

    fn next(ptr: *anyopaque, timeout_ms: u32) anyerror!?source_mod.Message {
        const self = from(ptr);
        if (self.held) |item| freeItem(item);
        self.held = null;
        self.shared.lock();
        const item = if (self.shared.queue.items.len > 0) self.shared.queue.orderedRemove(0) else null;
        self.shared.mutex.unlock();
        const value = item orelse {
            fn_support.sleepMs(@min(timeout_ms, 2));
            return null;
        };
        self.held = value;
        return .{ .topic = value.topic, .payload = value.payload, .qos = 1, .ack_token = value.token };
    }

    fn ack(ptr: *anyopaque, token: u64) anyerror!void {
        const shared = from(ptr).shared;
        shared.lock();
        defer shared.mutex.unlock();
        try shared.acked.append(testing.allocator, token);
    }

    fn keepalive(_: *anyopaque) anyerror!void {}

    fn destroy(ptr: *anyopaque) void {
        const self = from(ptr);
        if (self.held) |item| freeItem(item);
        self.shared.lock();
        self.shared.live -= 1;
        self.shared.mutex.unlock();
        self.allocator.destroy(self);
    }
};

const ingest_source =
    \\import { kv } from "tagline:data";
    \\export async function handler(event, context) {
    \\  for (const message of event.messages) await kv.increment("count");
    \\  const last = event.messages[event.messages.length - 1];
    \\  await kv.put("last", { worker: event.worker, trigger: context.trigger, topic: last.topic, payload: last.payload, encoding: last.encoding });
    \\  await kv.increment("batches");
    \\}
;

const spec =
    \\{"function":"ingest","source":{"type":"mqtt","url":"mqtt://broker.test","topics":["sensors/#"]},"batch":{"max_messages":3,"max_wait_ms":20}}
;

const fast = runner.Options{ .poll_ms = 5, .backoff_base_ms = 5, .backoff_max_ms = 20, .pending_check_ms = 5 };

const KvEquals = struct {
    fixture: *Fixture,
    key: []const u8,
    expected: []const u8,

    fn done(self: *KvEquals) bool {
        const value = (self.fixture.kvGet("acme", self.key) catch return false) orelse return false;
        defer testing.allocator.free(value);
        return std.mem.eql(u8, value, self.expected);
    }
};

fn expectKv(fixture: *Fixture, key: []const u8, expected: []const u8) !void {
    var check = KvEquals{ .fixture = fixture, .key = key, .expected = expected };
    fixture.runUntil(&check, KvEquals.done) catch |err| {
        const actual = try fixture.kvGet("acme", key);
        defer if (actual) |value| testing.allocator.free(value);
        std.debug.print("kv {s}: expected {s}, got {?s}\n", .{ key, expected, actual });
        return err;
    };
}

test "workers feed batches to their function and acknowledge after storing" {
    var fake = Fake{};
    defer fake.deinit();
    var fixture: Fixture = undefined;
    try fixture.initWith(.{ .worker_sources = fake.factory(), .worker_options = fast });
    defer fixture.deinit();
    const service = fixture.service;

    try testing.expectError(error.FunctionNotFound, service.putWorker("acme", "feed", spec));
    _ = try service.deploy("acme", "ingest", "{\"triggers\":[],\"grants\":{\"kv\":{\"write\":true}}}", ingest_source);
    try testing.expectError(error.InvalidName, service.putWorker("acme", "Feed", spec));
    try testing.expectError(error.InvalidSource, service.putWorker("acme", "feed", "{\"function\":\"ingest\",\"source\":{\"type\":\"mqtt\",\"url\":\"mqtt://h\",\"topics\":[\"a/#/b\"]}}"));
    try testing.expectEqual(@as(i64, 1), try service.putWorker("acme", "feed", spec));

    for (0..7) |index| {
        var buffer: [32]u8 = undefined;
        try fake.push("sensors/a", try std.fmt.bufPrint(&buffer, "{{\"n\":{d}}}", .{index}));
    }
    try expectKv(&fixture, "count", "7");
    try expectKv(&fixture, "last", "{\"worker\":\"feed\",\"trigger\":\"worker\",\"topic\":\"sensors/a\",\"payload\":\"{\\\"n\\\":6}\",\"encoding\":\"utf8\"}");
    try testing.expectEqual(@as(usize, 7), fake.ackedCount());
    {
        var view = try service.getWorker(testing.allocator, "acme", "feed");
        defer view.deinit(testing.allocator);
        const status = view.status.?;
        try testing.expectEqual(@as(u64, 7), status.received);
        // Three full batches of at most three messages: at least 3.
        try testing.expect(status.batches >= 3);
        try testing.expect(status.state == .running or status.state == .throttled);
        try testing.expectEqual(@as(?[]const u8, null), status.lastError());
    }

    // Paused: the source is closed and nothing is read.
    try service.setWorkerPaused("acme", "feed", true);
    try testing.expectEqual(@as(u32, 0), fake.liveSources());
    try fake.push("sensors/b", "late");
    for (0..30) |_| {
        fixture.loop.run(.nowait);
        fn_support.sleepMs(1);
    }
    {
        var view = try service.getWorker(testing.allocator, "acme", "feed");
        defer view.deinit(testing.allocator);
        try testing.expect(view.worker.paused and view.status == null);
    }
    try testing.expectEqual(@as(usize, 7), fake.ackedCount());

    // Resumed: what queued meanwhile arrives.
    try service.setWorkerPaused("acme", "feed", false);
    try expectKv(&fixture, "count", "8");

    // The same spec keeps the revision (and the connection); a new spec
    // restarts the runner with the next revision.
    try testing.expectEqual(@as(i64, 1), try service.putWorker("acme", "feed", spec));
    try testing.expectEqual(@as(i64, 2), try service.putWorker("acme", "feed", "{\"function\":\"ingest\",\"source\":{\"type\":\"mqtt\",\"url\":\"mqtt://broker.test\",\"topics\":[\"sensors/#\"]},\"batch\":{\"max_messages\":4}}"));
    try fake.push("sensors/b", "after-restart");
    try expectKv(&fixture, "count", "9");
    const views = try service.listWorkers(testing.allocator, "acme");
    defer service_mod.freeWorkerViews(testing.allocator, views);
    try testing.expectEqual(@as(usize, 1), views.len);
    try testing.expectEqual(@as(i64, 2), views[0].worker.revision);

    try service.deleteWorker("acme", "feed");
    try testing.expectEqual(@as(u32, 0), fake.liveSources());
    try testing.expectError(error.WorkerNotFound, service.getWorker(testing.allocator, "acme", "feed"));
    try testing.expectError(error.WorkerNotFound, service.deleteWorker("acme", "feed"));
}

test "a failing source backs off and reconnects without losing messages" {
    var fake = Fake{ .fail_connects = 3 };
    defer fake.deinit();
    var fixture: Fixture = undefined;
    try fixture.initWith(.{ .worker_sources = fake.factory(), .worker_options = fast });
    defer fixture.deinit();
    const service = fixture.service;
    _ = try service.deploy("acme", "ingest", "{\"triggers\":[],\"grants\":{\"kv\":{\"write\":true}}}", ingest_source);
    try fake.push("sensors/x", "\xff\x01");
    _ = try service.putWorker("acme", "feed", spec);
    try expectKv(&fixture, "count", "1");
    try expectKv(&fixture, "last", "{\"worker\":\"feed\",\"trigger\":\"worker\",\"topic\":\"sensors/x\",\"payload\":\"/wE=\",\"encoding\":\"base64\"}");
    var view = try service.getWorker(testing.allocator, "acme", "feed");
    defer view.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 3), view.status.?.reconnects);
    try testing.expectEqual(@as(?[]const u8, null), view.status.?.lastError());
}

test "redeploying a fixed function delivers batches queued behind a failing one" {
    var fake = Fake{};
    defer fake.deinit();
    var fixture: Fixture = undefined;
    try fixture.initWith(.{ .worker_sources = fake.factory(), .worker_options = fast, .relay_max_attempts = 1000 });
    defer fixture.deinit();
    const service = fixture.service;
    _ = try service.deploy("acme", "ingest", "{\"triggers\":[],\"grants\":{\"kv\":{\"write\":true}}}",
        \\export async function handler() { throw new Error("broken"); }
    );
    _ = try service.putWorker("acme", "feed", spec);
    try fake.push("sensors/a", "1");
    try fake.push("sensors/a", "2");
    const Stored = struct {
        fake: *Fake,
        fn done(self: *@This()) bool {
            return self.fake.ackedCount() == 2;
        }
    };
    var stored = Stored{ .fake = &fake };
    try fixture.runUntil(&stored, Stored.done);
    for (0..20) |_| {
        fixture.loop.run(.nowait);
        fn_support.sleepMs(2);
    }
    try testing.expectEqual(@as(?[]u8, null), try fixture.kvGet("acme", "count"));
    // Each failed batch is an invocation record (ADR-0012).
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const failures = try service.listInvocations(arena.allocator(), "acme", .{ .trigger = "worker", .status = .failed });
    try testing.expect(failures.len >= 1);
    try testing.expectEqualStrings("ingest", failures[0].function);
    try testing.expectEqualStrings("Error", failures[0].error_name.?);
    try testing.expectEqualStrings("broken", failures[0].error_message.?);

    _ = try service.deploy("acme", "ingest", "{\"triggers\":[],\"grants\":{\"kv\":{\"write\":true}}}", ingest_source);
    try expectKv(&fixture, "count", "2");
}

/// Wall time sped up 1000×: one real millisecond is one second.
const FastClock = struct {
    var start_real: i64 = 0;
    const start_fake: i64 = 1_800_000_000_000;

    fn now() i64 {
        return start_fake + (time.milliTimestamp() - start_real) * 1000;
    }

    fn create(_: ?*anyopaque, allocator: std.mem.Allocator, target: source_mod.Target) anyerror!source_mod.Source {
        const cron = try cron_source.CronSource.create(allocator, target.spec.source.cron, now);
        return cron.source();
    }
};

test "cron workers run their function on schedule" {
    FastClock.start_real = time.milliTimestamp();
    var fixture: Fixture = undefined;
    try fixture.initWith(.{ .worker_sources = .{ .create = FastClock.create }, .worker_options = fast });
    defer fixture.deinit();
    const service = fixture.service;
    _ = try service.deploy("acme", "report", "{\"triggers\":[],\"grants\":{\"kv\":{\"write\":true}}}",
        \\import { kv } from "tagline:data";
        \\export async function handler(event, context) {
        \\  const tick = event.messages[0];
        \\  const runs = await kv.increment("runs");
        \\  if (tick.scheduledAtMs % 60000 !== 0 || event.messages.length !== 1) await kv.put("bad", tick);
        \\  await kv.put("last", { schedule: tick.topic, trigger: context.trigger, runs: runs > 0 });
        \\}
    );
    try testing.expectError(error.InvalidSource, service.putWorker("acme", "nightly", "{\"function\":\"report\",\"source\":{\"type\":\"cron\",\"schedule\":\"0 0 31 2 *\"}}"));
    _ = try service.putWorker("acme", "nightly", "{\"function\":\"report\",\"source\":{\"type\":\"cron\",\"schedule\":\"* * * * *\"}}");
    try expectKv(&fixture, "last", "{\"schedule\":\"* * * * *\",\"trigger\":\"worker\",\"runs\":true}");
    const Runs = struct {
        fixture: *Fixture,
        fn done(self: *@This()) bool {
            const value = (self.fixture.kvGet("acme", "runs") catch return false) orelse return false;
            defer testing.allocator.free(value);
            return (std.fmt.parseInt(u32, value, 10) catch 0) >= 3;
        }
    };
    var runs = Runs{ .fixture = &fixture };
    try fixture.runUntil(&runs, Runs.done);
    try testing.expectEqual(@as(?[]u8, null), try fixture.kvGet("acme", "bad"));

    // Every tick becomes a batch. The runner counts a tick when it arrives
    // and its batch once it is stored, and the clock keeps ticking, so a
    // status read can fall in between: wait until the counts agree.
    const Settled = struct {
        fixture: *Fixture,
        fn done(self: *@This()) bool {
            var view = self.fixture.service.getWorker(testing.allocator, "acme", "nightly") catch return false;
            defer view.deinit(testing.allocator);
            const status = view.status orelse return false;
            return status.received >= 3 and status.received == status.batches and status.dropped == 0;
        }
    };
    var settled = Settled{ .fixture = &fixture };
    try fixture.runUntil(&settled, Settled.done);
}
