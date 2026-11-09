const std = @import("std");
const sqlite = @import("sqlite3_c");

pub const package_name = "zig-kvstore";
pub const package_version = "0.1.0";
pub const busy_timeout_ms: u32 = 5_000;

pub const Error = error{
    InvalidPath,
    Busy,
    Constraint,
    Corrupt,
    Sqlite,
    MigrationFailed,
    InvalidMigration,
};

pub const Migration = struct {
    version: u32,
    apply: *const fn (*Store) anyerror!void,
};

const StoreState = struct {
    db: ?*sqlite.sqlite3,
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    state: ?*anyopaque,

    pub fn open(allocator: std.mem.Allocator, path: []const u8, migrations: []const Migration) Error!Store {
        const ordered_migrations = try prepareMigrations(allocator, migrations);
        defer allocator.free(ordered_migrations);

        const path_z = allocator.dupeZ(u8, path) catch return error.Sqlite;
        defer allocator.free(path_z);

        var db: ?*sqlite.sqlite3 = null;
        const open_result = sqlite.sqlite3_open(path_z.ptr, &db);
        if (open_result != sqlite.SQLITE_OK or db == null) {
            if (db) |opened| _ = sqlite.sqlite3_close(opened);
            return mapSqliteCode(open_result);
        }

        const state = allocator.create(StoreState) catch {
            _ = sqlite.sqlite3_close(db.?);
            return error.Sqlite;
        };
        state.* = .{ .db = db };
        var store = Store{ .allocator = allocator, .state = state };
        errdefer store.close();
        try store.initialize();
        try store.migrate(ordered_migrations);
        return store;
    }

    pub fn close(self: *Store) void {
        if (self.state) |opaque_state| {
            const state: *StoreState = @ptrCast(@alignCast(opaque_state));
            if (state.db) |db| {
                if (sqlite.sqlite3_close(db) == sqlite.SQLITE_OK) {
                    state.db = null;
                    self.allocator.destroy(state);
                    self.state = null;
                }
            } else {
                self.allocator.destroy(state);
                self.state = null;
            }
        }
    }

    pub fn exec(self: *Store, sql: []const u8) Error!void {
        const db = try self.dbHandle();
        const sql_z = self.allocator.dupeZ(u8, sql) catch return error.Sqlite;
        defer self.allocator.free(sql_z);

        var message: [*c]u8 = null;
        const result = sqlite.sqlite3_exec(db, sql_z.ptr, null, null, &message);
        if (message != null) sqlite.sqlite3_free(message);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
    }

    pub fn sqliteVersion() [*:0]const u8 {
        return sqlite.sqlite3_libversion();
    }

    fn initialize(self: *Store) Error!void {
        const db = try self.dbHandle();
        if (sqlite.sqlite3_busy_timeout(db, @intCast(busy_timeout_ms)) != sqlite.SQLITE_OK) {
            return mapSqliteCode(sqlite.sqlite3_errcode(db));
        }
        try self.exec("PRAGMA journal_mode=WAL;");
        try self.exec("PRAGMA synchronous=FULL;");
        try self.exec("PRAGMA foreign_keys=ON;");
    }

    fn migrate(self: *Store, migrations: []const Migration) Error!void {
        try self.exec("CREATE TABLE IF NOT EXISTS kvstore_schema (version INTEGER PRIMARY KEY CHECK(version > 0));");
        try self.exec("BEGIN IMMEDIATE;");
        var committed = false;
        defer if (!committed) self.exec("ROLLBACK;") catch {};

        for (migrations) |migration| {
            if (try self.hasMigration(migration.version)) continue;
            migration.apply(self) catch return error.MigrationFailed;
            var sql_buffer: [96]u8 = undefined;
            const sql = std.fmt.bufPrint(&sql_buffer, "INSERT INTO kvstore_schema(version) VALUES ({d});", .{migration.version}) catch return error.Sqlite;
            try self.exec(sql);
        }

        try self.exec("COMMIT;");
        committed = true;
    }

    fn hasMigration(self: *Store, version: u32) Error!bool {
        const db = try self.dbHandle();
        var statement: ?*sqlite.sqlite3_stmt = null;
        const sql = "SELECT 1 FROM kvstore_schema WHERE version = ?1;";
        var sql_z: [sql.len + 1]u8 = undefined;
        @memcpy(sql_z[0..sql.len], sql);
        sql_z[sql.len] = 0;
        var result = sqlite.sqlite3_prepare_v2(db, &sql_z, @intCast(sql.len), &statement, null);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        defer _ = sqlite.sqlite3_finalize(statement.?);

        result = sqlite.sqlite3_bind_int64(statement.?, @intCast(1), @intCast(version));
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_step(statement.?);
        return switch (result) {
            sqlite.SQLITE_ROW => true,
            sqlite.SQLITE_DONE => false,
            else => mapSqliteCode(result),
        };
    }

    fn dbHandle(self: *Store) Error!*sqlite.sqlite3 {
        const opaque_state = self.state orelse return error.Sqlite;
        const state: *StoreState = @ptrCast(@alignCast(opaque_state));
        return state.db orelse error.Sqlite;
    }
};

