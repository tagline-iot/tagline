//! Shared configuration RPC handler helpers.
//! OCaml `lib/lns_rpc/handler_support.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Db = @import("../../../lib/db/lns_storage/db.zig");
const DbQuery = @import("../../../lib/db/lns_storage/query.zig");
const domain = @import("../domain.zig");
const Store = @import("../store.zig");
const ApiErrors = @import("api_error.zig");
const ApiError = ApiErrors.ApiError;
const Validate = @import("validate.zig");
const RequestContext = @import("request_context.zig");
const ServiceEnv = @import("service_env.zig").ServiceEnv;
const StoreCall = @import("store_call.zig");
const Result = @import("../../../lib/result.zig").Result;

pub fn timestamp(text: []const u8) Result(i64, ApiError) {
    return if (@import("timestamp.zig").ofSql(text)) |value| .{ .ok = value } else .{ .err = .internal };
}

pub fn optionalTimestamp(text: ?[]const u8) Result(?i64, ApiError) {
    const value = text orelse return .{ .ok = null };
    return switch (timestamp(value)) { .ok => |v| .{ .ok = v }, .err => |e| .{ .err = e } };
}

pub fn allOk(comptime T: type, comptime E: type, results: []const Result(T, E), arena: Allocator) Allocator.Error!Result([]const T, E) {
    var values: std.ArrayList(T) = .empty;
    for (results) |result| switch (result) {
        .ok => |value| try values.append(arena, value),
        .err => |err| return .{ .err = err },
    };
    return .{ .ok = values.items };
}

pub const IdArgument = struct { id: domain.ResourceId, text: []const u8 };
pub fn idArgument(arena: Allocator, field: []const u8, value: ?[]const u8) Allocator.Error!Result(IdArgument, ApiError) {
    const text = value orelse return .{ .err = ApiError.invalidArg(field, "missing") };
    const id = Validate.resourceId(field, text);
    if (id == .err) return .{ .err = id.err };
    return .{ .ok = .{ .id = id.ok, .text = try arena.dupe(u8, text) } };
}

pub const EuiArgument = struct { id: domain.Eui64, text: []const u8 };
pub fn euiArgument(arena: Allocator, field: []const u8, value: ?[]const u8) Allocator.Error!Result(EuiArgument, ApiError) {
    const text = value orelse return .{ .err = ApiError.invalidArg(field, "missing") };
    const id = Validate.eui64(field, text);
    if (id == .err) return .{ .err = id.err };
    return .{ .ok = .{ .id = id.ok, .text = try arena.dupe(u8, text) } };
}

pub fn expectedRevision(value: ?i64) Result(domain.Revision, ApiError) {
    const number = value orelse return .{ .err = ApiError.invalidArg("expected_revision", "missing") };
    return Validate.revision("expected_revision", number);
}

/// SHA-256 of compact JSON serialization (raw 32-byte digest).
pub fn fingerprint(arena: Allocator, value: anytype) Allocator.Error![32]u8 {
    const encoded = try std.json.Stringify.valueAlloc(arena, value, .{});
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(encoded, &digest, .{});
    return digest;
}

pub fn idempotency(arena: Allocator, request: RequestContext.Authorized, value: anytype) Allocator.Error!?Store.Management.Idempotency {
    const key = request.idempotency_key orelse return null;
    const digest = try fingerprint(arena, value);
    const owned = try arena.dupe(u8, &digest);
    return .{ .key = key, .fingerprint = owned };
}

pub fn context(services: *ServiceEnv, request: *const RequestContext.Authorized) Store.Management.Context {
    return StoreCall.managementContext(request, services.clock.now(), services.random);
}

pub fn parent(comptime T: type, resource: []const u8, id: []const u8, result: Result(T, Store.Management.Error)) Result(void, ApiError) {
    return switch (result) {
        .ok => .{ .ok = {} },
        .err => |err| if (err == .not_found) .{ .err = .{ .not_found = .{ .resource = resource, .id = id } } } else .{ .err = ApiErrors.ofManagement(.{ .resource = resource, .id = id, .field = resource }, err) },
    };
}

