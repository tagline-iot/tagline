const std = @import("std");
const kvstore = @import("kvstore");

test "public root exports compile with SQLite FFI" {
    try std.testing.expectEqualStrings("zig-kvstore", kvstore.package_name);
    try std.testing.expectEqualStrings("0.1.0", kvstore.package_version);
    try std.testing.expect(kvstore.Store == kvstore.Store);
    try std.testing.expect(kvstore.sqliteVersion()[0] != 0);
}

test "public CRUD API owns reads, copies writes, and preserves binary keys" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "public-crud.db" });
    defer std.testing.allocator.free(path);

    var store = try kvstore.Store.open(std.testing.allocator, path, &.{});
    defer store.close();

    var mutable_key = [_]u8{ 0, 0xff, 0x01, 0x80 };
    var mutable_value = [_]u8{ 0x00, 0xfe, 0x02, 0x80 };
    try store.putRaw(&mutable_key, &mutable_value);
    @memset(&mutable_value, 0xaa);
    try std.testing.expect(try store.exists(&mutable_key));
    const copied = (try store.getRaw(std.testing.allocator, &mutable_key)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(copied);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0xfe, 0x02, 0x80 }, copied);

    mutable_key[0] = 0x7f;
    try std.testing.expect(!(try store.exists(&mutable_key)));
    try std.testing.expect(try store.exists(&[_]u8{ 0, 0xff, 0x01, 0x80 }));

    var too_small_storage: [1]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&too_small_storage);
    try std.testing.expectError(error.Sqlite, store.getRaw(fixed.allocator(), &[_]u8{ 0, 0xff, 0x01, 0x80 }));
    try std.testing.expect(try store.exists(&[_]u8{ 0, 0xff, 0x01, 0x80 }));
}

test "raw insert is create-only while raw put replaces and preserves versions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "raw-operation-names.db" });
    defer std.testing.allocator.free(path);

    var store = try kvstore.Store.open(std.testing.allocator, path, &.{});
    defer store.close();

    const key = [_]u8{ 0, 0xff };
    try store.insertRaw(&key, "first");
    try std.testing.expectEqual(@as(?u64, 1), try store.version(&key));
    try std.testing.expectError(error.Constraint, store.insertRaw(&key, "duplicate"));
    const unchanged = (try store.getRaw(std.testing.allocator, &key)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(unchanged);
    try std.testing.expectEqualSlices(u8, "first", unchanged);
    try std.testing.expectEqual(@as(?u64, 1), try store.version(&key));

    try store.putRaw(&key, &.{ 0, 1, 0xff });
    const replaced = (try store.getRaw(std.testing.allocator, &key)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(replaced);
    try std.testing.expectEqualSlices(u8, &.{ 0, 1, 0xff }, replaced);
    try std.testing.expectEqual(@as(?u64, 2), try store.version(&key));
    try std.testing.expect(try store.deleteRaw(&key));
    try std.testing.expect(!(try store.deleteRaw(&key)));
    try std.testing.expect((try store.getRaw(std.testing.allocator, &key)) == null);
}

test "raw transaction insert duplicate consumes the transaction" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "raw-transaction.db" });
    defer std.testing.allocator.free(path);

    var store = try kvstore.Store.open(std.testing.allocator, path, &.{});
    defer store.close();
    try store.insertRaw("existing", "before");

    var transaction = try store.beginTransaction();
    try std.testing.expectError(error.Constraint, transaction.insertRaw("existing", "after"));
    try std.testing.expectError(error.TransactionClosed, transaction.putRaw("new", "value"));
    const value = (try store.getRaw(std.testing.allocator, "existing")) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(value);
    try std.testing.expectEqualSlices(u8, "before", value);
}

test "public CRUD operations after close retain stable error behavior" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "closed-crud.db" });
    defer std.testing.allocator.free(path);

    var store = try kvstore.Store.open(std.testing.allocator, path, &.{});
    store.close();
    try std.testing.expectError(error.Sqlite, store.putRaw(&[_]u8{1}, &[_]u8{2}));
    try std.testing.expectError(error.Sqlite, store.getRaw(std.testing.allocator, &[_]u8{1}));
    try std.testing.expectError(error.Sqlite, store.deleteRaw(&[_]u8{1}));
    try std.testing.expectError(error.Sqlite, store.exists(&[_]u8{1}));
}

