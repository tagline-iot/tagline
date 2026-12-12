const std = @import("std");
const sqlite = @import("sqlite3_c");

pub const package_name = "zig-kvstore";
pub const package_version = "0.1.0";
pub const busy_timeout_ms: u32 = 5_000;

pub const Error = error{
    InvalidTenantId,
    InvalidPath,
    Busy,
    Constraint,
    Corrupt,
    CounterOverflow,
    InvalidCounter,
    CasMismatch,
    Sqlite,
    MigrationFailed,
    InvalidMigration,
    InvalidLimit,
    PayloadTooLarge,
    InvalidCursor,
    FaultInjected,
    WorkerFailure,
    TransactionActive,
    TransactionClosed,
    InvalidRecord,
    NotFound,
    DuplicateKey,
    Conflict,
    DuplicateIndex,
    StaleIndex,
    LegacySchema,
};

pub const max_scan_limit: usize = 1_024;

pub const ScanEntry = struct {
    key: []u8,
    value: []u8,
};

pub const ScanPage = struct {
    entries: []ScanEntry,
    cursor: ?[]u8,
    allocator: std.mem.Allocator,
    storage: []ScanEntry,

    pub fn deinit(self: *ScanPage) void {
        for (self.entries) |entry| {
            self.allocator.free(entry.key);
            self.allocator.free(entry.value);
        }
        self.allocator.free(self.storage);
        if (self.cursor) |cursor| self.allocator.free(cursor);
        self.* = undefined;
    }
};

pub const Migration = struct {
    version: u32,
    apply: *const fn (*Store) anyerror!void,
};

pub const FaultPoint = enum { commit };
pub const FaultHook = *const fn (?*anyopaque, FaultPoint) Error!void;

/// Optional serialization boundary for an attached connection. The owner
/// keeps the lock across a Store transaction; standalone stores omit it.
pub const Access = struct {
    context: ?*anyopaque,
    lock: *const fn (?*anyopaque) void,
    unlock: *const fn (?*anyopaque) void,
};

pub const BatchOperation = union(enum) {
    put: struct { key: []const u8, value: []const u8 },
    delete: []const u8,
    increment: struct { key: []const u8, amount: i64 },
    compare_and_swap: struct { key: []const u8, expected_version: u64, value: []const u8 },
};

pub const OutboxEvent = struct {
    tenant_id: []const u8,
    event_id: []const u8,
    destination: []const u8,
    event_type: []const u8,
    aggregate_id: []const u8,
    payload: []const u8,
    /// When omitted, both timestamps use one enqueue-time clock reading.
    available_at_ms: ?i64 = null,
    created_at_ms: ?i64 = null,
};

/// The durable, package-owned envelope used by application adapters. The
/// package stores these fields separately from the opaque payload so indexes
/// and revisions remain transactional and do not require application SQL.
pub const RecordInput = struct {
    key: []const u8,
    kind: []const u8,
    kv_format: i64,
    schema_version: i64,
    tenant_id: ?[]const u8,
    payload: []const u8,
    updated_at_ms: i64,
};

pub const Record = struct {
    allocator: std.mem.Allocator,
    key: []u8,
    kind: []u8,
    kv_format: i64,
    schema_version: i64,
    revision: i64,
    tenant_id: ?[]u8,
    payload: []u8,
    updated_at_ms: i64,

    pub fn deinit(self: *Record) void {
        self.allocator.free(self.key);
        self.allocator.free(self.kind);
        if (self.tenant_id) |tenant| self.allocator.free(tenant);
        self.allocator.free(self.payload);
        self.* = undefined;
    }
};

/// An owned copy of a committed outbox event. The caller owns all fields and
/// releases them together with `deinit`.
pub const OutboxRecord = struct {
    allocator: std.mem.Allocator,
    event_id: []u8,
    destination: []u8,
    event_type: []u8,
    aggregate_id: []u8,
    payload: []u8,
    available_at_ms: i64,
    created_at_ms: i64,

    pub fn deinit(self: *OutboxRecord) void {
        self.allocator.free(self.event_id);
        self.allocator.free(self.destination);
        self.allocator.free(self.event_type);
        self.allocator.free(self.aggregate_id);
        self.allocator.free(self.payload);
        self.* = undefined;
    }
};

