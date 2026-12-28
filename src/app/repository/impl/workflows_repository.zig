//! Workflow definitions in the control database (ADR-0016 Definitions):
//! immutable versions and the current-version pointer.

const std = @import("std");

const db_mod = @import("../../../lib/db.zig");
const Db = db_mod.Db;
const versioned = @import("../versioned.zig");

pub const Versions = versioned.Versioned(.{ .current = "workflows", .pointer = "current_version", .versions = "workflow_versions", .number = "version", .document = "definition" });

pub const Saved = struct {
    version: i64,
    /// False when the definition equals the current version's, which is
    /// kept.
    created: bool,
};

/// A workflow and its current version.
pub const Workflow = struct {
    name: []u8,
    current_version: i64,
    created_at_ms: i64,
    updated_at_ms: i64,

    pub fn deinit(self: *Workflow, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
    }
};

pub fn freeTenants(allocator: std.mem.Allocator, tenants: [][]u8) void {
    for (tenants) |tenant| allocator.free(tenant);
    allocator.free(tenants);
}

pub fn freeWorkflows(allocator: std.mem.Allocator, workflows: []Workflow) void {
    for (workflows) |*workflow| workflow.deinit(allocator);
    allocator.free(workflows);
}

/// One version. `definition` is owned.
pub const Version = struct {
    version: i64,
    definition: []u8,
    created_at_ms: i64,

    pub fn deinit(self: *Version, allocator: std.mem.Allocator) void {
        allocator.free(self.definition);
    }
};

pub const VersionInfo = struct {
    version: i64,
    created_at_ms: i64,
};

