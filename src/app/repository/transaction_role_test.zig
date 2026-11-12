const std = @import("std");

const db_mod = @import("../../lib/db.zig");
const sqlite = @import("../../lib/db/sqlite.zig");
const migrations = @import("../migrations.zig");
const kv_repository = @import("impl/kv_repository.zig");
const outbox_repository = @import("impl/outbox_repository.zig");
const app_transaction = @import("transaction.zig");

fn countRows(db: *db_mod.Db, table: []const u8) !i64 {
    var sql: [64]u8 = undefined;
    const query = try std.fmt.bufPrint(&sql, "SELECT COUNT(*) FROM {s};", .{table});
    const statement = try db.prepare(query);
    defer statement.deinit();
    try statement.expectRow();
    return statement.readInt64(0);
}

fn event(event_id: []const u8, payload: []const u8) outbox_repository.EnqueueInput {
    return .{
        .event_id = event_id,
        .destination = "test",
        .event_type = "kv.changed",
        .aggregate_id = "binary-key",
        .payload = payload,
        .available_at_ms = 1,
        .created_at_ms = 1,
    };
}

test "KV transaction rollback stays absent after reopen and finalization is terminal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "rollback-reopen.db" });
    defer std.testing.allocator.free(path);

    var db = try sqlite.create(std.testing.allocator, path);
    try migrations.run(db);

    const key = [_]u8{ 0xff, 0x00, 0x01 };
    const value = [_]u8{ 0x80, 0x00, 0xfe };
    const payload = [_]u8{ 0x01, 0x00, 0xff };
    var transaction = try app_transaction.Transaction.begin(db);
    try transaction.put(&key, &value);
    try transaction.enqueue(event("rolled-back", &payload));
    transaction.rollback();
    transaction.rollback();
    try std.testing.expectError(error.TransactionNotActive, transaction.put(&key, &value));
    try std.testing.expectError(error.TransactionNotActive, transaction.commit());
    try std.testing.expectEqual(@as(i64, 0), try countRows(db, "kv_entries"));
    try std.testing.expectEqual(@as(i64, 0), try countRows(db, "outbox"));
    db.destroy();

    db = try sqlite.create(std.testing.allocator, path);
    try migrations.run(db);
    try std.testing.expectEqual(@as(i64, 0), try countRows(db, "kv_entries"));
    try std.testing.expectEqual(@as(i64, 0), try countRows(db, "outbox"));

    var committed = try app_transaction.Transaction.begin(db);
    try committed.put(&key, &value);
    try committed.commit();
    try std.testing.expectError(error.TransactionNotActive, committed.commit());
    committed.rollback();

    var followup = try app_transaction.Transaction.begin(db);
    try followup.put("follow-up", "value");
    try followup.commit();
    const stored = (try kv_repository.Repository.init(db).get(std.testing.allocator, &key)).?;
    defer std.testing.allocator.free(stored);
    try std.testing.expectEqualSlices(u8, &value, stored);
    db.destroy();
}