test "public transaction commits KV delete and outbox identity on one lifecycle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "public-transaction.db" });
    defer std.testing.allocator.free(path);

    var store = try kvstore.Store.open(std.testing.allocator, path, &.{});
    try store.putRaw("remove", "old");
    var event_id = [_]u8{ 'e', 'v', 'e', 'n', 't' };
    var transaction = try store.beginTransaction();
    try std.testing.expectEqual(true, try transaction.deleteRaw("remove"));
    try transaction.putRaw("created", "new");
    try transaction.enqueue(.{
        .tenant_id = "tenant-a",
        .event_id = &event_id,
        .destination = "mqtt",
        .event_type = "updated",
        .aggregate_id = "created",
        .payload = &[_]u8{ 0, 0xff },
    });
    event_id[0] = 'x';
    try transaction.commit();
    store.close();

    var reopened = try kvstore.Store.open(std.testing.allocator, path, &.{});
    defer reopened.close();
    try std.testing.expect(!(try reopened.exists("remove")));
    try std.testing.expect(try reopened.exists("created"));
    const stored_event = try reopened.getOutboxEvent(std.testing.allocator, "event") orelse return error.TestUnexpectedResult;
    var owned_event = stored_event;
    defer owned_event.deinit();
    try std.testing.expect(owned_event.available_at_ms >= 0);
    try std.testing.expectEqual(owned_event.available_at_ms, owned_event.created_at_ms);
    // The original event identity was copied before the caller changed its buffer.
    var duplicate = try reopened.beginTransaction();
    try std.testing.expectError(error.Constraint, duplicate.enqueue(.{
        .tenant_id = "tenant-a",
        .event_id = "event",
        .destination = "mqtt",
        .event_type = "updated",
        .aggregate_id = "created",
        .payload = &[_]u8{ 0, 0xff },
    }));
    try std.testing.expectError(error.TransactionClosed, duplicate.commit());
}

test "public transaction rollback and failed enqueue leave store reusable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "public-transaction-failure.db" });
    defer std.testing.allocator.free(path);

    var store = try kvstore.Store.open(std.testing.allocator, path, &.{});
    var rolled_back = try store.beginTransaction();
    try rolled_back.putRaw("rolled-back", "value");
    try rolled_back.enqueue(.{ .tenant_id = "tenant-a", .event_id = "rollback-event", .destination = "d", .event_type = "t", .aggregate_id = "a", .payload = &.{} });
    try rolled_back.rollback();
    try std.testing.expectError(error.TransactionClosed, rolled_back.rollback());
    try std.testing.expectError(error.TransactionClosed, rolled_back.commit());
    try std.testing.expectError(error.TransactionClosed, rolled_back.deleteRaw("after-rollback"));
    try std.testing.expect(!(try store.exists("rolled-back")));

    // Reusing the same event identity proves the rolled-back outbox row was not retained.
    var after_rollback = try store.beginTransaction();
    try after_rollback.enqueue(.{ .tenant_id = "tenant-a", .event_id = "rollback-event", .destination = "d", .event_type = "t", .aggregate_id = "a", .payload = &.{} });
    try after_rollback.commit();

    var failed = try store.beginTransaction();
    try failed.putRaw("failed", "value");
    try std.testing.expectError(error.Constraint, failed.enqueue(.{ .tenant_id = "tenant-a", .event_id = "rollback-event", .destination = "d", .event_type = "t", .aggregate_id = "a", .payload = &.{} }));
    try std.testing.expectError(error.TransactionClosed, failed.putRaw("after-failure", "nope"));
    try std.testing.expect(!(try store.exists("failed")));

    var active = try store.beginTransaction();
    try std.testing.expectError(error.TransactionActive, store.beginTransaction());
    try active.rollback();
    store.close();
}

const PublicCommitFault = struct {
    calls: usize = 0,

    fn inject(context: ?*anyopaque, point: kvstore.FaultPoint) kvstore.Error!void {
        if (point != .commit) return;
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        return error.FaultInjected;
    }
};

test "public transaction commit fault rolls back both sides and consumes handle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "public-transaction-fault.db" });
    defer std.testing.allocator.free(path);

    var fault = PublicCommitFault{};
    var store = try kvstore.Store.openWithFaultHook(std.testing.allocator, path, &.{}, PublicCommitFault.inject, &fault);
    var transaction = try store.beginTransaction();
    try transaction.putRaw("injected", "value");
    try transaction.enqueue(.{ .tenant_id = "tenant-a", .event_id = "injected-event", .destination = "d", .event_type = "t", .aggregate_id = "a", .payload = "payload" });
    try std.testing.expectError(error.FaultInjected, transaction.commit());
    try std.testing.expectEqual(@as(usize, 1), fault.calls);
    try std.testing.expectError(error.TransactionClosed, transaction.rollback());
    try std.testing.expect(!(try store.exists("injected")));

    store.close();

    // A fresh store can reuse the event identity after the injected rollback.
    var recovered_store = try kvstore.Store.open(std.testing.allocator, path, &.{});
    defer recovered_store.close();
    var recovered = try recovered_store.beginTransaction();
    try recovered.enqueue(.{ .tenant_id = "tenant-a", .event_id = "injected-event", .destination = "d", .event_type = "t", .aggregate_id = "a", .payload = "payload" });
    try recovered.commit();
    store.close();
}

