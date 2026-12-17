//! Resource identifier following the slug grammar in ADR-0006 §10.2.
//!
//! Port of lib/lns_domain/resource_id.ml.

pub const ResourceId = @import("slug.zig").Slug("ResourceId");

// PORT STATUS
// source: lib/lns_domain/resource_id.ml (+ .mli)
// status: complete
