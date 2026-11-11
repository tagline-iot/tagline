const std = @import("std");

const sqlite = @import("../../../lib/db/sqlite.zig");
const migrations = @import("../../migrations.zig");
const Repository = @import("outbox_repository.zig").Repository;
const max_batch_size = @import("outbox_repository.zig").max_batch_size;

const TestDb = struct {
    db: *@import("../../../lib/db.zig").Db,
    path: []u8,

    fn open(tmp: *std.testing.TmpDir) !TestDb {
        const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(directory);
        const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "outbox.db" });
        errdefer std.testing.allocator.free(path);
        const db = try sqlite.create(std.testing.allocator, path);
        errdefer db.destroy();
        try migrations.run(db);
        return .{ .db = db, .path = path };
    }

    fn close(self: *TestDb) void {
        self.db.destroy();
        std.testing.allocator.free(self.path);
    }
};

const Snapshot = struct {
    state: []u8,
    attempts: i64,
    lease_token: ?[]u8,
    lease_expires_at_ms: ?i64,
    delivered_at_ms: ?i64,

    fn deinit(self: *Snapshot) void {
        std.testing.allocator.free(self.state);
        if (self.lease_token) |token| std.testing.allocator.free(token);
    }
};

fn state(db: *@import("../../../lib/db.zig").Db, event_id: []const u8) !Snapshot {
    const stmt = try db.prepare(
        "SELECT state, attempts, lease_token, lease_expires_at_ms, delivered_at_ms FROM outbox WHERE event_id = ?;",
    );
    defer stmt.deinit();
    stmt.bindText(1, event_id);
    try stmt.expectRow();
    const state_copy = try std.testing.allocator.dupe(u8, stmt.readText(0).?);
    errdefer std.testing.allocator.free(state_copy);
    const token_copy = if (stmt.columnType(2) == .null) null else try std.testing.allocator.dupe(u8, stmt.readText(2).?);
    errdefer if (token_copy) |token| std.testing.allocator.free(token);
    return .{
        .state = state_copy,
        .attempts = stmt.readInt64(1),
        .lease_token = token_copy,
        .lease_expires_at_ms = if (stmt.columnType(3) == .null) null else stmt.readInt64(3),
        .delivered_at_ms = if (stmt.columnType(4) == .null) null else stmt.readInt64(4),
    };
}

test "outbox claim orders every ready tie breaker and persists lease state" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();

    try fixture.db.exec(
        "INSERT INTO outbox(event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES " ++
            "('z', 'mqtt', 'update', 'a', X'', 10, 20)," ++
            "('a', 'mqtt', 'update', 'a', X'01', 10, 20)," ++
            "('old', 'mqtt', 'update', 'a', X'', 10, 10)," ++
            "('future', 'mqtt', 'update', 'a', X'03', 11, 1);",
    );

    var batch = try Repository.init(fixture.db).claimReady(std.testing.allocator, 10, max_batch_size, 25);
    defer batch.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), batch.events.len);
    try std.testing.expectEqualStrings("old", batch.events[0].event_id);
    try std.testing.expectEqualStrings("a", batch.events[1].event_id);
    try std.testing.expectEqualStrings("z", batch.events[2].event_id);
    try std.testing.expectEqual(@as(usize, 0), batch.events[0].payload.len);

    var claimed = try state(fixture.db, "old");
    defer claimed.deinit();
    try std.testing.expectEqualStrings("processing", claimed.state);
    try std.testing.expectEqual(@as(i64, 1), claimed.attempts);
    try std.testing.expectEqual(@as(i64, 35), claimed.lease_expires_at_ms.?);
    try std.testing.expectEqualStrings(batch.events[0].lease_token, claimed.lease_token.?);
    try std.testing.expectEqual(@as(usize, 32), batch.events[0].lease_token.len);
    try std.testing.expect(claimed.delivered_at_ms == null);
    var untouched = try state(fixture.db, "future");
    defer untouched.deinit();
    try std.testing.expectEqualStrings("pending", untouched.state);
    try std.testing.expectEqual(@as(i64, 0), untouched.attempts);
}

