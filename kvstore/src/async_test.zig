const std = @import("std");
const async_kvstore = @import("kvstore_async");
const kvstore = @import("kvstore");

fn noopMigration(_: *kvstore.Store) anyerror!void {}

const Poster = struct {
    allocator: std.mem.Allocator,
    mutex: std.atomic.Mutex = .unlocked,
    completions: std.ArrayListUnmanaged(async_kvstore.Completion) = .empty,
    callback_count: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    hold_post: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    post_entered: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    fn post(context: ?*anyopaque, completion: async_kvstore.Completion) bool {
        const self: *Poster = @ptrCast(@alignCast(context.?));
        if (self.hold_post.load(.acquire)) {
            self.post_entered.store(true, .release);
            while (self.hold_post.load(.acquire)) std.Thread.yield() catch {};
        }
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();
        self.completions.append(self.allocator, completion) catch return false;
        return true;
    }

    fn callback(context: ?*anyopaque, completion: *const async_kvstore.Completion) void {
        _ = completion;
        const self: *Poster = @ptrCast(@alignCast(context.?));
        _ = self.callback_count.fetchAdd(1, .monotonic);
    }

    fn drain(self: *Poster) void {
        while (true) {
            while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
            if (self.completions.items.len == 0) {
                self.mutex.unlock();
                return;
            }
            var completion = self.completions.orderedRemove(0);
            self.mutex.unlock();
            completion.deliver();
        }
    }

    fn deinit(self: *Poster) void {
        self.drain();
        self.completions.deinit(self.allocator);
    }

    fn hasCompletions(self: *Poster) bool {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();
        return self.completions.items.len != 0;
    }
};

fn databasePath(tmp: *std.testing.TmpDir) ![]u8 {
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    return std.fs.path.join(std.testing.allocator, &.{ directory, "async.db" });
}

test "async worker copies requests and posts completions off the submit path" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 4);
    defer store.deinit();

    var key = [_]u8{ 0, 0xff };
    var value = [_]u8{ 'o', 'r', 'i', 'g', 'i', 'n', 'a', 'l' };
    try store.submitPut(&key, &value, Poster.callback, &poster);
    key[0] = 9;
    value[0] = 'x';
    try store.submitGet(&[_]u8{ 0, 0xff }, Poster.callback, &poster);
    try std.testing.expectEqual(@as(usize, 0), poster.callback_count.load(.monotonic));
    while (poster.callback_count.load(.monotonic) < 2) {
        poster.drain();
        std.Thread.yield() catch {};
    }
    poster.drain();
    try std.testing.expectEqual(@as(usize, 2), poster.callback_count.load(.monotonic));
}

test "async worker rejects full and closed queues and drains on deinit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 1);

    poster.hold_post.store(true, .release);
    try store.submitPut("key", "value", Poster.callback, &poster);
    while (!poster.post_entered.load(.acquire)) std.Thread.yield() catch {};
    try store.submitPut("key2", "value", Poster.callback, &poster);
    try std.testing.expectError(error.QueueFull, store.submitPut("key3", "value", Poster.callback, &poster));
    store.close();
    try std.testing.expectError(error.Closed, store.submitGet("key", Poster.callback, &poster));
    poster.hold_post.store(false, .release);
    store.deinit();
    try std.testing.expectEqual(@as(usize, 2), poster.completions.items.len);
    poster.drain();
    try std.testing.expectEqual(@as(usize, 2), poster.callback_count.load(.monotonic));
}

test "async worker releases queued byte reservations after completion" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.initWithLimits(std.testing.allocator, path, &.{}, Poster.post, &poster, 2, 4);
    defer store.deinit();

    try store.submitPut("a", "123", Poster.callback, &poster);
    while (!poster.hasCompletions()) std.Thread.yield() catch {};
    try std.testing.expectError(error.QueuedBytesFull, store.submitPut("b", "12", Poster.callback, &poster));
    poster.drain();
    try store.submitPut("b", "12", Poster.callback, &poster);
    while (poster.callback_count.load(.monotonic) < 2) {
        poster.drain();
        std.Thread.yield() catch {};
    }
}

test "async batch copies every operation payload" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 4);
    defer store.deinit();
    var key = [_]u8{1};
    var value = [_]u8{'v'};
    try store.submitBatch(&.{.{ .put = .{ .key = &key, .value = &value } }}, Poster.callback, &poster);
    key[0] = 2;
    value[0] = 'x';
    while (poster.callback_count.load(.monotonic) == 0) {
        poster.drain();
        std.Thread.yield() catch {};
    }
    poster.drain();
    var check = try kvstore.Store.open(std.testing.allocator, path, &.{});
    defer check.close();
    try std.testing.expect(try check.exists(&[_]u8{1}));
    try std.testing.expect(!(try check.exists(&[_]u8{2})));
}

