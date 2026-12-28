//! Tenant static assets in the control database (ADR-0011). Paths and
//! content types are checked by the caller (`static_assets.zig`); this
//! repository enforces the per-tenant quotas in the same transaction as
//! the write.

const std = @import("std");

const db_mod = @import("../../../lib/db.zig");
const Db = db_mod.Db;

pub const Limits = struct {
    max_assets: i64,
    max_bytes: i64,
};

pub const PutResult = enum { created, replaced, unchanged };

/// An asset's metadata. Owns `path` and `content_type`.
pub const AssetInfo = struct {
    path: []u8,
    content_type: []u8,
    sha256: [64]u8,
    size: i64,
    updated_at_ms: i64,
};

pub fn freeInfos(allocator: std.mem.Allocator, infos: []AssetInfo) void {
    for (infos) |info| {
        allocator.free(info.path);
        allocator.free(info.content_type);
    }
    allocator.free(infos);
}

/// An asset to serve. Owns `content_type` and `body`; `body` is empty when
/// it was not requested.
pub const Asset = struct {
    content_type: []u8,
    sha256: [64]u8,
    body: []u8,

    pub fn deinit(self: Asset, allocator: std.mem.Allocator) void {
        allocator.free(self.content_type);
        allocator.free(self.body);
    }
};