pub const Dependent = struct { resource: []const u8, table: []const u8, key: []const u8, column: ?[]const u8 = null };
pub fn dependents(arena: Allocator, db: *Db, tenant_id: domain.TenantId, value: []const u8, tables: []const Dependent) Result([]const ApiErrors.ResourceRef, ApiError) {
    const tenant = tenant_id.toString();
    var refs: std.ArrayList(ApiErrors.ResourceRef) = .empty;
    for (tables) |table| {
        // Table and column names are trusted constants supplied by handlers.
        const sql = std.fmt.allocPrint(arena, "SELECT {s} FROM {s} WHERE tenant_id = ?{s}{s}{s} ORDER BY {s} LIMIT {d}", .{
            table.key, table.table, if (table.column == null) "" else " AND ", table.column orelse "", if (table.column == null) "" else " = ?", table.key, ApiErrors.max_dependents,
        }) catch return .{ .err = .internal };
        const args: []const Db.Data = if (table.column) |column| blk: {
            _ = column;
            break :blk &.{ Db.text(tenant), Db.text(value) };
        } else &.{Db.text(tenant)};
        const Reader = struct {
            resource: []const u8,
            pub fn read(self: @This(), allocator: Allocator, rows: *const Db.Rows) DbQuery.Fault!ApiErrors.ResourceRef {
                return .{ .resource = self.resource, .id = try allocator.dupe(u8, rows.columnText(0)) };
            }
        }{ .resource = table.resource };
        const found = DbQuery.collect(ApiErrors.ResourceRef, arena, db, sql, args, Reader) catch return .{ .err = .{ .unavailable = .storage_unavailable } };
        refs.appendSlice(arena, found) catch return .{ .err = .internal };
    }
    return .{ .ok = refs.items };
}

pub fn inUse(arena: Allocator, db: *Db, tenant: domain.TenantId, value: []const u8, fallback: ApiErrors.ResourceRef, tables: []const Dependent) Allocator.Error!ApiError {
    return switch (dependents(arena, db, tenant, value, tables)) {
        .ok => |refs| if (refs.len == 0) .{ .resource_in_use = try arena.dupe(ApiErrors.ResourceRef, &.{fallback}) } else .{ .resource_in_use = refs },
        .err => |err| err,
    };
}

pub fn withParentError(comptime T: type, check: anytype, map: anytype, result: Result(T, Store.Management.Error)) anyerror!Result(T, ApiError) {
    return switch (result) {
        .ok => |value| .{ .ok = value },
        .err => |err| if (err == .not_found or err == .already_exists) blk: {
            const checked = try check();
            if (checked == .err) break :blk .{ .err = checked.err };
            break :blk .{ .err = map(err) };
        } else .{ .err = map(err) },
    };
}

pub fn creation(comptime T: type, db: *Db, arena: Allocator, create: anytype) anyerror!Result(struct { value: T, created: bool }, ApiError) {
    _ = arena;
    const before = try totalChanges(db);
    const result: Result(T, ApiError) = try create();
    if (result == .err) return .{ .err = result.err };
    const after = try totalChanges(db);
    return .{ .ok = .{ .value = result.ok, .created = before != after } };
}

fn totalChanges(db: *Db) anyerror!i64 {
    var rows = try db.query("SELECT total_changes()", &.{});
    defer rows.deinit();
    if (!try rows.next()) return error.Corrupt;
    const count = rows.columnInt(0);
    if (try rows.next()) return error.Corrupt;
    return count;
}

// PORT STATUS
// source: lib/lns_rpc/handler_support.ml (+ .mli)
// status: shared RPC helpers ported; call sites can migrate incrementally.
