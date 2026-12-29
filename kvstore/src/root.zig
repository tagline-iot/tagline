const std = @import("std");
const dbstore = @import("dbstore");
const nowMs = @import("clock.zig").nowMs;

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

/// Document collections and the change feed (ADR-0005).
pub const documents = @import("documents.zig");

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
    conn: ?dbstore.Connection,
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
    /// The thread that uses the store, in builds with runtime safety: the
    /// first to use it, until `disown`. 0 when none has.
    owner_thread: std.atomic.Value(std.Thread.Id) = .init(0),
    /// The outbox tenant for the events of `onDelete: nullify | cascade`
    /// links (ADR-0015), borrowed. Without one, a delete that would need
    /// such an event fails with `error.LinkActionsUnavailable`.
    link_outbox_tenant: ?[]const u8 = null,

    pub fn open(allocator: std.mem.Allocator, path: []const u8, migrations: []const Migration) Error!Store {
        return openWithFaultHook(allocator, path, migrations, null, null);
    }

    /// Attach the KV engine to an already-open connection. The caller
    /// retains ownership of the connection and must keep it alive until this
    /// store is closed. `create_outbox` is false for application compositions
    /// whose migration registry owns the outbox schema.
    pub fn openWithConnection(
        allocator: std.mem.Allocator,
        conn: dbstore.Connection,
        migrations: []const Migration,
        create_outbox: bool,
    ) Error!Store {
        const ordered_migrations = try prepareMigrations(allocator, migrations);
        defer allocator.free(ordered_migrations);

        const state = allocator.create(StoreState) catch return error.Sqlite;
        state.* = .{ .conn = conn, .owns_db = false };
        var store = Store{ .allocator = allocator, .state = state };
        errdefer store.close();
        try store.initialize(create_outbox);
        try store.migrate(ordered_migrations);
        return store;
    }

    pub fn openWithConnectionAndAccess(
        allocator: std.mem.Allocator,
        conn: dbstore.Connection,
        migrations: []const Migration,
        create_outbox: bool,
        access: Access,
    ) Error!Store {
        var store = try openWithConnection(allocator, conn, migrations, create_outbox);
        store.access = access;
        // Initialization has already completed; subsequent operations use
        // the owner's serialization boundary.
        return store;
    }

    /// Attach the KV engine to a shared `dbstore.Db`. Every store operation
    /// holds the Db's lock, so the store and the Db's other users never
    /// interleave statements on the connection. The Db must outlive the store.
    pub fn openShared(
        allocator: std.mem.Allocator,
        db: *dbstore.Db,
        migrations: []const Migration,
        create_outbox: bool,
    ) Error!Store {
        return openWithConnectionAndAccess(allocator, db.connection(), migrations, create_outbox, .{
            .context = db,
            .lock = lockSharedDb,
            .unlock = unlockSharedDb,
        });
    }

    fn lockSharedDb(context: ?*anyopaque) void {
        const db: *dbstore.Db = @ptrCast(@alignCast(context.?));
        db.lock();
    }

    fn unlockSharedDb(context: ?*anyopaque) void {
        const db: *dbstore.Db = @ptrCast(@alignCast(context.?));
        db.unlock();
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

        const conn = dbstore.Connection.open(path_z) catch |err| return switch (err) {
            error.CantOpen => error.InvalidPath,
            else => |other| other,
        };

        const state = allocator.create(StoreState) catch {
            conn.close();
            return error.Sqlite;
        };
        state.* = .{ .conn = conn, .owns_db = true };
        var store = Store{ .allocator = allocator, .state = state, .fault_hook = fault_hook, .fault_context = fault_context };
        errdefer store.close();
        try store.initialize(true);
        try store.migrate(ordered_migrations);
        return store;
    }

    /// A store over an in-memory copy of the database at `path`, taken in
    /// one read transaction. Writes go to the copy and are lost when the
    /// store is closed. A database larger than `max_bytes` is refused with
    /// `error.TooLarge`.
    pub fn openSnapshot(allocator: std.mem.Allocator, path: []const u8, max_bytes: u64) (Error || error{TooLarge})!Store {
        const path_z = allocator.dupeSentinel(u8, path, 0) catch return error.Sqlite;
        defer allocator.free(path_z);
        const source = dbstore.Connection.open(path_z) catch |err| return switch (err) {
            error.CantOpen => error.InvalidPath,
            else => |other| other,
        };
        defer source.close();
        try source.setBusyTimeout(busy_timeout_ms);
        if (try source.databaseBytes() > max_bytes) return error.TooLarge;

        const conn = dbstore.Connection.open(":memory:") catch return error.Sqlite;
        const state = allocator.create(StoreState) catch {
            conn.close();
            return error.Sqlite;
        };
        state.* = .{ .conn = conn, .owns_db = true };
        var store = Store{ .allocator = allocator, .state = state };
        errdefer store.close();
        try conn.copyFrom(source);
        try store.initialize(true);
        return store;
    }

    pub fn close(self: *Store) void {
        if (self.state) |opaque_state| {
            const state: *StoreState = @ptrCast(@alignCast(opaque_state));
            if (state.conn) |conn| {
                if (state.owns_db) conn.close();
                state.conn = null;
            }
            self.allocator.destroy(state);
            self.state = null;
        }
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
        try (try self.connection()).exec(sql);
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
        const statement = try self.prepare("SELECT key, kind, kv_format, schema_version, revision, tenant_id, payload, updated_at_ms FROM kvstore_records WHERE key = ?1 AND tenant_id IS ?2;");
        defer statement.deinit();
        try statement.bindText(1, key);
        try statement.bindOptionalText(2, tenant_id);
        if (!try statement.next()) return null;
        if (statement.columnBytes(6) > max_payload) return error.PayloadTooLarge;
        return try copyRecord(allocator, statement);
    }

    pub fn getRecordAt(self: *Store, allocator: std.mem.Allocator, key: []const u8, tenant_id: ?[]const u8) Error!?Record {
        const held = self.acquireAccess();
        defer self.releaseAccess(held);
        const statement = try self.prepare("SELECT key, kind, kv_format, schema_version, revision, tenant_id, payload, updated_at_ms FROM kvstore_records WHERE key = ?1 AND tenant_id IS ?2;");
        defer statement.deinit();
        try statement.bindText(1, key);
        try statement.bindOptionalText(2, tenant_id);
        if (!try statement.next()) return null;
        return try copyRecord(allocator, statement);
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
        defer statement.deinit();
        try statement.bindText(1, tenant_id);
        try statement.bindText(2, kind);
        try statement.bindText(3, index_name);
        try statement.bindText(4, index_value);
        if (!try statement.next()) return null;
        const key = try copyText(allocator, statement, 0);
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
        const statement = try self.prepare("SELECT value FROM kvstore_entries WHERE key = ?1 AND (expires_at_ms IS NULL OR expires_at_ms > ?2);");
        defer statement.deinit();
        try statement.bindBlob(1, key);
        try statement.bindInt64(2, observed_at_ms);
        if (!try statement.next()) return null;
        return try copyBlob(allocator, statement, 0);
    }

    /// Return an owned copy of a committed outbox event, or `null` when the
    /// event identity is absent. The caller must release a non-null result
    /// with `OutboxRecord.deinit`.
    pub fn getOutboxEvent(self: *Store, allocator: std.mem.Allocator, event_id: []const u8) Error!?OutboxRecord {
        const held = self.acquireAccess();
        defer self.releaseAccess(held);
        const statement = try self.prepare("SELECT event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms FROM outbox WHERE event_id = ?1;");
        defer statement.deinit();
        try statement.bindText(1, event_id);
        if (!try statement.next()) return null;

        const event_id_copy = try copyText(allocator, statement, 0);
        errdefer allocator.free(event_id_copy);
        const destination = try copyText(allocator, statement, 1);
        errdefer allocator.free(destination);
        const event_type = try copyText(allocator, statement, 2);
        errdefer allocator.free(event_type);
        const aggregate_id = try copyText(allocator, statement, 3);
        errdefer allocator.free(aggregate_id);
        const payload = try copyBlob(allocator, statement, 4);
        return .{
            .allocator = allocator,
            .event_id = event_id_copy,
            .destination = destination,
            .event_type = event_type,
            .aggregate_id = aggregate_id,
            .payload = payload,
            .available_at_ms = statement.readInt64(5),
            .created_at_ms = statement.readInt64(6),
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
        const statement = try self.prepare("SELECT version FROM kvstore_entries WHERE key = ?1 AND (expires_at_ms IS NULL OR expires_at_ms > ?2);");
        defer statement.deinit();
        try statement.bindBlob(1, key);
        try statement.bindInt64(2, observed_at_ms);
        if (!try statement.next()) return null;
        return @intCast(statement.readInt64(0));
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

        const sql_with_cursor = "SELECT key, value FROM kvstore_entries WHERE (expires_at_ms IS NULL OR expires_at_ms > ?1) AND (?2 = 0 OR substr(key, 1, ?2) = ?3) AND key > ?4 ORDER BY key LIMIT ?5;";
        const sql_without_cursor = "SELECT key, value FROM kvstore_entries WHERE (expires_at_ms IS NULL OR expires_at_ms > ?1) AND (?2 = 0 OR substr(key, 1, ?2) = ?3) ORDER BY key LIMIT ?4;";
        const statement = try self.prepare(if (cursor != null) sql_with_cursor else sql_without_cursor);
        defer statement.deinit();
        try statement.bindInt64(1, observed_at_ms);
        try statement.bindInt64(2, prefix.len);
        try statement.bindBlob(3, prefix);
        var parameter: usize = 4;
        if (cursor) |value| {
            try statement.bindBlob(parameter, value);
            parameter += 1;
        }
        try statement.bindInt64(parameter, limit + 1);

        var has_more = false;
        while (try statement.next()) {
            if (initialized == limit) {
                has_more = true;
                break;
            }
            const key = try copyBlob(allocator, statement, 0);
            const value = copyBlob(allocator, statement, 1) catch |err| {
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
        const statement = try self.prepare("DELETE FROM kvstore_entries WHERE key IN (SELECT key FROM kvstore_entries WHERE expires_at_ms IS NOT NULL AND expires_at_ms <= ?1 ORDER BY key LIMIT ?2);");
        defer statement.deinit();
        try statement.bindInt64(1, observed_at_ms);
        try statement.bindInt64(2, limit);
        try statement.run();
        const removed = (try self.connection()).changes();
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
        const statement = try self.prepare("SELECT 1 FROM kvstore_entries WHERE key = ?1 AND (expires_at_ms IS NULL OR expires_at_ms > ?2);");
        defer statement.deinit();
        try statement.bindBlob(1, key);
        try statement.bindInt64(2, observed_at_ms);
        return statement.next();
    }

    pub fn sqliteVersion() [*:0]const u8 {
        return dbstore.libVersion();
    }

    fn initialize(self: *Store, create_outbox: bool) Error!void {
        try (try self.connection()).applyDurability(.{ .busy_timeout_ms = busy_timeout_ms });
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
        if (!(try self.hasInternalMigration(2))) {
            try self.exec(documents.schema_sql);
            try self.exec("INSERT INTO kvstore_internal_schema(version) VALUES (2);");
        }
        if (!(try self.hasInternalMigration(3))) {
            try self.exec(documents.links_schema_sql);
            try self.exec("INSERT INTO kvstore_internal_schema(version) VALUES (3);");
        }
        if (!(try self.hasInternalMigration(4))) {
            try self.exec(documents.links_rules_schema_sql);
            try self.exec("INSERT INTO kvstore_internal_schema(version) VALUES (4);");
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
        defer statement.deinit();
        try statement.bindText(1, record.key);
        try statement.bindText(2, record.kind);
        try statement.bindInt64(3, record.kv_format);
        try statement.bindInt64(4, record.schema_version);
        try statement.bindOptionalText(5, record.tenant_id);
        try statement.bindBlob(6, record.payload);
        try statement.bindInt64(7, record.updated_at_ms);
        statement.run() catch |err| return if (err == error.Constraint) error.DuplicateKey else err;
    }

    fn updateRecordInTransaction(self: *Store, record: RecordInput, expected_revision: i64) Error!void {
        const statement = try self.prepare("UPDATE kvstore_records SET kind = ?1, kv_format = ?2, schema_version = ?3, revision = revision + 1, payload = ?4, updated_at_ms = ?5 WHERE key = ?6 AND tenant_id IS ?7 AND revision = ?8;");
        defer statement.deinit();
        try statement.bindText(1, record.kind);
        try statement.bindInt64(2, record.kv_format);
        try statement.bindInt64(3, record.schema_version);
        try statement.bindBlob(4, record.payload);
        try statement.bindInt64(5, record.updated_at_ms);
        try statement.bindText(6, record.key);
        try statement.bindOptionalText(7, record.tenant_id);
        try statement.bindInt64(8, expected_revision);
        try statement.run();
        if ((try self.connection()).changes() == 1) return;
        if (!(try self.recordExists(record.key, record.tenant_id, null))) return error.NotFound;
        return error.Conflict;
    }

    fn deleteRecordInTransaction(self: *Store, key: []const u8, tenant_id: ?[]const u8, expected_revision: i64) Error!void {
        const statement = try self.prepare("DELETE FROM kvstore_records WHERE key = ?1 AND tenant_id IS ?2 AND revision = ?3;");
        defer statement.deinit();
        try statement.bindText(1, key);
        try statement.bindOptionalText(2, tenant_id);
        try statement.bindInt64(3, expected_revision);
        try statement.run();
        if ((try self.connection()).changes() == 1) return;
        if (!(try self.recordExists(key, tenant_id, null))) return error.NotFound;
        return error.Conflict;
    }

    fn putIndexInTransaction(self: *Store, tenant_id: []const u8, kind: []const u8, index_name: []const u8, index_value: []const u8, key: []const u8) Error!void {
        if (!(try self.recordExists(key, tenant_id, kind))) return error.NotFound;
        const statement = try self.prepare("INSERT INTO kvstore_indexes(tenant_id, kind, index_name, index_value, key) VALUES (?1, ?2, ?3, ?4, ?5);");
        defer statement.deinit();
        try statement.bindText(1, tenant_id);
        try statement.bindText(2, kind);
        try statement.bindText(3, index_name);
        try statement.bindText(4, index_value);
        try statement.bindText(5, key);
        statement.run() catch |err| return if (err == error.Constraint) error.DuplicateIndex else err;
    }

    fn replaceIndexInTransaction(self: *Store, tenant_id: []const u8, kind: []const u8, index_name: []const u8, old_value: []const u8, new_value: []const u8, key: []const u8) Error!void {
        const remove = try self.prepare("DELETE FROM kvstore_indexes WHERE tenant_id = ?1 AND kind = ?2 AND index_name = ?3 AND index_value = ?4 AND key = ?5;");
        defer remove.deinit();
        try remove.bindText(1, tenant_id);
        try remove.bindText(2, kind);
        try remove.bindText(3, index_name);
        try remove.bindText(4, old_value);
        try remove.bindText(5, key);
        try remove.run();
        try self.putIndexInTransaction(tenant_id, kind, index_name, new_value, key);
    }

    fn recordExists(self: *Store, key: []const u8, tenant_id: ?[]const u8, kind: ?[]const u8) Error!bool {
        const statement = try self.prepare("SELECT 1 FROM kvstore_records WHERE key = ?1 AND tenant_id IS ?2 AND (?3 IS NULL OR kind = ?3);");
        defer statement.deinit();
        try statement.bindText(1, key);
        try statement.bindOptionalText(2, tenant_id);
        try statement.bindOptionalText(3, kind);
        return statement.next();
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
        self.rollbackOpen();
        self.transaction_active = false;
        self.releaseAccess(true);
    }

    /// Ends the open SQL transaction. ROLLBACK fails when SQLite already
    /// rolled back on its own (after a failed COMMIT, a full disk or an I/O
    /// error), and then there is nothing to undo. Were the transaction
    /// still open, the next BEGIN would fail and report it.
    fn rollbackOpen(self: *Store) void {
        self.exec("ROLLBACK;") catch {};
    }

    /// A store is used by one thread at a time. Its bookkeeping, such as
    /// `access_held` and `transaction_active`, is not shared state: a second
    /// thread would skip the lock or step into the first one's transaction.
    /// With runtime safety, the first thread to use the store owns it, and
    /// any other thread panics until the owner calls `disown`. Open a store
    /// per thread, as the function pool does, or hand one over with
    /// `disown` at a point where its owner no longer uses it.
    fn checkThread(self: *Store) void {
        if (!std.debug.runtime_safety) return;
        const me = std.Thread.getCurrentId();
        const owner = self.owner_thread.cmpxchgStrong(0, me, .acq_rel, .acquire) orelse return;
        if (owner != me) std.debug.panic("kvstore.Store used on thread {d} while thread {d} owns it; a store belongs to one thread (see Store.disown)", .{ me, owner });
    }

    /// Release the calling thread's claim, so that another thread may use
    /// the store next. Call it when this thread is done with the store, for
    /// example before handing it to a thread that is about to start.
    pub fn disown(self: *Store) void {
        self.owner_thread.store(0, .release);
    }

    fn acquireAccess(self: *Store) bool {
        self.checkThread();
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

    fn prepare(self: *Store, sql: []const u8) Error!dbstore.Statement {
        return (try self.connection()).prepare(sql);
    }

    fn putInTransaction(self: *Store, key: []const u8, value: []const u8, expires_at_ms: ?i64, updated_at_ms: i64) Error!void {
        const statement = try self.prepare("INSERT INTO kvstore_entries(key, value, version, counter, expires_at_ms, updated_at_ms) VALUES (?1, ?2, 1, NULL, ?3, ?4) ON CONFLICT(key) DO UPDATE SET value = excluded.value, version = kvstore_entries.version + 1, counter = NULL, expires_at_ms = excluded.expires_at_ms, updated_at_ms = excluded.updated_at_ms;");
        defer statement.deinit();
        try statement.bindBlob(1, key);
        try statement.bindBlob(2, value);
        try statement.bindOptionalInt64(3, expires_at_ms);
        try statement.bindInt64(4, updated_at_ms);
        try statement.run();
    }

    fn insertRawInTransaction(self: *Store, key: []const u8, value: []const u8) Error!void {
        const statement = try self.prepare("INSERT INTO kvstore_entries(key, value, version, counter, expires_at_ms, updated_at_ms) VALUES (?1, ?2, 1, NULL, NULL, ?3);");
        defer statement.deinit();
        try statement.bindBlob(1, key);
        try statement.bindBlob(2, value);
        try statement.bindInt64(3, nowMs());
        try statement.run();
    }

    fn deleteInTransaction(self: *Store, key: []const u8) Error!bool {
        const statement = try self.prepare("DELETE FROM kvstore_entries WHERE key = ?1;");
        defer statement.deinit();
        try statement.bindBlob(1, key);
        try statement.run();
        return (try self.connection()).changes() != 0;
    }

    fn compareAndSwapInTransaction(self: *Store, key: []const u8, expected_version: u64, value: []const u8) Error!bool {
        const statement = try self.prepare("UPDATE kvstore_entries SET value = ?2, version = version + 1, counter = NULL, expires_at_ms = NULL, updated_at_ms = ?4 WHERE key = ?1 AND version = ?3 AND (expires_at_ms IS NULL OR expires_at_ms > ?5);");
        defer statement.deinit();
        try statement.bindBlob(1, key);
        try statement.bindBlob(2, value);
        try statement.bindInt64(3, std.math.cast(i64, expected_version) orelse return false);
        try statement.bindInt64(4, nowMs());
        try statement.bindInt64(5, nowMs());
        try statement.run();
        return (try self.connection()).changes() != 0;
    }

    fn incrementInTransaction(self: *Store, key: []const u8, amount: i64) Error!i64 {
        const observation = nowMs();
        const select = try self.prepare("SELECT counter, version FROM kvstore_entries WHERE key = ?1 AND (expires_at_ms IS NULL OR expires_at_ms > ?2);");
        defer select.deinit();
        try select.bindBlob(1, key);
        try select.bindInt64(2, observation);
        const found = try select.next();

        var old: i64 = 0;
        var version_value: i64 = 0;
        if (found) {
            if (select.isNull(0)) return error.InvalidCounter;
            old = select.readInt64(0);
            version_value = select.readInt64(1);
        }
        const new_value = std.math.add(i64, old, amount) catch return error.CounterOverflow;
        const bytes = encodeCounter(new_value);
        if (!found) {
            // A physically retained expired row is logically missing, but
            // must be removed before the insert can reuse its primary key.
            const purge = try self.prepare("DELETE FROM kvstore_entries WHERE key = ?1 AND expires_at_ms IS NOT NULL AND expires_at_ms <= ?2;");
            defer purge.deinit();
            try purge.bindBlob(1, key);
            try purge.bindInt64(2, observation);
            try purge.run();
            const insert = try self.prepare("INSERT INTO kvstore_entries(key, value, version, counter, expires_at_ms, updated_at_ms) VALUES (?1, ?2, 1, ?3, NULL, ?4);");
            defer insert.deinit();
            try insert.bindBlob(1, key);
            try insert.bindBlob(2, &bytes);
            try insert.bindInt64(3, new_value);
            try insert.bindInt64(4, observation);
            try insert.run();
        } else {
            const update = try self.prepare("UPDATE kvstore_entries SET value = ?2, version = ?3, counter = ?4, expires_at_ms = NULL, updated_at_ms = ?5 WHERE key = ?1;");
            defer update.deinit();
            try update.bindBlob(1, key);
            try update.bindBlob(2, &bytes);
            try update.bindInt64(3, version_value + 1);
            try update.bindInt64(4, new_value);
            try update.bindInt64(5, observation);
            try update.run();
        }
        return new_value;
    }

    fn hasColumn(self: *Store, table: []const u8, column: []const u8) Error!bool {
        var sql_buffer: [128]u8 = undefined;
        const sql = std.fmt.bufPrint(&sql_buffer, "PRAGMA table_info({s});", .{table}) catch return error.Sqlite;
        const statement = try self.prepare(sql);
        defer statement.deinit();
        while (try statement.next()) {
            const name = statement.readText(1) orelse continue;
            if (std.mem.eql(u8, name, column)) return true;
        }
        return false;
    }

    fn hasTable(self: *Store, table: []const u8) Error!bool {
        const statement = try self.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1;");
        defer statement.deinit();
        try statement.bindText(1, table);
        return statement.next();
    }

    fn hasInternalMigration(self: *Store, migration_version: u32) Error!bool {
        const statement = try self.prepare("SELECT 1 FROM kvstore_internal_schema WHERE version = ?1;");
        defer statement.deinit();
        try statement.bindInt64(1, migration_version);
        return statement.next();
    }

    fn migrate(self: *Store, migrations: []const Migration) Error!void {
        try self.exec("CREATE TABLE IF NOT EXISTS kvstore_schema (version INTEGER PRIMARY KEY CHECK(version > 0));");
        try self.exec("BEGIN IMMEDIATE;");
        var committed = false;
        defer if (!committed) self.rollbackOpen();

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
        const statement = try self.prepare("SELECT 1 FROM kvstore_schema WHERE version = ?1;");
        defer statement.deinit();
        try statement.bindInt64(1, migration_version);
        return statement.next();
    }

    /// The connection with the store's access lock held, for package
    /// modules that run their own statements. Inside a transaction the lock
    /// is already held and is not taken again. Call `release` when done.
    pub fn lockConnection(self: *Store) Error!Locked {
        const held = self.acquireAccess();
        errdefer self.releaseAccess(held);
        return .{ .store = self, .held = held, .conn = try self.connection() };
    }

    pub const Locked = struct {
        store: *Store,
        held: bool,
        conn: dbstore.Connection,

        pub fn release(self: *Locked) void {
            self.store.releaseAccess(self.held);
            self.held = false;
        }
    };

    /// The store's connection, for lib-level adapters and tests that need
    /// SQL the Store API does not offer.
    pub fn connection(self: *Store) Error!dbstore.Connection {
        self.checkThread();
        const opaque_state = self.state orelse return error.Sqlite;
        const state: *StoreState = @ptrCast(@alignCast(opaque_state));
        return state.conn orelse error.Sqlite;
    }
};

pub const Transaction = struct {
    store: *Store,
    active: bool = true,

    fn ensureActive(self: *Transaction) Error!void {
        if (!self.active or !self.store.transaction_active) return error.TransactionClosed;
        _ = try self.store.connection();
    }

    /// The connection of an active transaction, for package modules that
    /// write with their own statements. On a failure that leaves the
    /// transaction inconsistent they call `abort`.
    pub fn sqlConnection(self: *Transaction) Error!dbstore.Connection {
        try self.ensureActive();
        return self.store.connection();
    }

    /// Roll back and close the transaction after a failed write.
    pub fn abort(self: *Transaction) void {
        self.fail();
    }

    pub fn isActive(self: *const Transaction) bool {
        return self.active and self.store.transaction_active;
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
        self.insertOutboxEvent(event) catch |err| {
            self.fail();
            return err;
        };
    }

    fn insertOutboxEvent(self: *Transaction, event: OutboxEvent) Error!void {
        const statement = try self.store.prepare("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8);");
        defer statement.deinit();
        const timestamp = nowMs();
        try statement.bindText(1, event.tenant_id);
        try statement.bindText(2, event.event_id);
        try statement.bindText(3, event.destination);
        try statement.bindText(4, event.event_type);
        try statement.bindText(5, event.aggregate_id);
        try statement.bindBlob(6, event.payload);
        try statement.bindInt64(7, event.available_at_ms orelse timestamp);
        try statement.bindInt64(8, event.created_at_ms orelse timestamp);
        try statement.run();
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

    /// Ends the transaction if it is still active, rolling its writes back;
    /// nothing when it already ended (committed, rolled back, or consumed by
    /// a failed operation). For cleanup paths, which must not fail: unlike
    /// `rollback`, a second call is not an error.
    pub fn discard(self: *Transaction) void {
        // An ended handle must not touch the store: another transaction
        // may be active on it by now.
        if (!self.active) return;
        self.fail();
    }

    fn fail(self: *Transaction) void {
        if (self.active and self.store.transaction_active) self.store.rollbackWrite();
        self.active = false;
        self.store.transaction_active = false;
    }
};

/// Copy a BLOB (or text) column. SQL NULL becomes an empty slice.
fn copyBlob(allocator: std.mem.Allocator, statement: dbstore.Statement, column: usize) Error![]u8 {
    return allocator.dupe(u8, statement.readBlob(column) orelse &.{}) catch error.Sqlite;
}

fn copyText(allocator: std.mem.Allocator, statement: dbstore.Statement, column: usize) Error![]u8 {
    return allocator.dupe(u8, statement.readText(column) orelse &.{}) catch error.Sqlite;
}

fn copyRecord(allocator: std.mem.Allocator, statement: dbstore.Statement) Error!Record {
    const key = try copyText(allocator, statement, 0);
    errdefer allocator.free(key);
    const kind = try copyText(allocator, statement, 1);
    errdefer allocator.free(kind);
    const tenant = if (statement.isNull(5)) null else try copyText(allocator, statement, 5);
    errdefer if (tenant) |value| allocator.free(value);
    const payload = try copyBlob(allocator, statement, 6);
    errdefer allocator.free(payload);
    return .{
        .allocator = allocator,
        .key = key,
        .kind = kind,
        .kv_format = statement.readInt64(2),
        .schema_version = statement.readInt64(3),
        .revision = statement.readInt64(4),
        .tenant_id = tenant,
        .payload = payload,
        .updated_at_ms = statement.readInt64(7),
    };
}

fn encodeCounter(value: i64) [8]u8 {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(i64, &bytes, value, .big);
    return bytes;
}

pub fn mapSqliteCode(code: i32) Error {
    if (dbstore.ResultCode.primary(code) == .cantopen) return error.InvalidPath;
    return dbstore.mapCode(code);
}

pub fn sqliteVersion() [*:0]const u8 {
    return dbstore.libVersion();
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

test {
    _ = documents;
    _ = @import("clock.zig");
}

test "SQLite pragmas and close/reopen lifecycle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp, "lifecycle.db");
    defer std.testing.allocator.free(path);

    var store = try Store.open(std.testing.allocator, path, &.{});
    try expectPragmaText(try store.connection(), "journal_mode", "wal");
    try std.testing.expectEqual(@as(i64, 2), try pragmaInt(try store.connection(), "synchronous"));
    try std.testing.expectEqual(@as(i64, 1), try pragmaInt(try store.connection(), "foreign_keys"));
    try std.testing.expectEqual(@as(i64, busy_timeout_ms), try pragmaInt(try store.connection(), "busy_timeout"));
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
    try expectPragmaText(try reopened.connection(), "journal_mode", "wal");
    try std.testing.expectEqual(@as(i64, 2), try pragmaInt(try reopened.connection(), "synchronous"));
    try std.testing.expectEqual(@as(i64, 1), try pragmaInt(try reopened.connection(), "foreign_keys"));
    try std.testing.expectEqual(@as(i64, busy_timeout_ms), try pragmaInt(try reopened.connection(), "busy_timeout"));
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
        .tenant_id = "tenant-a",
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
    try duplicate.enqueue(.{ .tenant_id = "tenant-a", .event_id = "same", .destination = "d", .event_type = "t", .aggregate_id = "a", .payload = &.{} });
    try std.testing.expectError(error.Constraint, duplicate.enqueue(.{ .tenant_id = "tenant-a", .event_id = "same", .destination = "d", .event_type = "t", .aggregate_id = "a", .payload = &.{} }));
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
    store.disown();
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
    // Each store is handed to its thread and back.
    first.disown();
    second.disown();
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
    try std.testing.expectEqual(@as(i64, 2), try migrationVersionCount(try reopened.connection()));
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
    try expectTable(try afterFailure.connection(), "third");
    try std.testing.expectEqual(@as(i64, 3), try migrationVersionCount(try afterFailure.connection()));
    afterFailure.close();

    migration_count = 0;
    var final = try Store.open(std.testing.allocator, path, &.{
        .{ .version = 3, .apply = migrationFour },
        .{ .version = 1, .apply = migrationOne },
        .{ .version = 2, .apply = migrationTwo },
    });
    defer final.close();
    try std.testing.expectEqual(@as(usize, 0), migration_count);
    try std.testing.expectEqual(@as(i64, 3), try migrationVersionCount(try final.connection()));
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
    try std.testing.expectEqual(error.InvalidPath, mapSqliteCode(dbstore.ResultCode.cantopen.code()));
    try std.testing.expectEqual(error.Busy, mapSqliteCode(dbstore.ResultCode.busy.code()));
    try std.testing.expectEqual(error.Busy, mapSqliteCode(dbstore.ResultCode.locked.code()));
    try std.testing.expectEqual(error.Constraint, mapSqliteCode(dbstore.ResultCode.constraint.code()));
    try std.testing.expectEqual(error.Corrupt, mapSqliteCode(dbstore.ResultCode.corrupt.code()));
    try std.testing.expectEqual(error.Sqlite, mapSqliteCode(dbstore.ResultCode.@"error".code()));
}

test "invalid SQLite paths map to a stable error and do not leak" {
    try std.testing.expectError(
        error.InvalidPath,
        Store.open(std.testing.allocator, "/definitely/missing/zig-kvstore.db", &.{}),
    );
}

fn pragmaInt(conn: dbstore.Connection, name: []const u8) Error!i64 {
    var sql_buffer: [64]u8 = undefined;
    const sql = std.fmt.bufPrint(&sql_buffer, "PRAGMA {s};", .{name}) catch return error.Sqlite;
    const statement = try conn.prepare(sql);
    defer statement.deinit();
    if (!try statement.next()) return error.Sqlite;
    return statement.readInt64(0);
}

fn testDatabasePath(tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    return std.fs.path.join(std.testing.allocator, &.{ directory_path, name });
}

fn createLegacyDatabase(path: []const u8) Error!void {
    const path_z = std.testing.allocator.dupeSentinel(u8, path, 0) catch return error.Sqlite;
    defer std.testing.allocator.free(path_z);
    const conn = dbstore.Connection.open(path_z) catch |err| return switch (err) {
        error.CantOpen => error.InvalidPath,
        else => |e| e,
    };
    defer conn.close();
    try conn.exec("CREATE TABLE kvstore_entries (key BLOB PRIMARY KEY NOT NULL, value BLOB NOT NULL) WITHOUT ROWID; INSERT INTO kvstore_entries(key, value) VALUES (X'6C6567616379', X'6265666F7265');");
}

fn migrationVersionCount(conn: dbstore.Connection) Error!i64 {
    const statement = try conn.prepare("SELECT COUNT(*) FROM kvstore_schema;");
    defer statement.deinit();
    if (!try statement.next()) return error.Sqlite;
    return statement.readInt64(0);
}

fn expectPragmaText(conn: dbstore.Connection, name: []const u8, expected: []const u8) Error!void {
    var sql_buffer: [64]u8 = undefined;
    const sql = std.fmt.bufPrint(&sql_buffer, "PRAGMA {s};", .{name}) catch return error.Sqlite;
    const statement = try conn.prepare(sql);
    defer statement.deinit();
    if (!try statement.next()) return error.Sqlite;
    const text = statement.readText(0) orelse return error.Sqlite;
    if (!std.mem.eql(u8, text, expected)) return error.Sqlite;
}

fn expectTable(conn: dbstore.Connection, name: []const u8) Error!void {
    const statement = try conn.prepare("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1;");
    defer statement.deinit();
    try statement.bindText(1, name);
    if (!try statement.next()) return error.Sqlite;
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
    defer statement.deinit();
    if (!try statement.next()) return error.Sqlite;
    return statement.readInt64(0);
}

fn outboxPayload(allocator: std.mem.Allocator, store: *Store, event_id: []const u8) Error!?[]u8 {
    const statement = try store.prepare("SELECT payload FROM outbox WHERE event_id = ?1;");
    defer statement.deinit();
    try statement.bindText(1, event_id);
    if (!try statement.next()) return null;
    return try copyBlob(allocator, statement, 0);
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
    defer statement.deinit();
    try statement.bindText(1, event_id);
    if (!try statement.next()) return error.TestUnexpectedResult;

    try std.testing.expectEqualStrings(event_id, statement.readText(0) orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings(destination, statement.readText(1) orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings(event_type, statement.readText(2) orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualStrings(aggregate_id, statement.readText(3) orelse return error.TestUnexpectedResult);
    try std.testing.expectEqualSlices(u8, payload, statement.readBlob(4) orelse return error.TestUnexpectedResult);
}

test "a store belongs to the first thread that uses it, until disown" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp, "owner.db");
    defer std.testing.allocator.free(path);
    var store = try Store.open(std.testing.allocator, path, &.{});
    defer store.close();
    if (!std.debug.runtime_safety) return error.SkipZigTest;
    // Opening used it.
    try std.testing.expectEqual(std.Thread.getCurrentId(), store.owner_thread.load(.acquire));
    store.disown();
    try std.testing.expectEqual(@as(std.Thread.Id, 0), store.owner_thread.load(.acquire));
    const Other = struct {
        fn run(shared: *Store, seen: *std.Thread.Id) void {
            shared.putRaw("k", "v") catch unreachable;
            seen.* = shared.owner_thread.load(.acquire);
            shared.disown();
        }
    };
    var seen: std.Thread.Id = 0;
    var thread = try std.Thread.spawn(.{}, Other.run, .{ &store, &seen });
    thread.join();
    try std.testing.expect(seen != 0 and seen != std.Thread.getCurrentId());
    // Handed back: this thread claims it again.
    const value = (try store.getRaw(std.testing.allocator, "k")).?;
    defer std.testing.allocator.free(value);
    try std.testing.expectEqual(std.Thread.getCurrentId(), store.owner_thread.load(.acquire));
}

test "public root exports compile with SQLite FFI" {
    try std.testing.expectEqualStrings("zig-kvstore", package_name);
    try std.testing.expectEqualStrings("0.1.0", package_version);
    try std.testing.expect(Store == Store);
    try std.testing.expect(sqliteVersion()[0] != 0);
}

test "public CRUD API owns reads, copies writes, and preserves binary keys" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "public-crud.db" });
    defer std.testing.allocator.free(path);

    var store = try Store.open(std.testing.allocator, path, &.{});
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

    var store = try Store.open(std.testing.allocator, path, &.{});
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

    var store = try Store.open(std.testing.allocator, path, &.{});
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

    var store = try Store.open(std.testing.allocator, path, &.{});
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

    var store = try Store.open(std.testing.allocator, path, &.{});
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

    var reopened = try Store.open(std.testing.allocator, path, &.{});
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

    var store = try Store.open(std.testing.allocator, path, &.{});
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

test "discard rolls back an active transaction and leaves an ended one alone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try testDatabasePath(&tmp, "discard.db");
    defer std.testing.allocator.free(path);

    var store = try Store.open(std.testing.allocator, path, &.{});
    defer store.close();

    var discarded = try store.beginTransaction();
    try discarded.putRaw("discarded", "value");
    discarded.discard();
    discarded.discard();
    try std.testing.expect(!(try store.exists("discarded")));
    try std.testing.expectError(error.TransactionClosed, discarded.commit());

    var committed = try store.beginTransaction();
    try committed.putRaw("committed", "value");
    try committed.commit();
    // A later transaction is active: discarding the ended handle must not
    // end it.
    var active = try store.beginTransaction();
    committed.discard();
    discarded.discard();
    try active.putRaw("active", "value");
    try active.commit();
    try std.testing.expect(try store.exists("committed"));
    try std.testing.expect(try store.exists("active"));
}

const PublicCommitFault = struct {
    calls: usize = 0,

    fn inject(context: ?*anyopaque, point: FaultPoint) Error!void {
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
    var store = try Store.openWithFaultHook(std.testing.allocator, path, &.{}, PublicCommitFault.inject, &fault);
    var transaction = try store.beginTransaction();
    try transaction.putRaw("injected", "value");
    try transaction.enqueue(.{ .tenant_id = "tenant-a", .event_id = "injected-event", .destination = "d", .event_type = "t", .aggregate_id = "a", .payload = "payload" });
    try std.testing.expectError(error.FaultInjected, transaction.commit());
    try std.testing.expectEqual(@as(usize, 1), fault.calls);
    try std.testing.expectError(error.TransactionClosed, transaction.rollback());
    try std.testing.expect(!(try store.exists("injected")));

    store.close();

    // A fresh store can reuse the event identity after the injected rollback.
    var recovered_store = try Store.open(std.testing.allocator, path, &.{});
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

    var store = try Store.open(std.testing.allocator, path, &.{});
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

    var store = try Store.open(std.testing.allocator, path, &.{});
    defer store.close();
    try store.putRaw("real", "one");

    var snapshot = try Store.openSnapshot(std.testing.allocator, path, 64 * 1024 * 1024);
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

    try std.testing.expectError(error.TooLarge, Store.openSnapshot(std.testing.allocator, path, 1024));
}