const StoreState = struct {
    db: ?*sqlite.sqlite3,
    owns_db: bool,
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    state: ?*anyopaque,
    fault_hook: ?FaultHook = null,
    fault_context: ?*anyopaque = null,
    transaction_active: bool = false,
    access: ?Access = null,
    access_held: bool = false,

    pub fn open(allocator: std.mem.Allocator, path: []const u8, migrations: []const Migration) Error!Store {
        return openWithFaultHook(allocator, path, migrations, null, null);
    }

    /// Attach the KV engine to an already-open SQLite connection. The caller
    /// retains ownership of the connection and must keep it alive until this
    /// store is closed. `create_outbox` is false for application compositions
    /// whose migration registry owns the outbox schema.
    pub fn openWithHandle(
        allocator: std.mem.Allocator,
        db: *sqlite.sqlite3,
        migrations: []const Migration,
        create_outbox: bool,
    ) Error!Store {
        const ordered_migrations = try prepareMigrations(allocator, migrations);
        defer allocator.free(ordered_migrations);

        const state = allocator.create(StoreState) catch return error.Sqlite;
        state.* = .{ .db = db, .owns_db = false };
        var store = Store{ .allocator = allocator, .state = state };
        errdefer store.close();
        try store.initialize(create_outbox);
        try store.migrate(ordered_migrations);
        return store;
    }

    pub fn openWithHandleAndAccess(
        allocator: std.mem.Allocator,
        db: *sqlite.sqlite3,
        migrations: []const Migration,
        create_outbox: bool,
        access: Access,
    ) Error!Store {
        var store = try openWithHandle(allocator, db, migrations, create_outbox);
        store.access = access;
        // Initialization has already completed; subsequent operations use
        // the owner's serialization boundary.
        return store;
    }

    /// Opens a store with an optional deterministic test fault hook. The hook
    /// is called immediately before each ordinary data transaction commit.
    /// Production callers should use `open`; this seam keeps failure tests
    /// independent of SQLite timing or filesystem faults.
    pub fn openWithFaultHook(
        allocator: std.mem.Allocator,
        path: []const u8,
        migrations: []const Migration,
        fault_hook: ?FaultHook,
        fault_context: ?*anyopaque,
    ) Error!Store {
        const ordered_migrations = try prepareMigrations(allocator, migrations);
        defer allocator.free(ordered_migrations);

        const path_z = allocator.dupeSentinel(u8, path, 0) catch return error.Sqlite;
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
        state.* = .{ .db = db, .owns_db = true };
        var store = Store{ .allocator = allocator, .state = state, .fault_hook = fault_hook, .fault_context = fault_context };
        errdefer store.close();
        try store.initialize(true);
        try store.migrate(ordered_migrations);
        return store;
    }

    pub fn close(self: *Store) void {
        if (self.state) |opaque_state| {
            const state: *StoreState = @ptrCast(@alignCast(opaque_state));
            if (state.db) |db| {
                if (!state.owns_db or sqlite.sqlite3_close(db) == sqlite.SQLITE_OK) {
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

    /// Returns the underlying connection for a lib-level adapter. Application
    /// code should use the Store API instead of issuing SQL through this
    /// handle.
    pub fn rawHandle(self: *Store) Error!*sqlite.sqlite3 {
        return self.dbHandle();
    }

    /// Begin a synchronous transaction on this store's private SQLite
    /// connection. The caller must terminally finalize the returned handle
    /// with `commit` or `rollback` before using or closing the store.
    pub fn beginTransaction(self: *Store) Error!Transaction {
        try self.beginWrite();
        return .{ .store = self };
    }

    pub fn exec(self: *Store, sql: []const u8) Error!void {
        const held = self.acquireAccess();
        defer self.releaseAccess(held);
        const db = try self.dbHandle();
        const sql_z = self.allocator.dupeSentinel(u8, sql, 0) catch return error.Sqlite;
        defer self.allocator.free(sql_z);

        var message: [*c]u8 = null;
        const result = sqlite.sqlite3_exec(db, sql_z.ptr, null, null, &message);
        if (message != null) sqlite.sqlite3_free(message);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
    }

    /// Store a complete copy of `value` under `key`, replacing any existing
    /// value. The input slices are borrowed only for the duration of this
    /// call. This is an upsert operation.
    pub fn putRaw(self: *Store, key: []const u8, value: []const u8) Error!void {
        return self.putWithExpiry(key, value, null);
    }

    /// Insert a complete copy of `value` under a missing `key`. Existing keys
    /// return the package's stable constraint error without being changed.
    pub fn insertRaw(self: *Store, key: []const u8, value: []const u8) Error!void {
        try self.beginWrite();
        var committed = false;
        defer if (!committed) self.rollbackWrite();
        try self.insertRawInTransaction(key, value);
        try self.commitWrite();
        committed = true;
    }

    /// Store a value with an optional absolute Unix expiration timestamp in
    /// milliseconds. `null` means the value does not expire.
    pub fn putWithExpiry(self: *Store, key: []const u8, value: []const u8, expires_at_ms: ?i64) Error!void {
        try self.beginWrite();
        var committed = false;
        defer if (!committed) self.rollbackWrite();
        try self.putInTransaction(key, value, expires_at_ms, nowMs());
        try self.commitWrite();
        committed = true;
    }

    /// Return a newly allocated copy of the value, or `null` when `key` is
    /// absent. The caller owns a non-null result and must free it with the
    /// allocator passed to this method.
    pub fn getRaw(self: *Store, allocator: std.mem.Allocator, key: []const u8) Error!?[]u8 {
        return self.getAt(allocator, key, nowMs());
    }

    pub fn insertRecord(self: *Store, record: RecordInput) Error!void {
        try self.beginWrite();
        var committed = false;
        defer if (!committed) self.rollbackWrite();
        try self.insertRecordInTransaction(record);
        try self.commitWrite();
        committed = true;
    }

    pub fn getRecord(self: *Store, allocator: std.mem.Allocator, key: []const u8, tenant_id: ?[]const u8) Error!?Record {
        return self.getRecordAt(allocator, key, tenant_id);
    }

    /// Return a record only when its persisted payload is within `max_payload`.
    /// SQLite reports the BLOB length before `copyRecord` allocates it, so a
    /// corrupt or unexpectedly large row cannot bypass the application bound.
    pub fn getRecordBounded(self: *Store, allocator: std.mem.Allocator, key: []const u8, tenant_id: ?[]const u8, max_payload: usize) Error!?Record {
        return self.getRecordBoundedAt(allocator, key, tenant_id, max_payload);
    }

    pub fn getRecordBoundedAt(self: *Store, allocator: std.mem.Allocator, key: []const u8, tenant_id: ?[]const u8, max_payload: usize) Error!?Record {
        const held = self.acquireAccess();
        defer self.releaseAccess(held);
        const db = try self.dbHandle();
        const statement = try self.prepare("SELECT key, kind, kv_format, schema_version, revision, tenant_id, payload, updated_at_ms FROM kvstore_records WHERE key = ?1 AND tenant_id IS ?2;");
        defer _ = sqlite.sqlite3_finalize(statement);
        var result = bindText(statement, 1, key);
        if (result == sqlite.SQLITE_OK) result = if (tenant_id) |value| bindText(statement, 2, value) else sqlite.sqlite3_bind_null(statement, 2);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_step(statement);
        if (result == sqlite.SQLITE_DONE) return null;
        if (result != sqlite.SQLITE_ROW) return mapSqliteCode(sqlite.sqlite3_errcode(db));
        const payload_length: usize = @intCast(sqlite.sqlite3_column_bytes(statement, 6));
        if (payload_length > max_payload) return error.PayloadTooLarge;
        return try copyRecord(allocator, statement);
    }

    pub fn getRecordAt(self: *Store, allocator: std.mem.Allocator, key: []const u8, tenant_id: ?[]const u8) Error!?Record {
        const held = self.acquireAccess();
        defer self.releaseAccess(held);
        const db = try self.dbHandle();
        const statement = try self.prepare("SELECT key, kind, kv_format, schema_version, revision, tenant_id, payload, updated_at_ms FROM kvstore_records WHERE key = ?1 AND tenant_id IS ?2;");
        defer _ = sqlite.sqlite3_finalize(statement);
        var result = bindText(statement, 1, key);
        if (result == sqlite.SQLITE_OK) result = if (tenant_id) |value| bindText(statement, 2, value) else sqlite.sqlite3_bind_null(statement, 2);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_step(statement);
        if (result == sqlite.SQLITE_DONE) return null;
        if (result != sqlite.SQLITE_ROW) return mapSqliteCode(sqlite.sqlite3_errcode(db));
        const copied = try copyRecord(allocator, statement);
        return copied;
    }

    pub fn updateRecord(self: *Store, record: RecordInput, expected_revision: i64) Error!void {
        try self.beginWrite();
        var committed = false;
        defer if (!committed) self.rollbackWrite();
        try self.updateRecordInTransaction(record, expected_revision);
        try self.commitWrite();
        committed = true;
    }

    pub fn deleteRecord(self: *Store, key: []const u8, tenant_id: ?[]const u8, expected_revision: i64) Error!void {
        try self.beginWrite();
        var committed = false;
        defer if (!committed) self.rollbackWrite();
        try self.deleteRecordInTransaction(key, tenant_id, expected_revision);
        try self.commitWrite();
        committed = true;
    }

    pub fn putIndex(self: *Store, tenant_id: []const u8, kind: []const u8, index_name: []const u8, index_value: []const u8, key: []const u8) Error!void {
        try self.beginWrite();
        var committed = false;
        defer if (!committed) self.rollbackWrite();
        try self.putIndexInTransaction(tenant_id, kind, index_name, index_value, key);
        try self.commitWrite();
        committed = true;
    }

    pub fn lookupIndex(self: *Store, allocator: std.mem.Allocator, tenant_id: []const u8, kind: []const u8, index_name: []const u8, index_value: []const u8) Error!?[]u8 {
        const held = self.acquireAccess();
        defer self.releaseAccess(held);
        const statement = try self.prepare("SELECT key FROM kvstore_indexes WHERE tenant_id = ?1 AND kind = ?2 AND index_name = ?3 AND index_value = ?4;");
        defer _ = sqlite.sqlite3_finalize(statement);
        if (bindText(statement, 1, tenant_id) != sqlite.SQLITE_OK or bindText(statement, 2, kind) != sqlite.SQLITE_OK or bindText(statement, 3, index_name) != sqlite.SQLITE_OK or bindText(statement, 4, index_value) != sqlite.SQLITE_OK) return error.Sqlite;
        const result = sqlite.sqlite3_step(statement);
        if (result == sqlite.SQLITE_DONE) return null;
        if (result != sqlite.SQLITE_ROW) return mapSqliteCode(result);
        const key = try copyTextColumn(allocator, statement, 0);
        if (!(try self.recordExists(key, tenant_id, kind))) {
            allocator.free(key);
            return error.StaleIndex;
        }
        return key;
    }

    /// Like `get`, with an explicit observation timestamp for deterministic
    /// callers and tests.
    pub fn getAt(self: *Store, allocator: std.mem.Allocator, key: []const u8, observed_at_ms: i64) Error!?[]u8 {
        const held = self.acquireAccess();
        defer self.releaseAccess(held);
        const db = try self.dbHandle();
        const sql = "SELECT value FROM kvstore_entries WHERE key = ?1 AND (expires_at_ms IS NULL OR expires_at_ms > ?2);";
        var statement: ?*sqlite.sqlite3_stmt = null;
        var sql_z: [sql.len + 1]u8 = undefined;
        @memcpy(sql_z[0..sql.len], sql);
        sql_z[sql.len] = 0;
        var result = sqlite.sqlite3_prepare_v2(db, &sql_z, @intCast(sql.len), &statement, null);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        defer _ = sqlite.sqlite3_finalize(statement.?);

        result = bindBlob(statement.?, 1, key);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_bind_int64(statement.?, 2, observed_at_ms);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_step(statement.?);
        if (result == sqlite.SQLITE_DONE) return null;
        if (result != sqlite.SQLITE_ROW) return mapSqliteCode(result);

        const length: usize = @intCast(sqlite.sqlite3_column_bytes(statement.?, 0));
        const value = allocator.alloc(u8, length) catch return error.Sqlite;
        errdefer allocator.free(value);
        if (length != 0) {
            const blob = sqlite.sqlite3_column_blob(statement.?, 0) orelse return error.Sqlite;
            @memcpy(value, @as([*]const u8, @ptrCast(blob))[0..length]);
        }
        return value;
    }

    /// Return an owned copy of a committed outbox event, or `null` when the
    /// event identity is absent. The caller must release a non-null result
    /// with `OutboxRecord.deinit`.
    pub fn getOutboxEvent(self: *Store, allocator: std.mem.Allocator, event_id: []const u8) Error!?OutboxRecord {
        const held = self.acquireAccess();
        defer self.releaseAccess(held);
        const statement = try self.prepare("SELECT event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms FROM outbox WHERE event_id = ?1;");
        defer _ = sqlite.sqlite3_finalize(statement);
        if (sqlite.sqlite3_bind_text(statement, 1, event_id.ptr, @intCast(event_id.len), null) != sqlite.SQLITE_OK) return error.Sqlite;
        const result = sqlite.sqlite3_step(statement);
        if (result == sqlite.SQLITE_DONE) return null;
        if (result != sqlite.SQLITE_ROW) return mapSqliteCode(result);

        const event_id_copy = try copyTextColumn(allocator, statement, 0);
        errdefer allocator.free(event_id_copy);
        const destination = try copyTextColumn(allocator, statement, 1);
        errdefer allocator.free(destination);
        const event_type = try copyTextColumn(allocator, statement, 2);
        errdefer allocator.free(event_type);
        const aggregate_id = try copyTextColumn(allocator, statement, 3);
        errdefer allocator.free(aggregate_id);
        const payload = try copyColumn(allocator, statement, 4);
        return .{
            .allocator = allocator,
            .event_id = event_id_copy,
            .destination = destination,
            .event_type = event_type,
            .aggregate_id = aggregate_id,
            .payload = payload,
            .available_at_ms = sqlite.sqlite3_column_int64(statement, 5),
            .created_at_ms = sqlite.sqlite3_column_int64(statement, 6),
        };
    }

    /// Remove `key`, returning whether a row was removed. An absent key is a
    /// successful no-op and returns `false`.
    pub fn deleteRaw(self: *Store, key: []const u8) Error!bool {
        try self.beginWrite();
        var committed = false;
        defer if (!committed) self.rollbackWrite();
        const removed = try self.deleteInTransaction(key);
        try self.commitWrite();
        committed = true;
        return removed;
    }

    /// Return the durable mutation version for `key`, or `null` when absent.
    pub fn version(self: *Store, key: []const u8) Error!?u64 {
        return self.versionAt(key, nowMs());
    }

    pub fn versionAt(self: *Store, key: []const u8, observed_at_ms: i64) Error!?u64 {
        const held = self.acquireAccess();
        defer self.releaseAccess(held);
        const db = try self.dbHandle();
        const sql = "SELECT version FROM kvstore_entries WHERE key = ?1 AND (expires_at_ms IS NULL OR expires_at_ms > ?2);";
        const statement = try self.prepare(sql);
        defer _ = sqlite.sqlite3_finalize(statement);
        const result = sqlite.sqlite3_bind_blob(statement, 1, blobPointer(key), @intCast(key.len), null);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        const time_result = sqlite.sqlite3_bind_int64(statement, 2, observed_at_ms);
        if (time_result != sqlite.SQLITE_OK) return mapSqliteCode(time_result);
        return switch (sqlite.sqlite3_step(statement)) {
            sqlite.SQLITE_ROW => @intCast(sqlite.sqlite3_column_int64(statement, 0)),
            sqlite.SQLITE_DONE => null,
            else => mapSqliteCode(sqlite.sqlite3_errcode(db)),
        };
    }

    pub const getVersion = version;

    /// Return one ordered page of live rows whose keys start with `prefix`.
    /// The returned keys, values, entries array, and cursor are owned by the
    /// page and must be released with `ScanPage.deinit`.
    pub fn scan(self: *Store, allocator: std.mem.Allocator, prefix: []const u8, cursor: ?[]const u8, limit: usize, observed_at_ms: i64) Error!ScanPage {
        const held = self.acquireAccess();
        defer self.releaseAccess(held);
        if (limit == 0 or limit > max_scan_limit) return error.InvalidLimit;
        if (cursor) |value| {
            if (prefix.len != 0 and (value.len < prefix.len or !std.mem.startsWith(u8, value, prefix))) return error.InvalidCursor;
        }

        const capacity = limit;
        var entries = allocator.alloc(ScanEntry, capacity) catch return error.Sqlite;
        var initialized: usize = 0;
        errdefer {
            for (entries[0..initialized]) |entry| {
                allocator.free(entry.key);
                allocator.free(entry.value);
            }
            allocator.free(entries);
        }

        const has_cursor = cursor != null;
        const sql_with_cursor = "SELECT key, value FROM kvstore_entries WHERE (expires_at_ms IS NULL OR expires_at_ms > ?1) AND (?2 = 0 OR substr(key, 1, ?2) = ?3) AND key > ?4 ORDER BY key LIMIT ?5;";
        const sql_without_cursor = "SELECT key, value FROM kvstore_entries WHERE (expires_at_ms IS NULL OR expires_at_ms > ?1) AND (?2 = 0 OR substr(key, 1, ?2) = ?3) ORDER BY key LIMIT ?4;";
        const statement = if (has_cursor) try self.prepare(sql_with_cursor) else try self.prepare(sql_without_cursor);
        defer _ = sqlite.sqlite3_finalize(statement);
        var result = sqlite.sqlite3_bind_int64(statement, 1, observed_at_ms);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_bind_int64(statement, 2, @intCast(prefix.len));
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = bindBlob(statement, 3, prefix);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        var parameter: c_int = 4;
        if (cursor) |value| {
            result = bindBlob(statement, parameter, value);
            if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
            parameter += 1;
        }
        result = sqlite.sqlite3_bind_int64(statement, parameter, @intCast(limit + 1));
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);

        var has_more = false;
        while (true) {
            result = sqlite.sqlite3_step(statement);
            if (result == sqlite.SQLITE_DONE) break;
            if (result != sqlite.SQLITE_ROW) return mapSqliteCode(result);
            if (initialized == limit) {
                has_more = true;
                break;
            }
            const key = try copyColumn(allocator, statement, 0);
            const value = copyColumn(allocator, statement, 1) catch |err| {
                allocator.free(key);
                return err;
            };
            entries[initialized] = .{ .key = key, .value = value };
            initialized += 1;
        }
        var next_cursor: ?[]u8 = null;
        if (has_more and initialized != 0) {
            next_cursor = allocator.dupe(u8, entries[initialized - 1].key) catch return error.Sqlite;
        }
        return .{ .entries = entries[0..initialized], .cursor = next_cursor, .allocator = allocator, .storage = entries };
    }

    /// Delete at most `limit` rows expired at `observed_at_ms`, in key order.
    pub fn cleanupExpired(self: *Store, observed_at_ms: i64, limit: usize) Error!usize {
        if (limit == 0) return 0;
        try self.beginWrite();
        var committed = false;
        defer if (!committed) self.rollbackWrite();
        const db = try self.dbHandle();
        const statement = try self.prepare("DELETE FROM kvstore_entries WHERE key IN (SELECT key FROM kvstore_entries WHERE expires_at_ms IS NOT NULL AND expires_at_ms <= ?1 ORDER BY key LIMIT ?2);");
        defer _ = sqlite.sqlite3_finalize(statement);
        var result = sqlite.sqlite3_bind_int64(statement, 1, observed_at_ms);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_bind_int64(statement, 2, @intCast(limit));
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_step(statement);
        if (result != sqlite.SQLITE_DONE) return mapSqliteCode(result);
        const removed = sqlite.sqlite3_changes(db);
        try self.commitWrite();
        committed = true;
        return @intCast(removed);
    }

    /// Replace a complete value only when the stored version matches. A
    /// mismatch, including a missing key, returns false without mutation.
    pub fn compareAndSwap(self: *Store, key: []const u8, expected_version: u64, value: []const u8) Error!bool {
        try self.beginWrite();
        var committed = false;
        defer if (!committed) self.rollbackWrite();
        const matched = try self.compareAndSwapInTransaction(key, expected_version, value);
        if (!matched) {
            self.rollbackWrite();
            committed = true;
            return false;
        }
        try self.commitWrite();
        committed = true;
        return true;
    }

    /// Atomically add `amount` to a signed 64-bit counter. Missing keys start
    /// at zero. Counter values are mirrored as big-endian bytes for `get`.
    pub fn increment(self: *Store, key: []const u8, amount: i64) Error!i64 {
        try self.beginWrite();
        var committed = false;
        defer if (!committed) self.rollbackWrite();
        const value = try self.incrementInTransaction(key, amount);
        try self.commitWrite();
        committed = true;
        return value;
    }

    /// Apply all operations in one transaction. Any error, including a CAS
    /// mismatch, rolls back every earlier operation in the batch.
    pub fn applyBatch(self: *Store, operations: []const BatchOperation) Error!void {
        try self.beginWrite();
        var committed = false;
        defer if (!committed) self.rollbackWrite();
        for (operations) |operation| switch (operation) {
            .put => |put_operation| try self.putInTransaction(put_operation.key, put_operation.value, null, nowMs()),
            .delete => |key| _ = try self.deleteInTransaction(key),
            .increment => |increment_operation| _ = try self.incrementInTransaction(increment_operation.key, increment_operation.amount),
            .compare_and_swap => |cas| {
                if (!(try self.compareAndSwapInTransaction(cas.key, cas.expected_version, cas.value))) return error.CasMismatch;
            },
        };
        try self.commitWrite();
        committed = true;
    }

    pub const batch = applyBatch;

    /// Return whether `key` has a stored value.
    pub fn exists(self: *Store, key: []const u8) Error!bool {
        return self.existsAt(key, nowMs());
    }

    pub fn existsAt(self: *Store, key: []const u8, observed_at_ms: i64) Error!bool {
        const held = self.acquireAccess();
        defer self.releaseAccess(held);
        const db = try self.dbHandle();
        const sql = "SELECT 1 FROM kvstore_entries WHERE key = ?1 AND (expires_at_ms IS NULL OR expires_at_ms > ?2);";
        var statement: ?*sqlite.sqlite3_stmt = null;
        var sql_z: [sql.len + 1]u8 = undefined;
        @memcpy(sql_z[0..sql.len], sql);
        sql_z[sql.len] = 0;
        var result = sqlite.sqlite3_prepare_v2(db, &sql_z, @intCast(sql.len), &statement, null);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        defer _ = sqlite.sqlite3_finalize(statement.?);

        result = bindBlob(statement.?, 1, key);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_bind_int64(statement.?, 2, observed_at_ms);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_step(statement.?);
        return switch (result) {
            sqlite.SQLITE_ROW => true,
            sqlite.SQLITE_DONE => false,
            else => mapSqliteCode(result),
        };
    }

    pub fn sqliteVersion() [*:0]const u8 {
        return sqlite.sqlite3_libversion();
    }

    fn initialize(self: *Store, create_outbox: bool) Error!void {
        const db = try self.dbHandle();
        if (sqlite.sqlite3_busy_timeout(db, @intCast(busy_timeout_ms)) != sqlite.SQLITE_OK) {
            return mapSqliteCode(sqlite.sqlite3_errcode(db));
        }
        try self.exec("PRAGMA journal_mode=WAL;");
        try self.exec("PRAGMA synchronous=FULL;");
        try self.exec("PRAGMA foreign_keys=ON;");
        if (try self.hasTable("kv_entries") or try self.hasTable("kv_indexes")) return error.LegacySchema;
        try self.exec("CREATE TABLE IF NOT EXISTS kvstore_entries (key BLOB PRIMARY KEY NOT NULL, value BLOB NOT NULL, version INTEGER NOT NULL DEFAULT 1, counter INTEGER, expires_at_ms INTEGER, updated_at_ms INTEGER NOT NULL DEFAULT 0) WITHOUT ROWID;");
        try self.exec("CREATE TABLE IF NOT EXISTS kvstore_internal_schema (version INTEGER PRIMARY KEY CHECK(version > 0));");
        try self.beginWrite();
        var committed = false;
        defer if (!committed) self.rollbackWrite();
        if (!(try self.hasInternalMigration(1))) {
            if (create_outbox) try self.exec("CREATE TABLE IF NOT EXISTS outbox (tenant_id TEXT NOT NULL DEFAULT 'tenant-a', event_id TEXT NOT NULL, destination TEXT NOT NULL, event_type TEXT NOT NULL, aggregate_id TEXT NOT NULL, payload BLOB NOT NULL, state TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'processing', 'delivered', 'dead')), attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0), available_at_ms INTEGER NOT NULL, created_at_ms INTEGER NOT NULL, lease_expires_at_ms INTEGER, lease_token TEXT, delivered_at_ms INTEGER, last_error TEXT, CHECK (lease_expires_at_ms IS NULL OR lease_expires_at_ms >= 0), CHECK (delivered_at_ms IS NULL OR delivered_at_ms >= 0), PRIMARY KEY (tenant_id, event_id));");
            try self.exec("CREATE TABLE IF NOT EXISTS kvstore_records (key TEXT PRIMARY KEY NOT NULL, kind TEXT NOT NULL, kv_format INTEGER NOT NULL, schema_version INTEGER NOT NULL, revision INTEGER NOT NULL CHECK (revision >= 1), tenant_id TEXT, payload BLOB NOT NULL, updated_at_ms INTEGER NOT NULL) WITHOUT ROWID;");
            try self.exec("CREATE TABLE IF NOT EXISTS kvstore_indexes (tenant_id TEXT NOT NULL, kind TEXT NOT NULL, index_name TEXT NOT NULL, index_value TEXT NOT NULL, key TEXT NOT NULL, PRIMARY KEY (tenant_id, kind, index_name, index_value), UNIQUE (tenant_id, kind, index_name, key), FOREIGN KEY (key) REFERENCES kvstore_records(key) ON DELETE CASCADE);");
            try self.exec("CREATE INDEX IF NOT EXISTS kvstore_indexes_by_key ON kvstore_indexes(tenant_id, kind, index_name, key);");
            try self.exec("INSERT INTO kvstore_internal_schema(version) VALUES (1);");
        }
        try self.exec("COMMIT;");
        self.transaction_active = false;
        self.releaseAccess(true);
        committed = true;
        if (!(try self.hasColumn("kvstore_entries", "version"))) {
            try self.exec("ALTER TABLE kvstore_entries ADD COLUMN version INTEGER NOT NULL DEFAULT 1;");
        }
        if (!(try self.hasColumn("kvstore_entries", "counter"))) {
            try self.exec("ALTER TABLE kvstore_entries ADD COLUMN counter INTEGER;");
        }
        if (!(try self.hasColumn("kvstore_entries", "expires_at_ms"))) {
            try self.exec("ALTER TABLE kvstore_entries ADD COLUMN expires_at_ms INTEGER;");
        }
        if (!(try self.hasColumn("kvstore_entries", "updated_at_ms"))) {
            try self.exec("ALTER TABLE kvstore_entries ADD COLUMN updated_at_ms INTEGER NOT NULL DEFAULT 0;");
        }
    }

    fn insertRecordInTransaction(self: *Store, record: RecordInput) Error!void {
        const statement = try self.prepare("INSERT INTO kvstore_records(key, kind, kv_format, schema_version, revision, tenant_id, payload, updated_at_ms) VALUES (?1, ?2, ?3, ?4, 1, ?5, ?6, ?7);");
        defer _ = sqlite.sqlite3_finalize(statement);
        var result = bindText(statement, 1, record.key);
        if (result == sqlite.SQLITE_OK) result = bindText(statement, 2, record.kind);
        if (result == sqlite.SQLITE_OK) result = sqlite.sqlite3_bind_int64(statement, 3, record.kv_format);
        if (result == sqlite.SQLITE_OK) result = sqlite.sqlite3_bind_int64(statement, 4, record.schema_version);
        if (result == sqlite.SQLITE_OK) result = if (record.tenant_id) |tenant| bindText(statement, 5, tenant) else sqlite.sqlite3_bind_null(statement, 5);
        if (result == sqlite.SQLITE_OK) result = bindBlob(statement, 6, record.payload);
        if (result == sqlite.SQLITE_OK) result = sqlite.sqlite3_bind_int64(statement, 7, record.updated_at_ms);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_step(statement);
        if (result == sqlite.SQLITE_CONSTRAINT) return error.DuplicateKey;
        if (result != sqlite.SQLITE_DONE) return mapSqliteCode(result);
    }

    fn updateRecordInTransaction(self: *Store, record: RecordInput, expected_revision: i64) Error!void {
        const statement = try self.prepare("UPDATE kvstore_records SET kind = ?1, kv_format = ?2, schema_version = ?3, revision = revision + 1, payload = ?4, updated_at_ms = ?5 WHERE key = ?6 AND tenant_id IS ?7 AND revision = ?8;");
        defer _ = sqlite.sqlite3_finalize(statement);
        var result = bindText(statement, 1, record.kind);
        if (result == sqlite.SQLITE_OK) result = sqlite.sqlite3_bind_int64(statement, 2, record.kv_format);
        if (result == sqlite.SQLITE_OK) result = sqlite.sqlite3_bind_int64(statement, 3, record.schema_version);
        if (result == sqlite.SQLITE_OK) result = bindBlob(statement, 4, record.payload);
        if (result == sqlite.SQLITE_OK) result = sqlite.sqlite3_bind_int64(statement, 5, record.updated_at_ms);
        if (result == sqlite.SQLITE_OK) result = bindText(statement, 6, record.key);
        if (result == sqlite.SQLITE_OK) result = if (record.tenant_id) |tenant| bindText(statement, 7, tenant) else sqlite.sqlite3_bind_null(statement, 7);
        if (result == sqlite.SQLITE_OK) result = sqlite.sqlite3_bind_int64(statement, 8, expected_revision);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_step(statement);
        if (result != sqlite.SQLITE_DONE) return mapSqliteCode(result);
        if (sqlite.sqlite3_changes(try self.dbHandle()) == 1) return;
        if (!(try self.recordExists(record.key, record.tenant_id, null))) return error.NotFound;
        return error.Conflict;
    }

    fn deleteRecordInTransaction(self: *Store, key: []const u8, tenant_id: ?[]const u8, expected_revision: i64) Error!void {
        const statement = try self.prepare("DELETE FROM kvstore_records WHERE key = ?1 AND tenant_id IS ?2 AND revision = ?3;");
        defer _ = sqlite.sqlite3_finalize(statement);
        var result = bindText(statement, 1, key);
        if (result == sqlite.SQLITE_OK) result = if (tenant_id) |tenant| bindText(statement, 2, tenant) else sqlite.sqlite3_bind_null(statement, 2);
        if (result == sqlite.SQLITE_OK) result = sqlite.sqlite3_bind_int64(statement, 3, expected_revision);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_step(statement);
        if (result != sqlite.SQLITE_DONE) return mapSqliteCode(result);
        if (sqlite.sqlite3_changes(try self.dbHandle()) == 1) return;
        if (!(try self.recordExists(key, tenant_id, null))) return error.NotFound;
        return error.Conflict;
    }

    fn putIndexInTransaction(self: *Store, tenant_id: []const u8, kind: []const u8, index_name: []const u8, index_value: []const u8, key: []const u8) Error!void {
        if (!(try self.recordExists(key, tenant_id, kind))) return error.NotFound;
        const statement = try self.prepare("INSERT INTO kvstore_indexes(tenant_id, kind, index_name, index_value, key) VALUES (?1, ?2, ?3, ?4, ?5);");
        defer _ = sqlite.sqlite3_finalize(statement);
        var result = bindText(statement, 1, tenant_id);
        if (result == sqlite.SQLITE_OK) result = bindText(statement, 2, kind);
        if (result == sqlite.SQLITE_OK) result = bindText(statement, 3, index_name);
        if (result == sqlite.SQLITE_OK) result = bindText(statement, 4, index_value);
        if (result == sqlite.SQLITE_OK) result = bindText(statement, 5, key);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_step(statement);
        if (result == sqlite.SQLITE_CONSTRAINT) return error.DuplicateIndex;
        if (result != sqlite.SQLITE_DONE) return mapSqliteCode(result);
    }

    fn replaceIndexInTransaction(self: *Store, tenant_id: []const u8, kind: []const u8, index_name: []const u8, old_value: []const u8, new_value: []const u8, key: []const u8) Error!void {
        const remove = try self.prepare("DELETE FROM kvstore_indexes WHERE tenant_id = ?1 AND kind = ?2 AND index_name = ?3 AND index_value = ?4 AND key = ?5;");
        defer _ = sqlite.sqlite3_finalize(remove);
        var result = bindText(remove, 1, tenant_id);
        if (result == sqlite.SQLITE_OK) result = bindText(remove, 2, kind);
        if (result == sqlite.SQLITE_OK) result = bindText(remove, 3, index_name);
        if (result == sqlite.SQLITE_OK) result = bindText(remove, 4, old_value);
        if (result == sqlite.SQLITE_OK) result = bindText(remove, 5, key);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_step(remove);
        if (result != sqlite.SQLITE_DONE) return mapSqliteCode(result);
        try self.putIndexInTransaction(tenant_id, kind, index_name, new_value, key);
    }

    fn recordExists(self: *Store, key: []const u8, tenant_id: ?[]const u8, kind: ?[]const u8) Error!bool {
        const statement = try self.prepare("SELECT 1 FROM kvstore_records WHERE key = ?1 AND tenant_id IS ?2 AND (?3 IS NULL OR kind = ?3);");
        defer _ = sqlite.sqlite3_finalize(statement);
        var result = bindText(statement, 1, key);
        if (result == sqlite.SQLITE_OK) result = if (tenant_id) |tenant| bindText(statement, 2, tenant) else sqlite.sqlite3_bind_null(statement, 2);
        if (result == sqlite.SQLITE_OK) result = if (kind) |value| bindText(statement, 3, value) else sqlite.sqlite3_bind_null(statement, 3);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_step(statement);
        return switch (result) {
            sqlite.SQLITE_ROW => true,
            sqlite.SQLITE_DONE => false,
            else => mapSqliteCode(result),
        };
    }

    fn beginWrite(self: *Store) Error!void {
        if (self.transaction_active) return error.TransactionActive;
        _ = self.acquireAccess();
        errdefer self.releaseAccess(true);
        try self.exec("BEGIN IMMEDIATE;");
        self.transaction_active = true;
    }

    fn commitWrite(self: *Store) Error!void {
        if (self.fault_hook) |hook| try hook(self.fault_context, .commit);
        self.exec("COMMIT;") catch |err| {
            self.rollbackWrite();
            return err;
        };
        self.transaction_active = false;
        self.releaseAccess(true);
    }

    fn rollbackWrite(self: *Store) void {
        self.exec("ROLLBACK;") catch {};
        self.transaction_active = false;
        self.releaseAccess(true);
    }

    fn acquireAccess(self: *Store) bool {
        if (self.access) |access| {
            if (!self.access_held) {
                access.lock(access.context);
                self.access_held = true;
                return true;
            }
        }
        return false;
    }

    fn releaseAccess(self: *Store, acquired: bool) void {
        if (!acquired) return;
        if (self.access) |access| {
            self.access_held = false;
            access.unlock(access.context);
        }
    }

    fn prepare(self: *Store, comptime sql: []const u8) Error!*sqlite.sqlite3_stmt {
        const db = try self.dbHandle();
        var statement: ?*sqlite.sqlite3_stmt = null;
        var sql_z: [sql.len + 1]u8 = undefined;
        @memcpy(sql_z[0..sql.len], sql);
        sql_z[sql.len] = 0;
        const result = sqlite.sqlite3_prepare_v2(db, &sql_z, @intCast(sql.len), &statement, null);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        return statement.?;
    }

    fn putInTransaction(self: *Store, key: []const u8, value: []const u8, expires_at_ms: ?i64, updated_at_ms: i64) Error!void {
        const statement = try self.prepare("INSERT INTO kvstore_entries(key, value, version, counter, expires_at_ms, updated_at_ms) VALUES (?1, ?2, 1, NULL, ?3, ?4) ON CONFLICT(key) DO UPDATE SET value = excluded.value, version = kvstore_entries.version + 1, counter = NULL, expires_at_ms = excluded.expires_at_ms, updated_at_ms = excluded.updated_at_ms;");
        defer _ = sqlite.sqlite3_finalize(statement);
        var result = bindBlob(statement, 1, key);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = bindBlob(statement, 2, value);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = if (expires_at_ms) |expiry| sqlite.sqlite3_bind_int64(statement, 3, expiry) else sqlite.sqlite3_bind_null(statement, 3);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_bind_int64(statement, 4, updated_at_ms);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_step(statement);
        if (result != sqlite.SQLITE_DONE) return mapSqliteCode(result);
    }

    fn insertRawInTransaction(self: *Store, key: []const u8, value: []const u8) Error!void {
        const statement = try self.prepare("INSERT INTO kvstore_entries(key, value, version, counter, expires_at_ms, updated_at_ms) VALUES (?1, ?2, 1, NULL, NULL, ?3);");
        defer _ = sqlite.sqlite3_finalize(statement);
        var result = bindBlob(statement, 1, key);
        if (result == sqlite.SQLITE_OK) result = bindBlob(statement, 2, value);
        if (result == sqlite.SQLITE_OK) result = sqlite.sqlite3_bind_int64(statement, 3, nowMs());
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_step(statement);
        if (result == sqlite.SQLITE_CONSTRAINT) return error.Constraint;
        if (result != sqlite.SQLITE_DONE) return mapSqliteCode(result);
    }

    fn deleteInTransaction(self: *Store, key: []const u8) Error!bool {
        const db = try self.dbHandle();
        const statement = try self.prepare("DELETE FROM kvstore_entries WHERE key = ?1;");
        defer _ = sqlite.sqlite3_finalize(statement);
        const result = bindBlob(statement, 1, key);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        if (sqlite.sqlite3_step(statement) != sqlite.SQLITE_DONE) return mapSqliteCode(sqlite.sqlite3_errcode(db));
        return sqlite.sqlite3_changes(db) != 0;
    }

    fn compareAndSwapInTransaction(self: *Store, key: []const u8, expected_version: u64, value: []const u8) Error!bool {
        const statement = try self.prepare("UPDATE kvstore_entries SET value = ?2, version = version + 1, counter = NULL, expires_at_ms = NULL, updated_at_ms = ?4 WHERE key = ?1 AND version = ?3 AND (expires_at_ms IS NULL OR expires_at_ms > ?5);");
        defer _ = sqlite.sqlite3_finalize(statement);
        var result = bindBlob(statement, 1, key);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = bindBlob(statement, 2, value);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_bind_int64(statement, 3, std.math.cast(i64, expected_version) orelse return false);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_bind_int64(statement, 4, nowMs());
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_bind_int64(statement, 5, nowMs());
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_step(statement);
        if (result != sqlite.SQLITE_DONE) return mapSqliteCode(result);
        return sqlite.sqlite3_changes(try self.dbHandle()) != 0;
    }

    fn incrementInTransaction(self: *Store, key: []const u8, amount: i64) Error!i64 {
        const db = try self.dbHandle();
        const observation = nowMs();
        const select = try self.prepare("SELECT counter, version FROM kvstore_entries WHERE key = ?1 AND (expires_at_ms IS NULL OR expires_at_ms > ?2);");
        defer _ = sqlite.sqlite3_finalize(select);
        var result = bindBlob(select, 1, key);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_bind_int64(select, 2, observation);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        const step = sqlite.sqlite3_step(select);
        if (step != sqlite.SQLITE_ROW and step != sqlite.SQLITE_DONE) return mapSqliteCode(step);

        var old: i64 = 0;
        var version_value: i64 = 0;
        if (step == sqlite.SQLITE_ROW) {
            if (sqlite.sqlite3_column_type(select, 0) == sqlite.SQLITE_NULL) return error.InvalidCounter;
            old = sqlite.sqlite3_column_int64(select, 0);
            version_value = sqlite.sqlite3_column_int64(select, 1);
        }
        const new_value = std.math.add(i64, old, amount) catch return error.CounterOverflow;
        const bytes = encodeCounter(new_value);
        if (step == sqlite.SQLITE_DONE) {
            // A physically retained expired row is logically missing, but
            // must be removed before the insert can reuse its primary key.
            const purge = try self.prepare("DELETE FROM kvstore_entries WHERE key = ?1 AND expires_at_ms IS NOT NULL AND expires_at_ms <= ?2;");
            defer _ = sqlite.sqlite3_finalize(purge);
            result = bindBlob(purge, 1, key);
            if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
            result = sqlite.sqlite3_bind_int64(purge, 2, observation);
            if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
            result = sqlite.sqlite3_step(purge);
            if (result != sqlite.SQLITE_DONE) return mapSqliteCode(result);
            const insert = try self.prepare("INSERT INTO kvstore_entries(key, value, version, counter, expires_at_ms, updated_at_ms) VALUES (?1, ?2, 1, ?3, NULL, ?4);");
            defer _ = sqlite.sqlite3_finalize(insert);
            result = bindBlob(insert, 1, key);
            if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
            result = bindBlob(insert, 2, &bytes);
            if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
            result = sqlite.sqlite3_bind_int64(insert, 3, new_value);
            if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
            result = sqlite.sqlite3_bind_int64(insert, 4, observation);
            if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
            result = sqlite.sqlite3_step(insert);
        } else {
            const update = try self.prepare("UPDATE kvstore_entries SET value = ?2, version = ?3, counter = ?4, expires_at_ms = NULL, updated_at_ms = ?5 WHERE key = ?1;");
            defer _ = sqlite.sqlite3_finalize(update);
            result = bindBlob(update, 1, key);
            if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
            result = bindBlob(update, 2, &bytes);
            if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
            result = sqlite.sqlite3_bind_int64(update, 3, version_value + 1);
            if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
            result = sqlite.sqlite3_bind_int64(update, 4, new_value);
            if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
            result = sqlite.sqlite3_bind_int64(update, 5, observation);
            if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
            result = sqlite.sqlite3_step(update);
        }
        if (result != sqlite.SQLITE_DONE) return mapSqliteCode(result);
        _ = db;
        return new_value;
    }

    fn hasColumn(self: *Store, table: []const u8, column: []const u8) Error!bool {
        const db = try self.dbHandle();
        var sql_buffer: [128]u8 = undefined;
        const sql = std.fmt.bufPrint(&sql_buffer, "PRAGMA table_info({s});", .{table}) catch return error.Sqlite;
        var statement: ?*sqlite.sqlite3_stmt = null;
        const result = sqlite.sqlite3_prepare_v2(db, sql.ptr, @intCast(sql.len), &statement, null);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        defer _ = sqlite.sqlite3_finalize(statement.?);
        while (sqlite.sqlite3_step(statement.?) == sqlite.SQLITE_ROW) {
            const name = sqlite.sqlite3_column_text(statement.?, 1) orelse continue;
            if (std.mem.eql(u8, std.mem.span(name), column)) return true;
        }
        return false;
    }

    fn hasTable(self: *Store, table: []const u8) Error!bool {
        const statement = try self.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1;");
        defer _ = sqlite.sqlite3_finalize(statement);
        const result = bindText(statement, 1, table);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        return sqlite.sqlite3_step(statement) == sqlite.SQLITE_ROW;
    }

    fn hasInternalMigration(self: *Store, migration_version: u32) Error!bool {
        const statement = try self.prepare("SELECT 1 FROM kvstore_internal_schema WHERE version = ?1;");
        defer _ = sqlite.sqlite3_finalize(statement);
        var result = sqlite.sqlite3_bind_int64(statement, 1, @intCast(migration_version));
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        result = sqlite.sqlite3_step(statement);
        return result == sqlite.SQLITE_ROW;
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

    fn hasMigration(self: *Store, migration_version: u32) Error!bool {
        const db = try self.dbHandle();
        var statement: ?*sqlite.sqlite3_stmt = null;
        const sql = "SELECT 1 FROM kvstore_schema WHERE version = ?1;";
        var sql_z: [sql.len + 1]u8 = undefined;
        @memcpy(sql_z[0..sql.len], sql);
        sql_z[sql.len] = 0;
        var result = sqlite.sqlite3_prepare_v2(db, &sql_z, @intCast(sql.len), &statement, null);
        if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
        defer _ = sqlite.sqlite3_finalize(statement.?);

        result = sqlite.sqlite3_bind_int64(statement.?, @intCast(1), @intCast(migration_version));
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

pub const Transaction = struct {
    store: *Store,
    active: bool = true,

    fn ensureActive(self: *Transaction) Error!void {
        if (!self.active or !self.store.transaction_active) return error.TransactionClosed;
        _ = try self.store.dbHandle();
    }

    /// Store a value in this transaction. Inputs are borrowed only until the
    /// call returns; SQLite copies them while executing the statement.
    pub fn putRaw(self: *Transaction, key: []const u8, value: []const u8) Error!void {
        try self.ensureActive();
        self.store.putInTransaction(key, value, null, nowMs()) catch |err| {
            self.fail();
            return err;
        };
    }

    pub fn insertRaw(self: *Transaction, key: []const u8, value: []const u8) Error!void {
        try self.ensureActive();
        self.store.insertRawInTransaction(key, value) catch |err| {
            self.fail();
            return err;
        };
    }

    pub fn insertRecord(self: *Transaction, record: RecordInput) Error!void {
        try self.ensureActive();
        self.store.insertRecordInTransaction(record) catch |err| {
            self.fail();
            return err;
        };
    }

    pub fn updateRecord(self: *Transaction, record: RecordInput, expected_revision: i64) Error!void {
        try self.ensureActive();
        self.store.updateRecordInTransaction(record, expected_revision) catch |err| {
            self.fail();
            return err;
        };
    }

    /// Read a record while retaining the transaction that may be needed to
    /// lazily migrate its payload. The returned record is owned by the caller.
    pub fn getRecordBounded(self: *Transaction, allocator: std.mem.Allocator, key: []const u8, tenant_id: ?[]const u8, max_payload: usize) Error!?Record {
        try self.ensureActive();
        return self.store.getRecordBounded(allocator, key, tenant_id, max_payload) catch |err| {
            self.fail();
            return err;
        };
    }

    pub fn deleteRecord(self: *Transaction, key: []const u8, tenant_id: ?[]const u8, expected_revision: i64) Error!void {
        try self.ensureActive();
        self.store.deleteRecordInTransaction(key, tenant_id, expected_revision) catch |err| {
            self.fail();
            return err;
        };
    }

    pub fn putIndex(self: *Transaction, tenant_id: []const u8, kind: []const u8, index_name: []const u8, index_value: []const u8, key: []const u8) Error!void {
        try self.ensureActive();
        self.store.putIndexInTransaction(tenant_id, kind, index_name, index_value, key) catch |err| {
            self.fail();
            return err;
        };
    }

    pub fn replaceIndex(self: *Transaction, tenant_id: []const u8, kind: []const u8, index_name: []const u8, old_value: []const u8, new_value: []const u8, key: []const u8) Error!void {
        try self.ensureActive();
        self.store.replaceIndexInTransaction(tenant_id, kind, index_name, old_value, new_value, key) catch |err| {
            self.fail();
            return err;
        };
    }

    /// Delete a key in this transaction. An absent key is a successful no-op.
    pub fn deleteRaw(self: *Transaction, key: []const u8) Error!bool {
        try self.ensureActive();
        const result = self.store.deleteInTransaction(key) catch |err| {
            self.fail();
            return err;
        };
        return result;
    }

    /// Enqueue an event in the same transaction as KV mutations. All fields
    /// are borrowed only for this call; SQLite copies them before it returns.
    pub fn enqueue(self: *Transaction, event: OutboxEvent) Error!void {
        try self.ensureActive();
        if (event.tenant_id.len == 0) {
            self.fail();
            return error.InvalidTenantId;
        }
        const statement = self.store.prepare("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8);") catch |err| {
            self.fail();
            return err;
        };
        defer _ = sqlite.sqlite3_finalize(statement);
        var result = bindText(statement, 1, event.tenant_id);
        if (result == sqlite.SQLITE_OK) result = bindText(statement, 2, event.event_id);
        if (result == sqlite.SQLITE_OK) result = bindText(statement, 3, event.destination);
        if (result == sqlite.SQLITE_OK) result = bindText(statement, 4, event.event_type);
        if (result == sqlite.SQLITE_OK) result = bindText(statement, 5, event.aggregate_id);
        if (result == sqlite.SQLITE_OK) result = bindBlob(statement, 6, event.payload);
        const timestamp = nowMs();
        if (result == sqlite.SQLITE_OK) result = sqlite.sqlite3_bind_int64(statement, 7, event.available_at_ms orelse timestamp);
        if (result == sqlite.SQLITE_OK) result = sqlite.sqlite3_bind_int64(statement, 8, event.created_at_ms orelse timestamp);
        if (result != sqlite.SQLITE_OK) {
            self.fail();
            return mapSqliteCode(result);
        }
        result = sqlite.sqlite3_step(statement);
        if (result != sqlite.SQLITE_DONE) {
            self.fail();
            return mapSqliteCode(result);
        }
    }

    /// Commit and consume this transaction handle. On failure the transaction
    /// is rolled back and the handle is consumed as well.
    pub fn commit(self: *Transaction) Error!void {
        try self.ensureActive();
        self.store.commitWrite() catch |err| {
            self.fail();
            return err;
        };
        self.active = false;
        self.store.transaction_active = false;
    }

    /// Roll back and consume this transaction handle. Repeated finalization
    /// returns `error.TransactionClosed`.
    pub fn rollback(self: *Transaction) Error!void {
        try self.ensureActive();
        self.fail();
    }

    fn fail(self: *Transaction) void {
        if (self.active and self.store.transaction_active) self.store.rollbackWrite();
        self.active = false;
        self.store.transaction_active = false;
    }
};

fn bindBlob(statement: *sqlite.sqlite3_stmt, index: c_int, bytes: []const u8) i32 {
    return sqlite.sqlite3_bind_blob(statement, index, blobPointer(bytes), @intCast(bytes.len), null);
}

fn bindText(statement: *sqlite.sqlite3_stmt, index: c_int, bytes: []const u8) i32 {
    return sqlite.sqlite3_bind_text(statement, index, bytes.ptr, @intCast(bytes.len), null);
}

fn blobPointer(bytes: []const u8) ?*const anyopaque {
    var empty: u8 = 0;
    return if (bytes.len == 0) @ptrCast(&empty) else @ptrCast(bytes.ptr);
}

fn copyColumn(allocator: std.mem.Allocator, statement: *sqlite.sqlite3_stmt, column: c_int) Error![]u8 {
    const length: usize = @intCast(sqlite.sqlite3_column_bytes(statement, column));
    const result = allocator.alloc(u8, length) catch return error.Sqlite;
    errdefer allocator.free(result);
    if (length != 0) {
        const blob = sqlite.sqlite3_column_blob(statement, column) orelse return error.Sqlite;
        @memcpy(result, @as([*]const u8, @ptrCast(blob))[0..length]);
    }
    return result;
}

fn copyTextColumn(allocator: std.mem.Allocator, statement: *sqlite.sqlite3_stmt, column: c_int) Error![]u8 {
    const length: usize = @intCast(sqlite.sqlite3_column_bytes(statement, column));
    const result = allocator.alloc(u8, length) catch return error.Sqlite;
    errdefer allocator.free(result);
    if (length != 0) {
        const text = sqlite.sqlite3_column_text(statement, column) orelse return error.Sqlite;
        @memcpy(result, @as([*]const u8, @ptrCast(text))[0..length]);
    }
    return result;
}

fn copyRecord(allocator: std.mem.Allocator, statement: *sqlite.sqlite3_stmt) Error!Record {
    const key = try copyTextColumn(allocator, statement, 0);
    errdefer allocator.free(key);
    const kind = try copyTextColumn(allocator, statement, 1);
    errdefer allocator.free(kind);
    const tenant = if (sqlite.sqlite3_column_type(statement, 5) == sqlite.SQLITE_NULL) null else try copyTextColumn(allocator, statement, 5);
    errdefer if (tenant) |value| allocator.free(value);
    const payload = try copyColumn(allocator, statement, 6);
    errdefer allocator.free(payload);
    return .{
        .allocator = allocator,
        .key = key,
        .kind = kind,
        .kv_format = sqlite.sqlite3_column_int64(statement, 2),
        .schema_version = sqlite.sqlite3_column_int64(statement, 3),
        .revision = sqlite.sqlite3_column_int64(statement, 4),
        .tenant_id = tenant,
        .payload = payload,
        .updated_at_ms = sqlite.sqlite3_column_int64(statement, 7),
    };
}

fn nowMs() i64 {
    var timestamp: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &timestamp) != 0) return 0;
    const nanos = @as(i128, @intCast(timestamp.sec)) * std.time.ns_per_s + @as(i128, @intCast(timestamp.nsec));
    return @intCast(@divFloor(nanos, std.time.ns_per_ms));
}

fn encodeCounter(value: i64) [8]u8 {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, value, .big);
    return bytes;
}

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
    try std.testing.expectError(error.Sqlite, store.version("closed"));
    try std.testing.expectError(error.Sqlite, store.scan(std.testing.allocator, &.{}, null, 1, 0));
    try std.testing.expectError(error.Sqlite, store.cleanupExpired(0, 1));
    try std.testing.expectError(error.Sqlite, store.compareAndSwap("closed", 1, "value"));
    try std.testing.expectError(error.Sqlite, store.increment("closed", 1));
    try std.testing.expectError(error.Sqlite, store.applyBatch(&.{.{ .put = .{ .key = "closed", .value = "value" } }}));

    var reopened = try Store.open(std.testing.allocator, path, &.{});
    defer reopened.close();
    try expectPragmaText(try reopened.dbHandle(), "journal_mode", "wal");
    try std.testing.expectEqual(@as(i64, 2), try pragmaInt(try reopened.dbHandle(), "synchronous"));
    try std.testing.expectEqual(@as(i64, 1), try pragmaInt(try reopened.dbHandle(), "foreign_keys"));
    try std.testing.expectEqual(@as(i64, busy_timeout_ms), try pragmaInt(try reopened.dbHandle(), "busy_timeout"));
}

test "CRUD preserves binary data, overwrite, deletion, and reopen" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp, "crud.db");
    defer std.testing.allocator.free(path);

    const key = &[_]u8{ 0, 0xff, 0x01, 0x80 };
    const first_value = &[_]u8{ 0, 0xff, 0x02, 0x00 };
    const replacement = &[_]u8{ 0x80, 0x00, 0xfe };

    var store = try Store.open(std.testing.allocator, path, &.{});
    defer store.close();
    try std.testing.expect(!(try store.exists(key)));
    try std.testing.expect(!(try store.deleteRaw(key)));
    try std.testing.expect((try store.getRaw(std.testing.allocator, key)) == null);

    try store.putRaw(key, first_value);
    try std.testing.expect(try store.exists(key));
    const first = (try store.getRaw(std.testing.allocator, key)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(first);
    try std.testing.expectEqualSlices(u8, first_value, first);

    try store.putRaw(key, replacement);
    const second = (try store.getRaw(std.testing.allocator, key)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(second);
    try std.testing.expectEqualSlices(u8, replacement, second);

    try std.testing.expect(try store.deleteRaw(key));
    try std.testing.expect(!(try store.exists(key)));
    try std.testing.expect(!(try store.deleteRaw(key)));

    try store.putRaw(&.{}, &.{});
    const empty = (try store.getRaw(std.testing.allocator, &.{})) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    store.close();

    var reopened = try Store.open(std.testing.allocator, path, &.{});
    defer reopened.close();
    try std.testing.expect(try reopened.exists(&.{}));
    const reopened_empty = (try reopened.getRaw(std.testing.allocator, &.{})) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(reopened_empty);
    try std.testing.expectEqual(@as(usize, 0), reopened_empty.len);
}

test "scans paginate binary prefixes and hide expired rows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp, "scans-ttl.db");
    defer std.testing.allocator.free(path);

    var store = try Store.open(std.testing.allocator, path, &.{});
    defer store.close();
    try store.putRaw(&.{ 0xff, 0x00 }, "first");
    try store.putRaw(&.{ 0xff, 0x01 }, "second");
    try store.putRaw(&.{ 0xfe, 0xff }, "other");
    try store.putWithExpiry(&.{ 0xff, 0x02 }, "at-now", 100);
    try store.putWithExpiry(&.{ 0xff, 0x03 }, "future", 200);

    var first = try store.scan(std.testing.allocator, &.{0xff}, null, 1, 100);
    defer first.deinit();
    try std.testing.expectEqual(@as(usize, 1), first.entries.len);
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0x00 }, first.entries[0].key);
    try std.testing.expectEqualSlices(u8, "first", first.entries[0].value);
    const cursor = first.cursor orelse return error.TestUnexpectedResult;

    var second = try store.scan(std.testing.allocator, &.{0xff}, cursor, 2, 100);
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 2), second.entries.len);
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0x01 }, second.entries[0].key);
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0x03 }, second.entries[1].key);
    try std.testing.expect(second.cursor == null);
    try std.testing.expectError(error.InvalidCursor, store.scan(std.testing.allocator, &.{0xff}, &.{0xfe}, 1, 100));
    try std.testing.expectError(error.InvalidLimit, store.scan(std.testing.allocator, &.{0xff}, null, 0, 100));
    try std.testing.expectError(error.InvalidLimit, store.scan(std.testing.allocator, &.{0xff}, null, max_scan_limit + 1, 100));
    var all = try store.scan(std.testing.allocator, &.{}, null, 5, 100);
    defer all.deinit();
    try std.testing.expectEqual(@as(usize, 4), all.entries.len);
    var no_match = try store.scan(std.testing.allocator, &.{0xaa}, null, 1, 100);
    defer no_match.deinit();
    try std.testing.expectEqual(@as(usize, 0), no_match.entries.len);
    try std.testing.expect(no_match.cursor == null);

    try std.testing.expect(!(try store.existsAt(&.{ 0xff, 0x02 }, 100)));
    try std.testing.expect((try store.getAt(std.testing.allocator, &.{ 0xff, 0x02 }, 100)) == null);
    try std.testing.expect((try store.versionAt(&.{ 0xff, 0x02 }, 100)) == null);
    try std.testing.expect(try store.existsAt(&.{ 0xff, 0x03 }, 100));
    try std.testing.expectEqual(@as(usize, 1), try store.cleanupExpired(100, 1));
    try std.testing.expectEqual(@as(usize, 0), try store.cleanupExpired(100, 1));
    try std.testing.expectEqual(@as(usize, 1), try store.cleanupExpired(200, 1));
    try std.testing.expect(try store.exists(&.{ 0xff, 0x00 }));
    try store.putWithExpiry("expired-counter", "not-live", -1);
    try std.testing.expectEqual(@as(i64, 3), try store.increment("expired-counter", 3));

    try store.putWithExpiry("reopen", "durable", 500);
    store.close();
    var reopened = try Store.open(std.testing.allocator, path, &.{});
    defer reopened.close();
    try std.testing.expect(try reopened.existsAt("reopen", 499));
    try std.testing.expect(!(try reopened.existsAt("reopen", 500)));
}

