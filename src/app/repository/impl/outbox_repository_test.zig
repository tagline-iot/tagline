const std = @import("std");

const dbstore = @import("../../../lib/db/dbstore.zig");
const migrations = @import("../../migrations.zig");
const Repository = @import("outbox_repository.zig").Repository;
const max_batch_size = @import("outbox_repository.zig").max_batch_size;
const max_retention_batch_size = @import("outbox_repository.zig").max_retention_batch_size;

const TestDb = struct {
    db: *@import("../../../lib/db.zig").Db,
    path: []u8,

    fn open(tmp: *std.testing.TmpDir) !TestDb {
        const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(directory);
        const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "outbox.db" });
        errdefer std.testing.allocator.free(path);
        const db = try dbstore.create(std.testing.allocator, path);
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
    try stmt.bindText(1, event_id);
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
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES " ++
            "('tenant-a', 'z', 'mqtt', 'update', 'a', X'', 10, 20)," ++
            "('tenant-a', 'a', 'mqtt', 'update', 'a', X'01', 10, 20)," ++
            "('tenant-a', 'old', 'mqtt', 'update', 'a', X'', 10, 10)," ++
            "('tenant-a', 'future', 'mqtt', 'update', 'a', X'03', 11, 1);",
    );

    var batch = try Repository.init(fixture.db).claimReady(std.testing.allocator, "tenant-a", 10, max_batch_size, 25);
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
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES" ++
            "('tenant-a', 'one', 'mqtt', 'update', 'aggregate-one', X'0102', 0, 0)," ++
            "('tenant-a', 'two', 'http', 'delete', 'aggregate-two', X'0304', 0, 1);",
    );

    var batch = try Repository.init(fixture.db).claimReady(std.testing.allocator, "tenant-a", 0, 2, 10);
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
    try fixture.db.exec("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', 'event', 'mqtt', 'update', 'a', X'01', 0, 0);");

    const repository = Repository.init(fixture.db);
    var first = try repository.claimReady(std.testing.allocator, "tenant-a", 10, 1, 10);
    defer first.deinit(std.testing.allocator);
    const token = try std.testing.allocator.dupe(u8, first.events[0].lease_token);
    defer std.testing.allocator.free(token);

    try std.testing.expect(!try repository.acknowledgeDelivered("tenant-a", "event", "wrong", 11));
    try std.testing.expect(!try repository.acknowledgeDelivered("tenant-a", "missing", token, 11));
    var still_processing = try state(fixture.db, "event");
    defer still_processing.deinit();
    try std.testing.expectEqualStrings("processing", still_processing.state);
    try std.testing.expectEqual(@as(i64, 20), still_processing.lease_expires_at_ms.?);

    try std.testing.expect(try repository.acknowledgeDelivered("tenant-a", "event", token, 11));
    var delivered = try state(fixture.db, "event");
    defer delivered.deinit();
    try std.testing.expectEqualStrings("delivered", delivered.state);
    try std.testing.expectEqual(@as(i64, 11), delivered.delivered_at_ms.?);
    try std.testing.expect(delivered.lease_token == null);
    try std.testing.expect(delivered.lease_expires_at_ms == null);
    try std.testing.expect(!try repository.acknowledgeDelivered("tenant-a", "event", token, 12));
    try std.testing.expectEqual(@as(usize, 0), try repository.recoverExpired("tenant-a", 100));
}