test "public scans preserve binary boundaries, cursor ownership, and cleanup bounds" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "public-scans.db" });
    defer std.testing.allocator.free(path);

    var store = try kvstore.Store.open(std.testing.allocator, path, &.{});
    defer store.close();

    try store.putRaw(&[_]u8{0x10}, "exact-prefix");
    try store.putRaw(&[_]u8{ 0x10, 0x00 }, "zero");
    try store.putRaw(&[_]u8{ 0x10, 0x00, 0xff }, "nested");
    try store.putRaw(&[_]u8{ 0x10, 0x01 }, "next");
    try store.putRaw(&[_]u8{ 0x10, 0x02 }, "last");
    try store.putRaw(&[_]u8{0x11}, "outside");

    var first = try store.scan(std.testing.allocator, &[_]u8{ 0x10, 0x00 }, null, 1, 0);
    const first_cursor = first.cursor orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x10, 0x00 }, first.entries[0].key);
    try std.testing.expectEqualSlices(u8, "zero", first.entries[0].value);

    var second = try store.scan(std.testing.allocator, &[_]u8{ 0x10, 0x00 }, first_cursor, 1, 0);
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 1), second.entries.len);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x10, 0x00, 0xff }, second.entries[0].key);
    try std.testing.expect(second.cursor == null);
    first.deinit();

    var bounded = try store.scan(std.testing.allocator, &[_]u8{0x10}, null, 10, 0);
    defer bounded.deinit();
    try std.testing.expectEqual(@as(usize, 5), bounded.entries.len);
    try std.testing.expectEqualSlices(u8, &[_]u8{0x10}, bounded.entries[0].key);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x10, 0x02 }, bounded.entries[4].key);

    var empty_prefix = try store.scan(std.testing.allocator, &[_]u8{}, null, 10, 0);
    defer empty_prefix.deinit();
    try std.testing.expectEqual(@as(usize, 6), empty_prefix.entries.len);
    try std.testing.expectEqualSlices(u8, &[_]u8{0x11}, empty_prefix.entries[5].key);
    try std.testing.expectError(error.InvalidCursor, store.scan(std.testing.allocator, &[_]u8{0x10}, &[_]u8{0x11}, 1, 0));
    try std.testing.expectError(error.InvalidLimit, store.scan(std.testing.allocator, &[_]u8{0x10}, null, 0, 0));

    try store.putWithExpiry("expired-a", "a", 100);
    try store.putWithExpiry("expired-b", "b", 100);
    try store.putWithExpiry("live", "live", 200);
    try std.testing.expectEqual(@as(usize, 0), try store.cleanupExpired(100, 0));
    try std.testing.expectEqual(@as(usize, 1), try store.cleanupExpired(100, 1));
    try std.testing.expectEqual(@as(usize, 1), try store.cleanupExpired(100, 1));
    try std.testing.expectEqual(@as(usize, 0), try store.cleanupExpired(100, 1));
    try std.testing.expect(try store.existsAt("live", 199));
    try std.testing.expect(!(try store.existsAt("live", 200)));
}

test "a snapshot reads the database and its writes stay in memory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "snapshot.db" });
    defer std.testing.allocator.free(path);

    var store = try kvstore.Store.open(std.testing.allocator, path, &.{});
    defer store.close();
    try store.putRaw("real", "one");

    var snapshot = try kvstore.Store.openSnapshot(std.testing.allocator, path, 64 * 1024 * 1024);
    const seen = (try snapshot.getRaw(std.testing.allocator, "real")) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(seen);
    try std.testing.expectEqualStrings("one", seen);
    try snapshot.putRaw("real", "changed");
    try snapshot.putRaw("new", "value");
    snapshot.close();

    const kept = (try store.getRaw(std.testing.allocator, "real")) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(kept);
    try std.testing.expectEqualStrings("one", kept);
    try std.testing.expect(!(try store.exists("new")));

    try std.testing.expectError(error.TooLarge, kvstore.Store.openSnapshot(std.testing.allocator, path, 1024));
}
