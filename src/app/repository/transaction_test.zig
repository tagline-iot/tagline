const std = @import("std");

const db_mod = @import("../../lib/db.zig");
const sqlite = @import("../../lib/db/sqlite.zig");
const migrations = @import("../migrations.zig");
const kv_repository = @import("impl/kv_repository.zig");
const outbox_repository = @import("impl/outbox_repository.zig");
const app_transaction = @import("transaction.zig");

const Transaction = app_transaction.Transaction;

const Fixture = struct {
    db: *db_mod.Db,
    path: []u8,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(directory);
        const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "atomic.db" });
        tmp.cleanup();
        const db = try sqlite.create(std.testing.allocator, path);
        errdefer std.testing.allocator.free(path);
        try migrations.run(db);
        return .{ .db = db, .path = path };
    }

    fn deinit(self: *Fixture) void {
        self.db.destroy();
        std.testing.allocator.free(self.path);
    }
};

fn commitFault(_: ?*anyopaque, _: db_mod.FaultPoint) anyerror!void {
    return error.InjectedCommitFailure;
}

fn countRows(db: *db_mod.Db, table: []const u8) !i64 {
    var sql: [64]u8 = undefined;
    const query = try std.fmt.bufPrint(&sql, "SELECT COUNT(*) FROM {s};", .{table});
    const stmt = try db.prepare(query);
    defer stmt.deinit();
    try stmt.expectRow();
    return stmt.readInt64(0);
}

fn enqueueInput(payload: []const u8) outbox_repository.EnqueueInput {
    return enqueueInputWithId("event-1", payload);
}

fn enqueueInputWithId(event_id: []const u8, payload: []const u8) outbox_repository.EnqueueInput {
    return .{
        .event_id = event_id,
        .destination = "mqtt",
        .event_type = "kv.updated",
        .aggregate_id = "aggregate-1",
        .payload = payload,
        .available_at_ms = 10,
        .created_at_ms = 10,
    };
}

test "KV transaction commits binary mutation and outbox atomically across reopen" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const key = [_]u8{ 0xff, 0x00, 0x7f };
    const value = [_]u8{ 0x01, 0x00, 0xfe };
    const payload = [_]u8{ 0x80, 0x00, 0x02 };
    var transaction = try Transaction.begin(fixture.db);
    try transaction.put(&key, &value);
    try transaction.enqueue(enqueueInput(&payload));
    try transaction.commit();
    try std.testing.expectError(error.TransactionNotActive, transaction.put("key", "value"));

    var empty_payload = try Transaction.begin(fixture.db);
    try empty_payload.enqueue(enqueueInputWithId("event-empty", &.{}));
    try empty_payload.commit();

    var stored = (try kv_repository.Repository.init(fixture.db).get(std.testing.allocator, &key)).?;
    try std.testing.expectEqualSlices(u8, &value, stored);
    std.testing.allocator.free(stored);
    try std.testing.expectEqual(@as(i64, 2), try countRows(fixture.db, "outbox"));
    fixture.db.destroy();
    fixture.db = try sqlite.create(std.testing.allocator, fixture.path);
    try migrations.run(fixture.db);
    stored = (try kv_repository.Repository.init(fixture.db).get(std.testing.allocator, &key)).?;
    defer std.testing.allocator.free(stored);
    try std.testing.expectEqualSlices(u8, &value, stored);
    const payload_stmt = try fixture.db.prepare("SELECT payload FROM outbox WHERE event_id = 'event-1';");
    defer payload_stmt.deinit();
    try payload_stmt.expectRow();
    try std.testing.expectEqualSlices(u8, &payload, payload_stmt.readBlob(0).?);
    const empty_payload_stmt = try fixture.db.prepare("SELECT payload FROM outbox WHERE event_id = 'event-empty';");
    defer empty_payload_stmt.deinit();
    try empty_payload_stmt.expectRow();
    try std.testing.expectEqual(@as(usize, 0), empty_payload_stmt.readBlob(0).?.len);
}

test "KV transaction rollback and operation failures leave both aggregates unchanged" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const key = [_]u8{0x00};
    var transaction = try Transaction.begin(fixture.db);
    try transaction.put(&key, &[_]u8{0x01});
    try transaction.enqueue(enqueueInput(&[_]u8{0x02}));
    transaction.rollback();
    try std.testing.expectEqual(@as(i64, 0), try countRows(fixture.db, "kv_entries"));
    try std.testing.expectEqual(@as(i64, 0), try countRows(fixture.db, "outbox"));

    var first = try Transaction.begin(fixture.db);
    try first.enqueue(enqueueInput(&[_]u8{0x03}));
    try first.commit();
    var duplicate = try Transaction.begin(fixture.db);
    try duplicate.put(&key, &[_]u8{0x04});
    try std.testing.expectError(error.SqliteStepFailed, duplicate.enqueue(enqueueInput(&[_]u8{0x05})));
    duplicate.rollback();
    try std.testing.expectEqual(@as(i64, 0), try countRows(fixture.db, "kv_entries"));
    try std.testing.expectEqual(@as(i64, 1), try countRows(fixture.db, "outbox"));

    fixture.db.destroy();
    fixture.db = try sqlite.create(std.testing.allocator, fixture.path);
    try migrations.run(fixture.db);
    try std.testing.expectEqual(@as(i64, 0), try countRows(fixture.db, "kv_entries"));
    try std.testing.expectEqual(@as(i64, 1), try countRows(fixture.db, "outbox"));
    try std.testing.expect((try kv_repository.Repository.init(fixture.db).get(std.testing.allocator, &key)) == null);
    const committed_event = try fixture.db.prepare("SELECT payload FROM outbox WHERE event_id = 'event-1';");
    defer committed_event.deinit();
    try committed_event.expectRow();
    try std.testing.expectEqualSlices(u8, &[_]u8{0x03}, committed_event.readBlob(0).?);
    const failed_event = try fixture.db.prepare("SELECT COUNT(*) FROM outbox WHERE event_id = 'event-1' AND payload = X'05';");
    defer failed_event.deinit();
    try failed_event.expectRow();
    try std.testing.expectEqual(@as(i64, 0), failed_event.readInt64(0));
}

test "KV transaction commit fault rolls back and permits a subsequent transaction" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var transaction = try Transaction.begin(fixture.db);
    try transaction.put("key", "value");
    try transaction.enqueue(enqueueInput("payload"));
    try std.testing.expectError(error.InjectedCommitFailure, transaction.commitWithFault(commitFault, null));
    try std.testing.expectError(error.TransactionNotActive, transaction.commit());
    try std.testing.expectEqual(@as(i64, 0), try countRows(fixture.db, "kv_entries"));
    try std.testing.expectEqual(@as(i64, 0), try countRows(fixture.db, "outbox"));

    fixture.db.destroy();
    fixture.db = try sqlite.create(std.testing.allocator, fixture.path);
    try migrations.run(fixture.db);
    try std.testing.expectEqual(@as(i64, 0), try countRows(fixture.db, "kv_entries"));
    try std.testing.expectEqual(@as(i64, 0), try countRows(fixture.db, "outbox"));
    try std.testing.expect((try kv_repository.Repository.init(fixture.db).get(std.testing.allocator, "key")) == null);

    var subsequent = try Transaction.begin(fixture.db);
    try subsequent.put("next", "value");
    try subsequent.commit();
    try std.testing.expectEqual(@as(i64, 1), try countRows(fixture.db, "kv_entries"));
}