test "outbox recovery only resets processing rows at or before the boundary" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, state, available_at_ms, created_at_ms, lease_expires_at_ms, lease_token) VALUES " ++
            "('tenant-a', 'before', 'mqtt', 'update', 'a', X'01', 'processing', 0, 0, 9, 'before-token')," ++
            "('tenant-a', 'exact', 'mqtt', 'update', 'a', X'02', 'processing', 0, 1, 10, 'exact-token')," ++
            "('tenant-a', 'after', 'mqtt', 'update', 'a', X'03', 'processing', 0, 2, 11, 'after-token')," ++
            "('tenant-a', 'pending', 'mqtt', 'update', 'a', X'04', 'pending', 0, 3, NULL, NULL)," ++
            "('tenant-a', 'delivered', 'mqtt', 'update', 'a', X'05', 'delivered', 0, 4, 1, 'delivered-token')," ++
            "('tenant-a', 'dead', 'mqtt', 'update', 'a', X'06', 'dead', 0, 5, 1, 'dead-token');",
    );

    const count = try Repository.init(fixture.db).recoverExpired("tenant-a", 10);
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
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, state, available_at_ms, created_at_ms, lease_expires_at_ms, lease_token, delivered_at_ms) VALUES" ++
            "('tenant-a', 'expired', 'mqtt', 'update', 'a', X'01', 'processing', 0, 0, 10, 'old-token', 9);",
    );

    try std.testing.expectEqual(@as(usize, 1), try Repository.init(fixture.db).recoverExpired("tenant-a", 10));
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

    var empty = try repository.claimReady(std.testing.allocator, "tenant-a", 0, 1, 1);
    defer empty.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), empty.events.len);
    try std.testing.expectError(error.TimestampOverflow, repository.claimReady(std.testing.allocator, "tenant-a", std.math.maxInt(i64), 1, 1));
    try std.testing.expectError(error.InvalidLeaseDuration, repository.claimReady(std.testing.allocator, "tenant-a", 0, 1, -1));
    try std.testing.expectError(error.InvalidLeaseDuration, repository.claimReady(std.testing.allocator, "tenant-a", 0, 1, 86_400_001));
    try std.testing.expectError(error.InvalidBatchLimit, repository.claimReady(std.testing.allocator, "tenant-a", 0, 0, 1));
}

test "outbox lease survives reopen and claim recovers an expired row" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    const path = try std.testing.allocator.dupe(u8, fixture.path);
    defer std.testing.allocator.free(path);

    try fixture.db.exec("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', 'event', 'mqtt', 'update', 'a', X'0102', 0, 0);");
    const repository = Repository.init(fixture.db);
    var first = try repository.claimReady(std.testing.allocator, "tenant-a", 10, 1, 10);
    defer first.deinit(std.testing.allocator);
    const old_token = try std.testing.allocator.dupe(u8, first.events[0].lease_token);
    defer std.testing.allocator.free(old_token);
    fixture.close();

    var reopened = try dbstore.create(std.testing.allocator, path);
    defer reopened.destroy();
    try migrations.run(reopened);
    var second = try Repository.init(reopened).claimReady(std.testing.allocator, "tenant-a", 20, 1, 10);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), second.events.len);
    try std.testing.expect(!std.mem.eql(u8, old_token, second.events[0].lease_token));
    try std.testing.expectEqual(@as(i64, 1), second.events[0].attempts);
    try std.testing.expectEqual(@as(i64, 30), second.events[0].lease_expires_at_ms);
    var claimed = try state(reopened, "event");
    defer claimed.deinit();
    try std.testing.expectEqual(@as(i64, 2), claimed.attempts);
    try std.testing.expect(!try Repository.init(reopened).acknowledgeDelivered("tenant-a", "event", old_token, 21));
    try std.testing.expect(try Repository.init(reopened).acknowledgeDelivered("tenant-a", "event", second.events[0].lease_token, 21));
}