pub const Repository = struct {
    db: *Db,

    pub fn init(db: *Db) Repository {
        return .{ .db = db };
    }

    /// Record the definition as the next version and make it current,
    /// unless it equals the current version.
    pub fn put(self: Repository, tenant_id: []const u8, name: []const u8, definition: []const u8, now_ms: i64) !Saved {
        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        const tx = transaction.db();
        const unchanged: ?i64 = blk: {
            const stmt = try tx.prepare(
                "SELECT w.current_version FROM workflows w JOIN workflow_versions v " ++
                    "ON v.tenant_id = w.tenant_id AND v.name = w.name AND v.version = w.current_version " ++
                    "WHERE w.tenant_id = ? AND w.name = ? AND v.definition = ?;",
            );
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, name);
            try stmt.bindText(3, definition);
            break :blk if (stmt.step() == .row) stmt.readInt64(0) else null;
        };
        if (unchanged) |version| {
            transaction.rollback();
            return .{ .version = version, .created = false };
        }
        const version = blk: {
            const stmt = try tx.prepare("SELECT COALESCE(MAX(version), 0) + 1 FROM workflow_versions WHERE tenant_id = ? AND name = ?;");
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, name);
            try stmt.expectRow();
            break :blk stmt.readInt64(0);
        };
        {
            const stmt = try tx.prepare("INSERT INTO workflow_versions(tenant_id, name, version, definition, created_at_ms) VALUES(?, ?, ?, ?, ?);");
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, name);
            try stmt.bindInt64(3, version);
            try stmt.bindText(4, definition);
            try stmt.bindInt64(5, now_ms);
            try stmt.expectDone();
        }
        {
            const stmt = try tx.prepare(
                "INSERT INTO workflows(tenant_id, name, current_version, created_at_ms, updated_at_ms) VALUES(?1, ?2, ?3, ?4, ?4) " ++
                    "ON CONFLICT(tenant_id, name) DO UPDATE SET current_version = excluded.current_version, updated_at_ms = excluded.updated_at_ms;",
            );
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, name);
            try stmt.bindInt64(3, version);
            try stmt.bindInt64(4, now_ms);
            try stmt.expectDone();
        }
        try transaction.commit();
        return .{ .version = version, .created = true };
    }

    /// Make a stored version current. Returns false when the workflow does
    /// not exist.
    pub fn activate(self: Repository, tenant_id: []const u8, name: []const u8, version: i64, now_ms: i64) !bool {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("UPDATE workflows SET current_version = ?3, updated_at_ms = ?4 WHERE tenant_id = ?1 AND name = ?2;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, name);
        try stmt.bindInt64(3, version);
        try stmt.bindInt64(4, now_ms);
        try stmt.expectDone();
        return self.db.changes() > 0;
    }

    pub fn get(self: Repository, allocator: std.mem.Allocator, tenant_id: []const u8, name: []const u8) !?Workflow {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("SELECT name, current_version, created_at_ms, updated_at_ms FROM workflows WHERE tenant_id = ? AND name = ?;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, name);
        if (stmt.step() != .row) return null;
        return try readWorkflow(allocator, stmt);
    }

    /// One tenant's workflows, by name.
    pub fn list(self: Repository, allocator: std.mem.Allocator, tenant_id: []const u8) ![]Workflow {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("SELECT name, current_version, created_at_ms, updated_at_ms FROM workflows WHERE tenant_id = ? ORDER BY name;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        var workflows: std.ArrayList(Workflow) = .empty;
        errdefer {
            for (workflows.items) |*workflow| workflow.deinit(allocator);
            workflows.deinit(allocator);
        }
        while (stmt.step() == .row) {
            var workflow = try readWorkflow(allocator, stmt);
            errdefer workflow.deinit(allocator);
            try workflows.append(allocator, workflow);
        }
        return workflows.toOwnedSlice(allocator);
    }

    /// The tenants that have workflows.
    pub fn tenants(self: Repository, allocator: std.mem.Allocator) ![][]u8 {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("SELECT DISTINCT tenant_id FROM workflows ORDER BY tenant_id;");
        defer stmt.deinit();
        var out: std.ArrayList([]u8) = .empty;
        errdefer {
            for (out.items) |tenant| allocator.free(tenant);
            out.deinit(allocator);
        }
        while (stmt.step() == .row) {
            const id = try allocator.dupe(u8, stmt.readText(0) orelse return error.InvalidWorkflow);
            out.append(allocator, id) catch |err| {
                allocator.free(id);
                return err;
            };
        }
        return out.toOwnedSlice(allocator);
    }

    /// A version's definition; null `version` means the current one.
    pub fn loadVersion(self: Repository, allocator: std.mem.Allocator, tenant_id: []const u8, name: []const u8, version: ?i64) !?Version {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare(
            "SELECT version, definition, created_at_ms FROM workflow_versions " ++
                "WHERE tenant_id = ?1 AND name = ?2 AND version = COALESCE(?3, (SELECT current_version FROM workflows w WHERE w.tenant_id = ?1 AND w.name = ?2));",
        );
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, name);
        try stmt.bindOptionalInt64(3, version);
        if (stmt.step() != .row) return null;
        return .{
            .version = stmt.readInt64(0),
            .definition = try allocator.dupe(u8, stmt.readText(1) orelse return error.InvalidWorkflow),
            .created_at_ms = stmt.readInt64(2),
        };
    }

    /// Every version of a workflow, newest first.
    pub fn versions(self: Repository, allocator: std.mem.Allocator, tenant_id: []const u8, name: []const u8) ![]VersionInfo {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("SELECT version, created_at_ms FROM workflow_versions WHERE tenant_id = ? AND name = ? ORDER BY version DESC;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, name);
        var out: std.ArrayList(VersionInfo) = .empty;
        errdefer out.deinit(allocator);
        while (stmt.step() == .row) try out.append(allocator, .{ .version = stmt.readInt64(0), .created_at_ms = stmt.readInt64(1) });
        return out.toOwnedSlice(allocator);
    }

    /// Remove a workflow and all its versions. Returns false when it does
    /// not exist.
    pub fn delete(self: Repository, tenant_id: []const u8, name: []const u8) !bool {
        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        const tx = transaction.db();
        const existed = blk: {
            const stmt = try tx.prepare("DELETE FROM workflows WHERE tenant_id = ? AND name = ?;");
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, name);
            try stmt.expectDone();
            break :blk tx.changes() > 0;
        };
        {
            const stmt = try tx.prepare("DELETE FROM workflow_versions WHERE tenant_id = ? AND name = ?;");
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, name);
            try stmt.expectDone();
        }
        try transaction.commit();
        return existed;
    }
};

fn readWorkflow(allocator: std.mem.Allocator, stmt: db_mod.Statement) !Workflow {
    return .{
        .name = try allocator.dupe(u8, stmt.readText(0) orelse return error.InvalidWorkflow),
        .current_version = stmt.readInt64(1),
        .created_at_ms = stmt.readInt64(2),
        .updated_at_ms = stmt.readInt64(3),
    };
}

const testing = std.testing;

fn openControl(tmp: *std.testing.TmpDir) !*Db {
    const dbstore = @import("../../../lib/db/dbstore.zig");
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const path = try std.fs.path.join(testing.allocator, &.{ directory, "control.db" });
    defer testing.allocator.free(path);
    const db = try dbstore.create(testing.allocator, path);
    errdefer db.destroy();
    try db.exec("PRAGMA foreign_keys = ON;");
    return db;
}

