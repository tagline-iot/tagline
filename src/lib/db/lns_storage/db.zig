//! Durable SQLite connections with private state directories, WAL mode and
//! versioned migrations. Application schemas and queries live with the
//! application; this module only provides the shared plumbing.
//!
//! Use a separate connection per worker; do not share a handle concurrently.
//! Private state guards against other users and symlink tricks; it is not
//! isolation between processes of the same user.
//!
//! Built on the shared `dbstore` package (PORTING.md §3): the connection is a
//! `dbstore.SQLiteDb`, statements are `dbstore.Statement` and transactions are
//! `dbstore.Transaction`, as in the app and `kvstore`. This module adds only
//! what the package lacks: the private-path checks, the WAL check, the
//! `user_version` migration runner and the OCaml-shaped diagnostics.
//! `sql()` hands repositories the package `Db` (`lib/db.zig`'s `Db`).
//!
//! Port shape (PORTING.md §7, diagnostic pattern): the OCaml raised
//! `Db_error` inside `protect`. Here every statement helper returns
//! `Fail!T` (`error.Db`) with the typed error in `Db.failure`; `protect`
//! turns such a result into `Result(T, Error)`. `tx` becomes
//! `try db.begin(); errdefer db.rollback(); ...; try db.commit();`.

const std = @import("std");
const dbstore = @import("dbstore");
const Result = @import("compat").Result;
const filename = @import("compat").filename;

/// An inline, truncated message so errors never borrow freed memory.
pub const Message = struct {
    bytes: [max]u8 = undefined,
    len: u16 = 0,

    pub const max = 240;

    pub fn init(bytes_in: []const u8) Message {
        var m: Message = .{};
        m.len = @intCast(@min(bytes_in.len, max));
        @memcpy(m.bytes[0..m.len], bytes_in[0..m.len]);
        return m;
    }

    pub fn print(comptime fmt: []const u8, args: anytype) Message {
        var m: Message = .{};
        const written = std.fmt.bufPrint(&m.bytes, fmt, args) catch m.bytes[0..];
        m.len = @intCast(written.len);
        return m;
    }

    pub fn slice(self: *const Message) []const u8 {
        return self.bytes[0..self.len];
    }

    pub fn eql(a: Message, b: Message) bool {
        return std.mem.eql(u8, a.slice(), b.slice());
    }
};

/// OCaml ``[ `Storage of string | `Not_found | `Conflict of string ]``.
pub const Error = union(enum) {
    storage: Message,
    not_found,
    conflict: Message,

    pub fn storageText(message: []const u8) Error {
        return .{ .storage = Message.init(message) };
    }
};

pub const Fail = error{Db};

/// OCaml `Sqlite3.Data.t`.
pub const Data = union(enum) {
    none,
    null,
    int: i64,
    float: f64,
    text: []const u8,
    blob: []const u8,
};

pub fn text(s: []const u8) Data {
    return .{ .text = s };
}

pub fn int(n: i64) Data {
    return .{ .int = n };
}

pub const int64 = int;

pub fn optText(s: ?[]const u8) Data {
    return if (s) |v| .{ .text = v } else .null;
}

/// Wall-clock time in milliseconds since the Unix epoch.
pub fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

const Db = @This();

handle: ?*dbstore.Db = null,
/// The open `BEGIN IMMEDIATE` transaction, if any. While it is open every
/// statement goes through it: the connection lock is not reentrant.
tx: ?dbstore.Transaction = null,
/// Set when a helper returns `error.Db`.
failure: ?Error = null,

/// Abort the enclosing protected region with `e` (OCaml `fail`).
pub fn fail(db: *Db, e: Error) error{Db} {
    db.failure = e;
    return error.Db;
}

fn failStorage(db: *Db, comptime fmt: []const u8, args: anytype) error{Db} {
    return db.fail(.{ .storage = Message.print(fmt, args) });
}