test "outbox claim allocation failure rolls back its lease" {
    var saw_failure = false;
    for (0..24) |fail_index| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var fixture = try TestDb.open(&tmp);
        defer fixture.close();
        try fixture.db.exec("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', 'event', 'mqtt', 'update', 'a', X'0102', 0, 0);");

        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const result = Repository.init(fixture.db).claimReady(failing.allocator(), "tenant-a", 0, 1, 10);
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

test "outbox retry and dead transitions are fenced and preserve attempts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', 'event', 'mqtt', 'update', 'a', X'01', 0, 0);");
    const repository = Repository.init(fixture.db);

    var batch = try repository.claimReady(std.testing.allocator, "tenant-a", 0, 1, 10);
    defer batch.deinit(std.testing.allocator);
    const event = batch.events[0];
    try std.testing.expect(!try repository.scheduleRetry("tenant-a", event.event_id, "stale", 20, "ignored"));
    try std.testing.expect(try repository.scheduleRetry("tenant-a", event.event_id, event.lease_token, 20, "temporary"));
    var retried = try state(fixture.db, "event");
    defer retried.deinit();
    try std.testing.expectEqualStrings("pending", retried.state);
    try std.testing.expectEqual(@as(i64, 1), retried.attempts);
    try std.testing.expect(retried.lease_token == null);
    const retry_row = try fixture.db.prepare("SELECT available_at_ms, last_error FROM outbox WHERE event_id = 'event';");
    defer retry_row.deinit();
    try retry_row.expectRow();
    try std.testing.expectEqual(@as(i64, 20), retry_row.readInt64(0));
    try std.testing.expectEqualStrings("temporary", retry_row.readText(1).?);

    var second = try repository.claimReady(std.testing.allocator, "tenant-a", 20, 1, 10);
    defer second.deinit(std.testing.allocator);
    try std.testing.expect(!try repository.deadLetter("tenant-a", second.events[0].event_id, "stale", "ignored"));

    // A worker that lost its lease must not be able to change the row after
    // recovery and a newer claim, for either retry or dead-letter outcomes.
    const stale_token = try std.testing.allocator.dupe(u8, second.events[0].lease_token);
    defer std.testing.allocator.free(stale_token);
    try std.testing.expectEqual(@as(usize, 1), try repository.recoverExpired("tenant-a", 30));
    var third = try repository.claimReady(std.testing.allocator, "tenant-a", 30, 1, 10);
    defer third.deinit(std.testing.allocator);
    try std.testing.expect(!try repository.scheduleRetry("tenant-a", third.events[0].event_id, stale_token, 40, "stale retry"));
    try std.testing.expect(!try repository.deadLetter("tenant-a", third.events[0].event_id, stale_token, "stale dead"));
    var active = try state(fixture.db, "event");
    defer active.deinit();
    try std.testing.expectEqualStrings("processing", active.state);
    try std.testing.expect(try repository.deadLetter("tenant-a", third.events[0].event_id, third.events[0].lease_token, "permanent"));
    var dead = try state(fixture.db, "event");
    defer dead.deinit();
    try std.testing.expectEqualStrings("dead", dead.state);
    try std.testing.expect(dead.lease_token == null);
    const diagnostic = try fixture.db.prepare("SELECT event_id, hex(payload), attempts, last_error FROM outbox WHERE event_id = 'event';");
    defer diagnostic.deinit();
    try diagnostic.expectRow();
    try std.testing.expectEqualStrings("event", diagnostic.readText(0).?);
    try std.testing.expectEqualStrings("01", diagnostic.readText(1).?);
    try std.testing.expectEqual(@as(i64, 3), diagnostic.readInt64(2));
    try std.testing.expectEqualStrings("permanent", diagnostic.readText(3).?);
    var not_claimable = try repository.claimReady(std.testing.allocator, "tenant-a", 100, 1, 10);
    defer not_claimable.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), not_claimable.events.len);
}

test "outbox retention is bounded and replay is explicit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, attempts, state, available_at_ms, created_at_ms, delivered_at_ms, last_error) VALUES " ++
            "('tenant-a', 'old', 'mqtt', 'update', 'a', X'01', 0, 'delivered', 0, 0, 9, NULL)," ++
            "('tenant-a', 'boundary', 'mqtt', 'update', 'a', X'02', 0, 'delivered', 0, 1, 10, NULL)," ++
            "('tenant-a', 'pending', 'mqtt', 'update', 'a', X'03', 0, 'pending', 0, 2, NULL, NULL)," ++
            "('tenant-a', 'dead', 'mqtt', 'update', 'a', X'04', 0, 'dead', 0, 3, NULL, 'bad')," ++
            "('tenant-a', 'exhausted', 'mqtt', 'update', 'a', X'05', 5, 'dead', 0, 4, NULL, 'exhausted');",
    );
    try fixture.db.exec("UPDATE outbox SET lease_expires_at_ms = 99, lease_token = 'stale-token', delivered_at_ms = 25 WHERE event_id = 'dead';");
    const repository = Repository.init(fixture.db);
    try std.testing.expectError(error.InvalidRetentionLimit, repository.retainDelivered("tenant-a", 10, 0));
    try std.testing.expectEqual(@as(usize, 1), try repository.retainDelivered("tenant-a", 10, max_retention_batch_size));
    var count = try fixture.db.prepare("SELECT COUNT(*) FROM outbox WHERE state = 'delivered';");
    defer count.deinit();
    try count.expectRow();
    try std.testing.expectEqual(@as(i64, 1), count.readInt64(0));
    const boundary = try fixture.db.prepare("SELECT COUNT(*) FROM outbox WHERE event_id = 'boundary';");
    defer boundary.deinit();
    try boundary.expectRow();
    try std.testing.expectEqual(@as(i64, 1), boundary.readInt64(0));
    const untouched = try fixture.db.prepare("SELECT COUNT(*) FROM outbox WHERE event_id IN ('pending', 'dead', 'exhausted');");
    defer untouched.deinit();
    try untouched.expectRow();
    try std.testing.expectEqual(@as(i64, 3), untouched.readInt64(0));
    try std.testing.expectEqual(@as(usize, 1), try repository.replayDead("tenant-a", 30, 1));
    var replayed = try state(fixture.db, "dead");
    defer replayed.deinit();
    try std.testing.expectEqualStrings("pending", replayed.state);
    try std.testing.expectEqual(@as(i64, 0), replayed.attempts);
    try std.testing.expect(replayed.lease_token == null);
    try std.testing.expect(replayed.lease_expires_at_ms == null);
    try std.testing.expect(replayed.delivered_at_ms == null);
    const replay_row = try fixture.db.prepare("SELECT event_id, hex(payload), available_at_ms, last_error FROM outbox WHERE event_id = 'dead';");
    defer replay_row.deinit();
    try replay_row.expectRow();
    try std.testing.expectEqualStrings("dead", replay_row.readText(0).?);
    try std.testing.expectEqualStrings("04", replay_row.readText(1).?);
    try std.testing.expectEqual(@as(i64, 30), replay_row.readInt64(2));
    try std.testing.expect(replay_row.columnType(3) == .null);

    var replayed_exhausted = try repository.claimReady(std.testing.allocator, "tenant-a", 30, 3, 10);
    defer replayed_exhausted.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), replayed_exhausted.events.len);
    try std.testing.expectEqualStrings("pending", replayed_exhausted.events[0].event_id);
    try std.testing.expectEqualStrings("dead", replayed_exhausted.events[1].event_id);
}

