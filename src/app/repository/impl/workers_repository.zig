//! Worker registry in the control database (ADR-0008).

const std = @import("std");

const db_mod = @import("../../../lib/db.zig");
const Db = db_mod.Db;
const versioned = @import("../versioned.zig");

pub const Versions = versioned.Versioned(.{ .current = "workers", .pointer = "revision", .versions = "worker_versions", .number = "revision", .document = "spec" });

/// One worker row. All slices are owned.
pub const Worker = struct {
    tenant_id: []u8,
    name: []u8,
    /// Canonical spec JSON.
    spec: []u8,
    paused: bool,
    revision: i64,
    created_at_ms: i64,
    updated_at_ms: i64,

    pub fn deinit(self: *Worker, allocator: std.mem.Allocator) void {
        allocator.free(self.tenant_id);
        allocator.free(self.name);
        allocator.free(self.spec);
    }
};

pub fn freeWorkers(allocator: std.mem.Allocator, workers: []Worker) void {
    for (workers) |*worker| worker.deinit(allocator);
    allocator.free(workers);
}

pub const Repository = struct {
    db: *Db,

    pub fn init(db: *Db) Repository {
        return .{ .db = db };
    }

    /// Create the worker, or replace its spec. A changed spec is stored as
    /// the next revision; the same spec keeps the revision, so a running
    /// worker is not restarted. `paused` is kept for an existing worker.
    /// Returns the revision.
    pub fn put(self: Repository, tenant_id: []const u8, name: []const u8, spec_json: []const u8, now_ms: i64) !i64 {
        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        const tx = transaction.db();
        const unchanged: ?i64 = blk: {
            const stmt = try tx.prepare("SELECT revision FROM workers WHERE tenant_id = ? AND name = ? AND spec = ?;");
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, name);
            try stmt.bindText(3, spec_json);
            break :blk if (stmt.step() == .row) stmt.readInt64(0) else null;
        };
        if (unchanged) |revision| {
            transaction.rollback();
            return revision;
        }
        const revision = blk: {
            const stmt = try tx.prepare("SELECT COALESCE(MAX(revision), 0) + 1 FROM worker_versions WHERE tenant_id = ? AND name = ?;");
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, name);
            try stmt.expectRow();
            break :blk stmt.readInt64(0);
        };
        inline for (.{
            "INSERT INTO worker_versions(tenant_id, name, revision, spec, created_at_ms) VALUES(?1, ?2, ?3, ?4, ?5);",
            "INSERT INTO workers(tenant_id, name, spec, paused, revision, created_at_ms, updated_at_ms) VALUES(?1, ?2, ?4, 0, ?3, ?5, ?5) " ++
                "ON CONFLICT(tenant_id, name) DO UPDATE SET spec = excluded.spec, revision = excluded.revision, updated_at_ms = excluded.updated_at_ms;",
        }) |sql| {
            const stmt = try tx.prepare(sql);
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, name);
            try stmt.bindInt64(3, revision);
            try stmt.bindText(4, spec_json);
            try stmt.bindInt64(5, now_ms);
            try stmt.expectDone();
        }
        try transaction.commit();
        return revision;
    }

    /// The spec of a stored revision, or null.
    pub fn loadSpec(self: Repository, allocator: std.mem.Allocator, tenant_id: []const u8, name: []const u8, revision: i64) !?[]u8 {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("SELECT spec FROM worker_versions WHERE tenant_id = ? AND name = ? AND revision = ?;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, name);
        try stmt.bindInt64(3, revision);
        if (stmt.step() != .row) return null;
        return try allocator.dupe(u8, stmt.readText(0) orelse return error.InvalidWorker);
    }

    /// Make a stored version current. Returns false when the worker does
    /// not exist.
    pub fn activate(self: Repository, tenant_id: []const u8, name: []const u8, version: i64, now_ms: i64) !bool {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("UPDATE workers SET revision = ?3, updated_at_ms = ?4, spec = (SELECT v.spec FROM worker_versions v WHERE v.tenant_id = ?1 AND v.name = ?2 AND v.revision = ?3) WHERE tenant_id = ?1 AND name = ?2;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, name);
        try stmt.bindInt64(3, version);
        try stmt.bindInt64(4, now_ms);
        try stmt.expectDone();
        return self.db.changes() > 0;
    }

    /// Pause or resume. Returns false when the worker does not exist.
    pub fn setPaused(self: Repository, tenant_id: []const u8, name: []const u8, paused: bool, now_ms: i64) !bool {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("UPDATE workers SET paused = ?, updated_at_ms = ? WHERE tenant_id = ? AND name = ?;");
        defer stmt.deinit();
        try stmt.bindInt64(1, @as(i64, @intFromBool(paused)));
        try stmt.bindInt64(2, now_ms);
        try stmt.bindText(3, tenant_id);
        try stmt.bindText(4, name);
        try stmt.expectDone();
        return self.db.changes() > 0;
    }

    /// Remove a worker and its revisions. Returns false when it does not
    /// exist.
    pub fn delete(self: Repository, tenant_id: []const u8, name: []const u8) !bool {
        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        const tx = transaction.db();
        var existed = false;
        inline for (.{ "worker_versions", "workers" }) |table| {
            const stmt = try tx.prepare("DELETE FROM " ++ table ++ " WHERE tenant_id = ? AND name = ?;");
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, name);
            try stmt.expectDone();
            existed = tx.changes() > 0;
        }
        try transaction.commit();
        return existed;
    }

    pub fn get(self: Repository, allocator: std.mem.Allocator, tenant_id: []const u8, name: []const u8) !?Worker {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("SELECT tenant_id, name, spec, paused, revision, created_at_ms, updated_at_ms FROM workers WHERE tenant_id = ? AND name = ?;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, name);
        if (stmt.step() != .row) return null;
        return try readWorker(allocator, stmt);
    }

    /// Every worker, or one tenant's, ordered by tenant and name.
    pub fn list(self: Repository, allocator: std.mem.Allocator, tenant_id: ?[]const u8) ![]Worker {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare(
            "SELECT tenant_id, name, spec, paused, revision, created_at_ms, updated_at_ms FROM workers " ++
                "WHERE ?1 IS NULL OR tenant_id = ?1 ORDER BY tenant_id, name;",
        );
        defer stmt.deinit();
        try stmt.bindOptionalText(1, tenant_id);
        var workers: std.ArrayList(Worker) = .empty;
        errdefer {
            for (workers.items) |*worker| worker.deinit(allocator);
            workers.deinit(allocator);
        }
        while (stmt.step() == .row) {
            var worker = try readWorker(allocator, stmt);
            errdefer worker.deinit(allocator);
            try workers.append(allocator, worker);
        }
        return workers.toOwnedSlice(allocator);
    }
};

fn readWorker(allocator: std.mem.Allocator, stmt: db_mod.Statement) !Worker {
    const tenant_id = try allocator.dupe(u8, stmt.readText(0) orelse return error.InvalidWorker);
    errdefer allocator.free(tenant_id);
    const name = try allocator.dupe(u8, stmt.readText(1) orelse return error.InvalidWorker);
    errdefer allocator.free(name);
    const spec = try allocator.dupe(u8, stmt.readText(2) orelse return error.InvalidWorker);
    return .{
        .tenant_id = tenant_id,
        .name = name,
        .spec = spec,
        .paused = stmt.readInt64(3) != 0,
        .revision = stmt.readInt64(4),
        .created_at_ms = stmt.readInt64(5),
        .updated_at_ms = stmt.readInt64(6),
    };
}

const testing = std.testing;

test "put creates and revises workers; pause and delete report missing rows" {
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
    try db.exec("INSERT INTO tenants VALUES('acme', 'Acme', 'acme.db', 'active', 1, 0, 0);");
    const repo = Repository.init(db);

    try testing.expectEqual(@as(i64, 1), try repo.put("acme", "ingest", "{\"v\":1}", 10));
    try testing.expect(try repo.setPaused("acme", "ingest", true, 15));
    try testing.expectEqual(@as(i64, 2), try repo.put("acme", "ingest", "{\"v\":2}", 20));
    try testing.expectEqual(@as(i64, 2), try repo.put("acme", "ingest", "{\"v\":2}", 25));
    try testing.expectEqual(@as(i64, 1), try repo.put("acme", "other", "{}", 30));
    try testing.expectError(error.SqliteStepFailed, repo.put("nobody", "x", "{}", 0));

    var worker = (try repo.get(testing.allocator, "acme", "ingest")).?;
    defer worker.deinit(testing.allocator);
    try testing.expectEqualStrings("{\"v\":2}", worker.spec);
    try testing.expect(worker.paused);
    try testing.expectEqual(@as(i64, 10), worker.created_at_ms);
    try testing.expectEqual(@as(i64, 20), worker.updated_at_ms);

    const all = try repo.list(testing.allocator, "acme");
    defer freeWorkers(testing.allocator, all);
    try testing.expectEqual(@as(usize, 2), all.len);
    try testing.expectEqualStrings("other", all[1].name);

    // A rollback restores the spec; the next change gets a new revision.
    try testing.expectEqual(1, try Versions.target(db, "acme", "ingest", null));
    try testing.expect(try repo.activate("acme", "ingest", 1, 40));
    var rolled_back = (try repo.get(testing.allocator, "acme", "ingest")).?;
    defer rolled_back.deinit(testing.allocator);
    try testing.expectEqualStrings("{\"v\":1}", rolled_back.spec);
    try testing.expectEqual(1, rolled_back.revision);
    try testing.expect(rolled_back.paused);
    try testing.expectEqual(3, try repo.put("acme", "ingest", "{\"v\":3}", 50));

    try testing.expect(try repo.delete("acme", "other"));
    try testing.expect(!try repo.delete("acme", "other"));
    try testing.expect(!try repo.setPaused("acme", "missing", false, 0));
    try testing.expectEqual(@as(?Worker, null), try repo.get(testing.allocator, "acme", "other"));
}

test "the worker_versions migration keeps existing workers and their specs" {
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
    try db.exec(
        "DROP TABLE worker_versions; DELETE FROM schema_migrations WHERE version >= 10;" ++
            "INSERT INTO tenants VALUES('acme', 'Acme', 'acme.db', 'active', 1, 0, 0);" ++
            "INSERT INTO workers VALUES('acme', 'ingest', '{\"v\":7}', 0, 7, 1, 2);",
    );
    try migrations.run(db);
    try migrations.run(db);
    try testing.expectError(error.NoPreviousVersion, Versions.target(db, "acme", "ingest", null));
    const repo = Repository.init(db);
    try testing.expectEqual(7, try repo.put("acme", "ingest", "{\"v\":7}", 3));
    try testing.expectEqual(8, try repo.put("acme", "ingest", "{\"v\":8}", 4));
    try testing.expectEqual(7, try Versions.target(db, "acme", "ingest", null));
}