test "CRUD-era schema upgrades without losing rows or resetting versions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp, "legacy-schema.db");
    defer std.testing.allocator.free(path);

    try createLegacyDatabase(path);
    var store = try Store.open(std.testing.allocator, path, &.{});
    try std.testing.expectEqual(@as(u64, 1), (try store.version("legacy")).?);
    const value = (try store.getRaw(std.testing.allocator, "legacy")).?;
    defer std.testing.allocator.free(value);
    try std.testing.expectEqualStrings("before", value);
    try std.testing.expect(try store.compareAndSwap("legacy", 1, "after"));
    try std.testing.expectEqual(@as(u64, 2), (try store.version("legacy")).?);
    store.close();

    var reopened = try Store.open(std.testing.allocator, path, &.{});
    defer reopened.close();
    try std.testing.expectEqual(@as(u64, 2), (try reopened.version("legacy")).?);
    const replaced = (try reopened.getRaw(std.testing.allocator, "legacy")).?;
    defer std.testing.allocator.free(replaced);
    try std.testing.expectEqualStrings("after", replaced);
}

test "versions and compare-and-swap are durable and non-mutating on mismatch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp, "atomic-cas.db");
    defer std.testing.allocator.free(path);

    var store = try Store.open(std.testing.allocator, path, &.{});
    try std.testing.expect((try store.version(&.{1})) == null);
    try store.putRaw(&.{1}, "one");
    try std.testing.expectEqual(@as(u64, 1), (try store.version(&.{1})).?);
    try std.testing.expect(try store.compareAndSwap(&.{1}, 1, "two"));
    try std.testing.expectEqual(@as(u64, 2), (try store.version(&.{1})).?);
    try std.testing.expect(!(try store.compareAndSwap(&.{1}, 1, "stale")));
    try std.testing.expect(!(try store.compareAndSwap(&.{2}, 1, "missing")));
    try std.testing.expectEqual(@as(u64, 2), (try store.version(&.{1})).?);
    const value = (try store.getRaw(std.testing.allocator, &.{1})).?;
    defer std.testing.allocator.free(value);
    try std.testing.expectEqualStrings("two", value);
    store.close();

    var reopened = try Store.open(std.testing.allocator, path, &.{});
    defer reopened.close();
    try std.testing.expectEqual(@as(u64, 2), (try reopened.version(&.{1})).?);
}