test "outbox dead events of one destination are listed and replayed alone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, attempts, state, available_at_ms, created_at_ms, delivered_at_ms, last_error) VALUES " ++
            "('tenant-a', 'l1', 'links:on-delete', 'on-delete', 'posts/p1', X'7B7D', 5, 'dead', 0, 1, NULL, 'busy')," ++
            "('tenant-a', 'l2', 'links:on-delete', 'on-delete', 'posts/p2', X'7B7D', 5, 'dead', 0, 2, NULL, NULL)," ++
            "('tenant-a', 'l3', 'links:on-delete', 'on-delete', 'posts/p3', X'7B7D', 0, 'pending', 0, 3, NULL, NULL)," ++
            "('tenant-a', 'f1', 'function:audit', 'http', 'audit', X'01', 5, 'dead', 0, 0, NULL, 'boom')," ++
            "('tenant-b', 'l9', 'links:on-delete', 'on-delete', 'posts/p9', X'7B7D', 5, 'dead', 0, 0, NULL, 'busy');",
    );
    const repository = Repository.init(fixture.db);
    const allocator = std.testing.allocator;
    const dead = try repository.listDeadFor(allocator, "tenant-a", "links:on-delete", 100);
    defer {
        for (dead) |*event| event.deinit(allocator);
        allocator.free(dead);
    }
    try std.testing.expectEqual(@as(usize, 2), dead.len);
    try std.testing.expectEqualStrings("l1", dead[0].event_id);
    try std.testing.expectEqualStrings("posts/p1", dead[0].aggregate_id);
    try std.testing.expectEqualStrings("{}", dead[0].payload);
    try std.testing.expectEqual(@as(i64, 5), dead[0].attempts);
    try std.testing.expectEqualStrings("busy", dead[0].last_error.?);
    try std.testing.expect(dead[1].last_error == null);

    // By id: a pending event, another destination's and another tenant's
    // are not touched.
    try std.testing.expectEqual(@as(usize, 1), try repository.replayDeadFor("tenant-a", "links:on-delete", &.{ "l1", "l3", "f1", "l9", "nothing" }, 30, 100));
    var replayed = try state(fixture.db, "l1");
    defer replayed.deinit();
    try std.testing.expectEqualStrings("pending", replayed.state);
    try std.testing.expectEqual(@as(i64, 0), replayed.attempts);
    // All of the destination's: only l2 is left.
    try std.testing.expectEqual(@as(usize, 1), try repository.replayDeadFor("tenant-a", "links:on-delete", null, 30, 100));
    try std.testing.expectEqual(@as(usize, 0), try repository.replayDeadFor("tenant-a", "links:on-delete", null, 30, 100));
    var function_event = try state(fixture.db, "f1");
    defer function_event.deinit();
    try std.testing.expectEqualStrings("dead", function_event.state);
    try std.testing.expectError(error.InvalidReplayLimit, repository.replayDeadFor("tenant-a", "links:on-delete", &.{ "a", "b" }, 30, 1));
    try std.testing.expectError(error.InvalidBatchLimit, repository.listDeadFor(allocator, "tenant-a", "links:on-delete", 0));
}

