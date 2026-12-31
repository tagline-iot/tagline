//! The database layer of tagline: the only code that calls SQLite.
//!
//! This package owns the vendored SQLite build and its C API, which stays
//! private here, as libuv's does in `uv`. `kvstore`, the LNS storage and the
//! application use these wrappers instead. It has two levels:
//!
//! - `Connection` and `Statement`: allocation-free wrappers with checked
//!   binds and steps that map SQLite result codes to `Error`, and
//!   `ResultCode` for the codes themselves.
//! - `Db`, `Transaction`, and `SQLiteDb`: the lockable, vtable-backed handle
//!   that application repositories receive, with a deterministic commit fault
//!   seam for failure tests.
//!
//! The package has no application, logging, or protocol dependencies. Callers
//! that want to log failed statements pass `Options.on_exec_error`.

const std = @import("std");
const builtin = @import("builtin");

/// The translated SQLite C API. Private: add a wrapper here when a caller
/// needs more of it.
const c = @import("sqlite3_c");

/// Stable errors for statement-level failures.
pub const Error = error{ Busy, Constraint, Corrupt, Sqlite };

/// `Connection.open` can additionally fail because the file cannot be opened.
pub const OpenError = Error || error{CantOpen};

/// Map a SQLite primary or extended result code to `Error`.
pub fn mapCode(code: c_int) Error {
    return switch (code & 0xff) {
        c.SQLITE_BUSY, c.SQLITE_LOCKED => error.Busy,
        c.SQLITE_CONSTRAINT => error.Constraint,
        c.SQLITE_CORRUPT, c.SQLITE_NOTADB => error.Corrupt,
        else => error.Sqlite,
    };
}

/// SQLite's primary result codes. `primary` drops the extended bits of a
/// code such as `Connection.errorCode` returns.
pub const ResultCode = enum(c_int) {
    ok = c.SQLITE_OK,
    @"error" = c.SQLITE_ERROR,
    internal = c.SQLITE_INTERNAL,
    perm = c.SQLITE_PERM,
    abort = c.SQLITE_ABORT,
    busy = c.SQLITE_BUSY,
    locked = c.SQLITE_LOCKED,
    nomem = c.SQLITE_NOMEM,
    readonly = c.SQLITE_READONLY,
    interrupt = c.SQLITE_INTERRUPT,
    ioerr = c.SQLITE_IOERR,
    corrupt = c.SQLITE_CORRUPT,
    notfound = c.SQLITE_NOTFOUND,
    full = c.SQLITE_FULL,
    cantopen = c.SQLITE_CANTOPEN,
    protocol = c.SQLITE_PROTOCOL,
    empty = c.SQLITE_EMPTY,
    schema = c.SQLITE_SCHEMA,
    toobig = c.SQLITE_TOOBIG,
    constraint = c.SQLITE_CONSTRAINT,
    mismatch = c.SQLITE_MISMATCH,
    misuse = c.SQLITE_MISUSE,
    nolfs = c.SQLITE_NOLFS,
    auth = c.SQLITE_AUTH,
    format = c.SQLITE_FORMAT,
    range = c.SQLITE_RANGE,
    notadb = c.SQLITE_NOTADB,
    row = c.SQLITE_ROW,
    done = c.SQLITE_DONE,
    _,

    pub fn primary(value: c_int) ResultCode {
        return @fromBackingInt(@intCast(value & 0xff));
    }

    pub fn code(self: ResultCode) c_int {
        return @backingInt(self);
    }

    /// The upper-case name without the `SQLITE_` prefix (`BUSY`), or
    /// `UNKNOWN`.
    pub fn name(self: ResultCode) []const u8 {
        return switch (self) {
            _ => "UNKNOWN",
            inline else => |tag| comptime upper(@tagName(tag)),
        };
    }

    fn upper(comptime text: []const u8) []const u8 {
        comptime {
            var buffer: [text.len]u8 = undefined;
            _ = std.ascii.upperString(&buffer, text);
            const final = buffer;
            return &final;
        }
    }
};

/// Called every `instructions` virtual machine steps while a statement
/// runs; a non-zero return interrupts it (SQLite's progress handler).
pub const ProgressHandler = *const fn (context: ?*anyopaque) callconv(.c) c_int;

fn check(code: c_int) Error!void {
    if (code != c.SQLITE_OK) return mapCode(code);
}

pub fn libVersion() [*:0]const u8 {
    return c.sqlite3_libversion();
}

/// Connection settings for state that must survive crashes. These are the
/// defaults both the application and `kvstore` use.
pub const Durability = struct {
    pub const default_busy_timeout_ms: u32 = 5_000;

    busy_timeout_ms: u32 = default_busy_timeout_ms,
    wal: bool = true,
    synchronous_full: bool = true,
    foreign_keys: bool = true,
};

