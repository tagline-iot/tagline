const std = @import("std");
const db_mod = @import("../lib/db.zig");

const outbox = @import("repository/impl/outbox_repository.zig");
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
                "tenant_id TEXT NOT NULL, " ++
                "event_id TEXT NOT NULL, " ++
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
                "CHECK (delivered_at_ms IS NULL OR delivered_at_ms >= 0), " ++
                "PRIMARY KEY (tenant_id, event_id)" ++
                ");" ++
                "CREATE INDEX outbox_ready_by_available ON outbox(tenant_id, available_at_ms, created_at_ms, event_id) WHERE state = 'pending';" ++
                "CREATE INDEX outbox_expired_leases_by_expiry ON outbox(tenant_id, lease_expires_at_ms) WHERE state = 'processing' AND lease_expires_at_ms IS NOT NULL;",
        );
        const stmt = try tx.prepare("INSERT INTO schema_migrations(version, name) VALUES(3, 'outbox');");
        defer stmt.deinit();
        try stmt.expectDone();
    }

    if (try currentVersion(tx) < 4) {
        // Rebuild the v3 table so databases created by the compatibility
        // schema no longer accept an event without an explicit tenant.
        // The original v3 schema did not have a tenant column at all. It is
        // unsafe to guess one during upgrade, so fail closed before changing
        // any schema objects and require an operator-owned tenant mapping.
        if (!try hasColumn(tx, "outbox", "tenant_id")) {
            return error.LegacyOutboxTenantMappingRequired;
        }
        try tx.exec(
            "DROP INDEX IF EXISTS outbox_ready_by_available;" ++
                "DROP INDEX IF EXISTS outbox_expired_leases_by_expiry;" ++
                "CREATE TABLE outbox_v4 (" ++
                "tenant_id TEXT NOT NULL, event_id TEXT NOT NULL, destination TEXT NOT NULL, " ++
                "event_type TEXT NOT NULL, aggregate_id TEXT NOT NULL, payload BLOB NOT NULL, " ++
                "state TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'processing', 'delivered', 'dead')), " ++
                "attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0), available_at_ms INTEGER NOT NULL, " ++
                "created_at_ms INTEGER NOT NULL, lease_expires_at_ms INTEGER, lease_token TEXT, " ++
                "delivered_at_ms INTEGER, last_error TEXT, " ++
                "CHECK (lease_expires_at_ms IS NULL OR lease_expires_at_ms >= 0), " ++
                "CHECK (delivered_at_ms IS NULL OR delivered_at_ms >= 0), " ++
                "PRIMARY KEY (tenant_id, event_id));" ++
                "INSERT INTO outbox_v4 SELECT tenant_id, event_id, destination, event_type, aggregate_id, payload, state, attempts, available_at_ms, created_at_ms, lease_expires_at_ms, lease_token, delivered_at_ms, last_error FROM outbox;" ++
                "DROP TABLE outbox;" ++
                "ALTER TABLE outbox_v4 RENAME TO outbox;" ++
                "CREATE INDEX outbox_ready_by_available ON outbox(tenant_id, available_at_ms, created_at_ms, event_id) WHERE state = 'pending';" ++
                "CREATE INDEX outbox_expired_leases_by_expiry ON outbox(tenant_id, lease_expires_at_ms) WHERE state = 'processing' AND lease_expires_at_ms IS NOT NULL;",
        );
        const stmt = try tx.prepare("INSERT INTO schema_migrations(version, name) VALUES(4, 'outbox_tenant_required');");
        defer stmt.deinit();
        try stmt.expectDone();
    }

    if (try currentVersion(tx) < 5) {
        // Function registry (ADR-0006). Bundles are immutable and addressed
        // by the SHA-256 of their source; a version pins a bundle and the
        // manifest it was deployed with; the active version is a pointer.
        try tx.exec(
            "CREATE TABLE function_bundles (" ++
                "sha256 TEXT PRIMARY KEY, size INTEGER NOT NULL CHECK (size >= 0), source BLOB NOT NULL, created_at_ms INTEGER NOT NULL);" ++
                "CREATE TABLE function_versions (" ++
                "tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id), name TEXT NOT NULL, version INTEGER NOT NULL CHECK (version > 0), " ++
                "bundle_sha256 TEXT NOT NULL REFERENCES function_bundles(sha256), manifest TEXT NOT NULL, created_at_ms INTEGER NOT NULL, " ++
                "PRIMARY KEY (tenant_id, name, version));" ++
                "CREATE TABLE functions (" ++
                "tenant_id TEXT NOT NULL, name TEXT NOT NULL, active_version INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL, " ++
                "PRIMARY KEY (tenant_id, name), " ++
                "FOREIGN KEY (tenant_id, name, active_version) REFERENCES function_versions(tenant_id, name, version));",
        );
        const stmt = try tx.prepare("INSERT INTO schema_migrations(version, name) VALUES(5, 'functions');");
        defer stmt.deinit();
        try stmt.expectDone();
    }

    if (try currentVersion(tx) < 6) {
        // Workers (ADR-0008): a source feeding a function. `spec` is the
        // canonical JSON from `functions.worker`; `revision` increases on
        // every change so a running worker knows it must restart.
        try tx.exec(
            "CREATE TABLE workers (" ++
                "tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id), name TEXT NOT NULL, spec TEXT NOT NULL, " ++
                "paused INTEGER NOT NULL DEFAULT 0 CHECK (paused IN (0, 1)), revision INTEGER NOT NULL CHECK (revision > 0), " ++
                "created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL, " ++
                "PRIMARY KEY (tenant_id, name));",
        );
        const stmt = try tx.prepare("INSERT INTO schema_migrations(version, name) VALUES(6, 'workers');");
        defer stmt.deinit();
        try stmt.expectDone();
    }

    if (try currentVersion(tx) < 7) {
        // Tenant secrets for `tagline:secrets`, read by functions granted
        // them by name. Values are stored as given: protect the control
        // database file like the secrets themselves.
        try tx.exec(
            "CREATE TABLE function_secrets (" ++
                "tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id), name TEXT NOT NULL, value TEXT NOT NULL, " ++
                "created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL, " ++
                "PRIMARY KEY (tenant_id, name));",
        );
        const stmt = try tx.prepare("INSERT INTO schema_migrations(version, name) VALUES(7, 'function_secrets');");
        defer stmt.deinit();
        try stmt.expectDone();
    }

    if (try currentVersion(tx) < 8) {
        // Static assets per tenant (ADR-0011), served at /static/:tenant/...
        // `sha256` is lowercase hex, the ETag.
        try tx.exec(
            "CREATE TABLE tenant_assets (" ++
                "tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id), path TEXT NOT NULL, content_type TEXT NOT NULL, " ++
                "sha256 TEXT NOT NULL, size INTEGER NOT NULL CHECK (size >= 0), body BLOB NOT NULL, " ++
                "created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL, " ++
                "PRIMARY KEY (tenant_id, path));",
        );
        const stmt = try tx.prepare("INSERT INTO schema_migrations(version, name) VALUES(8, 'tenant_assets');");
        defer stmt.deinit();
        try stmt.expectDone();
    }

    if (try currentVersion(tx) < 9) {
        // Workflow definitions (ADR-0016 Definitions). Versions are
        // immutable, compact JSON; the current version is a pointer, as for
        // functions. Runs live in the tenant databases.
        try tx.exec(
            "CREATE TABLE workflow_versions (" ++
                "tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id), name TEXT NOT NULL, version INTEGER NOT NULL CHECK (version > 0), " ++
                "definition TEXT NOT NULL, created_at_ms INTEGER NOT NULL, " ++
                "PRIMARY KEY (tenant_id, name, version));" ++
                "CREATE TABLE workflows (" ++
                "tenant_id TEXT NOT NULL, name TEXT NOT NULL, current_version INTEGER NOT NULL, " ++
                "created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL, " ++
                "PRIMARY KEY (tenant_id, name), " ++
                "FOREIGN KEY (tenant_id, name, current_version) REFERENCES workflow_versions(tenant_id, name, version));",
        );
        const stmt = try tx.prepare("INSERT INTO schema_migrations(version, name) VALUES(9, 'workflows');");
        defer stmt.deinit();
        try stmt.expectDone();
    }

    if (try currentVersion(tx) < 10) {
        // Worker specs are kept per revision, so a worker can be rolled
        // back as functions and workflows can. Earlier specs are gone: a
        // worker's history starts at its current revision.
        try tx.exec(
            "CREATE TABLE worker_versions (" ++
                "tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id), name TEXT NOT NULL, revision INTEGER NOT NULL CHECK (revision > 0), " ++
                "spec TEXT NOT NULL, created_at_ms INTEGER NOT NULL, " ++
                "PRIMARY KEY (tenant_id, name, revision));" ++
                "INSERT INTO worker_versions(tenant_id, name, revision, spec, created_at_ms) " ++
                "SELECT tenant_id, name, revision, spec, updated_at_ms FROM workers;",
        );
        const stmt = try tx.prepare("INSERT INTO schema_migrations(version, name) VALUES(10, 'worker_versions');");
        defer stmt.deinit();
        try stmt.expectDone();
    }

    if (try currentVersion(tx) < 11) {
        try tx.exec(outbox.state_indexes);
        const stmt = try tx.prepare("INSERT INTO schema_migrations(version, name) VALUES(11, 'outbox_state_indexes');");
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

fn hasColumn(db: *Db, table_name: []const u8, column_name: []const u8) !bool {
    const stmt = try db.prepare("SELECT name FROM pragma_table_info(?) WHERE name = ?;");
    defer stmt.deinit();
    try stmt.bindText(1, table_name);
    try stmt.bindText(2, column_name);
    return stmt.step() == .row;
}

test "outbox migration creates schema and indexes" {
    const dbstore = @import("../lib/db/dbstore.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "outbox.db" });
    defer std.testing.allocator.free(path);
    const db = try dbstore.create(std.testing.allocator, path);
    defer db.destroy();

    try run(db);

    const table = try db.prepare("SELECT sql FROM sqlite_master WHERE type = 'table' AND name = 'outbox';");
    defer table.deinit();
    try table.expectRow();
    try std.testing.expectEqualStrings(
        "CREATE TABLE \"outbox\" (tenant_id TEXT NOT NULL, event_id TEXT NOT NULL, destination TEXT NOT NULL, event_type TEXT NOT NULL, aggregate_id TEXT NOT NULL, payload BLOB NOT NULL, state TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'processing', 'delivered', 'dead')), attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0), available_at_ms INTEGER NOT NULL, created_at_ms INTEGER NOT NULL, lease_expires_at_ms INTEGER, lease_token TEXT, delivered_at_ms INTEGER, last_error TEXT, CHECK (lease_expires_at_ms IS NULL OR lease_expires_at_ms >= 0), CHECK (delivered_at_ms IS NULL OR delivered_at_ms >= 0), PRIMARY KEY (tenant_id, event_id))",
        table.readText(0).?,
    );

    const ready_index = try db.prepare("SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'outbox_ready_by_available';");
    defer ready_index.deinit();
    try ready_index.expectRow();
    try std.testing.expectEqualStrings(
        "CREATE INDEX outbox_ready_by_available ON outbox(tenant_id, available_at_ms, created_at_ms, event_id) WHERE state = 'pending'",
        ready_index.readText(0).?,
    );

    const expired_index = try db.prepare("SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'outbox_expired_leases_by_expiry';");
    defer expired_index.deinit();
    try expired_index.expectRow();
    try std.testing.expectEqualStrings(
        "CREATE INDEX outbox_expired_leases_by_expiry ON outbox(tenant_id, lease_expires_at_ms) WHERE state = 'processing' AND lease_expires_at_ms IS NOT NULL",
        expired_index.readText(0).?,
    );

    const columns = try db.prepare("PRAGMA table_info(outbox);");
    defer columns.deinit();
    const expected_columns = [_][]const u8{
        "tenant_id|TEXT|1||1",
        "event_id|TEXT|1||2",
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

    const migration = try db.prepare("SELECT name FROM schema_migrations WHERE version = 4;");
    defer migration.deinit();
    try migration.expectRow();
    try std.testing.expectEqualStrings("outbox_tenant_required", migration.readText(0).?);
}

test "outbox migration is idempotent and persists after reopen" {
    const dbstore = @import("../lib/db/dbstore.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "outbox.db" });
    defer std.testing.allocator.free(path);
    var db = try dbstore.create(std.testing.allocator, path);
    try run(db);
    try run(db);
    {
        // Finalized before the database closes below.
        const insert = try db.prepare("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', 'event-1', 'mqtt', 'updated', 'aggregate-1', X'0102', 10, 10);");
        defer insert.deinit();
        try insert.expectDone();
    }
    db.destroy();

    db = try dbstore.create(std.testing.allocator, path);
    defer db.destroy();
    try run(db);
    const count = try db.prepare("SELECT COUNT(*) FROM outbox WHERE event_id = 'event-1';");
    defer count.deinit();
    try count.expectRow();
    try std.testing.expectEqual(@as(i64, 1), count.readInt64(0));
    const migrations = try db.prepare("SELECT COUNT(*) FROM schema_migrations WHERE version = 4;");
    defer migrations.deinit();
    try migrations.expectRow();
    try std.testing.expectEqual(@as(i64, 1), migrations.readInt64(0));
}

test "outbox migration rolls back on schema failure" {
    const dbstore = @import("../lib/db/dbstore.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "outbox.db" });
    defer std.testing.allocator.free(path);
    const db = try dbstore.create(std.testing.allocator, path);
    defer db.destroy();
    try run(db);
    try db.exec("DROP INDEX outbox_ready_by_available; DROP INDEX outbox_expired_leases_by_expiry; DROP TABLE outbox; DROP TABLE functions; DROP TABLE function_versions; DROP TABLE function_bundles; DELETE FROM schema_migrations WHERE version >= 3; CREATE TABLE outbox (event_id TEXT PRIMARY KEY);");
    try std.testing.expectError(error.SqliteExecFailed, run(db));
}

test "outbox migration fails closed for the original v3 schema" {
    const dbstore = @import("../lib/db/dbstore.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "legacy-v3.db" });
    defer std.testing.allocator.free(path);
    const db = try dbstore.create(std.testing.allocator, path);
    defer db.destroy();

    try db.exec(
        "CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY, name TEXT NOT NULL, applied_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);" ++
            "INSERT INTO schema_migrations(version, name) VALUES(1, 'users'), (2, 'tenants'), (3, 'outbox');" ++
            "CREATE TABLE outbox (event_id TEXT NOT NULL PRIMARY KEY, destination TEXT NOT NULL, event_type TEXT NOT NULL, aggregate_id TEXT NOT NULL, payload BLOB NOT NULL, state TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0, available_at_ms INTEGER NOT NULL, created_at_ms INTEGER NOT NULL, lease_expires_at_ms INTEGER, lease_token TEXT, delivered_at_ms INTEGER, last_error TEXT, CHECK (lease_expires_at_ms IS NULL OR lease_expires_at_ms >= 0), CHECK (delivered_at_ms IS NULL OR delivered_at_ms >= 0));" ++
            "INSERT INTO outbox(event_id, destination, event_type, aggregate_id, payload, attempts, state, available_at_ms, created_at_ms, lease_token) VALUES('legacy-event', 'mqtt', 'updated', 'aggregate', X'00FF10', 2, 'processing', 10, 11, 'legacy-token');",
    );

    try std.testing.expectError(error.LegacyOutboxTenantMappingRequired, run(db));

    const version = try db.prepare("SELECT MAX(version) FROM schema_migrations;");
    defer version.deinit();
    try version.expectRow();
    try std.testing.expectEqual(@as(i64, 3), version.readInt64(0));

    const row = try db.prepare("SELECT event_id, hex(payload), attempts, state, lease_token FROM outbox;");
    defer row.deinit();
    try row.expectRow();
    try std.testing.expectEqualStrings("legacy-event", row.readText(0).?);
    try std.testing.expectEqualStrings("00FF10", row.readText(1).?);
    try std.testing.expectEqual(@as(i64, 2), row.readInt64(2));
    try std.testing.expectEqualStrings("processing", row.readText(3).?);
    try std.testing.expectEqualStrings("legacy-token", row.readText(4).?);
    try std.testing.expect(row.step() == .done);

    const tenant_column = try db.prepare("SELECT COUNT(*) FROM pragma_table_info('outbox') WHERE name = 'tenant_id';");
    defer tenant_column.deinit();
    try tenant_column.expectRow();
    try std.testing.expectEqual(@as(i64, 0), tenant_column.readInt64(0));
}

test "application migration leaves typed KV ownership to kvstore" {
    const dbstore = @import("../lib/db/dbstore.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "kv.db" });
    defer std.testing.allocator.free(path);
    const db = try dbstore.create(std.testing.allocator, path);
    defer db.destroy();
    try run(db);
    try run(db);
    const migration = try db.prepare("SELECT name FROM schema_migrations WHERE version = 4;");
    defer migration.deinit();
    try migration.expectRow();
    try std.testing.expectEqualStrings("outbox_tenant_required", migration.readText(0).?);
    const typed = try db.prepare("SELECT COUNT(*) FROM sqlite_master WHERE name IN ('kv_entries', 'kv_indexes');");
    defer typed.deinit();
    try typed.expectRow();
    try std.testing.expectEqual(@as(i64, 0), typed.readInt64(0));
}
