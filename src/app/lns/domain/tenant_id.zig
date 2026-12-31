//! Tenant identifier following the slug grammar in ADR-0006 §10.2.
//!
//! Port of lib/lns_domain/tenant_id.ml.

pub const TenantId = @import("slug.zig").Slug("TenantId");
