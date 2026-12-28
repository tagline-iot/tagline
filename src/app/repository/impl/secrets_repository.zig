//! Tenant secrets in the control database, read by functions through
//! `tagline:secrets`. Values never leave through `list`.

const std = @import("std");

const db_mod = @import("../../../lib/db.zig");
const Db = db_mod.Db;

/// A secret's name and times, without its value. Owns `name`.
pub const SecretInfo = struct {
    name: []u8,
    created_at_ms: i64,
    updated_at_ms: i64,
};

pub fn freeInfos(allocator: std.mem.Allocator, infos: []SecretInfo) void {
    for (infos) |info| allocator.free(info.name);
    allocator.free(infos);
}

pub const Repository = struct {
    db: *Db,

    pub fn init(db: *Db) Repository {
        return .{ .db = db };
    }

    /// Create or replace. Returns true when the secret is new.
    pub fn put(self: Repository, tenant_id: []const u8, name: []const u8, value: []const u8, now_ms: i64) !bool {
        self.db.lock();
        defer self.db.unlock();
        const existing = try self.db.prepare("SELECT 1 FROM function_secrets WHERE tenant_id = ? AND name = ?;");
        defer existing.deinit();
        try existing.bindText(1, tenant_id);
        try existing.bindText(2, name);
        const created = existing.step() != .row;
        const stmt = try self.db.prepare(
            "INSERT INTO function_secrets(tenant_id, name, value, created_at_ms, updated_at_ms) VALUES(?1, ?2, ?3, ?4, ?4) " ++
                "ON CONFLICT(tenant_id, name) DO UPDATE SET value = excluded.value, updated_at_ms = excluded.updated_at_ms;",
        );
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, name);
        try stmt.bindText(3, value);
        try stmt.bindInt64(4, now_ms);
        try stmt.expectDone();
        return created;
    }

    /// The value, owned by the caller; null when not set.
    pub fn get(self: Repository, allocator: std.mem.Allocator, tenant_id: []const u8, name: []const u8) !?[]u8 {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("SELECT value FROM function_secrets WHERE tenant_id = ? AND name = ?;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, name);
        if (stmt.step() != .row) return null;
        return try allocator.dupe(u8, stmt.readText(0) orelse "");
    }

    /// Names and times, ordered by name.
    pub fn list(self: Repository, allocator: std.mem.Allocator, tenant_id: []const u8) ![]SecretInfo {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("SELECT name, created_at_ms, updated_at_ms FROM function_secrets WHERE tenant_id = ? ORDER BY name;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        var infos: std.ArrayList(SecretInfo) = .empty;
        errdefer {
            for (infos.items) |info| allocator.free(info.name);
            infos.deinit(allocator);
        }
        while (stmt.step() == .row) {
            const name = try allocator.dupe(u8, stmt.readText(0) orelse "");
            errdefer allocator.free(name);
            try infos.append(allocator, .{ .name = name, .created_at_ms = stmt.readInt64(1), .updated_at_ms = stmt.readInt64(2) });
        }
        return infos.toOwnedSlice(allocator);
    }

    /// Returns false when the secret does not exist.
    pub fn delete(self: Repository, tenant_id: []const u8, name: []const u8) !bool {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("DELETE FROM function_secrets WHERE tenant_id = ? AND name = ?;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, name);
        try stmt.expectDone();
        return self.db.changes() > 0;
    }
};

const testing = std.testing;

test "secrets are stored per tenant, replaced, listed without values and deleted" {
    const dbstore = @import("../../../lib/db/dbstore.zig");
    const migrations = @import("../../migrations.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const path = try std.fs.path.join(testing.allocator, &.{ directory, "control.db" });
    defer testing.allocator.free(path);
    const db = try dbstore.create(testing.allocator, path);
    defer db.destroy();
    try db.exec("PRAGMA foreign_keys = ON;");
    try migrations.run(db);
    try db.exec("INSERT INTO tenants VALUES('acme', 'Acme', 'acme.db', 'active', 1, 0, 0), ('other', 'Other', 'other.db', 'active', 1, 0, 0);");
    const repo = Repository.init(db);

    try testing.expect(try repo.put("acme", "jwt-key", "one", 10));
    try testing.expect(!try repo.put("acme", "jwt-key", "two", 20));
    try testing.expect(try repo.put("other", "jwt-key", "theirs", 30));
    try testing.expectError(error.SqliteStepFailed, repo.put("missing", "k", "v", 1));

    const value = (try repo.get(testing.allocator, "acme", "jwt-key")).?;
    defer testing.allocator.free(value);
    try testing.expectEqualStrings("two", value);
    try testing.expectEqual(@as(?[]u8, null), try repo.get(testing.allocator, "acme", "unset"));

    const infos = try repo.list(testing.allocator, "acme");
    defer freeInfos(testing.allocator, infos);
    try testing.expectEqual(@as(usize, 1), infos.len);
    try testing.expectEqualStrings("jwt-key", infos[0].name);
    try testing.expectEqual(@as(i64, 10), infos[0].created_at_ms);
    try testing.expectEqual(@as(i64, 20), infos[0].updated_at_ms);

    try testing.expect(try repo.delete("acme", "jwt-key"));
    try testing.expect(!try repo.delete("acme", "jwt-key"));
    const theirs = (try repo.get(testing.allocator, "other", "jwt-key")).?;
    defer testing.allocator.free(theirs);
    try testing.expectEqualStrings("theirs", theirs);
}