pub fn mapSqliteCode(code: i32) Error {
    const base = code & 0xff;
    return switch (base) {
        sqlite.SQLITE_CANTOPEN => error.InvalidPath,
        sqlite.SQLITE_BUSY, sqlite.SQLITE_LOCKED => error.Busy,
        sqlite.SQLITE_CONSTRAINT => error.Constraint,
        sqlite.SQLITE_CORRUPT, sqlite.SQLITE_NOTADB => error.Corrupt,
        else => error.Sqlite,
    };
}

pub fn sqliteVersion() [*:0]const u8 {
    return sqlite.sqlite3_libversion();
}

fn sortMigrations(migrations: []Migration) void {
    var i: usize = 1;
    while (i < migrations.len) : (i += 1) {
        const item = migrations[i];
        var j = i;
        while (j > 0 and migrations[j - 1].version > item.version) : (j -= 1) {
            migrations[j] = migrations[j - 1];
        }
        migrations[j] = item;
    }
}

fn prepareMigrations(allocator: std.mem.Allocator, migrations: []const Migration) Error![]Migration {
    const ordered = allocator.dupe(Migration, migrations) catch return error.Sqlite;
    errdefer allocator.free(ordered);
    sortMigrations(ordered);

    var previous: u32 = 0;
    for (ordered) |migration| {
        if (migration.version == 0 or
            (previous != 0 and (previous == std.math.maxInt(u32) or migration.version != previous + 1)))
        {
            return error.InvalidMigration;
        }
        previous = migration.version;
    }
    return ordered;
}

test "SQLite pragmas and close/reopen lifecycle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp, "lifecycle.db");
    defer std.testing.allocator.free(path);

    var store = try Store.open(std.testing.allocator, path, &.{});
    try expectPragmaText(try store.dbHandle(), "journal_mode", "wal");
    try std.testing.expectEqual(@as(i64, 2), try pragmaInt(try store.dbHandle(), "synchronous"));
    try std.testing.expectEqual(@as(i64, 1), try pragmaInt(try store.dbHandle(), "foreign_keys"));
    try std.testing.expectEqual(@as(i64, busy_timeout_ms), try pragmaInt(try store.dbHandle(), "busy_timeout"));
    store.close();
    store.close();
    try std.testing.expectError(error.Sqlite, store.exec("SELECT 1;"));

    var reopened = try Store.open(std.testing.allocator, path, &.{});
    defer reopened.close();
    try expectPragmaText(try reopened.dbHandle(), "journal_mode", "wal");
    try std.testing.expectEqual(@as(i64, 2), try pragmaInt(try reopened.dbHandle(), "synchronous"));
    try std.testing.expectEqual(@as(i64, 1), try pragmaInt(try reopened.dbHandle(), "foreign_keys"));
    try std.testing.expectEqual(@as(i64, busy_timeout_ms), try pragmaInt(try reopened.dbHandle(), "busy_timeout"));
}