/// What `Connection.handle` and `Statement.handle` point to: SQLite's
/// `sqlite3` and `sqlite3_stmt`, opaque outside this file so the C API stays
/// private.
const ConnectionHandle = opaque {};
const StatementHandle = opaque {};

/// A SQLite connection handle. Copying the value does not copy the
/// connection; exactly one owner calls `close`.
pub const Connection = struct {
    handle: *ConnectionHandle,

    fn sqlite(self: Connection) *c.sqlite3 {
        return @ptrCast(self.handle);
    }

    /// True when both values are the same connection.
    pub fn same(self: Connection, other: Connection) bool {
        return self.handle == other.handle;
    }

    pub fn open(path: [:0]const u8) OpenError!Connection {
        var handle: ?*c.sqlite3 = null;
        const result = c.sqlite3_open(path.ptr, &handle);
        if (result != c.SQLITE_OK or handle == null) {
            if (handle) |opened| _ = c.sqlite3_close(opened);
            if ((result & 0xff) == c.SQLITE_CANTOPEN) return error.CantOpen;
            return mapCode(result);
        }
        return .{ .handle = @ptrCast(handle.?) };
    }

    /// Close the connection. Every statement and backup on it must be
    /// finished first: one still open is a bug, which a test build reports
    /// by panicking. Other builds then let SQLite close the connection once
    /// the last of them is finished (`sqlite3_close_v2`), so nothing leaks.
    pub fn close(self: Connection) void {
        if (c.sqlite3_close(self.sqlite()) == c.SQLITE_OK) return;
        if (builtin.is_test) @panic("dbstore: connection closed while a statement or backup is still open");
        _ = c.sqlite3_close_v2(self.sqlite());
    }

    /// Prepare exactly one statement. `sql` need not be NUL-terminated.
    pub fn prepare(self: Connection, sql: []const u8) Error!Statement {
        var raw: ?*c.sqlite3_stmt = null;
        try check(c.sqlite3_prepare_v2(self.sqlite(), sql.ptr, @intCast(sql.len), &raw, null));
        return .{ .handle = @ptrCast(raw orelse return error.Sqlite) };
    }

    /// Run every statement in `sql`, discarding result rows. `sql` need not
    /// be NUL-terminated, and no memory is allocated.
    pub fn exec(self: Connection, sql: []const u8) Error!void {
        var rest = sql;
        while (rest.len != 0) {
            var raw: ?*c.sqlite3_stmt = null;
            var tail: [*c]const u8 = null;
            try check(c.sqlite3_prepare_v2(self.sqlite(), rest.ptr, @intCast(rest.len), &raw, &tail));
            const consumed = if (tail == null) rest.len else @intFromPtr(tail) - @intFromPtr(rest.ptr);
            rest = rest[consumed..];
            // A null statement is whitespace or a comment.
            const statement = Statement{ .handle = @ptrCast(raw orelse {
                if (consumed == 0) break;
                continue;
            }) };
            defer statement.deinit();
            while (try statement.next()) {}
        }
    }

    pub fn changes(self: Connection) i64 {
        return c.sqlite3_changes(self.sqlite());
    }

    /// The rowid of the most recent successful INSERT on this connection.
    pub fn lastInsertRowId(self: Connection) i64 {
        return c.sqlite3_last_insert_rowid(self.sqlite());
    }

    /// True while a transaction is open on this connection.
    pub fn inTransaction(self: Connection) bool {
        return c.sqlite3_get_autocommit(self.sqlite()) == 0;
    }

    /// Ends the open transaction, undoing its changes; with none open, does
    /// nothing. SQLite may already have rolled back on its own (after a
    /// failed COMMIT, a full disk or an I/O error). A ROLLBACK that fails
    /// leaves the transaction open, and the next BEGIN reports it.
    pub fn rollback(self: Connection) void {
        if (!self.inTransaction()) return;
        self.exec("ROLLBACK;") catch {};
    }

    /// Install `handler`, replacing any other; `null` removes it.
    pub fn setProgressHandler(self: Connection, instructions: c_int, handler: ?ProgressHandler, context: ?*anyopaque) void {
        c.sqlite3_progress_handler(self.sqlite(), instructions, handler, context);
    }

    pub fn errorCode(self: Connection) c_int {
        return c.sqlite3_errcode(self.sqlite());
    }

    /// The message for the most recent failure on this connection. Valid
    /// until the next call on the connection.
    pub fn errorMessage(self: Connection) [:0]const u8 {
        return std.mem.span(c.sqlite3_errmsg(self.sqlite()));
    }

    /// The size of the main database in bytes: pages times page size.
    pub fn databaseBytes(self: Connection) Error!u64 {
        var total: u64 = 1;
        for ([_][]const u8{ "PRAGMA page_count;", "PRAGMA page_size;" }) |sql| {
            const statement = try self.prepare(sql);
            defer statement.deinit();
            if (!try statement.next()) return error.Sqlite;
            total *|= @intCast(@max(statement.readInt64(0), 0));
        }
        return total;
    }

    /// Replace this connection's main database with a consistent copy of
    /// `source`'s, read in one transaction (SQLite's online backup).
    pub fn copyFrom(self: Connection, source: Connection) Error!void {
        const backup = c.sqlite3_backup_init(self.sqlite(), "main", source.sqlite(), "main") orelse return mapCode(c.sqlite3_errcode(self.sqlite()));
        const stepped = c.sqlite3_backup_step(backup, -1);
        const finished = c.sqlite3_backup_finish(backup);
        if (stepped != c.SQLITE_DONE) return mapCode(stepped);
        try check(finished);
    }

    pub fn setBusyTimeout(self: Connection, milliseconds: u32) Error!void {
        try check(c.sqlite3_busy_timeout(self.sqlite(), @intCast(milliseconds)));
    }

    pub fn applyDurability(self: Connection, durability: Durability) Error!void {
        try self.setBusyTimeout(durability.busy_timeout_ms);
        if (durability.wal) try self.exec("PRAGMA journal_mode=WAL;");
        try self.exec(if (durability.synchronous_full) "PRAGMA synchronous=FULL;" else "PRAGMA synchronous=NORMAL;");
        try self.exec(if (durability.foreign_keys) "PRAGMA foreign_keys=ON;" else "PRAGMA foreign_keys=OFF;");
    }
};