/// Map a result to `Result(T, Error)`: `error.Db` gives `failure`, any other
/// error becomes `storage` with its name (OCaml: `Printexc.to_string`).
pub fn protect(db: *Db, comptime T: type, result: anyerror!T) Result(T, Error) {
    if (result) |value| {
        return .{ .ok = value };
    } else |e| {
        if (e == error.Db) {
            if (db.failure) |failure| return .{ .err = failure };
        }
        return .{ .err = .{ .storage = Message.init(@errorName(e)) } };
    }
}

/// OCaml `check`: a package error becomes `storage "RC: errmsg"`, read
/// from the connection right after the failing call.
fn check(db: *Db, result: anyerror!void) Fail!void {
    result catch |e| {
        if (e == error.Db) return error.Db;
        const conn = db.connection();
        return db.failStorage("{s}: {s}", .{ dbstore.ResultCode.primary(conn.errorCode()).name(), conn.errorMessage() });
    };
}

/// The package `Db` statements go through: the open transaction, else the
/// connection. Repositories may use it directly (`lib/db.zig`).
pub fn sql(db: *Db) *dbstore.Db {
    if (db.tx) |*t| return t.db();
    return db.handle orelse @panic("Storage.Db: connection is closed");
}

fn connection(db: *Db) dbstore.Connection {
    return db.sql().connection();
}

/// Execute SQL without parameters or results (may hold several statements).
pub fn exec(db: *Db, text_sql: []const u8) Fail!void {
    try db.check(db.sql().exec(text_sql));
}

/// One prepared, bound statement. Column readers are valid for the current
/// row; text and blob slices are valid until the next `next` or `deinit`.
pub const Rows = struct {
    db: *Db,
    stmt: dbstore.Statement,

    /// `true` for a row, `false` when done.
    pub fn next(self: *Rows) Fail!bool {
        const row = self.stmt.next() catch |e| {
            try self.db.check(e);
            unreachable;
        };
        return row;
    }

    pub fn deinit(self: *Rows) void {
        self.stmt.deinit();
    }

    pub fn columnInt(self: *const Rows, column: usize) i64 {
        return self.stmt.readInt64(column);
    }

    pub fn columnDouble(self: *const Rows, column: usize) f64 {
        return self.stmt.readDouble(column);
    }

    pub fn isNull(self: *const Rows, column: usize) bool {
        return self.stmt.isNull(column);
    }

    /// OCaml `column_text`: NULL reads as "".
    pub fn columnText(self: *const Rows, column: usize) []const u8 {
        return self.stmt.readText(column) orelse "";
    }

    pub fn columnBlob(self: *const Rows, column: usize) []const u8 {
        return self.stmt.readBlob(column) orelse "";
    }

    /// OCaml `Sqlite3.data_count`: columns in the current row, 0 when none.
    pub fn dataCount(self: *const Rows) usize {
        return self.stmt.dataCount();
    }

    /// OCaml `Sqlite3.column`: the typed value of a column in the current
    /// row. Text and blob slices are valid until the next `next` or `deinit`.
    pub fn columnData(self: *const Rows, index: usize) Data {
        return switch (self.stmt.columnType(index)) {
            .integer => .{ .int = self.stmt.readInt64(index) },
            .float => .{ .float = self.stmt.readDouble(index) },
            .text => .{ .text = self.stmt.readText(index) orelse "" },
            .blob => .{ .blob = self.stmt.readBlob(index) orelse "" },
            .null, .other => .null,
        };
    }
};

/// Bind `args` to `?1..?n`. The package binds without copying: the slices
/// must outlive the statement (`Rows.deinit`).
pub fn bind(stmt: dbstore.Statement, args: []const Data) dbstore.Error!void {
    for (args, 1..) |arg, i| switch (arg) {
        .none, .null => try stmt.bindNull(i),
        .int => |n| try stmt.bindInt64(i, n),
        .float => |f| try stmt.bindDouble(i, f),
        .text => |s| try stmt.bindText(i, s),
        .blob => |s| try stmt.bindBlob(i, s),
    };
}

