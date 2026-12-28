const std = @import("std");

const db_mod = @import("../../../lib/db.zig");
const Db = db_mod.Db;

const create_sql = "INSERT INTO tenants(tenant_id, display_name, database_path, status, schema_version, created_at_ms, updated_at_ms) VALUES(?, ?, ?, ?, ?, ?, ?);";
const select_sql = "SELECT tenant_id, display_name, database_path, status, schema_version, created_at_ms, updated_at_ms FROM tenants WHERE tenant_id = ?;";
const update_status_sql = "UPDATE tenants SET status = ?, updated_at_ms = ? WHERE tenant_id = ?;";

pub const Status = enum { active, disabled, migrating, quarantined };

pub const Entity = struct {
    tenant_id: []u8,
    display_name: []u8,
    database_path: []u8,
    status: Status,
    schema_version: i64,
    created_at_ms: i64,
    updated_at_ms: i64,

    pub fn deinit(self: *Entity, allocator: std.mem.Allocator) void {
        allocator.free(self.tenant_id);
        allocator.free(self.display_name);
        allocator.free(self.database_path);
    }
};

pub const CreateInput = struct {
    tenant_id: []const u8,
    display_name: []const u8,
    database_path: []const u8,
    status: Status = .active,
    schema_version: i64 = 1,
    created_at_ms: i64,
    updated_at_ms: i64,
};

pub const Repository = struct {
    db: *Db,

    pub fn init(db: *Db) Repository {
        return .{ .db = db };
    }

    pub fn create(self: Repository, input: CreateInput) !void {
        try validateCreate(input);
        self.db.lock();
        defer self.db.unlock();

        const stmt = try self.db.prepare(create_sql);
        defer stmt.deinit();
        try stmt.bindText(1, input.tenant_id);
        try stmt.bindText(2, input.display_name);
        try stmt.bindText(3, input.database_path);
        try stmt.bindText(4, @tagName(input.status));
        try stmt.bindInt64(5, input.schema_version);
        try stmt.bindInt64(6, input.created_at_ms);
        try stmt.bindInt64(7, input.updated_at_ms);
        try stmt.expectDone();
    }

    pub fn get(self: Repository, allocator: std.mem.Allocator, tenant_id: []const u8) !?Entity {
        if (tenant_id.len == 0) return error.InvalidTenantId;
        self.db.lock();
        defer self.db.unlock();

        const stmt = try self.db.prepare(select_sql);
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        if (stmt.step() != .row) return null;
        return try readEntity(stmt, allocator);
    }

    pub fn updateStatus(self: Repository, tenant_id: []const u8, status: Status, updated_at_ms: i64) !bool {
        if (tenant_id.len == 0 or updated_at_ms < 0) return error.InvalidTenant;
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare(update_status_sql);
        defer stmt.deinit();
        try stmt.bindText(1, @tagName(status));
        try stmt.bindInt64(2, updated_at_ms);
        try stmt.bindText(3, tenant_id);
        try stmt.expectDone();
        return self.db.changes() != 0;
    }
};

fn validateCreate(input: CreateInput) !void {
    if (input.tenant_id.len == 0 or input.display_name.len == 0 or input.database_path.len == 0) return error.InvalidTenant;
    if (input.schema_version < 1 or input.created_at_ms < 0 or input.updated_at_ms < 0) return error.InvalidTenant;
}

fn readEntity(stmt: db_mod.Statement, allocator: std.mem.Allocator) !Entity {
    const tenant_id = try allocator.dupe(u8, stmt.readText(0) orelse return error.InvalidTenant);
    errdefer allocator.free(tenant_id);
    const display_name = try allocator.dupe(u8, stmt.readText(1) orelse return error.InvalidTenant);
    errdefer allocator.free(display_name);
    const database_path = try allocator.dupe(u8, stmt.readText(2) orelse return error.InvalidTenant);
    errdefer allocator.free(database_path);
    const status_text = stmt.readText(3) orelse return error.InvalidTenant;
    const status = std.meta.stringToEnum(Status, status_text) orelse return error.InvalidTenant;
    return .{
        .tenant_id = tenant_id,
        .display_name = display_name,
        .database_path = database_path,
        .status = status,
        .schema_version = stmt.readInt64(4),
        .created_at_ms = stmt.readInt64(5),
        .updated_at_ms = stmt.readInt64(6),
    };
}

test "tenant repository creates and reads a tenant" {
    const dbstore = @import("../../../lib/db/dbstore.zig");
    const migrations = @import("../../migrations.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "tenant-control.db" });
    defer std.testing.allocator.free(path);
    var db = try dbstore.create(std.testing.allocator, path);
    defer db.destroy();
    try migrations.run(db);
    const repo = Repository.init(db);
    try repo.create(.{ .tenant_id = "t-1", .display_name = "Acme", .database_path = "data/tenants/a.sqlite3", .created_at_ms = 10, .updated_at_ms = 10 });
    var record = (try repo.get(std.testing.allocator, "t-1")).?;
    defer record.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Acme", record.display_name);
    try std.testing.expectEqual(Status.active, record.status);
    try std.testing.expect(try repo.updateStatus("t-1", .disabled, 20));
    var updated = (try repo.get(std.testing.allocator, "t-1")).?;
    defer updated.deinit(std.testing.allocator);
    try std.testing.expectEqual(Status.disabled, updated.status);
    try std.testing.expectEqual(@as(i64, 20), updated.updated_at_ms);
    try std.testing.expect(!(try repo.updateStatus("missing", .disabled, 20)));
    try std.testing.expectError(error.SqliteStepFailed, repo.create(.{ .tenant_id = "t-1", .display_name = "Other", .database_path = "data/tenants/b.sqlite3", .created_at_ms = 10, .updated_at_ms = 10 }));
}

test "tenant repository reports missing and invalid tenants" {
    const dbstore = @import("../../../lib/db/dbstore.zig");
    const migrations = @import("../../migrations.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "tenant-control.db" });
    defer std.testing.allocator.free(path);
    var db = try dbstore.create(std.testing.allocator, path);
    defer db.destroy();
    try migrations.run(db);
    const repo = Repository.init(db);
    try std.testing.expect((try repo.get(std.testing.allocator, "missing")) == null);
    try std.testing.expectError(error.InvalidTenant, repo.create(.{ .tenant_id = "", .display_name = "Acme", .database_path = "x", .created_at_ms = 0, .updated_at_ms = 0 }));
    try std.testing.expectError(error.InvalidTenantId, repo.get(std.testing.allocator, ""));
}

test "tenant migration is idempotent" {
    const dbstore = @import("../../../lib/db/dbstore.zig");
    const migrations = @import("../../migrations.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "tenant-control.db" });
    defer std.testing.allocator.free(path);
    var db = try dbstore.create(std.testing.allocator, path);
    defer db.destroy();
    try migrations.run(db);
    try migrations.run(db);
    const stmt = try db.prepare("SELECT COUNT(*) FROM schema_migrations WHERE version = 2;");
    defer stmt.deinit();
    try stmt.expectRow();
    try std.testing.expectEqual(@as(i64, 1), stmt.readInt64(0));
}
