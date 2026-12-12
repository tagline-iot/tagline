const std = @import("std");

const repository_mod = @import("../repository.zig");
const db_mod = @import("../../../lib/db.zig");

const Db = db_mod.Db;
const ListParams = repository_mod.ListParams;
const SortOrder = repository_mod.SortOrder;

pub const Entity = struct {
    id: i64,
    name: []u8,
    scopes: [][]u8,
    email: []const u8 = "",
    send_alerts: bool = false,
    created_at: []u8,
    updated_at: []u8,

    pub fn deinit(self: *Entity, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        for (self.scopes) |scope| allocator.free(scope);
        allocator.free(self.scopes);
        allocator.free(self.email);
        allocator.free(self.created_at);
        allocator.free(self.updated_at);
    }
};

pub const ScopeEntity = struct {
    scope: []const u8,
};

pub const Payload = struct {
    name: []const u8,
    password: ?[]const u8 = null,
    scopes: []const []const u8,
    email: []const u8 = "",
    send_alerts: bool = false,

    pub fn deinit(self: Payload, allocator: std.mem.Allocator) void {
        allocator.free(self.name);
        if (self.password) |value| allocator.free(value);
        for (self.scopes) |scope| allocator.free(scope);
        allocator.free(self.scopes);
        allocator.free(self.email);
    }
};

pub const Page = repository_mod.ListPage(Entity);
pub const ScopePage = repository_mod.ListPage(ScopeEntity);

const all_scopes = [_]ScopeEntity{
    .{ .scope = "users:read" },
    .{ .scope = "users:write" },
};

pub fn scopes() []const ScopeEntity {
    return &all_scopes;
}

pub const Repository = struct {
    storage: *Db,

    pub fn init(storage: *Db) Repository {
        return .{ .storage = storage };
    }

    pub fn list(self: Repository, allocator: std.mem.Allocator, params: ListParams) !Page {
        self.storage.lock();
        defer self.storage.unlock();

        const total_entries = try countUsers(self.storage);
        const sort_column = try sqlSortColumn(params.sort_by);
        const sort_direction = sqlSortDirection(params.sort_order);

        var sql_buf: [320]u8 = undefined;
        const sql = try std.fmt.bufPrint(
            &sql_buf,
            "SELECT id, name, email, send_alerts, created_at, updated_at " ++
                "FROM users ORDER BY {s} {s}, id {s} LIMIT ? OFFSET ?;",
            .{ sort_column, sort_direction, sort_direction },
        );
        const stmt = try self.storage.prepare(sql);
        defer stmt.deinit();

        try stmt.bindInt64(1, params.page_size);
        try stmt.bindInt64(2, params.offset());

        var out = std.ArrayList(Entity).empty;
        errdefer {
            for (out.items) |*item| item.deinit(allocator);
            out.deinit(allocator);
        }

        while (stmt.step() == .row) {
            const id = stmt.readInt64(0);
            try out.append(allocator, .{
                .id = id,
                .name = try allocator.dupe(u8, stmt.readText(1) orelse ""),
                .scopes = try loadScopes(self.storage, allocator, id),
                .email = try allocator.dupe(u8, stmt.readText(2) orelse ""),
                .send_alerts = stmt.readInt(3) != 0,
                .created_at = try allocator.dupe(u8, stmt.readText(4) orelse ""),
                .updated_at = try allocator.dupe(u8, stmt.readText(5) orelse ""),
            });
        }

        return Page.init(try out.toOwnedSlice(allocator), params, total_entries);
    }

    pub fn get(self: Repository, allocator: std.mem.Allocator, name: []const u8) !?Entity {
        self.storage.lock();
        defer self.storage.unlock();

        const sql = "SELECT id, name, email, send_alerts, created_at, updated_at FROM users WHERE name = ?;";
        const stmt = try self.storage.prepare(sql);
        defer stmt.deinit();

        try stmt.bindText(1, name);
        if (stmt.step() != .row) return null;

        return .{
            .id = stmt.readInt64(0),
            .name = try allocator.dupe(u8, stmt.readText(1) orelse ""),
            .scopes = try loadScopes(self.storage, allocator, stmt.readInt64(0)),
            .email = try allocator.dupe(u8, stmt.readText(2) orelse ""),
            .send_alerts = stmt.readInt(3) != 0,
            .created_at = try allocator.dupe(u8, stmt.readText(4) orelse ""),
            .updated_at = try allocator.dupe(u8, stmt.readText(5) orelse ""),
        };
    }

    pub fn create(self: Repository, payload: Payload) !void {
        try validateScopes(payload.scopes);

        const password_hash = try passwordHash(self.storage.allocator, payload.password orelse "");
        defer self.storage.allocator.free(password_hash);

        self.storage.lock();
        defer self.storage.unlock();

        const sql = "INSERT INTO users(name, password_hash, email, send_alerts, updated_at) VALUES(?, ?, ?, ?, CURRENT_TIMESTAMP);";
        const stmt = try self.storage.prepare(sql);
        defer stmt.deinit();

        try stmt.bindText(1, payload.name);
        try stmt.bindText(2, password_hash);
        try stmt.bindText(3, payload.email);
        try stmt.bindInt(4, @intFromBool(payload.send_alerts));
        stmt.expectDone() catch return error.UserCreateFailed;
        try replaceScopes(self.storage, payload.name, payload.scopes);
    }

    pub fn update(self: Repository, name: []const u8, payload: Payload) !bool {
        try validateScopes(payload.scopes);

        self.storage.lock();
        defer self.storage.unlock();

        if (payload.password) |password| {
            const password_hash_value = try passwordHash(self.storage.allocator, password);
            defer self.storage.allocator.free(password_hash_value);

            const sql =
                "UPDATE users SET name = ?, password_hash = ?, email = ?, send_alerts = ?, updated_at = CURRENT_TIMESTAMP " ++
                "WHERE name = ?;";
            const stmt = try self.storage.prepare(sql);
            defer stmt.deinit();

            try stmt.bindText(1, payload.name);
            try stmt.bindText(2, password_hash_value);
            try stmt.bindText(3, payload.email);
            try stmt.bindInt(4, @intFromBool(payload.send_alerts));
            try stmt.bindText(5, name);
            stmt.expectDone() catch return error.UserUpdateFailed;
        } else {
            const sql =
                "UPDATE users SET name = ?, email = ?, send_alerts = ?, updated_at = CURRENT_TIMESTAMP " ++
                "WHERE name = ?;";
            const stmt = try self.storage.prepare(sql);
            defer stmt.deinit();

            try stmt.bindText(1, payload.name);
            try stmt.bindText(2, payload.email);
            try stmt.bindInt(3, @intFromBool(payload.send_alerts));
            try stmt.bindText(4, name);
            stmt.expectDone() catch return error.UserUpdateFailed;
        }

        const updated = self.storage.changes() != 0;
        if (updated) try replaceScopes(self.storage, payload.name, payload.scopes);
        return updated;
    }

    pub fn delete(self: Repository, name: []const u8) !bool {
        self.storage.lock();
        defer self.storage.unlock();

        const stmt = try self.storage.prepare("DELETE FROM users WHERE name = ?;");
        defer stmt.deinit();

        try stmt.bindText(1, name);
        stmt.expectDone() catch return error.UserDeleteFailed;
        return self.storage.changes() != 0;
    }
};