/// Run one parameterised statement; read the rows with `Rows.next`.
/// Always `deinit` the result; `args` must outlive it.
pub fn query(db: *Db, text_sql: []const u8, args: []const Data) Fail!Rows {
    const stmt = db.sql().prepare(text_sql) catch |e| {
        try db.check(e);
        unreachable;
    };
    errdefer stmt.deinit();
    try db.check(bind(stmt, args));
    return .{ .db = db, .stmt = stmt };
}

/// Run one parameterised statement, ignoring result rows.
pub fn run(db: *Db, text_sql: []const u8, args: []const Data) Fail!void {
    var rows = try db.query(text_sql, args);
    defer rows.deinit();
    while (try rows.next()) {}
}

/// `tx`, part 1: `BEGIN IMMEDIATE` (`dbstore.Db.beginTransaction`).
/// Transactions do not nest.
pub fn begin(db: *Db) Fail!void {
    if (db.tx != null) return db.failStorage("{s}", .{"transaction already open"});
    db.tx = db.sql().beginTransaction() catch |e| {
        try db.check(e);
        unreachable;
    };
}

/// `tx`, part 2: commit on success.
pub fn commit(db: *Db) Fail!void {
    if (db.tx == null) return db.failStorage("{s}", .{"no open transaction"});
    // On failure the SQLite transaction rolls back and releases its lock;
    // the caller's `rollback` clears this adapter's transaction pointer.
    try db.check(db.tx.?.commit());
    db.tx = null;
}

/// `tx`, on failure: roll back, ignoring any error (as the OCaml did).
pub fn rollback(db: *Db) void {
    if (db.tx) |*t| t.rollback();
    db.tx = null;
}

pub fn lastInsertRowid(db: *Db) i64 {
    return db.connection().lastInsertRowId();
}

pub fn close(db: *Db) void {
    db.rollback();
    if (db.handle) |h| h.destroy();
    db.handle = null;
}

// ---------------------------------------------------------------- paths

const path_max = 4096;

const ZPath = struct {
    buf: [path_max + 1]u8 = undefined,

    fn of(self: *ZPath, db: *Db, path: []const u8) Fail![*:0]const u8 {
        if (path.len > path_max) return db.failStorage("{s}", .{"path too long"});
        @memcpy(self.buf[0..path.len], path);
        self.buf[path.len] = 0;
        return self.buf[0..path.len :0];
    }
};

fn errno() std.c.E {
    return @fromBackingInt(@intCast(std.c._errno().*));
}

/// OCaml `Printexc.to_string (Unix.Unix_error (e, call, path))`.
fn unixError(db: *Db, e: std.c.E, call: []const u8, path: []const u8) error{Db} {
    return db.failStorage("Unix.Unix_error(Unix.E{s}, \"{s}\", \"{s}\")", .{ @tagName(e), call, path });
}

/// The `Unix.stats` fields the checks read (Linux: from `statx`).
pub const Info = struct {
    mode: u32,
    uid: u32,
    nlink: u32,

    pub fn isDir(self: Info) bool {
        return self.mode & 0o170000 == 0o040000;
    }

    pub fn isReg(self: Info) bool {
        return self.mode & 0o170000 == 0o100000;
    }
};

/// `Unix.lstat` (`follow = false`) or `Unix.stat` (`follow = true`); the errno on failure.
pub fn statPath(path: [*:0]const u8, follow: bool, info: *Info) ?std.c.E {
    const linux = std.os.linux;
    var buf: linux.Statx = undefined;
    const flags: u32 = if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW;
    if (std.c.statx(linux.AT.FDCWD, path, flags, .{ .TYPE = true, .MODE = true, .NLINK = true, .UID = true }, &buf) != 0) return errno();
    info.* = .{ .mode = buf.mode, .uid = buf.uid, .nlink = buf.nlink };
    return null;
}

