//! API-key service validation and wire projection helpers.
//! OCaml `lib/lns_rpc/api_key_service.ml`.

const Allocator = @import("std").mem.Allocator;
const domain = @import("../domain.zig");
const Rows = @import("../store.zig").Rows;
const ApiError = @import("api_error.zig").ApiError;
const Principal = @import("principal.zig").Principal;
const Scope = @import("scope.zig").Scope;
const StringListJson = @import("string_list_json.zig");
const Tenancy = @import("tenancy.zig").Tenancy;
const Timestamp = @import("timestamp.zig");
const Validate = @import("validate.zig");
const Result = @import("../../../lib/result.zig").Result;

pub const CreateRequest = struct {
    name: []const u8,
    user_id: ?domain.ResourceId,
    user_id_text: ?[]const u8,
    scopes: []const Scope,
    expires_at_ms: ?i64,
};

fn timestamp(value: ?[]const u8) ?i64 {
    return if (value) |text| Timestamp.ofSql(text) else null;
}

/// Convert metadata only; this deliberately has no verifier-hash field.
pub fn toApiKey(arena: Allocator, row: Rows.ApiKeys.Metadata) Allocator.Error!Result(Tenancy.ApiKey, ApiError) {
    const created_at = Timestamp.ofSql(row.created_at) orelse return .{ .err = .internal };
    if ((row.expires_at != null and timestamp(row.expires_at) == null) or
        (row.last_used_at != null and timestamp(row.last_used_at) == null) or
        (row.revoked_at != null and timestamp(row.revoked_at) == null))
        return .{ .err = .internal };
    const scopes = (try StringListJson.decode(arena, row.scopes_json)) orelse return .{ .err = .internal };
    return .{ .ok = .{
        .id = row.id.toString(),
        .tenant_id = row.tenant_id.toString(),
        .name = row.name,
        .user_id = if (row.user_id) |id| id.toString() else null,
        .scopes = scopes,
        .key_prefix = row.key_prefix,
        .expires_at = timestamp(row.expires_at),
        .last_used_at = timestamp(row.last_used_at),
        .revoked_at = timestamp(row.revoked_at),
        .created_at = created_at,
    } };
}

pub fn keyId(field: []const u8, value: ?[]const u8) Result(struct { id: domain.ResourceId, text: []const u8 }, ApiError) {
    const text = switch (Validate.required([]const u8, field, value)) {
        .ok => |v| v,
        .err => |err| return .{ .err = err },
    };
    return switch (Validate.resourceId(field, text)) {
        .ok => |id| .{ .ok = .{ .id = id, .text = text } },
        .err => |err| .{ .err = err },
    };
}

/// Validate the public create request, preserving the original user ID text
/// for a precise NotFound response if the referenced user is absent.
pub fn validateCreate(arena: Allocator, now_ms: i64, input: ?*const Tenancy.ApiKeyCreate) Allocator.Error!Result(CreateRequest, ApiError) {
    const key = switch (Validate.required(*const Tenancy.ApiKeyCreate, "key", input)) {
        .ok => |v| v.*,
        .err => |err| return .{ .err = err },
    };
    const name = switch (Validate.name("key.name", key.name)) {
        .ok => |v| v,
        .err => |err| return .{ .err = err },
    };
    var user_id: ?domain.ResourceId = null;
    if (key.user_id) |text| user_id = switch (Validate.resourceId("key.user_id", text)) {
        .ok => |id| id,
        .err => |err| return .{ .err = err },
    };
    const scopes = try Validate.scopes(arena, "key.scopes", key.scopes);
    const parsed_scopes = switch (scopes) {
        .ok => |value| value,
        .err => |err| return .{ .err = err },
    };
    var expires_at_ms: ?i64 = null;
    if (key.expires_at) |value| expires_at_ms = switch (Validate.futureTimestamp("key.expires_at", now_ms, value)) {
        .ok => |at| at,
        .err => |err| return .{ .err = err },
    };
    return .{ .ok = .{
        .name = name,
        .user_id = user_id,
        .user_id_text = key.user_id,
        .scopes = parsed_scopes,
        .expires_at_ms = expires_at_ms,
    } };
}

/// The first requested scope the caller is not allowed to grant.
pub fn ungrantable(principal: Principal, requested: []const Scope) ?Scope {
    for (requested) |scope| {
        if (scope == .operator) {
            if (!principal.isOperator()) return scope;
        } else if (!principal.hasScope(scope)) return scope;
    }
    return null;
}

// PORT STATUS
// source: lib/lns_rpc/api_key_service.ml (+ .mli)
// todos: storage workflows and generated service dispatch    confidence: medium
// note: partial port begins with validation/projection; secrets never enter the metadata projection
