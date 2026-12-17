//! Positive 64-bit revision for optimistic concurrency.
//!
//! Port of lib/lns_domain/revision.ml.

pub const Revision = @import("positive_int64.zig").PositiveInt64("Revision");

// PORT STATUS
// source: lib/lns_domain/revision.ml (+ .mli)
// status: complete