/// SQLite reads zero bytes from this pointer; a non-null pointer keeps an
/// empty blob or text distinct from SQL NULL.
const empty_bytes: [1]u8 = .{0};

fn bytesPointer(bytes: []const u8) *const anyopaque {
    return if (bytes.len == 0) &empty_bytes else bytes.ptr;
}

/// A prepared statement. Bound slices are not copied: they must stay valid
/// until the statement is stepped to completion, reset, or finalized.
pub const Statement = struct {
    handle: *StatementHandle,

    fn sqlite(self: Statement) *c.sqlite3_stmt {
        return @ptrCast(self.handle);
    }

    pub const Step = enum {
        row,
        done,
        other,

        fn fromSqlite(value: c_int) Step {
            return switch (value) {
                c.SQLITE_ROW => .row,
                c.SQLITE_DONE => .done,
                else => .other,
            };
        }
    };

    pub const ColumnType = enum {
        integer,
        float,
        text,
        blob,
        null,
        other,

        fn fromSqlite(value: c_int) ColumnType {
            return switch (value) {
                c.SQLITE_INTEGER => .integer,
                c.SQLITE_FLOAT => .float,
                c.SQLITE_TEXT => .text,
                c.SQLITE_BLOB => .blob,
                c.SQLITE_NULL => .null,
                else => .other,
            };
        }
    };

    pub fn deinit(self: Statement) void {
        _ = c.sqlite3_finalize(self.sqlite());
    }

    pub fn reset(self: Statement) Error!void {
        try check(c.sqlite3_reset(self.sqlite()));
    }

    pub fn bindText(self: Statement, index: usize, value: []const u8) Error!void {
        try check(c.sqlite3_bind_text(self.sqlite(), @intCast(index), @ptrCast(bytesPointer(value)), @intCast(value.len), null));
    }

    pub fn bindBlob(self: Statement, index: usize, value: []const u8) Error!void {
        try check(c.sqlite3_bind_blob(self.sqlite(), @intCast(index), bytesPointer(value), @intCast(value.len), null));
    }

    pub fn bindInt(self: Statement, index: usize, value: anytype) Error!void {
        try check(c.sqlite3_bind_int(self.sqlite(), @intCast(index), @as(c_int, @intCast(value))));
    }

    pub fn bindInt64(self: Statement, index: usize, value: anytype) Error!void {
        try check(c.sqlite3_bind_int64(self.sqlite(), @intCast(index), @as(c.sqlite3_int64, @intCast(value))));
    }

    pub fn bindDouble(self: Statement, index: usize, value: f64) Error!void {
        try check(c.sqlite3_bind_double(self.sqlite(), @intCast(index), value));
    }

    pub fn bindNull(self: Statement, index: usize) Error!void {
        try check(c.sqlite3_bind_null(self.sqlite(), @intCast(index)));
    }

    pub fn bindOptionalText(self: Statement, index: usize, value: ?[]const u8) Error!void {
        if (value) |text| return self.bindText(index, text);
        return self.bindNull(index);
    }

    pub fn bindOptionalInt64(self: Statement, index: usize, value: ?i64) Error!void {
        if (value) |number| return self.bindInt64(index, number);
        return self.bindNull(index);
    }

    /// Advance the statement: `true` for a row, `false` when it completed.
    pub fn next(self: Statement) Error!bool {
        const result = c.sqlite3_step(self.sqlite());
        return switch (result) {
            c.SQLITE_ROW => true,
            c.SQLITE_DONE => false,
            else => mapCode(result),
        };
    }

    /// Step a statement that returns no rows.
    pub fn run(self: Statement) Error!void {
        if (try self.next()) return error.Sqlite;
    }

    /// Step without error detail; failures are reported as `.other`.
    pub fn step(self: Statement) Step {
        return Step.fromSqlite(c.sqlite3_step(self.sqlite()));
    }

    pub fn expectDone(self: Statement) !void {
        if (self.step() != .done) return error.SqliteStepFailed;
    }

    pub fn expectRow(self: Statement) !void {
        if (self.step() != .row) return error.SqliteStepFailed;
    }

    pub fn readInt(self: Statement, column: usize) i32 {
        return c.sqlite3_column_int(self.sqlite(), @intCast(column));
    }

    pub fn readInt64(self: Statement, column: usize) i64 {
        return c.sqlite3_column_int64(self.sqlite(), @intCast(column));
    }

    pub fn readDouble(self: Statement, column: usize) f64 {
        return c.sqlite3_column_double(self.sqlite(), @intCast(column));
    }

    /// Text of a column, or `null` for SQL NULL. Binary-safe: the length
    /// comes from SQLite, not from a terminator. Valid until the next step.
    pub fn readText(self: Statement, column: usize) ?[]const u8 {
        const value = c.sqlite3_column_text(self.sqlite(), @intCast(column)) orelse return null;
        const length: usize = @intCast(c.sqlite3_column_bytes(self.sqlite(), @intCast(column)));
        return @as([*]const u8, @ptrCast(value))[0..length];
    }

    /// Bytes of a column, or `null` for SQL NULL. Valid until the next step.
    pub fn readBlob(self: Statement, column: usize) ?[]const u8 {
        const length = c.sqlite3_column_bytes(self.sqlite(), @intCast(column));
        if (length == 0) {
            if (c.sqlite3_column_type(self.sqlite(), @intCast(column)) == c.SQLITE_NULL) return null;
            return &[_]u8{};
        }
        const value = c.sqlite3_column_blob(self.sqlite(), @intCast(column)) orelse return null;
        return @as([*]const u8, @ptrCast(value))[0..@intCast(length)];
    }

    pub fn columnBytes(self: Statement, column: usize) usize {
        return @intCast(c.sqlite3_column_bytes(self.sqlite(), @intCast(column)));
    }

    /// Columns in the current row; 0 before the first `next`, after the last
    /// row, or for a statement that returns no data.
    pub fn dataCount(self: Statement) usize {
        return @intCast(c.sqlite3_data_count(self.sqlite()));
    }

    pub fn columnType(self: Statement, column: usize) ColumnType {
        return ColumnType.fromSqlite(c.sqlite3_column_type(self.sqlite(), @intCast(column)));
    }

    pub fn isNull(self: Statement, column: usize) bool {
        return c.sqlite3_column_type(self.sqlite(), @intCast(column)) == c.SQLITE_NULL;
    }
};