test "increments are atomic, versioned, binary-readable, and reject invalid values" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp, "atomic-increment.db");
    defer std.testing.allocator.free(path);

    var store = try Store.open(std.testing.allocator, path, &.{});
    defer store.close();
    try std.testing.expectEqual(@as(i64, 4), try store.increment(&.{1}, 4));
    try std.testing.expectEqual(@as(u64, 1), (try store.version(&.{1})).?);
    try std.testing.expectEqual(@as(i64, -3), try store.increment(&.{1}, -7));
    try std.testing.expectEqual(@as(u64, 2), (try store.version(&.{1})).?);
    const encoded = (try store.getRaw(std.testing.allocator, &.{1})).?;
    defer std.testing.allocator.free(encoded);
    try std.testing.expectEqualSlices(u8, &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xfd }, encoded);

    try store.putRaw(&.{2}, "not a counter");
    try std.testing.expectError(error.InvalidCounter, store.increment(&.{2}, 1));
    try std.testing.expectEqual(std.math.maxInt(i64) - 3, try store.increment(&.{1}, std.math.maxInt(i64)));
    try std.testing.expectError(error.CounterOverflow, store.increment(&.{1}, 4));
    try std.testing.expectEqual(std.math.maxInt(i64) - 3, try store.increment(&.{1}, 0));
    try std.testing.expectEqual(@as(u64, 4), (try store.version(&.{1})).?);
}

