//! Nonce validation and Join-Accept parameters for OTAA (LID-005).
//!
//! Port of lib/lns_domain/join_policy.ml.

const Eu868 = @import("../../../lib/lorawan/region.zig").Eu868;

pub const Error = error{
    DevNonceOutOfRange,
    DevNonceNotIncreasing,
    JoinNonceOutOfRange,
    JoinNonceExhausted,
};

// LID-005: both nonces advance without wrapping.
fn validDevNonce(value: i64) bool {
    return value >= 0 and value <= 0xffff;
}

/// Both values must fit in 16 bits. With null, any valid first value is
/// accepted. Otherwise `received` must be strictly greater than the stored
/// value.
pub fn checkDevNonce(last_accepted: ?i64, received: i64) Error!void {
    if (!validDevNonce(received)) return error.DevNonceOutOfRange;
    const last = last_accepted orelse return;
    if (!validDevNonce(last)) return error.DevNonceOutOfRange;
    if (received <= last) return error.DevNonceNotIncreasing;
}

const max_join_nonce: i64 = 0xff_ffff;

/// Returns the next 24-bit JoinNonce. Pass zero for newly initialized
/// state, which allocates one on the first join. At `0xff_ffff`, returns
/// `error.JoinNonceExhausted`.
pub fn nextJoinNonce(last_allocated: i64) Error!i64 {
    if (last_allocated < 0 or last_allocated > max_join_nonce) return error.JoinNonceOutOfRange;
    if (last_allocated == max_join_nonce) return error.JoinNonceExhausted;
    return last_allocated + 1;
}

pub const dl_settings: i64 = 0x00;

pub const Rx2 = struct { frequency_hz: i64, dr: i64 };

/// RX2 channel and data rate for the session, derived from the EU868
/// default frequency and the RX2DataRate bits of `dl_settings`.
// TS001-1.0.4 §6.2.6, Table 55: RX2DataRate is DLSettings bits 3:0.
// The frequency is the regional default (RP002-1.0.4 §2.4.7).
pub const rx2: Rx2 = .{ .frequency_hz = Eu868.rx2_frequency_hz, .dr = dl_settings & 0xf };

pub const rx_delay: i64 = 1;

/// The MVP omits the CFList.
pub const cf_list: ?[]const u8 = null;

// PORT STATUS
// source: lib/lns_domain/join_policy.ml (+ .mli)
// status: complete