/// Deterministic transaction fault points used by failure-injection tests.
/// Normal callers use `Transaction.commit`, which never invokes a hook.
pub const FaultPoint = enum { commit };
pub const FaultHook = *const fn (?*anyopaque, FaultPoint) anyerror!void;

/// Runtime storage interface. Concrete implementations embed this field and
/// application code only receives a pointer to it.
pub const Db = struct {
    allocator: std.mem.Allocator,
    vtable: *const VTable,

    pub const VTable = struct {
        lock: *const fn (*Db) void,
        unlock: *const fn (*Db) void,
        exec: *const fn (*Db, []const u8) anyerror!void,
        prepare: *const fn (*Db, []const u8) anyerror!Statement,
        changes: *const fn (*Db) i64,
        destroy: *const fn (*Db) void,
        connection: *const fn (*Db) Connection,
    };

    pub fn lock(self: *Db) void {
        self.vtable.lock(self);
    }

    pub fn unlock(self: *Db) void {
        self.vtable.unlock(self);
    }

    pub fn exec(self: *Db, sql: []const u8) !void {
        self.lock();
        defer self.unlock();
        return self.vtable.exec(self, sql);
    }

    pub fn prepare(self: *Db, sql: []const u8) !Statement {
        return self.vtable.prepare(self, sql);
    }

    pub fn changes(self: *Db) i64 {
        return self.vtable.changes(self);
    }

    pub fn destroy(self: *Db) void {
        self.vtable.destroy(self);
    }

    /// The connection under this Db, borrowed: do not `close` it. For
    /// lib-level adapters such as `kvstore`; application code uses Db's SQL
    /// boundary.
    pub fn connection(self: *Db) Connection {
        return self.vtable.connection(self);
    }

    pub fn beginTransaction(self: *Db) !Transaction {
        self.lock();
        errdefer self.unlock();
        try executeStatement(self, "BEGIN IMMEDIATE;");
        return Transaction.init(self);
    }
};