fn lstat(db: *Db, path: []const u8, st: *Info) Fail!?std.c.E {
    var z: ZPath = .{};
    return statPath(try z.of(db, path), false, st);
}

/// Reject symlinks throughout the state path before opening SQLite sidecars.
fn checkParents(db: *Db, path: []const u8) Fail!void {
    const parent = filename.dirname(path);
    if (!std.mem.eql(u8, parent, path)) try db.checkParents(parent);
    var st: Info = undefined;
    if (try db.lstat(path, &st)) |e| return db.unixError(e, "lstat", path);
    if (!st.isDir()) return db.failStorage("{s}", .{"state parent is not a directory"});
}

fn privateFile(db: *Db, path: []const u8) Fail!void {
    var st: Info = undefined;
    if (try db.lstat(path, &st)) |e| {
        if (e == .NOENT) return;
        return db.unixError(e, "lstat", path);
    }
    if (st.isReg() and st.uid == std.c.getuid() and st.nlink == 1) {
        var z: ZPath = .{};
        if (std.c.chmod(try z.of(db, path), 0o600) != 0) return db.unixError(errno(), "chmod", path);
        return;
    }
    return db.failStorage("{s}", .{"unsafe database or sidecar path"});
}

fn preparePath(db: *Db, path: []const u8) Fail!void {
    if (path.len == 0 or std.mem.eql(u8, path, ":memory:"))
        return db.failStorage("{s}", .{"a durable database path is required"});
    const parent = filename.dirname(path);
    try db.checkParents(filename.dirname(parent));
    var z: ZPath = .{};
    const parent_z = try z.of(db, parent);
    if (std.c.mkdir(parent_z, 0o700) != 0) {
        const e = errno();
        if (e != .EXIST) return db.unixError(e, "mkdir", parent);
    }
    try db.checkParents(parent);
    var st: Info = undefined;
    if (statPath(parent_z, true, &st)) |e| return db.unixError(e, "stat", parent);
    if (st.uid != std.c.getuid()) return db.failStorage("{s}", .{"state directory belongs to another user"});
    if (std.c.chmod(parent_z, 0o700) != 0) return db.unixError(errno(), "chmod", parent);
    var sidecar: [path_max + 16]u8 = undefined;
    for ([_][]const u8{ "", "-wal", "-shm", "-journal" }) |suffix| {
        const name = std.fmt.bufPrint(&sidecar, "{s}{s}", .{ path, suffix }) catch return db.failStorage("{s}", .{"path too long"});
        try db.privateFile(name);
    }
    var pz: ZPath = .{};
    const fd = std.c.open(try pz.of(db, path), .{ .CREAT = true, .EXCL = true, .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0o600));
    if (fd < 0) {
        const e = errno();
        if (e != .EXIST) return db.unixError(e, "open", path);
    } else _ = std.c.close(fd);
}

fn userVersion(db: *Db) Fail!?i64 {
    var rows = try db.query("PRAGMA user_version", &.{});
    defer rows.deinit();
    if (!try rows.next()) return null;
    const version = rows.columnInt(0);
    if (try rows.next()) return null;
    return version;
}

fn migrate(db: *Db, migrations: []const []const u8) Fail!void {
    const target: i64 = @intCast(migrations.len);
    try db.begin();
    errdefer db.rollback();
    const version = (try db.userVersion()) orelse return db.failStorage("{s}", .{"unsupported database schema version"});
    if (version < 0 or version > target) return db.failStorage("{s}", .{"unsupported database schema version"});
    if (version < target) {
        for (migrations[@intCast(version)..]) |script| try db.exec(script);
        var pragma: [64]u8 = undefined;
        try db.exec(std.fmt.bufPrint(&pragma, "PRAGMA user_version={d}", .{target}) catch unreachable);
    }
    try db.commit();
}