var migration_order: [3]u8 = undefined;
var migration_count: usize = 0;

fn migrationOne(store: *Store) !void {
    migration_order[migration_count] = 1;
    migration_count += 1;
    try store.exec("CREATE TABLE first (value INTEGER);");
}

fn migrationTwo(store: *Store) !void {
    migration_order[migration_count] = 2;
    migration_count += 1;
    try store.exec("CREATE TABLE second (value INTEGER);");
}

fn migrationThree(store: *Store) !void {
    migration_order[migration_count] = 3;
    migration_count += 1;
    try store.exec("CREATE TABLE third (value INTEGER);");
    return error.ExpectedFailure;
}

fn migrationFour(store: *Store) !void {
    try store.exec("CREATE TABLE third (value INTEGER);");
}

test "migrations are ordered, durable, and rollback on failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp, "migration.db");
    defer std.testing.allocator.free(path);

    migration_count = 0;
    var store = try Store.open(std.testing.allocator, path, &.{
        .{ .version = 1, .apply = migrationOne },
    });
    store.close();
    try std.testing.expectEqualSlices(u8, &.{1}, migration_order[0..migration_count]);

    migration_count = 0;
    var reopened = try Store.open(std.testing.allocator, path, &.{
        .{ .version = 2, .apply = migrationTwo },
        .{ .version = 1, .apply = migrationOne },
    });
    try std.testing.expectEqualSlices(u8, &.{2}, migration_order[0..migration_count]);
    try std.testing.expectEqual(@as(i64, 2), try migrationVersionCount(try reopened.dbHandle()));
    reopened.close();
    try std.testing.expectEqual(@as(usize, 1), migration_count);

    migration_count = 0;
    try std.testing.expectError(error.MigrationFailed, Store.open(std.testing.allocator, path, &.{
        .{ .version = 1, .apply = migrationOne },
        .{ .version = 2, .apply = migrationTwo },
        .{ .version = 3, .apply = migrationThree },
    }));
    try std.testing.expectEqual(@as(usize, 1), migration_count);

    var afterFailure = try Store.open(std.testing.allocator, path, &.{
        .{ .version = 1, .apply = migrationOne },
        .{ .version = 2, .apply = migrationTwo },
        .{ .version = 3, .apply = migrationFour },
    });
    try expectTable(try afterFailure.dbHandle(), "third");
    try std.testing.expectEqual(@as(i64, 3), try migrationVersionCount(try afterFailure.dbHandle()));
    afterFailure.close();

    migration_count = 0;
    var final = try Store.open(std.testing.allocator, path, &.{
        .{ .version = 3, .apply = migrationFour },
        .{ .version = 1, .apply = migrationOne },
        .{ .version = 2, .apply = migrationTwo },
    });
    defer final.close();
    try std.testing.expectEqual(@as(usize, 0), migration_count);
    try std.testing.expectEqual(@as(i64, 3), try migrationVersionCount(try final.dbHandle()));
}

test "migration registry rejects zero, duplicate, and gapped versions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp, "invalid-migrations.db");
    defer std.testing.allocator.free(path);

    try std.testing.expectError(error.InvalidMigration, Store.open(std.testing.allocator, path, &.{
        .{ .version = 0, .apply = migrationOne },
    }));
    try std.testing.expectError(error.InvalidMigration, Store.open(std.testing.allocator, path, &.{
        .{ .version = 1, .apply = migrationOne },
        .{ .version = 1, .apply = migrationTwo },
    }));
    try std.testing.expectError(error.InvalidMigration, Store.open(std.testing.allocator, path, &.{
        .{ .version = 1, .apply = migrationOne },
        .{ .version = 3, .apply = migrationThree },
    }));
}

