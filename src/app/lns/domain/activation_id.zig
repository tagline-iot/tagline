//! Positive 64-bit session activation identifier.
//!
//! Port of lib/lns_domain/activation_id.ml.

pub const ActivationId = @import("positive_int64.zig").PositiveInt64("ActivationId");

// PORT STATUS
// source: lib/lns_domain/activation_id.ml (+ .mli)
// status: complete