test "batches commit together and rollback values and versions on failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp, "atomic-batch.db");
    defer std.testing.allocator.free(path);

    var store = try Store.open(std.testing.allocator, path, &.{});
    defer store.close();
    try store.putRaw(&.{1}, "before");
    try store.putRaw(&.{2}, "counter");
    try std.testing.expectError(error.InvalidCounter, store.applyBatch(&.{
        .{ .put = .{ .key = &.{1}, .value = "after" } },
        .{ .increment = .{ .key = &.{2}, .amount = 1 } },
    }));
    try std.testing.expectEqual(@as(u64, 1), (try store.version(&.{1})).?);
    const unchanged = (try store.getRaw(std.testing.allocator, &.{1})).?;
    defer std.testing.allocator.free(unchanged);
    try std.testing.expectEqualStrings("before", unchanged);

    try std.testing.expectError(error.CasMismatch, store.batch(&.{
        .{ .put = .{ .key = &.{3}, .value = "created" } },
        .{ .compare_and_swap = .{ .key = &.{1}, .expected_version = 99, .value = "nope" } },
    }));
    try std.testing.expect(!(try store.exists(&.{3})));
    try std.testing.expectEqual(@as(u64, 1), (try store.version(&.{1})).?);
    const cas_unchanged = (try store.getRaw(std.testing.allocator, &.{1})).?;
    defer std.testing.allocator.free(cas_unchanged);
    try std.testing.expectEqualStrings("before", cas_unchanged);

    var batch_key = [_]u8{5};
    var batch_value = [_]u8{ 'c', 'o', 'p', 'i', 'e', 'd' };
    try store.batch(&.{.{ .put = .{ .key = &batch_key, .value = &batch_value } }});
    batch_key[0] = 9;
    batch_value[0] = 'x';
    const copied = (try store.getRaw(std.testing.allocator, &.{5})).?;
    defer std.testing.allocator.free(copied);
    try std.testing.expectEqualStrings("copied", copied);

    try store.batch(&.{
        .{ .put = .{ .key = &.{3}, .value = "created" } },
        .{ .increment = .{ .key = &.{4}, .amount = 7 } },
    });
    try std.testing.expectEqual(@as(u64, 1), (try store.version(&.{3})).?);
    try std.testing.expectEqual(@as(i64, 7), try store.increment(&.{4}, 0));
    try std.testing.expectEqual(@as(u64, 2), (try store.version(&.{4})).?);
}

