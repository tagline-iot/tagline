//! Handler errors and their mapping to the IDL exceptions of ADR-0006
//! §10.2. Handlers return `ApiError`; the request runner converts it to the
//! exception variant the method declares with `toDeclared`. An error a
//! method does not declare, and `internal`, become
//! `TApplicationException INTERNAL_ERROR` carrying only the request ID. No
//! variant carries key material, payloads or secrets.
//! OCaml `lib/lns_rpc/api_error.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const domain = @import("../domain.zig");
const store = @import("../store.zig");
const Scope = @import("scope.zig").Scope;
const Common = @import("common.zig").Common;

pub const Unauthenticated = enum {
    /// Empty or absent API key; wire reason "missing".
    missing,
    /// Malformed, unknown, revoked or expired key; wire reason "invalid".
    invalid_key,
};

pub const Conflict = union(enum) {
    /// "revision_mismatch" with the current revision.
    revision_mismatch: domain.Revision,
    already_exists,
    idempotency_key_reused,
    /// The resource's state does not allow the operation.
    invalid_state,
    /// The downlink cannot be cancelled.
    not_cancellable,
};

pub const Unavailable = enum { storage_unavailable, join_service_unavailable };

pub const ResourceRef = struct { resource: []const u8, id: []const u8 };

pub const ApiError = union(enum) {
    unauthenticated: Unauthenticated,
    /// The scope that would allow the call.
    permission_denied: Scope,
    /// Dotted field path and snake-case reason, e.g. "ctx.request_id",
    /// "too_long".
    invalid: struct { field: []const u8, reason: []const u8 },
    /// Absent or owned by another tenant.
    not_found: ResourceRef,
    conflict: Conflict,
    resource_in_use: []const ResourceRef,
    overloaded: struct { retry_after_ms: i64 },
    unavailable: Unavailable,
    /// Unexpected failure; never reaches the client in detail.
    internal,

    pub fn invalidArg(field: []const u8, reason: []const u8) ApiError {
        return .{ .invalid = .{ .field = field, .reason = reason } };
    }
};

// ------------------------------------------------------ store errors

/// What an operation was about: `resource` and `id` fill `NotFound`,
/// `field` names the argument blamed for `invalid_input`.
pub const Subject = struct { resource: []const u8, id: []const u8, field: []const u8 };

fn notFound(subject: Subject) ApiError {
    return .{ .not_found = .{ .resource = subject.resource, .id = subject.id } };
}

/// Radio-path errors cannot result from a management request and map to
/// `internal`. `lns_store` does not report dependents, so handlers that can
/// hit `resource_in_use` look them up and replace the empty list.
pub fn ofStore(subject: Subject, e: store.Error) ApiError {
    return switch (e) {
        .not_found => notFound(subject),
        .conflict => |c| .{ .conflict = .{ .revision_mismatch = c.current_revision } },
        .resource_in_use => .{ .resource_in_use = &.{} },
        .invalid_transition => .{ .conflict = .invalid_state },
        .unavailable => .{ .unavailable = .storage_unavailable },
        .stale_activation, .candidate_limit, .invalid_frame, .counter_exhausted, .deadline_passed => .internal,
    };
}

pub fn ofManagement(subject: Subject, e: store.Management.Error) ApiError {
    return switch (e) {
        .not_found => notFound(subject),
        .conflict => |c| .{ .conflict = .{ .revision_mismatch = c.current_revision } },
        .already_exists => .{ .conflict = .already_exists },
        .resource_in_use => .{ .resource_in_use = &.{} },
        .idempotency_key_reused => .{ .conflict = .idempotency_key_reused },
        .invalid_input => .{ .invalid = .{ .field = subject.field, .reason = "invalid_input" } },
        .unavailable => .{ .unavailable = .storage_unavailable },
    };
}

/// A storage-service failure: a full queue is `overloaded`, a stopped
/// service `storage_unavailable`, and a job error goes through `map`.
pub fn ofService(retry_after_ms: i64, comptime E: type, map: anytype, e: store.Service.Error(E)) ApiError {
    return switch (e) {
        .overloaded => .{ .overloaded = .{ .retry_after_ms = retry_after_ms } },
        .unavailable => .{ .unavailable = .storage_unavailable },
        .job_error => |job| map(job),
    };
}