test "async worker reports operation errors exactly once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 2);
    defer store.deinit();
    var saw_error = false;
    const error_callback = struct {
        fn check(context: ?*anyopaque, completion: *const async_kvstore.Completion) void {
            const saw: *bool = @ptrCast(@alignCast(context.?));
            saw.* = switch (completion.result) {
                .err => |err| err == error.InvalidLimit,
                else => false,
            };
        }
    }.check;
    try store.submitScan("prefix", null, 0, 0, error_callback, &saw_error);
    while (!saw_error) {
        poster.drain();
        std.Thread.yield() catch {};
    }
}

test "async worker fault after dequeue is terminal and releases the request" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();

    const Fault = struct {
        calls: usize = 0,
        fn inject(context: ?*anyopaque, kind: async_kvstore.CompletionKind) bool {
            _ = kind;
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            return self.calls == 1;
        }
    };
    const Probe = struct {
        calls: usize = 0,
        saw_failure: bool = false,
        fn callback(context: ?*anyopaque, completion: *const async_kvstore.Completion) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            self.saw_failure = switch (completion.result) {
                .err => |err| err == error.WorkerFailure,
                else => false,
            };
        }
    };
    var fault = Fault{};
    var probe = Probe{};
    var store = try async_kvstore.AsyncStore.initWithWorkerFaultHook(
        std.testing.allocator,
        path,
        &.{},
        Poster.post,
        &poster,
        2,
        Fault.inject,
        &fault,
    );
    defer store.deinit();

    try store.submitPut("discarded", "value", Probe.callback, &probe);
    while (probe.calls == 0) {
        poster.drain();
        std.Thread.yield() catch {};
    }
    poster.drain();
    try std.testing.expect(probe.saw_failure);
    try std.testing.expectEqual(@as(usize, 1), fault.calls);
    try std.testing.expectError(error.Closed, store.submitPut("rejected", "value", Probe.callback, &probe));
    var reopened = try kvstore.Store.open(std.testing.allocator, path, &.{});
    defer reopened.close();
    try std.testing.expect(!(try reopened.exists("discarded")));
}

test "async worker continues after an operation error" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 2);
    defer store.deinit();

    const Probe = struct {
        calls: usize = 0,
        errors: usize = 0,
        puts: usize = 0,

        fn callback(context: ?*anyopaque, completion: *const async_kvstore.Completion) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.calls += 1;
            switch (completion.result) {
                .err => |err| {
                    if (err == error.InvalidLimit) self.errors += 1;
                },
                .ok => {
                    if (completion.kind == .put) self.puts += 1;
                },
                else => {},
            }
        }
    };
    var probe = Probe{};
    try store.submitScan("prefix", null, 0, 0, Probe.callback, &probe);
    try store.submitPut("key", "value", Probe.callback, &probe);
    while (probe.calls < 2) {
        poster.drain();
        std.Thread.yield() catch {};
    }
    poster.drain();

    try std.testing.expectEqual(@as(usize, 2), probe.calls);
    try std.testing.expectEqual(@as(usize, 1), probe.errors);
    try std.testing.expectEqual(@as(usize, 1), probe.puts);
}

const ResultProbe = struct {
    callback_thread: usize = 0,
    put_ok: bool = false,
    value_ok: bool = false,
    deleted_ok: bool = false,
    page_ok: bool = false,
    calls: usize = 0,

    fn callback(context: ?*anyopaque, completion: *const async_kvstore.Completion) void {
        const self: *ResultProbe = @ptrCast(@alignCast(context.?));
        self.callback_thread = std.Thread.getCurrentId();
        self.calls += 1;
        switch (completion.kind) {
            .put => self.put_ok = switch (completion.result) {
                .ok => true,
                else => false,
            },
            .get => self.value_ok = switch (completion.result) {
                .value => |value| value != null and std.mem.eql(u8, value.?, "value"),
                else => false,
            },
            .delete => self.deleted_ok = switch (completion.result) {
                .deleted => |deleted| deleted,
                else => false,
            },
            .scan => self.page_ok = switch (completion.result) {
                .page => |page| page.entries.len == 1 and
                    std.mem.eql(u8, page.entries[0].key, "prefix/key") and
                    std.mem.eql(u8, page.entries[0].value, "value"),
                else => false,
            },
            .batch => {},
        }
    }
};