test "same-connection transaction commits KV and copied outbox event together" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp, "transaction-outbox.db");
    defer std.testing.allocator.free(path);

    var store = try Store.open(std.testing.allocator, path, &.{});
    var event_id = [_]u8{ 'e', 'v', 'e', 'n', 't' };
    var destination = [_]u8{ 'm', 'q', 't', 't' };
    var event_type = [_]u8{ 'u', 'p', 'd', 'a', 't', 'e', 'd' };
    var aggregate_id = [_]u8{ 'k', 'e', 'y' };
    var payload = [_]u8{ 0, 0xff, 0x01 };
    var transaction = try store.beginTransaction();
    try transaction.putRaw("key", "value");
    try transaction.enqueue(.{
        .event_id = &event_id,
        .destination = &destination,
        .event_type = &event_type,
        .aggregate_id = &aggregate_id,
        .payload = &payload,
    });
    event_id[0] = 'x';
    destination[0] = 'x';
    event_type[0] = 'x';
    aggregate_id[0] = 'x';
    payload[0] = 0xaa;
    try transaction.commit();
    try std.testing.expectError(error.TransactionClosed, transaction.rollback());
    try std.testing.expectError(error.TransactionClosed, transaction.putRaw("other", "nope"));
    try std.testing.expectEqual(@as(i64, 1), try outboxCount(&store));
    try expectOutboxEvent(&store, "event", "mqtt", "updated", "key", &[_]u8{ 0, 0xff, 0x01 });
    const outbox_payload = (try outboxPayload(std.testing.allocator, &store, "event")) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(outbox_payload);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0, 0xff, 0x01 }, outbox_payload);
    store.close();

    var reopened = try Store.open(std.testing.allocator, path, &.{});
    defer reopened.close();
    try std.testing.expect(try reopened.exists("key"));
    try std.testing.expectEqual(@as(i64, 1), try outboxCount(&reopened));
    try expectOutboxEvent(&reopened, "event", "mqtt", "updated", "key", &[_]u8{ 0, 0xff, 0x01 });
}