test "SQLite result codes have stable public errors" {
    try std.testing.expectEqual(error.InvalidPath, mapSqliteCode(sqlite.SQLITE_CANTOPEN));
    try std.testing.expectEqual(error.Busy, mapSqliteCode(sqlite.SQLITE_BUSY));
    try std.testing.expectEqual(error.Busy, mapSqliteCode(sqlite.SQLITE_LOCKED));
    try std.testing.expectEqual(error.Constraint, mapSqliteCode(sqlite.SQLITE_CONSTRAINT));
    try std.testing.expectEqual(error.Corrupt, mapSqliteCode(sqlite.SQLITE_CORRUPT));
    try std.testing.expectEqual(error.Sqlite, mapSqliteCode(sqlite.SQLITE_ERROR));
}

test "invalid SQLite paths map to a stable error and do not leak" {
    try std.testing.expectError(
        error.InvalidPath,
        Store.open(std.testing.allocator, "/definitely/missing/zig-kvstore.db", &.{}),
    );
}

fn pragmaInt(db: *sqlite.sqlite3, name: []const u8) Error!i64 {
    var sql_buffer: [64]u8 = undefined;
    const sql = std.fmt.bufPrint(&sql_buffer, "PRAGMA {s};", .{name}) catch return error.Sqlite;
    var statement: ?*sqlite.sqlite3_stmt = null;
    const result = sqlite.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &statement, null);
    if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
    defer _ = sqlite.sqlite3_finalize(statement.?);
    if (sqlite.sqlite3_step(statement.?) != sqlite.SQLITE_ROW) return error.Sqlite;
    return sqlite.sqlite3_column_int64(statement.?, 0);
}

fn testDatabasePath(tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    return std.fs.path.join(std.testing.allocator, &.{ directory_path, name });
}

fn migrationVersionCount(db: *sqlite.sqlite3) Error!i64 {
    var statement: ?*sqlite.sqlite3_stmt = null;
    const sql = "SELECT COUNT(*) FROM kvstore_schema;";
    var sql_z: [sql.len + 1]u8 = undefined;
    @memcpy(sql_z[0..sql.len], sql);
    sql_z[sql.len] = 0;
    const result = sqlite.sqlite3_prepare_v2(db, &sql_z, @intCast(sql.len), &statement, null);
    if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
    defer _ = sqlite.sqlite3_finalize(statement.?);
    if (sqlite.sqlite3_step(statement.?) != sqlite.SQLITE_ROW) return error.Sqlite;
    return sqlite.sqlite3_column_int64(statement.?, 0);
}

fn expectPragmaText(db: *sqlite.sqlite3, name: []const u8, expected: []const u8) Error!void {
    var sql_buffer: [64]u8 = undefined;
    const sql = std.fmt.bufPrint(&sql_buffer, "PRAGMA {s};", .{name}) catch return error.Sqlite;
    var statement: ?*sqlite.sqlite3_stmt = null;
    const result = sqlite.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &statement, null);
    if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
    defer _ = sqlite.sqlite3_finalize(statement.?);
    if (sqlite.sqlite3_step(statement.?) != sqlite.SQLITE_ROW) return error.Sqlite;
    const text = sqlite.sqlite3_column_text(statement.?, 0) orelse return error.Sqlite;
    if (!std.mem.eql(u8, std.mem.span(text), expected)) return error.Sqlite;
}

fn expectTable(db: *sqlite.sqlite3, name: []const u8) Error!void {
    var statement: ?*sqlite.sqlite3_stmt = null;
    const sql = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1;";
    var sql_z: [sql.len + 1]u8 = undefined;
    @memcpy(sql_z[0..sql.len], sql);
    sql_z[sql.len] = 0;
    var result = sqlite.sqlite3_prepare_v2(db, &sql_z, @intCast(sql.len), &statement, null);
    if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
    defer _ = sqlite.sqlite3_finalize(statement.?);
    result = sqlite.sqlite3_bind_text(statement.?, 1, name.ptr, @intCast(name.len), null);
    if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
    if (sqlite.sqlite3_step(statement.?) != sqlite.SQLITE_ROW) return error.Sqlite;
}
