//! A payload binding key within a tenant (ADR-0007 §7).
//!
//! Port of lib/lns_domain/payload_binding.ml.

const ResourceId = @import("resource_id.zig").ResourceId;

pub const Direction = enum { uplink, downlink };
pub const Error = error{InvalidFport};

const PayloadBinding = @This();

device_profile_id: ResourceId,
direction: Direction,
fport: i64,

/// Accepts application ports 1 through 223, inclusive.
pub fn make(device_profile_id: ResourceId, direction: Direction, fport: i64) Error!PayloadBinding {
    if (fport < 1 or fport > 223) return error.InvalidFport;
    return .{ .device_profile_id = device_profile_id, .direction = direction, .fport = fport };
}

// PORT STATUS
// source: lib/lns_domain/payload_binding.ml (+ .mli)
// status: complete
// divergences: the `private` record is a plain struct; build it with `make`.