test "transaction rollback, constraint failure, and commit fault are terminal and atomic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp, "transaction-failures.db");
    defer std.testing.allocator.free(path);

    var store = try Store.open(std.testing.allocator, path, &.{});
    var transaction = try store.beginTransaction();
    try transaction.putRaw("rolled-back", "value");
    try transaction.rollback();
    try std.testing.expectError(error.TransactionClosed, transaction.commit());
    try std.testing.expect(!(try store.exists("rolled-back")));
    try std.testing.expectEqual(@as(i64, 0), try outboxCount(&store));

    var duplicate = try store.beginTransaction();
    try duplicate.putRaw("failed", "value");
    try duplicate.enqueue(.{ .event_id = "same", .destination = "d", .event_type = "t", .aggregate_id = "a", .payload = &.{} });
    try std.testing.expectError(error.Constraint, duplicate.enqueue(.{ .event_id = "same", .destination = "d", .event_type = "t", .aggregate_id = "a", .payload = &.{} }));
    try std.testing.expectError(error.TransactionClosed, duplicate.commit());
    try std.testing.expect(!(try store.exists("failed")));
    try std.testing.expectEqual(@as(i64, 0), try outboxCount(&store));
    store.close();

    var fault = CommitFault{};
    var faulty = try Store.openWithFaultHook(std.testing.allocator, path, &.{}, CommitFault.inject, &fault);
    var injected = try faulty.beginTransaction();
    try injected.putRaw("injected", "value");
    try std.testing.expectError(error.FaultInjected, injected.commit());
    try std.testing.expectError(error.TransactionClosed, injected.rollback());
    try std.testing.expect(!(try faulty.exists("injected")));
    try std.testing.expectEqual(@as(i64, 0), try outboxCount(&faulty));
    try std.testing.expectEqual(@as(usize, 1), fault.calls);
    faulty.close();
}