test "outbox queue depth counts only active delivery rows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, state, available_at_ms, created_at_ms) VALUES " ++
            "('tenant-a', 'pending', 'mqtt', 'update', 'a', X'01', 'pending', 0, 0)," ++
            "('tenant-a', 'dead', 'mqtt', 'update', 'a', X'02', 'dead', 0, 1)," ++
            "('tenant-a', 'delivered', 'mqtt', 'update', 'a', X'03', 'delivered', 0, 2);",
    );
    try std.testing.expectEqual(@as(usize, 1), try Repository.init(fixture.db).queueDepth("tenant-a"));
}

test "outbox tenant scope fences colliding event identities" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES " ++
            "('tenant-a', 'same-event', 'mqtt', 'update', 'same-aggregate', X'01', 0, 0)," ++
            "('tenant-b', 'same-event', 'mqtt', 'update', 'same-aggregate', X'02', 0, 0);",
    );
    const repository = Repository.init(fixture.db);
    var first = try repository.claimReady(std.testing.allocator, "tenant-a", 0, 1, 10);
    defer first.deinit(std.testing.allocator);
    var second = try repository.claimReady(std.testing.allocator, "tenant-b", 0, 1, 10);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &[_]u8{0x01}, first.events[0].payload);
    try std.testing.expectEqualSlices(u8, &[_]u8{0x02}, second.events[0].payload);
    try std.testing.expect(!try repository.acknowledgeDelivered("tenant-b", first.events[0].event_id, first.events[0].lease_token, 1));
    try std.testing.expect(try repository.acknowledgeDelivered("tenant-a", first.events[0].event_id, first.events[0].lease_token, 1));
    try std.testing.expect(try repository.acknowledgeDelivered("tenant-b", second.events[0].event_id, second.events[0].lease_token, 1));
}

test "outbox tenant scope fences retry and replay transitions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES " ++
            "('tenant-a', 'same-event', 'mqtt', 'update', 'same-aggregate', X'01', 0, 0)," ++
            "('tenant-b', 'same-event', 'mqtt', 'update', 'same-aggregate', X'02', 0, 0);",
    );
    const repository = Repository.init(fixture.db);
    var claimed = try repository.claimReady(std.testing.allocator, "tenant-a", 0, 1, 10);
    defer claimed.deinit(std.testing.allocator);
    const event = claimed.events[0];
    try std.testing.expect(!try repository.scheduleRetry("tenant-b", event.event_id, event.lease_token, 20, "wrong tenant"));
    try std.testing.expect(!try repository.deadLetter("tenant-b", event.event_id, event.lease_token, "wrong tenant"));
    var active = try fixture.db.prepare("SELECT state, attempts, available_at_ms FROM outbox WHERE tenant_id = 'tenant-a' AND event_id = 'same-event';");
    defer active.deinit();
    try active.expectRow();
    try std.testing.expectEqualStrings("processing", active.readText(0).?);
    try std.testing.expectEqual(@as(i64, 1), active.readInt64(1));
    try std.testing.expectEqual(@as(i64, 0), active.readInt64(2));

    try fixture.db.exec(
        "UPDATE outbox SET state = 'dead', attempts = 4, last_error = 'dead-a' WHERE tenant_id = 'tenant-a' AND event_id = 'same-event';" ++
            "UPDATE outbox SET state = 'dead', attempts = 5, last_error = 'dead-b' WHERE tenant_id = 'tenant-b' AND event_id = 'same-event';",
    );
    try std.testing.expectEqual(@as(usize, 1), try repository.replayDead("tenant-b", 30, 1));
    const replay = try fixture.db.prepare("SELECT tenant_id, state, attempts, hex(payload), last_error FROM outbox WHERE event_id = 'same-event' ORDER BY tenant_id;");
    defer replay.deinit();
    try replay.expectRow();
    try std.testing.expectEqualStrings("tenant-a", replay.readText(0).?);
    try std.testing.expectEqualStrings("dead", replay.readText(1).?);
    try std.testing.expectEqual(@as(i64, 4), replay.readInt64(2));
    try std.testing.expectEqualStrings("01", replay.readText(3).?);
    try std.testing.expectEqualStrings("dead-a", replay.readText(4).?);
    try replay.expectRow();
    try std.testing.expectEqualStrings("tenant-b", replay.readText(0).?);
    try std.testing.expectEqualStrings("pending", replay.readText(1).?);
    try std.testing.expectEqual(@as(i64, 0), replay.readInt64(2));
    try std.testing.expectEqualStrings("02", replay.readText(3).?);
    try std.testing.expect(replay.columnType(4) == .null);
    try std.testing.expect(replay.step() == .done);
}