fn openInner(db: *Db, gpa: std.mem.Allocator, path: []const u8, migrations: []const []const u8) Fail!void {
    try db.preparePath(path);
    db.handle = dbstore.SQLiteDb.create(gpa, path) catch |e| return db.failStorage("open: {s}", .{@errorName(e)});
    errdefer db.close();
    try db.check(db.connection().applyDurability(.{}));
    {
        var rows = try db.query("PRAGMA journal_mode", &.{});
        defer rows.deinit();
        const wal = (try rows.next()) and std.mem.eql(u8, rows.columnText(0), "wal") and !(try rows.next());
        if (!wal) return db.failStorage("{s}", .{"database does not support WAL mode"});
    }
    try db.migrate(migrations);
}

/// Open (creating if needed) the database at `path`. The parent directory is
/// created or tightened to 0700 and must belong to the current user;
/// symlinks anywhere along the path, and non-regular or hard-linked database
/// and sidecar files, are rejected. The connection takes the package's
/// durability defaults (WAL, `synchronous=FULL`, foreign keys, 5 s busy
/// timeout) and must report WAL.
///
/// `migrations` are SQL scripts; migration `i` upgrades schema version `i`
/// to `i + 1`, tracked by `PRAGMA user_version`. Pending migrations run in
/// one transaction. A version newer than `migrations.len` is an error.
/// In-memory or empty paths are rejected. `gpa` owns the connection until
/// `close`.
pub fn open(gpa: std.mem.Allocator, path: []const u8, migrations: []const []const u8) Result(Db, Error) {
    var db: Db = .{};
    db.openInner(gpa, path, migrations) catch return .{ .err = db.failure.? };
    return .{ .ok = db };
}

// PORT STATUS
// source: lib/storage/db.ml (+ .mli)
// todos: 0    confidence: medium
// note: statements, transactions and the connection come from the shared
//       `dbstore` package (no direct sqlite3_* calls); Unix → libc (std.c);
//       `query` row closure → Rows iterator; `protect` maps non-Db errors
//       to @errorName instead of Printexc text; `open` takes an allocator

// Port of test/storage/db_test.ml: shared SQLite plumbing — private paths,
// migrations, transactions, errors.
const testing = std.testing;
const test_Db = @import("../lns_storage.zig").Db;
const v1 = "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT NOT NULL)";
const v2 = "ALTER TABLE items ADD COLUMN note TEXT";

fn ok(result: anytype) !@TypeOf(result.ok) {
    return switch (result) {
        .ok => |v| v,
        .err => |e| {
            std.debug.print("unexpected error: {any}\n", .{e});
            return error.TestUnexpectedResult;
        },
    };
}

fn isStorageError(result: anytype) bool {
    return result == .err and result.err == .storage;
}

fn test_userVersion(db: *test_Db) !i64 {
    var rows = try db.query("PRAGMA user_version", &.{});
    defer rows.deinit();
    try testing.expect(try rows.next());
    const v = rows.columnInt(0);
    try testing.expect(!try rows.next());
    return v;
}

fn expectNames(db: *test_Db, expected: []const []const u8) !void {
    var rows = try db.query("SELECT name FROM items ORDER BY id", &.{});
    defer rows.deinit();
    for (expected) |name| {
        try testing.expect(try rows.next());
        try testing.expectEqualStrings(name, rows.columnText(0));
    }
    try testing.expect(!try rows.next());
}

fn test_mode(path: [:0]const u8) !u32 {
    var st: test_Db.Info = undefined;
    try testing.expect(test_Db.statPath(path, true, &st) == null);
    return st.mode & 0o7777;
}

fn insertThenFail(db: *test_Db) !void {
    try db.begin();
    errdefer db.rollback();
    try db.run("INSERT INTO items(name) VALUES(?)", &.{test_Db.text("dropped")});
    return error.Boom;
}

