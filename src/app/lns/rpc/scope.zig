//! API-key scopes (ADR-0006 §10.5, the scope list in
//! `idl/tagline/v1/tenancy.thrift`). OCaml
//! `lib/lns_rpc/scope.ml`.

const std = @import("std");

pub const Scope = enum {
    tenants_read,
    tenants_write,
    users_read,
    users_write,
    keys_read,
    keys_write,
    gateways_read,
    gateways_write,
    profiles_read,
    profiles_write,
    devices_read,
    devices_write,
    applications_read,
    applications_write,
    downlinks_read,
    downlinks_write,
    uplinks_read,
    uplinks_write,
    events_read,
    events_write,
    schemas_read,
    schemas_write,
    /// Cross-tenant administration; implies every other scope and allows
    /// `ctx.acting_tenant_id`.
    operator,

    /// Every scope, in declaration order.
    pub const all = std.enums.values(Scope);

    /// Wire spelling, e.g. "devices:write" or "operator".
    pub fn toString(self: Scope) []const u8 {
        return switch (self) {
            .tenants_read => "tenants:read",
            .tenants_write => "tenants:write",
            .users_read => "users:read",
            .users_write => "users:write",
            .keys_read => "keys:read",
            .keys_write => "keys:write",
            .gateways_read => "gateways:read",
            .gateways_write => "gateways:write",
            .profiles_read => "profiles:read",
            .profiles_write => "profiles:write",
            .devices_read => "devices:read",
            .devices_write => "devices:write",
            .applications_read => "applications:read",
            .applications_write => "applications:write",
            .downlinks_read => "downlinks:read",
            .downlinks_write => "downlinks:write",
            .uplinks_read => "uplinks:read",
            .uplinks_write => "uplinks:write",
            .events_read => "events:read",
            .events_write => "events:write",
            .schemas_read => "schemas:read",
            .schemas_write => "schemas:write",
            .operator => "operator",
        };
    }

    /// Inverse of `toString`; null for any other string.
    pub fn ofString(value: []const u8) ?Scope {
        for (all) |scope| if (std.mem.eql(u8, scope.toString(), value)) return scope;
        return null;
    }

    /// The OCaml ordering ranks (14 and 15 belonged to retired scopes).
    fn rank(self: Scope) u8 {
        const i: u8 = @backingInt(self);
        return if (i >= @backingInt(Scope.downlinks_read)) i + 2 else i;
    }

    pub fn compare(a: Scope, b: Scope) std.math.Order {
        return std.math.order(a.rank(), b.rank());
    }

    pub fn eql(a: Scope, b: Scope) bool {
        return a == b;
    }

    /// `required` is in `held`, or `held` contains `operator`. A `:write`
    /// scope does not imply the matching `:read` scope.
    pub fn grants(held: []const Scope, required: Scope) bool {
        for (held) |scope| if (scope == .operator or scope == required) return true;
        return false;
    }
};