test "outbox schema does not silently default a missing tenant" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();

    const columns = try fixture.db.prepare("PRAGMA table_info(outbox);");
    defer columns.deinit();
    var found_tenant = false;
    while (true) {
        switch (columns.step()) {
            .done => break,
            .other => return error.SqliteStepFailed,
            .row => {
                if (!std.mem.eql(u8, columns.readText(1).?, "tenant_id")) continue;
                found_tenant = true;
                try std.testing.expectEqual(@as(i64, 1), columns.readInt(3));
                try std.testing.expect(columns.columnType(4) == .null);
            },
        }
    }
    try std.testing.expect(found_tenant);
    try std.testing.expectError(error.SqliteExecFailed, fixture.db.exec("INSERT INTO outbox(event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('missing-tenant', 'mqtt', 'update', 'aggregate', X'01', 0, 0);"));
}

test "outbox tenant-required migration preserves rows from the compatibility schema" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "legacy-outbox.db" });
    defer std.testing.allocator.free(path);
    const db = try dbstore.create(std.testing.allocator, path);
    defer db.destroy();

    try db.exec(
        "CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY, name TEXT NOT NULL, applied_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);" ++
            "INSERT INTO schema_migrations(version, name) VALUES(1, 'users'), (2, 'tenants'), (3, 'outbox');" ++
            "CREATE TABLE outbox (tenant_id TEXT NOT NULL DEFAULT 'tenant-a', event_id TEXT NOT NULL PRIMARY KEY, destination TEXT NOT NULL, event_type TEXT NOT NULL, aggregate_id TEXT NOT NULL, payload BLOB NOT NULL, state TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0, available_at_ms INTEGER NOT NULL, created_at_ms INTEGER NOT NULL, lease_expires_at_ms INTEGER, lease_token TEXT, delivered_at_ms INTEGER, last_error TEXT);" ++
            "INSERT INTO outbox(event_id, destination, event_type, aggregate_id, payload, attempts, state, available_at_ms, created_at_ms, lease_token) VALUES('legacy-event', 'mqtt', 'updated', 'aggregate', X'00FF10', 2, 'processing', 10, 11, 'legacy-token');",
    );

    try migrations.run(db);

    const row = try db.prepare("SELECT tenant_id, event_id, hex(payload), attempts, state, lease_token FROM outbox;");
    defer row.deinit();
    try row.expectRow();
    try std.testing.expectEqualStrings("tenant-a", row.readText(0).?);
    try std.testing.expectEqualStrings("legacy-event", row.readText(1).?);
    try std.testing.expectEqualStrings("00FF10", row.readText(2).?);
    try std.testing.expectEqual(@as(i64, 2), row.readInt64(3));
    try std.testing.expectEqualStrings("processing", row.readText(4).?);
    try std.testing.expectEqualStrings("legacy-token", row.readText(5).?);
    try std.testing.expect(row.step() == .done);
}

test "outbox bounded claim caps a multi-row batch at remaining capacity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES " ++
            "('tenant-a', 'one', 'mqtt', 'update', 'a', X'01', 0, 0)," ++
            "('tenant-a', 'two', 'mqtt', 'update', 'a', X'02', 0, 1)," ++
            "('tenant-a', 'three', 'mqtt', 'update', 'a', X'03', 0, 2);",
    );
    const repository = Repository.init(fixture.db);

    var first = try repository.claimReadyBounded(std.testing.allocator, "tenant-a", 0, 10, 10, 4);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), first.events.len);
    try std.testing.expectEqual(@as(usize, 3), try repository.queueDepth("tenant-a"));
}