test "versions are kept, the newest current; an unchanged definition keeps its version" {
    const migrations = @import("../../migrations.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db = try openControl(&tmp);
    defer db.destroy();
    try migrations.run(db);
    try db.exec("INSERT INTO tenants VALUES('acme', 'Acme', 'acme.db', 'active', 1, 0, 0);");
    const repo = Repository.init(db);

    try testing.expectEqual(Saved{ .version = 1, .created = true }, try repo.put("acme", "orders", "{\"v\":1}", 10));
    try testing.expectEqual(Saved{ .version = 2, .created = true }, try repo.put("acme", "orders", "{\"v\":2}", 20));
    try testing.expectEqual(Saved{ .version = 2, .created = false }, try repo.put("acme", "orders", "{\"v\":2}", 25));
    // Going back to an older definition makes a new version.
    try testing.expectEqual(Saved{ .version = 3, .created = true }, try repo.put("acme", "orders", "{\"v\":1}", 30));
    try testing.expectEqual(Saved{ .version = 1, .created = true }, try repo.put("acme", "billing", "{}", 40));
    try testing.expectError(error.SqliteStepFailed, repo.put("nobody", "x", "{}", 0));

    var workflow = (try repo.get(testing.allocator, "acme", "orders")).?;
    defer workflow.deinit(testing.allocator);
    try testing.expectEqual(@as(i64, 3), workflow.current_version);
    try testing.expectEqual(@as(i64, 10), workflow.created_at_ms);
    try testing.expectEqual(@as(i64, 30), workflow.updated_at_ms);

    var current = (try repo.loadVersion(testing.allocator, "acme", "orders", null)).?;
    defer current.deinit(testing.allocator);
    try testing.expectEqual(@as(i64, 3), current.version);
    try testing.expectEqualStrings("{\"v\":1}", current.definition);
    var second = (try repo.loadVersion(testing.allocator, "acme", "orders", 2)).?;
    defer second.deinit(testing.allocator);
    try testing.expectEqualStrings("{\"v\":2}", second.definition);
    try testing.expect(try repo.loadVersion(testing.allocator, "acme", "orders", 9) == null);

    const all_versions = try repo.versions(testing.allocator, "acme", "orders");
    defer testing.allocator.free(all_versions);
    try testing.expectEqual(@as(usize, 3), all_versions.len);
    try testing.expectEqual(VersionInfo{ .version = 3, .created_at_ms = 30 }, all_versions[0]);

    try testing.expectEqual(2, try Versions.target(db, "acme", "orders", null));
    try testing.expect(try repo.activate("acme", "orders", 2, 45));
    var rolled_back = (try repo.loadVersion(testing.allocator, "acme", "orders", null)).?;
    defer rolled_back.deinit(testing.allocator);
    try testing.expectEqualStrings("{\"v\":2}", rolled_back.definition);

    const all = try repo.list(testing.allocator, "acme");
    defer freeWorkflows(testing.allocator, all);
    try testing.expectEqual(@as(usize, 2), all.len);
    try testing.expectEqualStrings("billing", all[0].name);

    try testing.expect(try repo.delete("acme", "orders"));
    try testing.expect(!try repo.delete("acme", "orders"));
    try testing.expect(try repo.get(testing.allocator, "acme", "orders") == null);
    try testing.expect(try repo.loadVersion(testing.allocator, "acme", "orders", 1) == null);
    // A new workflow by the same name starts again at version 1.
    try testing.expectEqual(Saved{ .version = 1, .created = true }, try repo.put("acme", "orders", "{\"v\":4}", 50));
}

test "the workflows migration upgrades an existing control database" {
    const migrations = @import("../../migrations.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db = try openControl(&tmp);
    defer db.destroy();
    // A control database at version 8, with a tenant and a function.
    try migrations.run(db);
    try db.exec(
        "DROP TABLE worker_versions; DROP TABLE workflows; DROP TABLE workflow_versions; DELETE FROM schema_migrations WHERE version >= 9;" ++
            "INSERT INTO tenants VALUES('acme', 'Acme', 'acme.db', 'active', 1, 0, 0);" ++
            "INSERT INTO function_bundles VALUES('aa', 1, X'00', 0);" ++
            "INSERT INTO function_versions VALUES('acme', 'f', 1, 'aa', '{}', 0);" ++
            "INSERT INTO functions VALUES('acme', 'f', 1, 0);",
    );
    try migrations.run(db);
    try migrations.run(db);
    const version = try db.prepare("SELECT name FROM schema_migrations WHERE version = 9;");
    defer version.deinit();
    try version.expectRow();
    try testing.expectEqualStrings("workflows", version.readText(0).?);
    const kept = try db.prepare("SELECT COUNT(*) FROM functions;");
    defer kept.deinit();
    try kept.expectRow();
    try testing.expectEqual(@as(i64, 1), kept.readInt64(0));
    try testing.expectEqual(Saved{ .version = 1, .created = true }, try Repository.init(db).put("acme", "orders", "{}", 1));
}