pub const Transaction = struct {
    interface: Db,
    parent: *Db,
    active: bool = true,

    const vtable = Db.VTable{
        .lock = lock,
        .unlock = unlock,
        .exec = exec,
        .prepare = prepare,
        .changes = transactionChanges,
        .destroy = destroy,
        .connection = connection,
    };

    fn init(parent: *Db) Transaction {
        return .{
            .interface = .{ .allocator = parent.allocator, .vtable = &vtable },
            .parent = parent,
        };
    }

    pub fn db(self: *Transaction) *Db {
        return &self.interface;
    }

    pub fn commit(self: *Transaction) !void {
        if (!self.active) return error.TransactionNotActive;
        // SQLite can reject COMMIT (for example, a deferred constraint). In
        // that case the transaction remains open; close it here so callers
        // cannot accidentally retain the parent's non-reentrant DB lock.
        errdefer self.rollback();
        try executeStatement(&self.interface, "COMMIT;");
        self.active = false;
        self.parent.unlock();
    }

    /// Commit with an optional deterministic test fault immediately before
    /// SQLite receives COMMIT. An injected failure rolls the transaction back
    /// and releases the parent connection just like a failed commit.
    pub fn commitWithFault(
        self: *Transaction,
        hook: ?FaultHook,
        context: ?*anyopaque,
    ) !void {
        if (!self.active) return error.TransactionNotActive;
        errdefer self.rollback();
        if (hook) |fault| {
            fault(context, .commit) catch |err| {
                self.rollback();
                return err;
            };
        }
        try executeStatement(&self.interface, "COMMIT;");
        self.active = false;
        self.parent.unlock();
    }

    /// Ends the transaction, undoing its changes (see
    /// `Connection.rollback`), and releases the parent's lock. Does nothing
    /// once the transaction has ended.
    pub fn rollback(self: *Transaction) void {
        if (!self.active) return;
        self.parent.connection().rollback();
        self.active = false;
        self.parent.unlock();
    }

    fn fromInterface(value: *Db) *Transaction {
        return @fieldParentPtr("interface", value);
    }
    fn lock(_: *Db) void {}
    fn unlock(_: *Db) void {}
    fn exec(value: *Db, sql: []const u8) !void {
        return fromInterface(value).parent.vtable.exec(fromInterface(value).parent, sql);
    }
    fn prepare(value: *Db, sql: []const u8) !Statement {
        return fromInterface(value).parent.prepare(sql);
    }
    fn transactionChanges(value: *Db) i64 {
        return fromInterface(value).parent.changes();
    }
    fn destroy(_: *Db) void {
        unreachable;
    }
    fn connection(value: *Db) Connection {
        return fromInterface(value).parent.connection();
    }
};

fn executeStatement(storage: *Db, sql: []const u8) !void {
    const stmt = try storage.prepare(sql);
    defer stmt.deinit();
    try stmt.expectDone();
}

/// A file-backed `Db`: one connection guarded by a non-reentrant lock.
pub const SQLiteDb = struct {
    allocator: std.mem.Allocator,
    conn: Connection,
    options: Options,
    mutex: std.Io.Mutex = .init,
    interface: Db,

    pub const Options = struct {
        /// Called with SQLite's message when `Db.exec` fails.
        on_exec_error: ?*const fn (message: []const u8) void = null,
        /// How long a statement waits for another connection's lock
        /// before it fails with "database is locked".
        busy_timeout_ms: u32 = Durability.default_busy_timeout_ms,
    };

    const vtable = Db.VTable{
        .lock = lock,
        .unlock = unlock,
        .exec = exec,
        .prepare = prepare,
        .changes = sqliteChanges,
        .destroy = destroy,
        .connection = connection,
    };

    pub fn create(allocator: std.mem.Allocator, path: []const u8) !*Db {
        return SQLiteDb.createWithOptions(allocator, path, .{});
    }

    /// Open `path`, creating its directory (mode 0700) and restricting the
    /// database file to mode 0600.
    pub fn createWithOptions(allocator: std.mem.Allocator, path: []const u8, options: Options) !*Db {
        try ensureDbDir(path);

        const path_z = try allocator.dupeSentinel(u8, path, 0);
        defer allocator.free(path_z);

        const conn = Connection.open(path_z) catch return error.SqliteOpenFailed;
        errdefer conn.close();
        conn.setBusyTimeout(options.busy_timeout_ms) catch return error.SqliteOpenFailed;
        try restrictPathMode(allocator, path, 0o600);

        const self = try allocator.create(SQLiteDb);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .conn = conn,
            .options = options,
            .interface = .{
                .allocator = allocator,
                .vtable = &vtable,
            },
        };
        return &self.interface;
    }

    fn fromDb(db: *Db) *SQLiteDb {
        return @fieldParentPtr("interface", db);
    }

    fn lock(db: *Db) void {
        fromDb(db).mutex.lockUncancelable(lockIo());
    }

    fn unlock(db: *Db) void {
        fromDb(db).mutex.unlock(lockIo());
    }

    fn exec(db: *Db, sql: []const u8) !void {
        const self = fromDb(db);
        self.conn.exec(sql) catch {
            if (self.options.on_exec_error) |report| report(self.conn.errorMessage());
            return error.SqliteExecFailed;
        };
    }

    fn prepare(db: *Db, sql: []const u8) !Statement {
        return fromDb(db).conn.prepare(sql) catch error.SqlitePrepareFailed;
    }

    fn sqliteChanges(db: *Db) i64 {
        return fromDb(db).conn.changes();
    }

    fn destroy(db: *Db) void {
        const self = fromDb(db);
        self.conn.close();
        self.allocator.destroy(self);
    }

    fn connection(db: *Db) Connection {
        return fromDb(db).conn;
    }
};

