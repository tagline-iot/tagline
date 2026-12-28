//! Function registry in the control database (ADR-0006): content-addressed
//! bundles, immutable versions, and the active-version pointer.

const std = @import("std");

const db_mod = @import("../../../lib/db.zig");
const Db = db_mod.Db;
const versioned = @import("../versioned.zig");

pub const Versions = versioned.Versioned(.{ .current = "functions", .pointer = "active_version", .versions = "function_versions", .number = "version", .document = "manifest" });

pub const max_bundle_bytes = 1024 * 1024;

pub const Deployed = struct {
    version: i64,
    /// Lowercase hex SHA-256 of the source.
    sha256: [64]u8,
};

/// One function version. All slices are owned.
pub const Version = struct {
    tenant_id: []u8,
    name: []u8,
    version: i64,
    sha256: []u8,
    manifest: []u8,
    /// Empty unless loaded with the source.
    source: []u8,

    pub fn deinit(self: *Version, allocator: std.mem.Allocator) void {
        allocator.free(self.tenant_id);
        allocator.free(self.name);
        allocator.free(self.sha256);
        allocator.free(self.manifest);
        allocator.free(self.source);
    }
};

pub fn freeVersions(allocator: std.mem.Allocator, versions: []Version) void {
    for (versions) |*version| version.deinit(allocator);
    allocator.free(versions);
}

pub const Repository = struct {
    db: *Db,

    pub fn init(db: *Db) Repository {
        return .{ .db = db };
    }

    /// Store the bundle (once per distinct source), record the next version
    /// with its manifest, and make it active, atomically.
    pub fn deploy(self: Repository, tenant_id: []const u8, name: []const u8, manifest_json: []const u8, source: []const u8, now_ms: i64) !Deployed {
        if (tenant_id.len == 0 or name.len == 0) return error.InvalidFunction;
        if (source.len > max_bundle_bytes) return error.BundleTooLarge;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(source, &digest, .{});
        const sha256 = std.fmt.bytesToHex(digest, .lower);

        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        const tx = transaction.db();
        {
            const stmt = try tx.prepare("INSERT OR IGNORE INTO function_bundles(sha256, size, source, created_at_ms) VALUES(?, ?, ?, ?);");
            defer stmt.deinit();
            try stmt.bindText(1, &sha256);
            try stmt.bindInt64(2, @as(i64, @intCast(source.len)));
            try stmt.bindBlob(3, source);
            try stmt.bindInt64(4, now_ms);
            try stmt.expectDone();
        }
        const version = blk: {
            const stmt = try tx.prepare("SELECT COALESCE(MAX(version), 0) + 1 FROM function_versions WHERE tenant_id = ? AND name = ?;");
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, name);
            try stmt.expectRow();
            break :blk stmt.readInt64(0);
        };
        {
            const stmt = try tx.prepare("INSERT INTO function_versions(tenant_id, name, version, bundle_sha256, manifest, created_at_ms) VALUES(?, ?, ?, ?, ?, ?);");
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, name);
            try stmt.bindInt64(3, version);
            try stmt.bindText(4, &sha256);
            try stmt.bindText(5, manifest_json);
            try stmt.bindInt64(6, now_ms);
            try stmt.expectDone();
        }
        {
            const stmt = try tx.prepare(
                "INSERT INTO functions(tenant_id, name, active_version, updated_at_ms) VALUES(?, ?, ?, ?) " ++
                    "ON CONFLICT(tenant_id, name) DO UPDATE SET active_version = excluded.active_version, updated_at_ms = excluded.updated_at_ms;",
            );
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, name);
            try stmt.bindInt64(3, version);
            try stmt.bindInt64(4, now_ms);
            try stmt.expectDone();
        }
        try transaction.commit();
        return .{ .version = version, .sha256 = sha256 };
    }

    /// Make a stored version current. Returns false when the function does
    /// not exist.
    pub fn activate(self: Repository, tenant_id: []const u8, name: []const u8, version: i64, now_ms: i64) !bool {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("UPDATE functions SET active_version = ?3, updated_at_ms = ?4 WHERE tenant_id = ?1 AND name = ?2;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, name);
        try stmt.bindInt64(3, version);
        try stmt.bindInt64(4, now_ms);
        try stmt.expectDone();
        return self.db.changes() > 0;
    }

    /// Remove a function, its versions, and the bundles no other version
    /// uses. Returns false when it does not exist.
    pub fn delete(self: Repository, tenant_id: []const u8, name: []const u8) !bool {
        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        const tx = transaction.db();
        const existed = blk: {
            const stmt = try tx.prepare("DELETE FROM functions WHERE tenant_id = ? AND name = ?;");
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, name);
            try stmt.expectDone();
            break :blk tx.changes() > 0;
        };
        {
            const stmt = try tx.prepare("DELETE FROM function_versions WHERE tenant_id = ? AND name = ?;");
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, name);
            try stmt.expectDone();
        }
        try tx.exec("DELETE FROM function_bundles WHERE sha256 NOT IN (SELECT bundle_sha256 FROM function_versions);");
        try transaction.commit();
        return existed;
    }

    pub fn activeVersion(self: Repository, tenant_id: []const u8, name: []const u8) !?i64 {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("SELECT active_version FROM functions WHERE tenant_id = ? AND name = ?;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, name);
        if (stmt.step() != .row) return null;
        return stmt.readInt64(0);
    }

    /// The active version with its source.
    pub fn loadActive(self: Repository, allocator: std.mem.Allocator, tenant_id: []const u8, name: []const u8) !?Version {
        return self.loadWhere(allocator, tenant_id, name, null);
    }

    /// A specific version with its source.
    pub fn loadVersion(self: Repository, allocator: std.mem.Allocator, tenant_id: []const u8, name: []const u8, version: i64) !?Version {
        return self.loadWhere(allocator, tenant_id, name, version);
    }

    fn loadWhere(self: Repository, allocator: std.mem.Allocator, tenant_id: []const u8, name: []const u8, version: ?i64) !?Version {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare(
            "SELECT v.tenant_id, v.name, v.version, v.bundle_sha256, v.manifest, b.source FROM function_versions v " ++
                "JOIN function_bundles b ON b.sha256 = v.bundle_sha256 " ++
                "WHERE v.tenant_id = ?1 AND v.name = ?2 AND v.version = COALESCE(?3, (SELECT active_version FROM functions f WHERE f.tenant_id = ?1 AND f.name = ?2));",
        );
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, name);
        try stmt.bindOptionalInt64(3, version);
        if (stmt.step() != .row) return null;
        return try readVersion(allocator, stmt, true);
    }

    /// Active versions (without source) of every function, or of one
    /// tenant's functions, ordered by tenant and name.
    pub fn listActive(self: Repository, allocator: std.mem.Allocator, tenant_id: ?[]const u8) ![]Version {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare(
            "SELECT v.tenant_id, v.name, v.version, v.bundle_sha256, v.manifest FROM functions f " ++
                "JOIN function_versions v ON v.tenant_id = f.tenant_id AND v.name = f.name AND v.version = f.active_version " ++
                "WHERE ?1 IS NULL OR f.tenant_id = ?1 ORDER BY f.tenant_id, f.name;",
        );
        defer stmt.deinit();
        try stmt.bindOptionalText(1, tenant_id);
        var versions: std.ArrayList(Version) = .empty;
        errdefer {
            for (versions.items) |*version| version.deinit(allocator);
            versions.deinit(allocator);
        }
        while (stmt.step() == .row) {
            var version = try readVersion(allocator, stmt, false);
            errdefer version.deinit(allocator);
            try versions.append(allocator, version);
        }
        return versions.toOwnedSlice(allocator);
    }
};

