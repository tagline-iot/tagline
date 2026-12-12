const std = @import("std");
const logger = @import("../../logger.zig");

pub const c = @import("sqlite3_c");
pub const SqliteHandle = c.sqlite3;

pub const Statement = struct {
    raw: *c.sqlite3_stmt,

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

    pub fn prepare(db: *c.sqlite3, sql: []const u8) !Statement {
        var stmt: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(db, sql.ptr, @as(c_int, @intCast(sql.len)), &stmt, null) != c.SQLITE_OK) {
            return error.SqlitePrepareFailed;
        }
        return .{ .raw = stmt.? };
    }

    pub fn deinit(self: Statement) void {
        _ = c.sqlite3_finalize(self.raw);
    }

    pub fn bindText(self: Statement, index: usize, value: []const u8) void {
        _ = c.sqlite3_bind_text(self.raw, @intCast(index), value.ptr, @as(c_int, @intCast(value.len)), null);
    }

    pub fn bindBlob(self: Statement, index: usize, value: []const u8) void {
        const empty: u8 = 0;
        const pointer: ?*const anyopaque = if (value.len == 0) &empty else value.ptr;
        _ = c.sqlite3_bind_blob(self.raw, @intCast(index), pointer, @as(c_int, @intCast(value.len)), null);
    }

    pub fn bindInt(self: Statement, index: usize, value: anytype) void {
        _ = c.sqlite3_bind_int(self.raw, @intCast(index), @as(c_int, @intCast(value)));
    }

    pub fn bindInt64(self: Statement, index: usize, value: anytype) void {
        _ = c.sqlite3_bind_int64(self.raw, @intCast(index), @as(c.sqlite3_int64, @intCast(value)));
    }

    pub fn bindNull(self: Statement, index: usize) void {
        _ = c.sqlite3_bind_null(self.raw, @intCast(index));
    }

    pub fn step(self: Statement) Step {
        return Step.fromSqlite(c.sqlite3_step(self.raw));
    }

    pub fn expectDone(self: Statement) !void {
        if (self.step() != .done) return error.SqliteStepFailed;
    }

    pub fn expectRow(self: Statement) !void {
        if (self.step() != .row) return error.SqliteStepFailed;
    }

    pub fn readInt(self: Statement, column: usize) i32 {
        return c.sqlite3_column_int(self.raw, @intCast(column));
    }

    pub fn readInt64(self: Statement, column: usize) i64 {
        return c.sqlite3_column_int64(self.raw, @intCast(column));
    }

    pub fn readText(self: Statement, column: usize) ?[]const u8 {
        const value = c.sqlite3_column_text(self.raw, @intCast(column)) orelse return null;
        return std.mem.span(value);
    }

    pub fn readBlob(self: Statement, column: usize) ?[]const u8 {
        const length = c.sqlite3_column_bytes(self.raw, @intCast(column));
        if (length == 0) {
            if (c.sqlite3_column_type(self.raw, @intCast(column)) == c.SQLITE_NULL) return null;
            return &[_]u8{};
        }
        const value = c.sqlite3_column_blob(self.raw, @intCast(column)) orelse return null;
        return @as([*]const u8, @ptrCast(value))[0..@intCast(length)];
    }

    pub fn columnType(self: Statement, column: usize) ColumnType {
        return ColumnType.fromSqlite(c.sqlite3_column_type(self.raw, @intCast(column)));
    }
};

pub fn changes(db: *c.sqlite3) i64 {
    return c.sqlite3_changes(db);
}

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
        rawHandle: *const fn (*Db) *c.sqlite3,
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

    /// Exposes the concrete connection only to the lib-level KV adapter. App
    /// code must continue to use Db's SQL boundary.
    pub fn rawHandle(self: *Db) *c.sqlite3 {
        return self.vtable.rawHandle(self);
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
        .rawHandle = rawHandle,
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

    pub fn rollback(self: *Transaction) void {
        if (!self.active) return;
        executeStatement(&self.interface, "ROLLBACK;") catch {};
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
    fn rawHandle(_: *Db) *c.sqlite3 {
        unreachable;
    }
};

fn executeStatement(storage: *Db, sql: []const u8) !void {
    const stmt = try storage.prepare(sql);
    defer stmt.deinit();
    try stmt.expectDone();
}

pub const SQLiteDb = struct {
    allocator: std.mem.Allocator,
    conn: *c.sqlite3,
    mutex: std.atomic.Mutex = .unlocked,
    interface: Db,

    const vtable = Db.VTable{
        .lock = lock,
        .unlock = unlock,
        .exec = exec,
        .prepare = prepare,
        .changes = sqliteChanges,
        .destroy = destroy,
        .rawHandle = rawHandle,
    };

    pub fn create(allocator: std.mem.Allocator, path: []const u8) !*Db {
        try ensureDbDir(path);

        const path_z = try allocator.dupeSentinel(u8, path, 0);
        defer allocator.free(path_z);

        var db_ptr: ?*c.sqlite3 = null;
        if (c.sqlite3_open(path_z.ptr, &db_ptr) != c.SQLITE_OK or db_ptr == null) {
            return error.SqliteOpenFailed;
        }
        errdefer _ = c.sqlite3_close(db_ptr.?);
        try restrictPathMode(allocator, path, 0o600);

        const self = try allocator.create(SQLiteDb);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .conn = db_ptr.?,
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
        lockMutex(&fromDb(db).mutex);
    }

    fn unlock(db: *Db) void {
        fromDb(db).mutex.unlock();
    }

    fn exec(db: *Db, sql: []const u8) !void {
        const self = fromDb(db);
        try self.execUnlocked(sql);
    }

    fn prepare(db: *Db, sql: []const u8) !Statement {
        return Statement.prepare(fromDb(db).conn, sql);
    }

    fn sqliteChanges(db: *Db) i64 {
        return changes(fromDb(db).conn);
    }

    fn destroy(db: *Db) void {
        const self = fromDb(db);
        _ = c.sqlite3_close(self.conn);
        self.allocator.destroy(self);
    }

    fn rawHandle(db: *Db) *c.sqlite3 {
        return fromDb(db).conn;
    }

    fn execUnlocked(self: *SQLiteDb, sql: []const u8) !void {
        const sql_z = try self.allocator.dupeSentinel(u8, sql, 0);
        defer self.allocator.free(sql_z);

        var err_msg: [*c]u8 = null;
        if (c.sqlite3_exec(self.conn, sql_z.ptr, null, null, &err_msg) != c.SQLITE_OK) {
            if (err_msg != null) {
                logger.err("storage", "sqlite_exec_failed", "sqlite exec failed", .{
                    .error_message = std.mem.span(@as([*:0]const u8, err_msg)),
                });
                c.sqlite3_free(err_msg);
            }
            return error.SqliteExecFailed;
        }
    }
};

fn lockMutex(mutex: *std.atomic.Mutex) void {
    while (!mutex.tryLock()) {
        std.atomic.spinLoopHint();
    }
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

fn restrictPathMode(allocator: std.mem.Allocator, path: []const u8, mode: std.c.mode_t) !void {
    if (@import("builtin").os.tag == .windows) return;
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    if (std.c.chmod(path_z.ptr, mode) != 0) return error.FilePermissionsFailed;
}