pub const create = SQLiteDb.create;
pub const createWithOptions = SQLiteDb.createWithOptions;

/// For the lock of a `Db`: a thread that finds it taken sleeps until it is
/// free, because a statement or an fsync may hold it for long. The global
/// `Io` only makes the futex calls and keeps no state for them, so every
/// thread can use it.
fn lockIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn ensureDbDir(path: []const u8) !void {
    const dir_path = std.fs.path.dirname(path) orelse return;
    var io_backend = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer io_backend.deinit();
    const io = io_backend.io();

    // If the directory already exists there is nothing to create. This also
    // handles the case where a path component is a symlink to a directory
    // (e.g. /tmp -> /private/tmp on macOS): createDirPath would otherwise
    // reject the symlink component with error.NotDir. statFile follows
    // symlinks, so a symlinked directory reports kind == .directory.
    if (std.Io.Dir.cwd().statFile(io, dir_path, .{})) |st| {
        if (st.kind == .directory) return;
    } else |_| {}

    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    try restrictPathMode(std.heap.page_allocator, dir_path, 0o700);
}

fn restrictPathMode(allocator: std.mem.Allocator, path: []const u8, mode: std.posix.mode_t) !void {
    _ = allocator;
    if (builtin.os.tag == .windows) return;
    const io = std.Io.Threaded.global_single_threaded.io();
    std.Io.Dir.cwd().setFilePermissions(io, path, .fromMode(mode), .{}) catch return error.FilePermissionsFailed;
}

test "result codes map to stable errors" {
    try std.testing.expectEqual(error.Busy, mapCode(c.SQLITE_BUSY));
    try std.testing.expectEqual(error.Busy, mapCode(c.SQLITE_LOCKED));
    try std.testing.expectEqual(error.Constraint, mapCode(c.SQLITE_CONSTRAINT));
    try std.testing.expectEqual(error.Constraint, mapCode(c.SQLITE_CONSTRAINT_PRIMARYKEY));
    try std.testing.expectEqual(error.Corrupt, mapCode(c.SQLITE_CORRUPT));
    try std.testing.expectEqual(error.Corrupt, mapCode(c.SQLITE_NOTADB));
    try std.testing.expectEqual(error.Sqlite, mapCode(c.SQLITE_ERROR));
}

test "result codes have names and drop extended bits" {
    try std.testing.expectEqualStrings("BUSY", ResultCode.primary(c.SQLITE_BUSY).name());
    try std.testing.expectEqualStrings("CONSTRAINT", ResultCode.primary(c.SQLITE_CONSTRAINT_PRIMARYKEY).name());
    try std.testing.expectEqualStrings("ERROR", ResultCode.@"error".name());
    try std.testing.expectEqualStrings("DONE", ResultCode.done.name());
    try std.testing.expectEqualStrings("UNKNOWN", ResultCode.primary(99).name());
    try std.testing.expectEqual(c.SQLITE_CANTOPEN, ResultCode.cantopen.code());
}

test "dataCount counts the columns of the current row only" {
    const conn = try Connection.open(":memory:");
    defer conn.close();
    const statement = try conn.prepare("SELECT 1, 'two', NULL;");
    defer statement.deinit();
    try std.testing.expectEqual(@as(usize, 0), statement.dataCount());
    try std.testing.expect(try statement.next());
    try std.testing.expectEqual(@as(usize, 3), statement.dataCount());
    try std.testing.expect(!try statement.next());
    try std.testing.expectEqual(@as(usize, 0), statement.dataCount());
}

test "handles are opaque outside this file" {
    try std.testing.expect(@FieldType(Connection, "handle") == *ConnectionHandle);
    try std.testing.expect(@FieldType(Statement, "handle") == *StatementHandle);
    try std.testing.expect(@typeInfo(ConnectionHandle) == .@"opaque");
    try std.testing.expect(@typeInfo(StatementHandle) == .@"opaque");
}