fn readVersion(allocator: std.mem.Allocator, stmt: db_mod.Statement, with_source: bool) !Version {
    const tenant_id = try allocator.dupe(u8, stmt.readText(0) orelse return error.InvalidFunction);
    errdefer allocator.free(tenant_id);
    const name = try allocator.dupe(u8, stmt.readText(1) orelse return error.InvalidFunction);
    errdefer allocator.free(name);
    const sha256 = try allocator.dupe(u8, stmt.readText(3) orelse return error.InvalidFunction);
    errdefer allocator.free(sha256);
    const manifest = try allocator.dupe(u8, stmt.readText(4) orelse return error.InvalidFunction);
    errdefer allocator.free(manifest);
    const source = if (with_source) try allocator.dupe(u8, stmt.readBlob(5) orelse "") else try allocator.alloc(u8, 0);
    return .{ .tenant_id = tenant_id, .name = name, .version = stmt.readInt64(2), .sha256 = sha256, .manifest = manifest, .source = source };
}

const testing = std.testing;

fn openTestDb(tmp: *std.testing.TmpDir) !*Db {
    const dbstore = @import("../../../lib/db/dbstore.zig");
    const migrations = @import("../../migrations.zig");
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const path = try std.fs.path.join(testing.allocator, &.{ directory, "control.db" });
    defer testing.allocator.free(path);
    const db = try dbstore.create(testing.allocator, path);
    errdefer db.destroy();
    try db.exec("PRAGMA foreign_keys = ON;");
    try migrations.run(db);
    try db.exec("INSERT INTO tenants VALUES('acme', 'Acme', 'acme.db', 'active', 1, 0, 0);");
    return db;
}