pub fn scopesPage(params: ListParams) ScopePage {
    const start = @min(params.offset(), all_scopes.len);
    const end = @min(start + params.page_size, all_scopes.len);
    return ScopePage.init(@constCast(all_scopes[start..end]), params, all_scopes.len);
}

fn countUsers(storage: *Db) !usize {
    const stmt = try storage.prepare("SELECT COUNT(*) FROM users;");
    defer stmt.deinit();

    try stmt.expectRow();
    return @intCast(stmt.readInt64(0));
}

fn sqlSortColumn(sort_by: []const u8) ![]const u8 {
    if (std.mem.eql(u8, sort_by, "id")) return "id";
    if (std.mem.eql(u8, sort_by, "name")) return "name";
    if (std.mem.eql(u8, sort_by, "created_at")) return "created_at";
    if (std.mem.eql(u8, sort_by, "updated_at")) return "updated_at";
    return error.BadRequest;
}

fn sqlSortDirection(sort_order: SortOrder) []const u8 {
    return switch (sort_order) {
        .asc => "ASC",
        .desc => "DESC",
    };
}

fn loadScopes(storage: *Db, allocator: std.mem.Allocator, user_id: i64) ![][]u8 {
    const stmt = try storage.prepare("SELECT scope FROM user_scopes WHERE user_id = ? ORDER BY scope;");
    defer stmt.deinit();
    try stmt.bindInt64(1, user_id);
    var values = std.ArrayList([]u8).empty;
    errdefer {
        for (values.items) |scope| allocator.free(scope);
        values.deinit(allocator);
    }
    while (stmt.step() == .row) try values.append(allocator, try allocator.dupe(u8, stmt.readText(0) orelse ""));
    return values.toOwnedSlice(allocator);
}

fn replaceScopes(storage: *Db, user_name: []const u8, scope_values: []const []const u8) !void {
    const delete_stmt = try storage.prepare("DELETE FROM user_scopes WHERE user_id = (SELECT id FROM users WHERE name = ?);");
    defer delete_stmt.deinit();
    try delete_stmt.bindText(1, user_name);
    try delete_stmt.expectDone();
    for (scope_values) |scope| {
        const insert_stmt = try storage.prepare("INSERT INTO user_scopes(user_id, scope) SELECT id, ? FROM users WHERE name = ?;");
        defer insert_stmt.deinit();
        try insert_stmt.bindText(1, scope);
        try insert_stmt.bindText(2, user_name);
        try insert_stmt.expectDone();
    }
}

fn validateScopes(values: []const []const u8) !void {
    for (values) |value| {
        if (!isKnownScope(value)) return error.InvalidScope;
    }
}

fn isKnownScope(value: []const u8) bool {
    for (all_scopes) |scope| {
        if (std.mem.eql(u8, value, scope.scope)) return true;
    }
    return false;
}

fn passwordHash(allocator: std.mem.Allocator, password: []const u8) ![]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(password, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return allocator.dupe(u8, &hex);
}