test "inTransaction follows BEGIN and COMMIT" {
    const conn = try Connection.open(":memory:");
    defer conn.close();
    try std.testing.expect(!conn.inTransaction());
    try conn.exec("BEGIN;");
    try std.testing.expect(conn.inTransaction());
    try conn.exec("COMMIT;");
    try std.testing.expect(!conn.inTransaction());
}

test "rollback undoes an open transaction and does nothing without one" {
    const conn = try Connection.open(":memory:");
    defer conn.close();
    conn.rollback();
    try conn.exec("CREATE TABLE t (v INTEGER); BEGIN; INSERT INTO t VALUES (1);");
    conn.rollback();
    try std.testing.expect(!conn.inTransaction());
    const count = try conn.prepare("SELECT count(*) FROM t;");
    defer count.deinit();
    try std.testing.expect(try count.next());
    try std.testing.expectEqual(@as(i64, 0), count.readInt64(0));
}

test "a progress handler interrupts a long statement until it is removed" {
    const conn = try Connection.open(":memory:");
    defer conn.close();
    const Calls = struct {
        count: usize = 0,
        fn interrupt(context: ?*anyopaque) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.count += 1;
            return 1;
        }
    };
    var calls: Calls = .{};
    const sql = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000) SELECT COUNT(*) FROM n;";

    conn.setProgressHandler(100, Calls.interrupt, &calls);
    try std.testing.expectError(error.Sqlite, conn.exec(sql));
    try std.testing.expectEqual(ResultCode.interrupt, ResultCode.primary(conn.errorCode()));
    try std.testing.expectEqual(@as(usize, 1), calls.count);

    conn.setProgressHandler(0, null, null);
    try conn.exec(sql);
    try std.testing.expectEqual(@as(usize, 1), calls.count);
}

test "exec runs several statements without a terminator and checked steps map errors" {
    const conn = try Connection.open(":memory:");
    defer conn.close();

    const script = "CREATE TABLE t (k TEXT PRIMARY KEY, v BLOB); -- comment\n INSERT INTO t VALUES ('a', x'00ff');   ";
    try conn.exec(script[0..script.len]);
    try std.testing.expectError(error.Sqlite, conn.exec("SELEC nonsense;"));

    const insert = try conn.prepare("INSERT INTO t VALUES (?1, ?2);");
    defer insert.deinit();
    try insert.bindText(1, "a");
    try insert.bindBlob(2, "");
    try std.testing.expectError(error.Constraint, insert.run());
    try std.testing.expectError(error.Sqlite, insert.bindText(3, "out of range"));
}

test "copyFrom copies a database and databaseBytes measures it" {
    const source = try Connection.open(":memory:");
    defer source.close();
    try source.exec("CREATE TABLE t (v TEXT); INSERT INTO t VALUES ('kept');");
    const copy = try Connection.open(":memory:");
    defer copy.close();
    try copy.copyFrom(source);
    try source.exec("DELETE FROM t;");
    const read = try copy.prepare("SELECT v FROM t;");
    defer read.deinit();
    try std.testing.expect(try read.next());
    try std.testing.expectEqualStrings("kept", read.readText(0).?);
    try std.testing.expect(try copy.databaseBytes() >= 4096);
}

test "binary-safe reads keep empty values distinct from NULL" {
    const conn = try Connection.open(":memory:");
    defer conn.close();
    try conn.exec("CREATE TABLE t (id INTEGER, text_value TEXT, blob_value BLOB);");

    const insert = try conn.prepare("INSERT INTO t VALUES (?1, ?2, ?3);");
    defer insert.deinit();
    try insert.bindInt64(1, 1);
    try insert.bindText(2, "a\x00b");
    try insert.bindBlob(3, "");
    try insert.run();
    try insert.reset();
    try insert.bindInt64(1, 2);
    try insert.bindOptionalText(2, null);
    try insert.bindNull(3);
    try insert.run();

    const select = try conn.prepare("SELECT text_value, blob_value FROM t ORDER BY id;");
    defer select.deinit();
    try std.testing.expect(try select.next());
    try std.testing.expectEqualStrings("a\x00b", select.readText(0).?);
    try std.testing.expectEqual(@as(usize, 0), select.readBlob(1).?.len);
    try std.testing.expect(try select.next());
    try std.testing.expect(select.readText(0) == null);
    try std.testing.expect(select.readBlob(1) == null);
    try std.testing.expect(select.isNull(1));
    try std.testing.expect(!try select.next());
}