test "deploy versions functions, shares bundles, and moves the active pointer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db = try openTestDb(&tmp);
    defer db.destroy();
    const repo = Repository.init(db);

    const first = try repo.deploy("acme", "hello", "{\"v\":1}", "export const handler = () => 1;", 10);
    const second = try repo.deploy("acme", "hello", "{\"v\":2}", "export const handler = () => 2;", 20);
    const third = try repo.deploy("acme", "other", "{}", "export const handler = () => 1;", 30);
    try testing.expectEqual(@as(i64, 1), first.version);
    try testing.expectEqual(@as(i64, 2), second.version);
    try testing.expectEqual(@as(i64, 1), third.version);
    try testing.expectEqualSlices(u8, &first.sha256, &third.sha256);
    try testing.expectEqual(@as(?i64, 2), try repo.activeVersion("acme", "hello"));
    try testing.expectEqual(@as(?i64, null), try repo.activeVersion("acme", "missing"));

    var active = (try repo.loadActive(testing.allocator, "acme", "hello")).?;
    defer active.deinit(testing.allocator);
    try testing.expectEqualStrings("export const handler = () => 2;", active.source);
    try testing.expectEqualStrings("{\"v\":2}", active.manifest);
    var pinned = (try repo.loadVersion(testing.allocator, "acme", "hello", 1)).?;
    defer pinned.deinit(testing.allocator);
    try testing.expectEqualStrings("export const handler = () => 1;", pinned.source);

    const listed = try repo.listActive(testing.allocator, "acme");
    defer freeVersions(testing.allocator, listed);
    try testing.expectEqual(@as(usize, 2), listed.len);
    try testing.expectEqualStrings("hello", listed[0].name);
    try testing.expectEqual(@as(i64, 2), listed[0].version);

    const bundles = try db.prepare("SELECT COUNT(*) FROM function_bundles;");
    defer bundles.deinit();
    try bundles.expectRow();
    try testing.expectEqual(@as(i64, 2), bundles.readInt64(0));
}

test "rollback moves the active pointer; delete keeps bundles that others use" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db = try openTestDb(&tmp);
    defer db.destroy();
    const repo = Repository.init(db);
    _ = try repo.deploy("acme", "hello", "{\"v\":1}", "one", 10);
    try testing.expectError(error.NoPreviousVersion, Versions.target(db, "acme", "hello", null));
    _ = try repo.deploy("acme", "hello", "{\"v\":2}", "two", 20);
    _ = try repo.deploy("acme", "hello", "{\"v\":3}", "three", 30);
    _ = try repo.deploy("acme", "other", "{}", "one", 40);

    try testing.expectEqual(2, try Versions.target(db, "acme", "hello", null));
    try testing.expectEqual(1, try Versions.target(db, "acme", "hello", 1));
    try testing.expectError(error.VersionNotFound, Versions.target(db, "acme", "hello", 9));
    try testing.expectError(error.NotDeployed, Versions.target(db, "acme", "missing", null));
    try testing.expect(try repo.activate("acme", "hello", 2, 50));
    try testing.expectEqual(@as(?i64, 2), try repo.activeVersion("acme", "hello"));

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const all = try Versions.deployed(db, arena.allocator());
    try testing.expectEqual(2, all.len);
    try testing.expectEqualDeep(versioned.Deployed{ .tenant_id = "acme", .name = "hello", .version = 2, .previous = 1, .latest = 3, .created_at_ms = 20, .document = "{\"v\":2}" }, all[0]);
    try testing.expectEqual(@as(?i64, null), all[1].previous);

    // The next deploy does not reuse a version number.
    try testing.expectEqual(4, (try repo.deploy("acme", "hello", "{}", "four", 60)).version);

    try testing.expect(try repo.delete("acme", "hello"));
    try testing.expect(!try repo.delete("acme", "hello"));
    try testing.expectEqual(@as(?i64, null), try repo.activeVersion("acme", "hello"));
    var kept = (try repo.loadActive(testing.allocator, "acme", "other")).?;
    defer kept.deinit(testing.allocator);
    try testing.expectEqualStrings("one", kept.source);
    const bundles = try db.prepare("SELECT COUNT(*) FROM function_bundles;");
    defer bundles.deinit();
    try bundles.expectRow();
    try testing.expectEqual(1, bundles.readInt64(0));
}

test "deploy requires an existing tenant" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db = try openTestDb(&tmp);
    defer db.destroy();
    try testing.expectError(error.SqliteStepFailed, Repository.init(db).deploy("nobody", "hello", "{}", "x", 0));
    try testing.expectEqual(@as(?i64, null), try Repository.init(db).activeVersion("nobody", "hello"));
}