// ------------------------------------------------- declared exceptions

/// At most 20 dependents are reported in `ResourceInUse`.
pub const max_dependents = 20;
/// `Overloaded.retry_after_ms` is clamped to 0..60_000.
pub const max_retry_after_ms: i64 = 60_000;

fn conflictRecord(c: Conflict) Common.Conflict {
    return switch (c) {
        .revision_mismatch => |r| .{ .reason = "revision_mismatch", .current_revision = r.toInt64() },
        .already_exists => .{ .reason = "already_exists" },
        .idempotency_key_reused => .{ .reason = "idempotency_key_reused" },
        .invalid_state => .{ .reason = "invalid_state" },
        .not_cancellable => .{ .reason = "not_cancellable" },
    };
}

fn lessRef(_: void, a: ResourceRef, b: ResourceRef) bool {
    return switch (std.mem.order(u8, a.resource, b.resource)) {
        .lt => true,
        .gt => false,
        .eq => std.mem.order(u8, a.id, b.id) == .lt,
    };
}

/// Sorted by resource then id, deduplicated, truncated.
fn dependents(arena: Allocator, refs: []const ResourceRef) Allocator.Error![]const Common.ResourceRef {
    const sorted = try arena.dupe(ResourceRef, refs);
    std.mem.sort(ResourceRef, sorted, {}, lessRef);
    var out: std.ArrayList(Common.ResourceRef) = .empty;
    for (sorted, 0..) |r, i| {
        if (i > 0 and std.mem.eql(u8, r.resource, sorted[i - 1].resource) and std.mem.eql(u8, r.id, sorted[i - 1].id)) continue;
        if (out.items.len == max_dependents) break;
        try out.append(arena, .{ .resource = r.resource, .id = r.id });
    }
    return out.items;
}

fn clampRetry(value: i64) i64 {
    return std.math.clamp(value, 0, max_retry_after_ms);
}

/// The field of the method's exception union `Exc` whose payload is `P`
/// (OCaml: the method's `declared` record), or null when undeclared.
fn declaredField(comptime Exc: type, comptime P: type) ?[]const u8 {
    const info = @typeInfo(Exc).@"union";
    for (info.field_names, info.field_types) |name, T| if (T == P) return name;
    return null;
}

fn make(comptime Exc: type, comptime P: type, value: P) ?Exc {
    const name = comptime declaredField(Exc, P);
    if (name == null) return null;
    return @unionInit(Exc, name.?, value);
}

/// The method's exception for an error, or null when the method (whose
/// generated `<method>_exception` union is `Exc`) does not declare it or
/// the error is `internal`.
pub fn toDeclared(comptime Exc: type, arena: Allocator, e: ApiError) Allocator.Error!?Exc {
    return switch (e) {
        .unauthenticated => |r| make(Exc, Common.Unauthenticated, .{ .reason = switch (r) {
            .missing => "missing",
            .invalid_key => "invalid",
        } }),
        .permission_denied => |s| make(Exc, Common.PermissionDenied, .{ .required_scope = s.toString() }),
        .invalid => |i| make(Exc, Common.InvalidArgument, .{ .field = i.field, .reason = i.reason }),
        .not_found => |r| make(Exc, Common.NotFound, .{ .resource = r.resource, .id = r.id }),
        .conflict => |c| make(Exc, Common.Conflict, conflictRecord(c)),
        .resource_in_use => |refs| if (comptime declaredField(Exc, Common.ResourceInUse) == null)
            null
        else
            make(Exc, Common.ResourceInUse, .{ .dependents = try dependents(arena, refs) }),
        .overloaded => |o| make(Exc, Common.Overloaded, .{ .retry_after_ms = clampRetry(o.retry_after_ms) }),
        .unavailable => |u| make(Exc, Common.Unavailable, .{ .reason = switch (u) {
            .storage_unavailable => "storage_unavailable",
            .join_service_unavailable => "join_service_unavailable",
        } }),
        .internal => null,
    };
}

// PORT STATUS
// source: lib/lns_rpc/api_error.ml (+ .mli)
// todos: 0    confidence: medium
// note: the per-method `declared` record of constructors → the generated
//       `<method>_exception` union, whose field for each `Common` exception
//       type is found at comptime; `undeclared` is a union without it
