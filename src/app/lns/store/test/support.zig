//! Shared fixtures for the lns_store tests (the OCaml tests' `with_path`,
//! `with_db`, `parse` and `count` helpers).

const std = @import("std");
const testing = std.testing;
const Db = @import("../../../../lib/db/lns_storage.zig").Db;
const schema = @import("../schema.zig");
const domain = @import("../../domain.zig");
const fs = @import("os").fs;

/// OCaml `parse`: a fixture that must be valid.
pub fn parse(result: anytype) @typeInfo(@TypeOf(result)).error_union.payload {
    return result catch @panic("invalid fixture");
}

pub fn tenant(id: []const u8) domain.TenantId {
    return parse(domain.TenantId.ofString(id));
}

pub fn resourceId(value: []const u8) domain.ResourceId {
    return parse(domain.ResourceId.ofString(value));
}

pub fn eui(value: []const u8) domain.Eui64 {
    return parse(domain.Eui64.ofString(value));
}

pub fn revision(value: i64) domain.Revision {
    return parse(domain.Revision.ofInt64(value));
}

/// OCaml `with_path`: a fresh private directory holding `lns.sqlite`,
/// removed with its SQLite sidecars by `deinit`.
pub const TempPath = TempFile("lns.sqlite");

/// A fresh directory with mode 0700 from `std.testing.tmpDir`, and the
/// path of `name` in it. `deinit` removes the directory and everything in
/// it. The paths are relative to the working directory, which child
/// processes inherit; that keeps Unix socket paths in it short. Do not move
/// it after `init`: the paths point into it.
pub fn TempFile(comptime name: []const u8) type {
    return struct {
        tmp: testing.TmpDir = undefined,
        dir_buf: [64]u8 = undefined,
        path_buf: [64 + name.len + 1]u8 = undefined,
        dir: [:0]const u8 = "",
        path: [:0]const u8 = "",

        pub fn init(self: *@This()) !void {
            self.tmp = testing.tmpDir(.{});
            errdefer self.tmp.cleanup();
            self.dir = try std.fmt.bufPrintSentinel(&self.dir_buf, ".zig-cache/tmp/{s}", .{self.tmp.sub_path}, 0);
            try fs.chmod(self.dir, 0o700);
            self.path = try std.fmt.bufPrintSentinel(&self.path_buf, "{s}/" ++ name, .{self.dir}, 0);
        }

        pub fn deinit(self: *@This()) void {
            self.tmp.cleanup();
        }
    };
}

/// OCaml `with_db`: open with every migration; close with `db.close()`.
pub fn openDb(path: []const u8) !Db {
    return switch (schema.openDb(testing.allocator, path)) {
        .ok => |db| db,
        .err => |e| {
            switch (e) {
                .storage => |m| std.debug.print("open_db: {s}\n", .{m.slice()}),
                else => std.debug.print("open_db: {s}\n", .{@tagName(e)}),
            }
            return error.OpenFailed;
        },
    };
}

/// `SELECT count(*) FROM <table> WHERE tenant_id = ?`.
pub fn count(db: *Db, table: []const u8, scope: domain.TenantId) !i64 {
    var buf: [128]u8 = undefined;
    const sql = try std.fmt.bufPrint(&buf, "SELECT count(*) FROM {s} WHERE tenant_id = ?", .{table});
    return scalar(db, sql, &.{Db.text(scope.toString())});
}

/// The single integer a query returns.
pub fn scalar(db: *Db, sql: []const u8, args: []const Db.Data) !i64 {
    var rows = try db.query(sql, args);
    defer rows.deinit();
    if (!try rows.next()) return error.ExpectedOneRow;
    const value = rows.columnInt(0);
    if (try rows.next()) return error.ExpectedOneRow;
    return value;
}

/// The single text value a query returns, copied into `arena`.
pub fn scalarText(arena: std.mem.Allocator, db: *Db, sql: []const u8, args: []const Db.Data) ![]const u8 {
    var rows = try db.query(sql, args);
    defer rows.deinit();
    if (!try rows.next()) return error.ExpectedOneRow;
    const value = try arena.dupe(u8, rows.columnText(0));
    if (try rows.next()) return error.ExpectedOneRow;
    return value;
}

/// Every row of a query rendered as text (OCaml `Sqlite3.row_data` lists
/// compared with `=`): integers in decimal, `'text'`, `x'hex'` blobs,
/// `NULL`, floats as `f:<value>`; columns joined by `,`, rows ended by `;`.
pub fn cells(arena: std.mem.Allocator, db: *Db, sql: []const u8, args: []const Db.Data) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var rows = try db.query(sql, args);
    defer rows.deinit();
    while (try rows.next()) {
        for (0..rows.dataCount()) |i| {
            if (i != 0) try out.append(arena, ',');
            switch (rows.columnData(i)) {
                .none, .null => try out.appendSlice(arena, "NULL"),
                .int => |n| try out.print(arena, "{d}", .{n}),
                .float => |f| try out.print(arena, "f:{d}", .{f}),
                .text => |t| try out.print(arena, "'{s}'", .{t}),
                .blob => |b| try out.print(arena, "x'{x}'", .{b}),
            }
        }
        try out.append(arena, ';');
    }
    return out.items;
}

/// OCaml `snapshot`: `SELECT * FROM <table> ORDER BY rowid` as `cells`.
pub fn snapshot(arena: std.mem.Allocator, db: *Db, table: []const u8) ![]const u8 {
    const sql = try std.mem.concat(arena, u8, &.{ "SELECT * FROM ", table, " ORDER BY rowid" });
    return cells(arena, db, sql, &.{});
}

/// Expect `exec(sql)` to fail with a storage message starting `expected`.
pub fn expectConstraint(db: *Db, label: []const u8, expected: []const u8, sql: []const u8) !void {
    switch (Db.protect(db, void, db.exec(sql))) {
        .ok => {
            std.debug.print("{s}: accepted\n", .{label});
            return error.ConstraintNotEnforced;
        },
        .err => |e| switch (e) {
            .storage => |m| if (!std.mem.startsWith(u8, m.slice(), expected)) {
                std.debug.print("{s}: {s}\n", .{ label, m.slice() });
                return error.UnexpectedConstraint;
            },
            else => {
                std.debug.print("{s}: {s}\n", .{ label, @tagName(e) });
                return error.UnexpectedConstraint;
            },
        },
    }
}

/// Fail with `label` when `passed` is false (OCaml `check`).
pub fn check(label: []const u8, passed: bool) !void {
    if (!passed) {
        std.debug.print("check failed: {s}\n", .{label});
        return error.CheckFailed;
    }
}

fn Value(comptime R: type) type {
    return if (@typeInfo(R) == .error_union) @typeInfo(R).error_union.payload else @FieldType(R, "ok");
}

/// The value of an error union or of a management `Result`, or fail with
/// `label` (OCaml `ok`).
pub fn ok(label: []const u8, result: anytype) !Value(@TypeOf(result)) {
    if (@typeInfo(@TypeOf(result)) == .error_union) return result catch |e| {
        std.debug.print("{s}: {s}\n", .{ label, @errorName(e) });
        return error.UnexpectedError;
    };
    return switch (result) {
        .ok => |v| v,
        .err => |e| {
            std.debug.print("{s}: {any}\n", .{ label, e });
            return error.UnexpectedError;
        },
    };
}

/// Whether `result` failed with `expected`.
pub fn isErr(result: anytype, expected: anyerror) bool {
    return if (result) |_| false else |e| e == expected;
}