test "outbox claim returns independently owned event fields" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES" ++
            "('one', 'mqtt', 'update', 'aggregate-one', X'0102', 0, 0)," ++
            "('two', 'http', 'delete', 'aggregate-two', X'0304', 0, 1);",
    );

    var batch = try Repository.init(fixture.db).claimReady(std.testing.allocator, 0, 2, 10);
    defer batch.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), batch.events.len);

    batch.events[0].destination[0] = 'X';
    batch.events[0].event_type[0] = 'X';
    batch.events[0].aggregate_id[0] = 'X';
    batch.events[0].payload[0] = 0xff;
    try std.testing.expectEqualStrings("http", batch.events[1].destination);
    try std.testing.expectEqualStrings("delete", batch.events[1].event_type);
    try std.testing.expectEqualStrings("aggregate-two", batch.events[1].aggregate_id);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x03, 0x04 }, batch.events[1].payload);
}

test "outbox delivery fencing rejects wrong duplicate stale and unknown acknowledgements" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec("INSERT INTO outbox(event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('event', 'mqtt', 'update', 'a', X'01', 0, 0);");

    const repository = Repository.init(fixture.db);
    var first = try repository.claimReady(std.testing.allocator, 10, 1, 10);
    defer first.deinit(std.testing.allocator);
    const token = try std.testing.allocator.dupe(u8, first.events[0].lease_token);
    defer std.testing.allocator.free(token);

    try std.testing.expect(!try repository.acknowledgeDelivered("event", "wrong", 11));
    try std.testing.expect(!try repository.acknowledgeDelivered("missing", token, 11));
    var still_processing = try state(fixture.db, "event");
    defer still_processing.deinit();
    try std.testing.expectEqualStrings("processing", still_processing.state);
    try std.testing.expectEqual(@as(i64, 20), still_processing.lease_expires_at_ms.?);

    try std.testing.expect(try repository.acknowledgeDelivered("event", token, 11));
    var delivered = try state(fixture.db, "event");
    defer delivered.deinit();
    try std.testing.expectEqualStrings("delivered", delivered.state);
    try std.testing.expectEqual(@as(i64, 11), delivered.delivered_at_ms.?);
    try std.testing.expect(delivered.lease_token == null);
    try std.testing.expect(delivered.lease_expires_at_ms == null);
    try std.testing.expect(!try repository.acknowledgeDelivered("event", token, 12));
    try std.testing.expectEqual(@as(usize, 0), try repository.recoverExpired(100));
}

test "outbox recovery only resets processing rows at or before the boundary" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(event_id, destination, event_type, aggregate_id, payload, state, available_at_ms, created_at_ms, lease_expires_at_ms, lease_token) VALUES " ++
            "('before', 'mqtt', 'update', 'a', X'01', 'processing', 0, 0, 9, 'before-token')," ++
            "('exact', 'mqtt', 'update', 'a', X'02', 'processing', 0, 1, 10, 'exact-token')," ++
            "('after', 'mqtt', 'update', 'a', X'03', 'processing', 0, 2, 11, 'after-token')," ++
            "('pending', 'mqtt', 'update', 'a', X'04', 'pending', 0, 3, NULL, NULL)," ++
            "('delivered', 'mqtt', 'update', 'a', X'05', 'delivered', 0, 4, 1, 'delivered-token')," ++
            "('dead', 'mqtt', 'update', 'a', X'06', 'dead', 0, 5, 1, 'dead-token');",
    );

    const count = try Repository.init(fixture.db).recoverExpired(10);
    try std.testing.expectEqual(@as(usize, 2), count);
    for ([_][]const u8{ "before", "exact" }) |event_id| {
        var recovered = try state(fixture.db, event_id);
        defer recovered.deinit();
        try std.testing.expectEqualStrings("pending", recovered.state);
        try std.testing.expect(recovered.lease_token == null);
        try std.testing.expect(recovered.lease_expires_at_ms == null);
        try std.testing.expect(recovered.delivered_at_ms == null);
    }
    for ([_][]const u8{ "after", "pending", "delivered", "dead" }) |event_id| {
        var unchanged = try state(fixture.db, event_id);
        defer unchanged.deinit();
        try std.testing.expectEqualStrings(if (std.mem.eql(u8, event_id, "pending")) "pending" else if (std.mem.eql(u8, event_id, "delivered")) "delivered" else if (std.mem.eql(u8, event_id, "dead")) "dead" else "processing", unchanged.state);
    }
}

