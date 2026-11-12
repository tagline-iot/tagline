const std = @import("std");
const db_mod = @import("../lib/db.zig");

const Db = db_mod.Db;

/// Creates the application schema. Future LoRaWAN state is owned by the
/// external actor system rather than this process.
pub fn run(db: *Db) !void {
    var transaction = try db.beginTransaction();
    errdefer transaction.rollback();
    const tx = transaction.db();

    try tx.exec("CREATE TABLE IF NOT EXISTS schema_migrations (version INTEGER PRIMARY KEY, name TEXT NOT NULL, applied_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);");

    if (try currentVersion(tx) < 1) {
        try tx.exec(
            "CREATE TABLE users (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL UNIQUE, password_hash TEXT NOT NULL, email TEXT NOT NULL DEFAULT '', send_alerts INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP, updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);" ++
                "CREATE TABLE user_scopes (user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE, scope TEXT NOT NULL, PRIMARY KEY(user_id, scope));",
        );
        const stmt = try tx.prepare("INSERT INTO schema_migrations(version, name) VALUES(1, 'users');");
        defer stmt.deinit();
        try stmt.expectDone();
    }

    if (try currentVersion(tx) < 2) {
        try tx.exec(
            "CREATE TABLE IF NOT EXISTS tenants (" ++
                "tenant_id TEXT PRIMARY KEY, display_name TEXT NOT NULL, database_path TEXT NOT NULL UNIQUE, " ++
                "status TEXT NOT NULL CHECK (status IN ('active', 'disabled', 'migrating', 'quarantined')), " ++
                "schema_version INTEGER NOT NULL, created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL);" ++
                "CREATE TABLE IF NOT EXISTS device_routes (" ++
                "dev_eui BLOB NOT NULL, join_eui BLOB NOT NULL, tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id), " ++
                "PRIMARY KEY (dev_eui, join_eui));" ++
                "CREATE TABLE IF NOT EXISTS session_routes (" ++
                "dev_addr INTEGER NOT NULL, tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id), expires_at_ms INTEGER, " ++
                "PRIMARY KEY (dev_addr, tenant_id));" ++
                "CREATE INDEX IF NOT EXISTS session_routes_by_dev_addr ON session_routes(dev_addr);",
        );
        const stmt = try tx.prepare("INSERT INTO schema_migrations(version, name) VALUES(2, 'tenants');");
        defer stmt.deinit();
        try stmt.expectDone();
    }

    if (try currentVersion(tx) < 3) {
        try tx.exec(
            "CREATE TABLE outbox (" ++
                "event_id TEXT NOT NULL PRIMARY KEY, " ++
                "destination TEXT NOT NULL, " ++
                "event_type TEXT NOT NULL, " ++
                "aggregate_id TEXT NOT NULL, " ++
                "payload BLOB NOT NULL, " ++
                "state TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'processing', 'delivered', 'dead')), " ++
                "attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0), " ++
                "available_at_ms INTEGER NOT NULL, " ++
                "created_at_ms INTEGER NOT NULL, " ++
                "lease_expires_at_ms INTEGER, " ++
                "lease_token TEXT, " ++
                "delivered_at_ms INTEGER, " ++
                "last_error TEXT, " ++
                "CHECK (lease_expires_at_ms IS NULL OR lease_expires_at_ms >= 0), " ++
                "CHECK (delivered_at_ms IS NULL OR delivered_at_ms >= 0)" ++
                ");" ++
                "CREATE INDEX outbox_ready_by_available ON outbox(available_at_ms, created_at_ms, event_id) WHERE state = 'pending';" ++
                "CREATE INDEX outbox_expired_leases_by_expiry ON outbox(lease_expires_at_ms) WHERE state = 'processing' AND lease_expires_at_ms IS NOT NULL;",
        );
        const stmt = try tx.prepare("INSERT INTO schema_migrations(version, name) VALUES(3, 'outbox');");
        defer stmt.deinit();
        try stmt.expectDone();
    }

    if (try currentVersion(tx) < 4) {
        try tx.exec(
            "CREATE TABLE kv_entries (" ++
                "key BLOB NOT NULL PRIMARY KEY, " ++
                "value BLOB NOT NULL" ++
                ") WITHOUT ROWID;",
        );
        const stmt = try tx.prepare("INSERT INTO schema_migrations(version, name) VALUES(4, 'kv_entries');");
        defer stmt.deinit();
        try stmt.expectDone();
    }

    try transaction.commit();
}