test "durability defaults apply WAL, full sync, foreign keys, and busy timeout" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.joinZ(std.testing.allocator, &.{ directory, "durable.db" });
    defer std.testing.allocator.free(path);

    const conn = try Connection.open(path);
    defer conn.close();
    try conn.applyDurability(.{});

    inline for (.{ .{ "PRAGMA journal_mode;", "wal" }, .{ "PRAGMA synchronous;", "2" }, .{ "PRAGMA foreign_keys;", "1" }, .{ "PRAGMA busy_timeout;", "5000" } }) |case| {
        const statement = try conn.prepare(case[0]);
        defer statement.deinit();
        try std.testing.expect(try statement.next());
        try std.testing.expectEqualStrings(case[1], statement.readText(0).?);
    }
}

fn recordExecError(message: []const u8) void {
    last_exec_error_len = @min(message.len, last_exec_error.len);
    @memcpy(last_exec_error[0..last_exec_error_len], message[0..last_exec_error_len]);
}
var last_exec_error: [128]u8 = undefined;
var last_exec_error_len: usize = 0;

test "Db transactions commit, roll back, and report exec failures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "nested", "app.db" });
    defer std.testing.allocator.free(path);

    const db = try createWithOptions(std.testing.allocator, path, .{ .on_exec_error = recordExecError });
    defer db.destroy();
    try db.exec("CREATE TABLE t (v INTEGER NOT NULL);");

    var committed = try db.beginTransaction();
    try committed.db().exec("INSERT INTO t VALUES (1);");
    try committed.commit();
    var rolled_back = try db.beginTransaction();
    try rolled_back.db().exec("INSERT INTO t VALUES (2);");
    rolled_back.rollback();
    try std.testing.expect(db.connection().same(rolled_back.db().connection()));

    const count = try db.prepare("SELECT count(*), sum(v) FROM t;");
    defer count.deinit();
    try count.expectRow();
    try std.testing.expectEqual(@as(i64, 1), count.readInt64(0));
    try std.testing.expectEqual(@as(i64, 1), count.readInt64(1));

    try std.testing.expectError(error.SqliteExecFailed, db.exec("INSERT INTO t VALUES (NULL);"));
    try std.testing.expect(std.mem.find(u8, last_exec_error[0..last_exec_error_len], "NOT NULL") != null);
}

test "create waits for another connection's lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "app.db" });
    defer std.testing.allocator.free(path);

    const db = try create(std.testing.allocator, path);
    defer db.destroy();
    const timeout = try db.prepare("PRAGMA busy_timeout;");
    defer timeout.deinit();
    try timeout.expectRow();
    try std.testing.expectEqual(@as(i64, 5000), timeout.readInt64(0));

    const quick = try createWithOptions(std.testing.allocator, path, .{ .busy_timeout_ms = 20 });
    defer quick.destroy();
    try db.exec("CREATE TABLE t (v INTEGER); BEGIN IMMEDIATE;");
    // The other connection holds the write lock: wait 20 ms, then fail.
    try std.testing.expectError(error.SqliteExecFailed, quick.exec("INSERT INTO t VALUES (1);"));
    try db.exec("COMMIT;");
    try quick.exec("INSERT INTO t VALUES (1);");
}

test "a thread that waits for the Db lock sleeps" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "wait.db" });
    defer std.testing.allocator.free(path);
    const db = try create(std.testing.allocator, path);
    defer db.destroy();

    const Waiter = struct {
        cpu_ns: i96 = 0,

        fn run(self: *@This(), shared: *Db) void {
            const clock: std.Io.Clock = .cpu_thread;
            const before = clock.now(std.testing.io).nanoseconds;
            shared.lock();
            shared.unlock();
            self.cpu_ns = clock.now(std.testing.io).nanoseconds - before;
        }
    };
    var waiter: Waiter = .{};
    db.lock();
    const thread = std.Thread.spawn(.{}, Waiter.run, .{ &waiter, db }) catch |err| {
        db.unlock();
        return err;
    };
    try std.Io.sleep(std.testing.io, .fromMilliseconds(200), .awake);
    db.unlock();
    thread.join();
    try std.testing.expect(waiter.cpu_ns < 50 * std.time.ns_per_ms);
}

test "failed SQLite commit rolls back and releases the Db lock" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.joinZ(std.testing.allocator, &.{ directory, "commit-failure.db" });
    defer std.testing.allocator.free(path);

    const db = try create(std.testing.allocator, path);
    defer db.destroy();
    try db.exec("PRAGMA foreign_keys = ON; CREATE TABLE parent(id INTEGER PRIMARY KEY); CREATE TABLE child(parent_id INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED);");

    var transaction = try db.beginTransaction();
    try transaction.db().exec("INSERT INTO child(parent_id) VALUES (42);");
    try std.testing.expectError(error.SqliteStepFailed, transaction.commit());
    try std.testing.expectError(error.TransactionNotActive, transaction.commit());

    // Beginning another transaction would block forever if the failed COMMIT
    // left the parent's non-reentrant mutex locked.
    var next = try db.beginTransaction();
    next.rollback();
}
