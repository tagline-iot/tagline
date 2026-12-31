//! Transaction and row helpers shared by the LNS SQLite repositories
//! (`app/lns/store`, `app/lns/join`): OCaml `Storage.Db.tx` and
//! `Storage.Db.query` with a reader instead of a closure.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Db = @import("db.zig");
const Data = Db.Data;

/// A storage failure (`error.Db`, details in `db.failure`) or allocation
/// failure.
pub const Fault = Db.Fail || Allocator.Error;

/// Abort the protected region with a `Storage` message.
pub fn storageFail(db: *Db, message: []const u8) error{Db} {
    return db.fail(Db.Error.storageText(message));
}

/// OCaml `Storage.Db.tx`: commit when `f` returns a value, roll back when it
/// returns an error. A `Result` is a value, so its `err` commits too.
pub fn inTx(db: *Db, comptime T: type, comptime f: anytype, args: anytype) !T {
    try db.begin();
    errdefer db.rollback();
    const result = try @call(.auto, f, args);
    try db.commit();
    return result;
}

/// OCaml `query`: read every row with `reader.read(arena, rows)`.
pub fn collect(comptime T: type, arena: Allocator, db: *Db, sql: []const u8, args: []const Data, reader: anytype) Fault![]T {
    var rows = try db.query(sql, args);
    defer rows.deinit();
    var out: std.ArrayList(T) = .empty;
    while (try rows.next()) try out.append(arena, try reader.read(arena, &rows));
    return out.items;
}

/// Rows of a query, counted (OCaml `query db sql args (fun _ -> ())`).
pub fn countRows(db: *Db, sql: []const u8, args: []const Data) Fault!usize {
    var rows = try db.query(sql, args);
    defer rows.deinit();
    var n: usize = 0;
    while (try rows.next()) n += 1;
    return n;
}

pub const int_reader = struct {
    pub fn read(_: @This(), _: Allocator, rows: *const Db.Rows) Fault!i64 {
        return rows.columnInt(0);
    }
}{};

pub const text_reader = struct {
    pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault![]const u8 {
        return arena.dupe(u8, rows.columnText(0));
    }
}{};

pub const blob_reader = struct {
    pub fn read(_: @This(), arena: Allocator, rows: *const Db.Rows) Fault![]const u8 {
        return arena.dupe(u8, rows.columnBlob(0));
    }
}{};

/// A nullable integer column.
pub fn optionalNumber(rows: *const Db.Rows, i: usize) ?i64 {
    return if (rows.isNull(i)) null else rows.columnInt(i);
}

pub fn nullableInt(value: ?i64) Data {
    return if (value) |v| Db.int(v) else .null;
}

pub fn blob(bytes: []const u8) Data {
    return .{ .blob = bytes };
}