fn currentVersion(db: *Db) !i64 {
    const stmt = try db.prepare("SELECT COALESCE(MAX(version), 0) FROM schema_migrations;");
    defer stmt.deinit();
    try stmt.expectRow();
    return stmt.readInt64(0);
}

test "outbox migration creates schema and indexes" {
    const sqlite = @import("../lib/db/sqlite.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "outbox.db" });
    defer std.testing.allocator.free(path);
    const db = try sqlite.create(std.testing.allocator, path);
    defer db.destroy();

    try run(db);

    const table = try db.prepare("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'outbox';");
    defer table.deinit();
    try table.expectRow();
    try std.testing.expectEqualStrings(
        "CREATE TABLE outbox (event_id TEXT NOT NULL PRIMARY KEY, destination TEXT NOT NULL, event_type TEXT NOT NULL, aggregate_id TEXT NOT NULL, payload BLOB NOT NULL, state TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'processing', 'delivered', 'dead')), attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0), available_at_ms INTEGER NOT NULL, created_at_ms INTEGER NOT NULL, lease_expires_at_ms INTEGER, lease_token TEXT, delivered_at_ms INTEGER, last_error TEXT, CHECK (lease_expires_at_ms IS NULL OR lease_expires_at_ms >= 0), CHECK (delivered_at_ms IS NULL OR delivered_at_ms >= 0))",
        table.readText(0).?,
    );

    const ready_index = try db.prepare("SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'outbox_ready_by_available';");
    defer ready_index.deinit();
    try ready_index.expectRow();
    try std.testing.expectEqualStrings(
        "CREATE INDEX outbox_ready_by_available ON outbox(available_at_ms, created_at_ms, event_id) WHERE state = 'pending'",
        ready_index.readText(0).?,
    );

    const expired_index = try db.prepare("SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'outbox_expired_leases_by_expiry';");
    defer expired_index.deinit();
    try expired_index.expectRow();
    try std.testing.expectEqualStrings(
        "CREATE INDEX outbox_expired_leases_by_expiry ON outbox(lease_expires_at_ms) WHERE state = 'processing' AND lease_expires_at_ms IS NOT NULL",
        expired_index.readText(0).?,
    );

    const columns = try db.prepare("PRAGMA table_info(outbox);");
    defer columns.deinit();
    const expected_columns = [_][]const u8{
        "event_id|TEXT|1||1",
        "destination|TEXT|1||0",
        "event_type|TEXT|1||0",
        "aggregate_id|TEXT|1||0",
        "payload|BLOB|1||0",
        "state|TEXT|1|'pending'|0",
        "attempts|INTEGER|1|0|0",
        "available_at_ms|INTEGER|1||0",
        "created_at_ms|INTEGER|1||0",
        "lease_expires_at_ms|INTEGER|0||0",
        "lease_token|TEXT|0||0",
        "delivered_at_ms|INTEGER|0||0",
        "last_error|TEXT|0||0",
    };
    for (expected_columns) |expected| {
        try columns.expectRow();
        var actual: [128]u8 = undefined;
        const rendered = try std.fmt.bufPrint(&actual, "{s}|{s}|{d}|{s}|{d}", .{
            columns.readText(1).?,
            columns.readText(2).?,
            columns.readInt(3),
            columns.readText(4) orelse "",
            columns.readInt(5),
        });
        try std.testing.expectEqualStrings(expected, rendered);
    }
    try std.testing.expect(columns.step() == .done);

    const migration = try db.prepare("SELECT name FROM schema_migrations WHERE version = 3;");
    defer migration.deinit();
    try migration.expectRow();
    try std.testing.expectEqualStrings("outbox", migration.readText(0).?);
}

test "outbox migration is idempotent and persists after reopen" {
    const sqlite = @import("../lib/db/sqlite.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "outbox.db" });
    defer std.testing.allocator.free(path);
    var db = try sqlite.create(std.testing.allocator, path);
    try run(db);
    try run(db);
    const insert = try db.prepare("INSERT INTO outbox(event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('event-1', 'mqtt', 'updated', 'aggregate-1', X'0102', 10, 10);");
    defer insert.deinit();
    try insert.expectDone();
    db.destroy();

    db = try sqlite.create(std.testing.allocator, path);
    defer db.destroy();
    try run(db);
    const count = try db.prepare("SELECT COUNT(*) FROM outbox WHERE event_id = 'event-1';");
    defer count.deinit();
    try count.expectRow();
    try std.testing.expectEqual(@as(i64, 1), count.readInt64(0));
    const migrations = try db.prepare("SELECT COUNT(*) FROM schema_migrations WHERE version = 3;");
    defer migrations.deinit();
    try migrations.expectRow();
    try std.testing.expectEqual(@as(i64, 1), migrations.readInt64(0));
}

test "outbox migration rolls back on schema failure" {
    const sqlite = @import("../lib/db/sqlite.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "outbox.db" });
    defer std.testing.allocator.free(path);
    const db = try sqlite.create(std.testing.allocator, path);
    defer db.destroy();
    try run(db);
    try db.exec("DROP INDEX outbox_ready_by_available; DROP INDEX outbox_expired_leases_by_expiry; DROP TABLE outbox; DROP TABLE kv_entries; DELETE FROM schema_migrations WHERE version IN (3, 4); CREATE TABLE outbox (event_id TEXT PRIMARY KEY);");
    try std.testing.expectError(error.SqliteExecFailed, run(db));

    const version = try db.prepare("SELECT MAX(version) FROM schema_migrations;");
    defer version.deinit();
    try version.expectRow();
    try std.testing.expectEqual(@as(i64, 2), version.readInt64(0));
    const indexes = try db.prepare("SELECT COUNT(*) FROM sqlite_master WHERE type = 'index' AND name LIKE 'outbox_%';");
    defer indexes.deinit();
    try indexes.expectRow();
    try std.testing.expectEqual(@as(i64, 0), indexes.readInt64(0));
}

test "KV migration is idempotent, binary-safe, and rolls back independently" {
    const sqlite = @import("../lib/db/sqlite.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "kv-migration.db" });
    defer std.testing.allocator.free(path);
    var db = try sqlite.create(std.testing.allocator, path);
    try run(db);
    try run(db);
    {
        const schema = try db.prepare("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'kv_entries';");
        defer schema.deinit();
        try schema.expectRow();
        try std.testing.expectEqualStrings(
            "CREATE TABLE kv_entries (key BLOB NOT NULL PRIMARY KEY, value BLOB NOT NULL) WITHOUT ROWID",
            schema.readText(0).?,
        );
        const migration = try db.prepare("SELECT COUNT(*) FROM schema_migrations WHERE version = 4 AND name = 'kv_entries';");
        defer migration.deinit();
        try migration.expectRow();
        try std.testing.expectEqual(@as(i64, 1), migration.readInt64(0));
    }
    db.destroy();

    db = try sqlite.create(std.testing.allocator, path);
    defer db.destroy();
    try run(db);
    {
        const reopened = try db.prepare("SELECT COUNT(*) FROM schema_migrations WHERE version = 4;");
        defer reopened.deinit();
        try reopened.expectRow();
        try std.testing.expectEqual(@as(i64, 1), reopened.readInt64(0));
    }

    try db.exec("DROP TABLE kv_entries; DELETE FROM schema_migrations WHERE version = 4; CREATE TABLE kv_entries(key TEXT);");
    try std.testing.expectError(error.SqliteExecFailed, run(db));
    {
        const version = try db.prepare("SELECT MAX(version) FROM schema_migrations;");
        defer version.deinit();
        try version.expectRow();
        try std.testing.expectEqual(@as(i64, 3), version.readInt64(0));
    }
    try db.exec("DROP TABLE kv_entries;");
    try run(db);
}
