//! Port of test/storage/db_test.ml: shared SQLite plumbing — private paths,
//! migrations, transactions, errors.

const std = @import("std");
const testing = std.testing;
const Db = @import("../../lns_storage.zig").Db;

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

fn userVersion(db: *Db) !i64 {
    var rows = try db.query("PRAGMA user_version", &.{});
    defer rows.deinit();
    try testing.expect(try rows.next());
    const v = rows.columnInt(0);
    try testing.expect(!try rows.next());
    return v;
}

fn expectNames(db: *Db, expected: []const []const u8) !void {
    var rows = try db.query("SELECT name FROM items ORDER BY id", &.{});
    defer rows.deinit();
    for (expected) |name| {
        try testing.expect(try rows.next());
        try testing.expectEqualStrings(name, rows.columnText(0));
    }
    try testing.expect(!try rows.next());
}

fn mode(path: [:0]const u8) !u32 {
    var st: Db.Info = undefined;
    try testing.expect(Db.statPath(path, true, &st) == null);
    return st.mode & 0o7777;
}

fn insertThenFail(db: *Db) !void {
    try db.begin();
    errdefer db.rollback();
    try db.run("INSERT INTO items(name) VALUES(?)", &.{Db.text("dropped")});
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
    var db = try ok(Db.open(testing.allocator, path, &.{v1}));
    try testing.expectEqual(@as(u32, 0o700), try mode(dir));
    try testing.expectEqual(@as(u32, 0o600), try mode(path));
    try testing.expectEqual(@as(i64, 1), try userVersion(&db));
    {
        var rows = try db.query("PRAGMA journal_mode", &.{});
        defer rows.deinit();
        try testing.expect(try rows.next());
        try testing.expectEqualStrings("wal", rows.columnText(0));
    }
    try db.run("INSERT INTO items(name) VALUES(?)", &.{Db.text("kept")});
    try testing.expectEqual(@as(i64, 1), db.lastInsertRowid());
    // A raised exception rolls the transaction back.
    try testing.expect(isStorageError(db.protect(void, insertThenFail(&db))));
    // fail maps error
    try testing.expect(db.protect(void, @as(Db.Fail!void, db.fail(.not_found))).err == .not_found);
    // sql error
    const bad = db.protect(void, db.exec("NOT SQL"));
    try testing.expect(isStorageError(bad));
    try testing.expect(std.mem.startsWith(u8, bad.err.storage.slice(), "ERROR: "));
    // connection usable
    try expectNames(&db, &.{"kept"});
    db.close();

    // Reopening applies only the pending migration and keeps data.
    db = try ok(Db.open(testing.allocator, path, &.{ v1, v2 }));
    try testing.expectEqual(@as(i64, 2), try userVersion(&db));
    try db.run("UPDATE items SET note=?", &.{Db.optText(null)});
    try expectNames(&db, &.{"kept"});
    db.close();

    // A schema newer than the migrations is refused.
    try testing.expect(isStorageError(Db.open(testing.allocator, path, &.{v1})));
    // Durable paths only; symlinks are rejected.
    try testing.expect(isStorageError(Db.open(testing.allocator, ":memory:", &.{})));
    try testing.expect(isStorageError(Db.open(testing.allocator, "", &.{})));
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(path, link));
    try testing.expect(isStorageError(Db.open(testing.allocator, link, &.{ v1, v2 })));
    try testing.expectEqual(@as(c_int, 0), std.c.symlink(dir, linked_dir));
    try testing.expect(isStorageError(Db.open(testing.allocator, linked_db, &.{ v1, v2 })));
}

fn printZ(buf: []u8, comptime fmt: []const u8, args: anytype) ![:0]u8 {
    return std.fmt.bufPrintSentinel(buf, fmt, args, 0);
}
