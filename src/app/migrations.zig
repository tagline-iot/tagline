const db_mod = @import("../lib/db.zig");

const Db = db_mod.Db;

/// Creates the user-management schema. Future LoRaWAN state is owned by the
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

    try transaction.commit();
}

fn currentVersion(db: *Db) !i64 {
    const stmt = try db.prepare("SELECT COALESCE(MAX(version), 0) FROM schema_migrations;");
    defer stmt.deinit();
    try stmt.expectRow();
    return stmt.readInt64(0);
}
