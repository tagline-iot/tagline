//! Positive 64-bit correlation identifier.
//!
//! Port of lib/lns_domain/correlation_id.ml.

pub const CorrelationId = @import("positive_int64.zig").PositiveInt64("CorrelationId");

// PORT STATUS
// source: lib/lns_domain/correlation_id.ml (+ .mli)
// status: complete