fn incrementWorker(store: *Store, count: usize) void {
    for (0..count) |_| _ = store.increment("shared", 1) catch unreachable;
}

test "two stores serialize concurrent increments without lost updates" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp, "atomic-concurrency.db");
    defer std.testing.allocator.free(path);

    var first = try Store.open(std.testing.allocator, path, &.{});
    defer first.close();
    var second = try Store.open(std.testing.allocator, path, &.{});
    defer second.close();
    const count = 40;
    var thread_one = try std.Thread.spawn(.{}, incrementWorker, .{ &first, count });
    var thread_two = try std.Thread.spawn(.{}, incrementWorker, .{ &second, count });
    thread_one.join();
    thread_two.join();
    try std.testing.expectEqual(@as(i64, count * 2), try first.increment("shared", 0));
    try std.testing.expectEqual(@as(u64, count * 2 + 1), (try first.version("shared")).?);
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

fn createLegacyDatabase(path: []const u8) Error!void {
    const path_z = std.testing.allocator.dupeSentinel(u8, path, 0) catch return error.Sqlite;
    defer std.testing.allocator.free(path_z);
    var db: ?*sqlite.sqlite3 = null;
    var result = sqlite.sqlite3_open(path_z.ptr, &db);
    if (result != sqlite.SQLITE_OK or db == null) {
        if (db) |opened| _ = sqlite.sqlite3_close(opened);
        return mapSqliteCode(result);
    }
    defer _ = sqlite.sqlite3_close(db.?);
    const schema = "CREATE TABLE kvstore_entries (key BLOB PRIMARY KEY NOT NULL, value BLOB NOT NULL) WITHOUT ROWID; INSERT INTO kvstore_entries(key, value) VALUES (X'6C6567616379', X'6265666F7265');";
    var message: [*c]u8 = null;
    result = sqlite.sqlite3_exec(db.?, schema, null, null, &message);
    if (message != null) sqlite.sqlite3_free(message);
    if (result != sqlite.SQLITE_OK) return mapSqliteCode(result);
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

const CommitFault = struct {
    calls: usize = 0,

    fn inject(context: ?*anyopaque, point: FaultPoint) Error!void {
        if (point != .commit) return;
        const self: *CommitFault = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        return error.FaultInjected;
    }
};

fn outboxCount(store: *Store) Error!i64 {
    const statement = try store.prepare("SELECT COUNT(*) FROM outbox;");
    defer _ = sqlite.sqlite3_finalize(statement);
    if (sqlite.sqlite3_step(statement) != sqlite.SQLITE_ROW) return error.Sqlite;
    return sqlite.sqlite3_column_int64(statement, 0);
}

fn outboxPayload(allocator: std.mem.Allocator, store: *Store, event_id: []const u8) Error!?[]u8 {
    const statement = try store.prepare("SELECT payload FROM outbox WHERE event_id = ?1;");
    defer _ = sqlite.sqlite3_finalize(statement);
    if (sqlite.sqlite3_bind_text(statement, 1, event_id.ptr, @intCast(event_id.len), null) != sqlite.SQLITE_OK) return error.Sqlite;
    const result = sqlite.sqlite3_step(statement);
    if (result == sqlite.SQLITE_DONE) return null;
    if (result != sqlite.SQLITE_ROW) return error.Sqlite;
    const payload = try copyColumn(allocator, statement, 0);
    return payload;
}

fn expectOutboxEvent(
    store: *Store,
    event_id: []const u8,
    destination: []const u8,
    event_type: []const u8,
    aggregate_id: []const u8,
    payload: []const u8,
) !void {
    const statement = try store.prepare("SELECT event_id, destination, event_type, aggregate_id, payload FROM outbox WHERE event_id = ?1;");
    defer _ = sqlite.sqlite3_finalize(statement);
    if (sqlite.sqlite3_bind_text(statement, 1, event_id.ptr, @intCast(event_id.len), null) != sqlite.SQLITE_OK) return error.Sqlite;
    if (sqlite.sqlite3_step(statement) != sqlite.SQLITE_ROW) return error.TestUnexpectedResult;

    const actual_event_id = sqlite.sqlite3_column_text(statement, 0) orelse return error.TestUnexpectedResult;
    const actual_destination = sqlite.sqlite3_column_text(statement, 1) orelse return error.TestUnexpectedResult;
    const actual_event_type = sqlite.sqlite3_column_text(statement, 2) orelse return error.TestUnexpectedResult;
    const actual_aggregate_id = sqlite.sqlite3_column_text(statement, 3) orelse return error.TestUnexpectedResult;
    if (!std.mem.eql(u8, std.mem.span(actual_event_id), event_id)) return error.TestUnexpectedResult;
    if (!std.mem.eql(u8, std.mem.span(actual_destination), destination)) return error.TestUnexpectedResult;
    if (!std.mem.eql(u8, std.mem.span(actual_event_type), event_type)) return error.TestUnexpectedResult;
    if (!std.mem.eql(u8, std.mem.span(actual_aggregate_id), aggregate_id)) return error.TestUnexpectedResult;

    const payload_length: usize = @intCast(sqlite.sqlite3_column_bytes(statement, 4));
    if (payload_length != payload.len) return error.TestUnexpectedResult;
    if (payload.len != 0) {
        const actual_payload = sqlite.sqlite3_column_blob(statement, 4) orelse return error.TestUnexpectedResult;
        if (!std.mem.eql(u8, payload, @as([*]const u8, @ptrCast(actual_payload))[0..payload.len])) return error.TestUnexpectedResult;
    }
}
