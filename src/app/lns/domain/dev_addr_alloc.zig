//! Tenant-scoped DevAddr selection for private NetID 000000 (LID-005).
//!
//! Port of lib/lns_domain/dev_addr_alloc.ml.

const DevAddr = @import("dev_addr.zig");

pub const Error = error{ SequenceOutOfRange, AddressExhausted };
pub const Candidate = struct { dev_addr: DevAddr, next_sequence: i64 };

// LID-005: private NetID zero gives a zero prefix and a 25-bit NwkAddr.
// Pigeon's tenant sequence reserves zero.
pub const max_sequence: i64 = 0x01ff_ffff;

/// The sequence is the NwkAddr, from 1 through `0x01ff_ffff`, inclusive.
/// The following sequence wraps from `0x01ff_ffff` to 1.
pub fn nextCandidate(sequence: i64) Error!Candidate {
    if (sequence < 1 or sequence > max_sequence) return error.SequenceOutOfRange;
    return .{
        .dev_addr = .{ .bits = @intCast(sequence) },
        .next_sequence = if (sequence == max_sequence) 1 else sequence + 1,
    };
}

/// Returns the first free candidate and its following sequence. Checks up
/// to 32 candidates against the tenant's occupancy predicate
/// `is_in_use.isInUse(DevAddr) bool`. Returns `error.AddressExhausted` when
/// all 32 are in use.
pub fn allocate(sequence: i64, is_in_use: anytype) Error!Candidate {
    var next = sequence;
    for (0..32) |_| {
        const candidate = try nextCandidate(next);
        if (!is_in_use.isInUse(candidate.dev_addr)) return candidate;
        next = candidate.next_sequence;
    }
    return error.AddressExhausted;
}

// PORT STATUS
// source: lib/lns_domain/dev_addr_alloc.ml (+ .mli)
// status: complete
// divergences: the `is_in_use` closure → a context with `isInUse`.