test "async completions deliver owned get and scan results on the host thread" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 8);
    defer store.deinit();

    var probe = ResultProbe{};
    const host_thread = std.Thread.getCurrentId();
    try store.submitPut("prefix/key", "value", ResultProbe.callback, &probe);
    try store.submitGet("prefix/key", ResultProbe.callback, &probe);
    try store.submitDelete("prefix/key", ResultProbe.callback, &probe);
    try store.submitPut("prefix/key", "value", ResultProbe.callback, &probe);
    try store.submitScan("prefix", null, 4, 0, ResultProbe.callback, &probe);
    while (probe.calls < 5) {
        poster.drain();
        std.Thread.yield() catch {};
    }
    poster.drain();

    try std.testing.expectEqual(host_thread, probe.callback_thread);
    try std.testing.expect(probe.put_ok);
    try std.testing.expect(probe.value_ok);
    try std.testing.expect(probe.deleted_ok);
    try std.testing.expect(probe.page_ok);
}

const RejectingPoster = struct {
    calls: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),

    fn post(context: ?*anyopaque, completion: async_kvstore.Completion) bool {
        _ = completion;
        const self: *RejectingPoster = @ptrCast(@alignCast(context.?));
        _ = self.calls.fetchAdd(1, .monotonic);
        return false;
    }
};

test "rejected host posts release operation-owned completion results" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = RejectingPoster{};
    var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, RejectingPoster.post, &poster, 2);
    try store.submitPut("key", "value", Poster.callback, &poster);
    try store.submitGet("key", Poster.callback, &poster);
    store.deinit();
    try std.testing.expectEqual(@as(usize, 2), poster.calls.load(.monotonic));
}

test "rejected host post closes the worker before accepting more work" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = RejectingPoster{};
    var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, RejectingPoster.post, &poster, 2);
    defer store.deinit();

    try store.submitPut("key", "value", Poster.callback, &poster);
    while (poster.calls.load(.acquire) == 0) std.Thread.yield() catch {};
    try std.testing.expectError(error.Closed, store.submitGet("key", Poster.callback, &poster));
}

test "rejected host post drains queued work without reopening admission" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = RejectingPoster{};
    var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, RejectingPoster.post, &poster, 3);

    try store.submitPut("first", "value", Poster.callback, &poster);
    try store.submitPut("second", "value", Poster.callback, &poster);
    while (poster.calls.load(.acquire) == 0) std.Thread.yield() catch {};
    try std.testing.expectError(error.Closed, store.submitPut("third", "value", Poster.callback, &poster));

    store.deinit();
    try std.testing.expectEqual(@as(usize, 2), poster.calls.load(.monotonic));
}

test "rejected host post releases its queued-byte reservation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var rejecting = RejectingPoster{};
    var callback_owner = Poster{ .allocator = std.testing.allocator };
    defer callback_owner.deinit();
    var store = try async_kvstore.AsyncStore.initWithLimits(
        std.testing.allocator,
        path,
        &.{},
        RejectingPoster.post,
        &rejecting,
        2,
        5,
    );

    try store.submitPut("k", "1234", Poster.callback, &callback_owner);
    while (true) {
        while (!store.mutex.tryLock()) std.atomic.spinLoopHint();
        const dropped = store.dropped_count != 0;
        store.mutex.unlock();
        if (dropped) break;
        std.Thread.yield() catch {};
    }
    while (true) {
        while (!store.mutex.tryLock()) std.atomic.spinLoopHint();
        const reserved = store.queued_bytes;
        store.mutex.unlock();
        if (reserved == 5) break;
        std.Thread.yield() catch {};
    }
    store.drainDropped();
    while (!store.mutex.tryLock()) std.atomic.spinLoopHint();
    const remaining = store.queued_bytes;
    store.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 0), remaining);
    store.deinit();
}

test "cancelling an accepted completion releases bytes for later work" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.initWithLimits(std.testing.allocator, path, &.{}, Poster.post, &poster, 2, 5);
    defer store.deinit();

    try store.submitPut("k", "1234", Poster.callback, &poster);
    while (!poster.hasCompletions()) std.Thread.yield() catch {};
    while (!store.mutex.tryLock()) std.atomic.spinLoopHint();
    const reserved_before_cancel = store.queued_bytes;
    store.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 5), reserved_before_cancel);

    while (!poster.mutex.tryLock()) std.atomic.spinLoopHint();
    var completion = poster.completions.orderedRemove(0);
    poster.mutex.unlock();
    completion.deinit();

    while (!store.mutex.tryLock()) std.atomic.spinLoopHint();
    const remaining = store.queued_bytes;
    store.mutex.unlock();
    try std.testing.expectEqual(@as(usize, 0), remaining);
    try store.submitPut("z", "1234", Poster.callback, &poster);
}

