//! The authenticated caller of an RPC: the API key's identity, home tenant
//! and granted scopes (ADR-0006 §10.5). Produced by the authenticator,
//! never from request arguments. OCaml `lib/lns_rpc/principal.ml`.

const domain = @import("../domain.zig");
const Scope = @import("scope.zig").Scope;

pub const Principal = struct {
    key_id: domain.ResourceId,
    /// The tenant that owns the key.
    tenant: domain.TenantId,
    scopes: []const Scope,

    /// Whether the key holds `operator`.
    pub fn isOperator(self: *const Principal) bool {
        for (self.scopes) |s| if (s == .operator) return true;
        return false;
    }

    /// `Scope.grants` over the key's scopes.
    pub fn hasScope(self: *const Principal, scope: Scope) bool {
        return Scope.grants(self.scopes, scope);
    }
};

// PORT STATUS
// source: lib/lns_rpc/principal.ml (+ .mli)
// todos: 0    confidence: high
