//! Worker registry in the control database (ADR-0008).

const std = @import("std");

const db_mod = @import("../../../lib/db.zig");
const Db = db_mod.Db;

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

    /// Create the worker, or replace its spec. A changed spec increases the
    /// revision; the same spec keeps it, so a running worker is not
    /// restarted. `paused` is kept for an existing worker. Returns the
    /// revision.
    pub fn put(self: Repository, tenant_id: []const u8, name: []const u8, spec_json: []const u8, now_ms: i64) !i64 {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare(
            "INSERT INTO workers(tenant_id, name, spec, paused, revision, created_at_ms, updated_at_ms) VALUES(?1, ?2, ?3, 0, 1, ?4, ?4) " ++
                "ON CONFLICT(tenant_id, name) DO UPDATE SET spec = excluded.spec, revision = workers.revision + 1, updated_at_ms = excluded.updated_at_ms " ++
                "WHERE workers.spec IS NOT excluded.spec RETURNING revision;",
        );
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, name);
        try stmt.bindText(3, spec_json);
        try stmt.bindInt64(4, now_ms);
        if (stmt.step() == .row) return stmt.readInt64(0);
        // Unchanged: the update was skipped, or the insert failed.
        const current = try self.db.prepare("SELECT revision FROM workers WHERE tenant_id = ? AND name = ?;");
        defer current.deinit();
        try current.bindText(1, tenant_id);
        try current.bindText(2, name);
        if (current.step() != .row) return error.SqliteStepFailed;
        return current.readInt64(0);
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

    /// Returns false when the worker does not exist.
    pub fn delete(self: Repository, tenant_id: []const u8, name: []const u8) !bool {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("DELETE FROM workers WHERE tenant_id = ? AND name = ?;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, name);
        try stmt.expectDone();
        return self.db.changes() > 0;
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
    const sqlite = @import("../../../lib/db/sqlite.zig");
    const migrations = @import("../../migrations.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const path = try std.fs.path.join(testing.allocator, &.{ directory, "control.db" });
    defer testing.allocator.free(path);
    const db = try sqlite.create(testing.allocator, path);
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

    try testing.expect(try repo.delete("acme", "other"));
    try testing.expect(!try repo.delete("acme", "other"));
    try testing.expect(!try repo.setPaused("acme", "missing", false, 0));
    try testing.expectEqual(@as(?Worker, null), try repo.get(testing.allocator, "acme", "other"));
}
