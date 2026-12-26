//! Durable SQLite connections with private state directories, WAL mode and
//! versioned migrations. Application schemas and queries live with the
//! application; this module only provides the shared plumbing.
//!
//! Use a separate connection per worker; do not share a handle concurrently.
//! Private state guards against other users and symlink tricks; it is not
//! isolation between processes of the same user.
//!
//! Built on the shared `sqlite` package (PORTING.md §3): the connection is a
//! `sqlite.SQLiteDb`, statements are `sqlite.Statement` and transactions are
//! `sqlite.Transaction`, as in the app and `kvstore`. This module adds only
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
const sqlite = @import("sqlite");
const c = sqlite.c;
const Result = @import("../../result.zig").Result;
const filename = @import("../../compat/filename.zig");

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

handle: ?*sqlite.Db = null,
/// The open `BEGIN IMMEDIATE` transaction, if any. While it is open every
/// statement goes through it: the connection lock is not reentrant.
tx: ?sqlite.Transaction = null,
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

fn rcName(rc: c_int) []const u8 {
    return switch (rc & 0xff) {
        c.SQLITE_OK => "OK",
        c.SQLITE_ERROR => "ERROR",
        c.SQLITE_INTERNAL => "INTERNAL",
        c.SQLITE_PERM => "PERM",
        c.SQLITE_ABORT => "ABORT",
        c.SQLITE_BUSY => "BUSY",
        c.SQLITE_LOCKED => "LOCKED",
        c.SQLITE_NOMEM => "NOMEM",
        c.SQLITE_READONLY => "READONLY",
        c.SQLITE_INTERRUPT => "INTERRUPT",
        c.SQLITE_IOERR => "IOERR",
        c.SQLITE_CORRUPT => "CORRUPT",
        c.SQLITE_NOTFOUND => "NOTFOUND",
        c.SQLITE_FULL => "FULL",
        c.SQLITE_CANTOPEN => "CANTOPEN",
        c.SQLITE_PROTOCOL => "PROTOCOL",
        c.SQLITE_EMPTY => "EMPTY",
        c.SQLITE_SCHEMA => "SCHEMA",
        c.SQLITE_TOOBIG => "TOOBIG",
        c.SQLITE_CONSTRAINT => "CONSTRAINT",
        c.SQLITE_MISMATCH => "MISMATCH",
        c.SQLITE_MISUSE => "MISUSE",
        c.SQLITE_NOLFS => "NOLFS",
        c.SQLITE_AUTH => "AUTH",
        c.SQLITE_FORMAT => "FORMAT",
        c.SQLITE_RANGE => "RANGE",
        c.SQLITE_NOTADB => "NOTADB",
        c.SQLITE_ROW => "ROW",
        c.SQLITE_DONE => "DONE",
        else => "UNKNOWN",
    };
}

/// OCaml `check`: a package error becomes `storage "RC: errmsg"`, read
/// from the connection right after the failing call.
fn check(db: *Db, result: anyerror!void) Fail!void {
    result catch |e| {
        if (e == error.Db) return error.Db;
        const conn = db.connection();
        return db.failStorage("{s}: {s}", .{ rcName(conn.errorCode()), conn.errorMessage() });
    };
}

/// The package `Db` statements go through: the open transaction, else the
/// connection. Repositories may use it directly (`lib/db.zig`).
pub fn sql(db: *Db) *sqlite.Db {
    if (db.tx) |*t| return t.db();
    return db.handle orelse @panic("Storage.Db: connection is closed");
}

fn connection(db: *Db) sqlite.Connection {
    return sqlite.Connection.borrow(db.sql().rawHandle());
}

/// Execute SQL without parameters or results (may hold several statements).
pub fn exec(db: *Db, text_sql: []const u8) Fail!void {
    try db.check(db.sql().exec(text_sql));
}

/// One prepared, bound statement. Column readers are valid for the current
/// row; text and blob slices are valid until the next `next` or `deinit`.
pub const Rows = struct {
    db: *Db,
    stmt: sqlite.Statement,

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
        return @intCast(c.sqlite3_data_count(self.stmt.raw));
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
pub fn bind(stmt: sqlite.Statement, args: []const Data) sqlite.Error!void {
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

/// `tx`, part 1: `BEGIN IMMEDIATE` (`sqlite.Db.beginTransaction`).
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
    db.handle = sqlite.SQLiteDb.create(gpa, path) catch |e| return db.failStorage("open: {s}", .{@errorName(e)});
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
//       `sqlite` package (no direct sqlite3_* calls); Unix → libc (std.c);
//       `query` row closure → Rows iterator; `protect` maps non-Db errors
//       to @errorName instead of Printexc text; `open` takes an allocator