test "outbox recovery clears stale delivery metadata on expired processing rows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(event_id, destination, event_type, aggregate_id, payload, state, available_at_ms, created_at_ms, lease_expires_at_ms, lease_token, delivered_at_ms) VALUES" ++
            "('expired', 'mqtt', 'update', 'a', X'01', 'processing', 0, 0, 10, 'old-token', 9);",
    );

    try std.testing.expectEqual(@as(usize, 1), try Repository.init(fixture.db).recoverExpired(10));
    var recovered = try state(fixture.db, "expired");
    defer recovered.deinit();
    try std.testing.expectEqualStrings("pending", recovered.state);
    try std.testing.expect(recovered.lease_token == null);
    try std.testing.expect(recovered.lease_expires_at_ms == null);
    try std.testing.expect(recovered.delivered_at_ms == null);
}

test "outbox claim handles empty queues and rejects timestamp overflow" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    const repository = Repository.init(fixture.db);

    var empty = try repository.claimReady(std.testing.allocator, 0, 1, 1);
    defer empty.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), empty.events.len);
    try std.testing.expectError(error.TimestampOverflow, repository.claimReady(std.testing.allocator, std.math.maxInt(i64), 1, 1));
    try std.testing.expectError(error.InvalidLeaseDuration, repository.claimReady(std.testing.allocator, 0, 1, -1));
    try std.testing.expectError(error.InvalidLeaseDuration, repository.claimReady(std.testing.allocator, 0, 1, 86_400_001));
    try std.testing.expectError(error.InvalidBatchLimit, repository.claimReady(std.testing.allocator, 0, 0, 1));
}

test "outbox lease survives reopen and claim recovers an expired row" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    const path = try std.testing.allocator.dupe(u8, fixture.path);
    defer std.testing.allocator.free(path);

    try fixture.db.exec("INSERT INTO outbox(event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('event', 'mqtt', 'update', 'a', X'0102', 0, 0);");
    const repository = Repository.init(fixture.db);
    var first = try repository.claimReady(std.testing.allocator, 10, 1, 10);
    defer first.deinit(std.testing.allocator);
    const old_token = try std.testing.allocator.dupe(u8, first.events[0].lease_token);
    defer std.testing.allocator.free(old_token);
    fixture.close();

    var reopened = try sqlite.create(std.testing.allocator, path);
    defer reopened.destroy();
    try migrations.run(reopened);
    var second = try Repository.init(reopened).claimReady(std.testing.allocator, 20, 1, 10);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), second.events.len);
    try std.testing.expect(!std.mem.eql(u8, old_token, second.events[0].lease_token));
    try std.testing.expectEqual(@as(i64, 1), second.events[0].attempts);
    try std.testing.expectEqual(@as(i64, 30), second.events[0].lease_expires_at_ms);
    var claimed = try state(reopened, "event");
    defer claimed.deinit();
    try std.testing.expectEqual(@as(i64, 2), claimed.attempts);
    try std.testing.expect(!try Repository.init(reopened).acknowledgeDelivered("event", old_token, 21));
    try std.testing.expect(try Repository.init(reopened).acknowledgeDelivered("event", second.events[0].lease_token, 21));
}

test "outbox claim allocation failure rolls back its lease" {
    var saw_failure = false;
    for (0..24) |fail_index| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var fixture = try TestDb.open(&tmp);
        defer fixture.close();
        try fixture.db.exec("INSERT INTO outbox(event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('event', 'mqtt', 'update', 'a', X'0102', 0, 0);");

        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const result = Repository.init(fixture.db).claimReady(failing.allocator(), 0, 1, 10);
        if (result) |batch| {
            var owned = batch;
            owned.deinit(failing.allocator());
        } else |err| switch (err) {
            error.OutOfMemory => {
                saw_failure = true;
                var unchanged = try state(fixture.db, "event");
                defer unchanged.deinit();
                try std.testing.expectEqualStrings("pending", unchanged.state);
                try std.testing.expectEqual(@as(i64, 0), unchanged.attempts);
            },
            else => return err,
        }
    }
    try std.testing.expect(saw_failure);
}