test "deinit defers storage release until accepted completion is released" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.initWithLimits(std.testing.allocator, path, &.{}, Poster.post, &poster, 1, 5);

    try store.submitPut("k", "1234", Poster.callback, &poster);
    while (!poster.hasCompletions()) std.Thread.yield() catch {};

    store.deinit();
    try std.testing.expectEqual(@as(usize, 1), poster.completions.items.len);
    poster.drain();
    store.deinit();
}

test "batch payloads consume and release queued-byte reservations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.initWithLimits(std.testing.allocator, path, &.{}, Poster.post, &poster, 2, 3);
    defer store.deinit();

    try store.submitBatch(&.{.{ .put = .{ .key = "a", .value = "12" } }}, Poster.callback, &poster);
    while (!poster.hasCompletions()) std.Thread.yield() catch {};
    try std.testing.expectError(
        error.QueuedBytesFull,
        store.submitBatch(&.{.{ .put = .{ .key = "ab", .value = "12" } }}, Poster.callback, &poster),
    );
    poster.drain();
    try store.submitBatch(&.{.{ .put = .{ .key = "ab", .value = "1" } }}, Poster.callback, &poster);
    while (poster.callback_count.load(.monotonic) < 2) {
        poster.drain();
        std.Thread.yield() catch {};
    }
}

test "async store deinit is idempotent" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 1);
    store.deinit();
    store.deinit();
}

test "async worker rejects startup failure without accepting work" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "missing", "async.db" });
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();

    try std.testing.expectError(
        error.InvalidPath,
        async_kvstore.AsyncStore.init(
            std.testing.allocator,
            path,
            &.{.{ .version = 1, .apply = noopMigration }},
            Poster.post,
            &poster,
            2,
        ),
    );
    try std.testing.expectEqual(@as(usize, 0), poster.completions.items.len);
}

test "async worker startup failure releases adapter allocations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "missing", "async.db" });
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();

    var gpa = std.heap.DebugAllocator(.{}){};
    const result = async_kvstore.AsyncStore.init(
        gpa.allocator(),
        path,
        &.{.{ .version = 1, .apply = noopMigration }},
        Poster.post,
        &poster,
        2,
    );
    try std.testing.expectError(error.InvalidPath, result);
    try std.testing.expectEqual(std.heap.Check.ok, gpa.deinit());
}

test "async worker rejects zero queue capacity before startup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();

    try std.testing.expectError(
        error.InvalidLimit,
        async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 0),
    );
    try std.testing.expectEqual(@as(usize, 0), poster.completions.items.len);
}

test "async worker close is idempotent before deinit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 2);
    store.close();
    store.close();
    try std.testing.expectError(error.Closed, store.submitPut("key", "value", Poster.callback, &poster));
    store.deinit();
}

test "async queued byte budgets are independent and reusable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();
    var store = try async_kvstore.AsyncStore.initWithLimits(std.testing.allocator, path, &.{}, Poster.post, &poster, 4, 64);
    defer store.deinit();
    var tenant_a = async_kvstore.QueueBudget.init(3);
    var tenant_b = async_kvstore.QueueBudget.init(3);

    poster.hold_post.store(true, .release);
    try store.submitPutWithBudget("a", "x", Poster.callback, &poster, &tenant_a);
    while (!poster.post_entered.load(.acquire)) std.Thread.yield() catch {};
    try std.testing.expectError(error.QueuedBytesFull, store.submitPutWithBudget("b", "x", Poster.callback, &poster, &tenant_a));
    try store.submitPutWithBudget("b", "x", Poster.callback, &poster, &tenant_b);
    poster.hold_post.store(false, .release);
    while (poster.callback_count.load(.monotonic) < 2) {
        poster.drain();
        std.Thread.yield() catch {};
    }
    try store.submitPutWithBudget("c", "x", Poster.callback, &poster, &tenant_a);
    while (poster.callback_count.load(.monotonic) < 3) {
        poster.drain();
        std.Thread.yield() catch {};
    }
}

test "async store repeated deinit remains safe beyond tombstone capacity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try databasePath(&tmp);
    defer std.testing.allocator.free(path);
    var poster = Poster{ .allocator = std.testing.allocator };
    defer poster.deinit();

    var index: usize = 0;
    while (index < 4100) : (index += 1) {
        var store = try async_kvstore.AsyncStore.init(std.testing.allocator, path, &.{}, Poster.post, &poster, 1);
        store.deinit();
        store.deinit();
    }
}