pub const Repository = struct {
    db: *Db,

    pub fn init(db: *Db) Repository {
        return .{ .db = db };
    }

    /// Create or replace `path`. Unchanged bytes write nothing. Fails with
    /// `TooManyAssets` or `TenantQuotaExceeded` past `limits`, counting
    /// the new size instead of the old one for a replacement.
    pub fn put(self: Repository, tenant_id: []const u8, path: []const u8, content_type: []const u8, sha256: *const [64]u8, body: []const u8, now_ms: i64, limits: Limits) !PutResult {
        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        const tx = transaction.db();

        const existing: ?[64]u8 = blk: {
            const stmt = try tx.prepare("SELECT sha256 FROM tenant_assets WHERE tenant_id = ? AND path = ?;");
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, path);
            if (stmt.step() != .row) break :blk null;
            const text = stmt.readText(0) orelse "";
            if (text.len != 64) break :blk @as([64]u8, @splat('0'));
            break :blk text[0..64].*;
        };
        if (existing) |hash| if (std.mem.eql(u8, &hash, sha256)) {
            transaction.rollback();
            return .unchanged;
        };

        {
            const stmt = try tx.prepare("SELECT COUNT(*), COALESCE(SUM(size), 0) FROM tenant_assets WHERE tenant_id = ? AND path <> ?;");
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, path);
            try stmt.expectRow();
            if (stmt.readInt64(0) + 1 > limits.max_assets) return error.TooManyAssets;
            if (stmt.readInt64(1) + @as(i64, @intCast(body.len)) > limits.max_bytes) return error.TenantQuotaExceeded;
        }
        {
            const stmt = try tx.prepare(
                "INSERT INTO tenant_assets(tenant_id, path, content_type, sha256, size, body, created_at_ms, updated_at_ms) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?7) " ++
                    "ON CONFLICT(tenant_id, path) DO UPDATE SET content_type = excluded.content_type, sha256 = excluded.sha256, " ++
                    "size = excluded.size, body = excluded.body, updated_at_ms = excluded.updated_at_ms;",
            );
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, path);
            try stmt.bindText(3, content_type);
            try stmt.bindText(4, sha256);
            try stmt.bindInt64(5, @as(i64, @intCast(body.len)));
            try stmt.bindBlob(6, body);
            try stmt.bindInt64(7, now_ms);
            try stmt.expectDone();
        }
        try transaction.commit();
        return if (existing == null) .created else .replaced;
    }

    /// The asset at `path`, owned by the caller, with its bytes only when
    /// `with_body` (a 304 needs just the hash); null when there is none.
    pub fn get(self: Repository, allocator: std.mem.Allocator, tenant_id: []const u8, path: []const u8, with_body: bool) !?Asset {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare(if (with_body)
            "SELECT content_type, sha256, body FROM tenant_assets WHERE tenant_id = ? AND path = ?;"
        else
            "SELECT content_type, sha256 FROM tenant_assets WHERE tenant_id = ? AND path = ?;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, path);
        if (stmt.step() != .row) return null;
        const content_type = try allocator.dupe(u8, stmt.readText(0) orelse "application/octet-stream");
        errdefer allocator.free(content_type);
        const body = try allocator.dupe(u8, if (with_body) stmt.readBlob(2) orelse "" else "");
        var sha256: [64]u8 = @splat('0');
        const text = stmt.readText(1) orelse "";
        if (text.len == 64) sha256 = text[0..64].*;
        return .{ .content_type = content_type, .sha256 = sha256, .body = body };
    }

    /// Metadata of every asset of the tenant, ordered by path.
    pub fn list(self: Repository, allocator: std.mem.Allocator, tenant_id: []const u8) ![]AssetInfo {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("SELECT path, content_type, sha256, size, updated_at_ms FROM tenant_assets WHERE tenant_id = ? ORDER BY path;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        var infos: std.ArrayList(AssetInfo) = .empty;
        errdefer {
            for (infos.items) |info| {
                allocator.free(info.path);
                allocator.free(info.content_type);
            }
            infos.deinit(allocator);
        }
        while (stmt.step() == .row) {
            const path = try allocator.dupe(u8, stmt.readText(0) orelse "");
            errdefer allocator.free(path);
            const content_type = try allocator.dupe(u8, stmt.readText(1) orelse "");
            errdefer allocator.free(content_type);
            var sha256: [64]u8 = @splat('0');
            const text = stmt.readText(2) orelse "";
            if (text.len == 64) sha256 = text[0..64].*;
            try infos.append(allocator, .{ .path = path, .content_type = content_type, .sha256 = sha256, .size = stmt.readInt64(3), .updated_at_ms = stmt.readInt64(4) });
        }
        return infos.toOwnedSlice(allocator);
    }

    /// Returns false when there is no such asset.
    pub fn delete(self: Repository, tenant_id: []const u8, path: []const u8) !bool {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("DELETE FROM tenant_assets WHERE tenant_id = ? AND path = ?;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, path);
        try stmt.expectDone();
        return self.db.changes() > 0;
    }
};

const testing = std.testing;

test "assets are stored per tenant, replaced, listed, served and deleted within quotas" {
    const dbstore = @import("../../../lib/db/dbstore.zig");
    const migrations = @import("../../migrations.zig");
    const static_assets = @import("../../static_assets.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const db_path = try std.fs.path.join(testing.allocator, &.{ directory, "control.db" });
    defer testing.allocator.free(db_path);
    const db = try dbstore.create(testing.allocator, db_path);
    defer db.destroy();
    try db.exec("PRAGMA foreign_keys = ON;");
    try migrations.run(db);
    try db.exec("INSERT INTO tenants VALUES('acme', 'Acme', 'acme.db', 'active', 1, 0, 0), ('other', 'Other', 'other.db', 'active', 1, 0, 0);");
    const repo = Repository.init(db);
    const limits = Limits{ .max_assets = 2, .max_bytes = 10 };

    const one = static_assets.sha256Hex("body{}");
    try testing.expectEqual(PutResult.created, try repo.put("acme", "app.css", "text/css", &one, "body{}", 10, limits));
    try testing.expectEqual(PutResult.unchanged, try repo.put("acme", "app.css", "text/css", &one, "body{}", 20, limits));
    const two = static_assets.sha256Hex("p{}");
    try testing.expectEqual(PutResult.replaced, try repo.put("acme", "app.css", "text/css", &two, "p{}", 30, limits));
    const empty = static_assets.sha256Hex("");
    try testing.expectEqual(PutResult.created, try repo.put("acme", "empty.js", "text/javascript", &empty, "", 40, limits));
    // Quotas: a third file, or more than 10 bytes in all.
    try testing.expectError(error.TooManyAssets, repo.put("acme", "third.css", "text/css", &two, "p{}", 50, limits));
    const big = static_assets.sha256Hex("12345678901");
    try testing.expectError(error.TenantQuotaExceeded, repo.put("acme", "app.css", "text/css", &big, "12345678901", 50, limits));
    // A replacement counts its new size, not old plus new.
    const ten = static_assets.sha256Hex("1234567890");
    try testing.expectEqual(PutResult.replaced, try repo.put("acme", "app.css", "text/css", &ten, "1234567890", 60, limits));
    try testing.expectEqual(PutResult.created, try repo.put("other", "app.css", "text/css", &one, "body{}", 70, limits));
    try testing.expectError(error.SqliteStepFailed, repo.put("missing", "a.css", "text/css", &one, "body{}", 1, limits));

    const asset = (try repo.get(testing.allocator, "acme", "app.css", true)).?;
    defer asset.deinit(testing.allocator);
    try testing.expectEqualStrings("1234567890", asset.body);
    try testing.expectEqualStrings("text/css", asset.content_type);
    try testing.expectEqualStrings(&ten, &asset.sha256);
    const head = (try repo.get(testing.allocator, "acme", "app.css", false)).?;
    defer head.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), head.body.len);
    try testing.expectEqualStrings(&ten, &head.sha256);
    try testing.expect(try repo.get(testing.allocator, "acme", "nope.css", true) == null);

    const infos = try repo.list(testing.allocator, "acme");
    defer freeInfos(testing.allocator, infos);
    try testing.expectEqual(@as(usize, 2), infos.len);
    try testing.expectEqualStrings("app.css", infos[0].path);
    try testing.expectEqual(@as(i64, 10), infos[0].size);
    try testing.expectEqual(@as(i64, 60), infos[0].updated_at_ms);
    try testing.expectEqualStrings("empty.js", infos[1].path);

    try testing.expect(try repo.delete("acme", "app.css"));
    try testing.expect(!try repo.delete("acme", "app.css"));
    const theirs = (try repo.get(testing.allocator, "other", "app.css", true)).?;
    defer theirs.deinit(testing.allocator);
    try testing.expectEqualStrings("body{}", theirs.body);
}
