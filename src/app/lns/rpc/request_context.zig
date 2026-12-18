//! Pure validation of `common.RequestContext` and tenant resolution
//! (ADR-0006 §10.2, §10.5). No I/O: authentication happens between
//! `validate` and `authorize`. OCaml `lib/lns_rpc/request_context.ml`.

const std = @import("std");
const domain = @import("../domain.zig");
const observability = @import("../../../lib/observability.zig");
const Result = @import("../../../lib/result.zig").Result;
const ApiError = @import("api_error.zig").ApiError;
const Common = @import("common.zig").Common;
const Principal = @import("principal.zig").Principal;
const Scope = @import("scope.zig").Scope;

pub const Scoping = enum {
    /// The method acts on one tenant: the key's own, or
    /// `ctx.acting_tenant_id` for operator keys.
    tenant_scoped,
    /// The method is not tenant-scoped (`SystemService`, `TenantService`);
    /// `ctx.acting_tenant_id` must be absent.
    global,
};

/// A syntactically valid context, not yet authenticated.
pub const RequestContext = struct {
    /// Bearer credential; never log or echo it.
    api_key: []const u8,
    /// Client-supplied or generated.
    request_id: []const u8,
    idempotency_key: ?[]const u8,
    acting_tenant: ?domain.TenantId,
    /// The caller's span from `ctx.traceparent` and `ctx.tracestate`, or
    /// `Context.empty`.
    trace: observability.Context,
};

/// The bound on `request_id` and `idempotency_key`.
pub const max_token_length = 128;

fn tokenError(value: []const u8) ?[]const u8 {
    if (value.len == 0) return "empty";
    if (value.len > max_token_length) return "too_long";
    for (value) |c| if (c < 0x21 or c > 0x7e) return "malformed";
    return null;
}

/// 1 to `max_token_length` printable ASCII characters (0x21..0x7e), the
/// grammar of `request_id` and `idempotency_key`.
pub fn validToken(value: []const u8) bool {
    return tokenError(value) == null;
}

fn checkToken(field: []const u8, value: ?[]const u8) ?ApiError {
    const v = value orelse return null;
    const reason = tokenError(v) orelse return null;
    return ApiError.invalidArg(field, reason);
}

/// Check, in order: an absent context or empty `api_key` is
/// `unauthenticated.missing`; `request_id` and `idempotency_key` must
/// satisfy `validToken`; `acting_tenant_id` must be absent for `global`
/// methods ("not_allowed") and a valid id otherwise ("malformed").
/// `generate_request_id` runs only when `request_id` is absent. Trace
/// metadata is advisory: malformed values are ignored, never rejected.
pub fn validate(
    scoping: Scoping,
    generator: anytype,
    context: ?*const Common.RequestContext,
) Result(RequestContext, ApiError) {
    const c = context orelse return .{ .err = .{ .unauthenticated = .missing } };
    if (c.api_key.len == 0) return .{ .err = .{ .unauthenticated = .missing } };
    if (checkToken("ctx.request_id", c.request_id)) |e| return .{ .err = e };
    if (checkToken("ctx.idempotency_key", c.idempotency_key)) |e| return .{ .err = e };
    const acting_tenant: ?domain.TenantId = if (c.acting_tenant_id) |id| switch (scoping) {
        .global => return .{ .err = ApiError.invalidArg("ctx.acting_tenant_id", "not_allowed") },
        .tenant_scoped => domain.TenantId.ofString(id) catch
            return .{ .err = ApiError.invalidArg("ctx.acting_tenant_id", "malformed") },
    } else null;
    return .{ .ok = .{
        .api_key = c.api_key,
        .request_id = c.request_id orelse generator.generateRequestId(),
        .idempotency_key = c.idempotency_key,
        .acting_tenant = acting_tenant,
        .trace = observability.Context.ofWire(c.traceparent, c.tracestate),
    } };
}

pub const Authorized = struct {
    request_id: []const u8,
    idempotency_key: ?[]const u8,
    principal: Principal,
    /// Tenant the request acts on: `acting_tenant` for operator keys that
    /// set it, otherwise the key's own tenant.
    tenant: domain.TenantId,
    /// Parent for handler spans: the `rpc_request` span under
    /// `Request.run`, otherwise the client's context.
    trace: observability.Context,

    /// Replace `trace`, e.g. with the server span that runs the handler.
    pub fn withTrace(self: Authorized, trace: observability.Context) Authorized {
        var out = self;
        out.trace = trace;
        return out;
    }
};

/// Resolve the tenant and check the scope. `acting_tenant` on a key without
/// the operator scope is `permission_denied operator`; a missing `required`
/// scope is `permission_denied required`.
pub fn authorize(context: *const RequestContext, principal: Principal, required: ?Scope) Result(Authorized, ApiError) {
    const tenant = if (context.acting_tenant) |t| blk: {
        if (!principal.isOperator()) return .{ .err = .{ .permission_denied = .operator } };
        break :blk t;
    } else principal.tenant;
    if (required) |scope| if (!principal.hasScope(scope)) return .{ .err = .{ .permission_denied = scope } };
    return .{ .ok = .{
        .request_id = context.request_id,
        .idempotency_key = context.idempotency_key,
        .principal = principal,
        .tenant = tenant,
        .trace = context.trace,
    } };
}

// PORT STATUS
// source: lib/lns_rpc/request_context.ml (+ .mli)
// todos: 0    confidence: high
// note: `generate_request_id` closure → `generator.generateRequestId()`
