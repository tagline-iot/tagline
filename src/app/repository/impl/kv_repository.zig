const std = @import("std");

const db_mod = @import("../../../lib/db.zig");
const Db = db_mod.Db;

pub const Repository = struct {
    db: *Db,

    pub fn init(db: *Db) Repository {
        return .{ .db = db };
    }

    pub fn put(self: Repository, key: []const u8, value: []const u8) !void {
        self.db.lock();
        defer self.db.unlock();
        try putInTransaction(self.db, key, value);
    }

    pub fn get(self: Repository, allocator: std.mem.Allocator, key: []const u8) !?[]u8 {
        self.db.lock();
        defer self.db.unlock();
        return getInTransaction(self.db, allocator, key);
    }

    pub fn delete(self: Repository, key: []const u8) !bool {
        self.db.lock();
        defer self.db.unlock();
        return deleteInTransaction(self.db, key);
    }

    pub fn putInTransaction(db: *Db, key: []const u8, value: []const u8) !void {
        const stmt = try db.prepare("INSERT INTO kv_entries(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value;");
        defer stmt.deinit();
        stmt.bindBlob(1, key);
        stmt.bindBlob(2, value);
        try stmt.expectDone();
    }

    pub fn getInTransaction(db: *Db, allocator: std.mem.Allocator, key: []const u8) !?[]u8 {
        const stmt = try db.prepare("SELECT value FROM kv_entries WHERE key = ?;");
        defer stmt.deinit();
        stmt.bindBlob(1, key);
        if (stmt.step() != .row) return null;
        const value = stmt.readBlob(0) orelse return error.InvalidKvRow;
        return try allocator.dupe(u8, value);
    }

    pub fn deleteInTransaction(db: *Db, key: []const u8) !bool {
        const stmt = try db.prepare("DELETE FROM kv_entries WHERE key = ?;");
        defer stmt.deinit();
        stmt.bindBlob(1, key);
        try stmt.expectDone();
        return db.changes() == 1;
    }
};

test "KV repository preserves binary keys, values, overwrites, deletes, and reopen" {
    const sqlite = @import("../../../lib/db/sqlite.zig");
    const migrations = @import("../../migrations.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "kv.db" });
    defer std.testing.allocator.free(path);

    var db = try sqlite.create(std.testing.allocator, path);
    try migrations.run(db);
    const repository = Repository.init(db);
    const key = [_]u8{ 0xff, 0x00, 0x01 };
    const first = [_]u8{ 0x10, 0x00 };
    const second = [_]u8{ 0x80, 0x00, 0xfe };
    try repository.put(&key, &first);
    var value = (try repository.get(std.testing.allocator, &key)).?;
    try std.testing.expectEqualSlices(u8, &first, value);
    std.testing.allocator.free(value);
    value = (try repository.get(std.testing.allocator, &key)).?;
    try repository.put(&key, &second);
    std.testing.allocator.free(value);
    value = (try repository.get(std.testing.allocator, &key)).?;
    defer std.testing.allocator.free(value);
    try std.testing.expectEqualSlices(u8, &second, value);
    try std.testing.expect(try repository.delete(&key));
    try std.testing.expect(!(try repository.delete(&key)));
    try std.testing.expect((try repository.get(std.testing.allocator, &key)) == null);
    try repository.put(&.{}, &.{});
    const empty = (try repository.get(std.testing.allocator, &.{})).?;
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    db.destroy();

    db = try sqlite.create(std.testing.allocator, path);
    defer db.destroy();
    try migrations.run(db);
    const reopened = Repository.init(db);
    const persisted = (try reopened.get(std.testing.allocator, &.{})).?;
    defer std.testing.allocator.free(persisted);
    try std.testing.expectEqual(@as(usize, 0), persisted.len);
}