test "storage db" {
    // with_root: a fresh private temporary directory, removed afterwards.
    var root_buf: [128]u8 = undefined;
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.REALTIME, &ts);
    const root = try printZ(&root_buf, "/tmp/storage-db-test-{d}-{d}", .{ std.c.getpid(), ts.nsec });
    try testing.expectEqual(@as(c_int, 0), std.c.mkdir(root, 0o700));
    var bufs: [6][256]u8 = undefined;
    const dir = try printZ(&bufs[0], "{s}/state", .{root});
    const path = try printZ(&bufs[1], "{s}/db.sqlite", .{dir});
    const link = try printZ(&bufs[2], "{s}/link.sqlite", .{dir});
    const linked_dir = try printZ(&bufs[3], "{s}/linked", .{root});
    const linked_db = try printZ(&bufs[4], "{s}/db.sqlite", .{linked_dir});
    defer {
        var side: [256]u8 = undefined;
        for ([_][]const u8{ "", "-wal", "-shm", "-journal" }) |suffix| {
            const p = printZ(&side, "{s}{s}", .{ path, suffix }) catch unreachable;
            _ = std.c.unlink(p);
        }
        _ = std.c.unlink(link);
        _ = std.c.unlink(linked_dir);
        _ = std.c.rmdir(dir);
        _ = std.c.rmdir(root);
    }

    // Fresh database: private directory and file, WAL, first migration.
    var db = try ok(test_Db.open(testing.allocator, path, &.{v1}));
    try testing.expectEqual(@as(u32, 0o700), try test_mode(dir));
    try testing.expectEqual(@as(u32, 0o600), try test_mode(path));
    try testing.expectEqual(@as(i64, 1), try test_userVersion(&db));
    {
        var rows = try db.query("PRAGMA journal_mode", &.{});
        defer rows.deinit();
        try testing.expect(try rows.next());
        try testing.expectEqualStrings("wal", rows.columnText(0));
    }
    try db.run("INSERT INTO items(name) VALUES(?)", &.{test_Db.text("kept")});
    try testing.expectEqual(@as(i64, 1), db.lastInsertRowid());
    // A raised exception rolls the transaction back.
    try testing.expect(isStorageError(db.protect(void, insertThenFail(&db))));
    // fail maps error
    try testing.expect(db.protect(void, @as(test_Db.Fail!void, db.fail(.not_found))).err == .not_found);
    // sql error
    const bad = db.protect(void, db.exec("NOT SQL"));
    try testing.expect(isStorageError(bad));
    try testing.expect(std.mem.startsWith(u8, bad.err.storage.slice(), "ERROR: "));
    // connection usable
    try expectNames(&db, &.{"kept"});
    db.close();

    // Reopening applies only the pending migration and keeps data.
    db = try ok(test_Db.open(testing.allocator, path, &.{ v1, v2 }));
    try testing.expectEqual(@as(i64, 2), try test_userVersion(&db));
    try db.run("UPDATE items SET note=?", &.{test_Db.optText(null)});
    try expectNames(&db, &.{"kept"});
    db.close();

    // A schema newer than the migrations is refused.
    try testing.expect(isStorageError(test_Db.open(testing.allocator, path, &.{v1})));
    // Durable paths only; symlinks are rejected.
    try testing.expect(isStorageError(test_Db.open(testing.allocator, ":memory:", &.{})));
    try testing.expect(isStorageError(test_Db.open(testing.allocator, "", &.{})));
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(path, link));
    try testing.expect(isStorageError(test_Db.open(testing.allocator, link, &.{ v1, v2 })));
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(dir, linked_dir));
    try testing.expect(isStorageError(test_Db.open(testing.allocator, linked_db, &.{ v1, v2 })));
}

fn printZ(buf: []u8, comptime fmt: []const u8, args: anytype) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, fmt, args, 0);
}
