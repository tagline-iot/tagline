//! Pure Class C scheduling decisions (ADR-0015 §2.2–§2.5). All instants are
//! on the same monotonic microsecond timeline. Callers supply nonnegative
//! durations and ensure timing arithmetic fits in `i64`.
//!
//! Port of lib/lns_domain/class_c.ml.

const Eu868 = @import("../../../lib/lorawan/region.zig").Eu868;
const TxReservation = @import("tx_reservation.zig");
const JoinPolicy = @import("join_policy.zig");

pub const ProfileClass = enum { a, b, c };

/// Half-open interval on the device's timeline. Equal endpoints denote an
/// empty hold.
pub const Rx1Hold = struct { start: i64, stop: i64 };

pub const Eligibility = union(enum) { ineligible, held_until: i64, eligible };

/// Starts `guard_us` before `received_at_us + rx1_delay_us`. Ends one
/// committed RX1 airtime after that RX1 instant, or `default_hold_us` after
/// it when no transmission was committed.
pub fn rx1Hold(received_at_us: i64, rx1_delay_us: i64, guard_us: i64, default_hold_us: i64, rx1_airtime_us: ?i64) Rx1Hold {
    const rx1 = received_at_us + rx1_delay_us;
    return .{ .start = rx1 - guard_us, .stop = rx1 + (rx1_airtime_us orelse default_hold_us) };
}

/// Requires Class C and an accepted uplink in the current activation
/// (ADR-0015 §2.2 and TS001-1.0.4 §6.2.7 for OTAA). Returns `.held_until`
/// with the hold's end if the proposed nonempty reservation overlaps the
/// hold (TS001-1.0.4 §15).
pub fn eligibility(profile: ProfileClass, has_accepted_uplink: bool, hold: ?Rx1Hold, transmission: TxReservation.Interval) Eligibility {
    if (profile != .c or !has_accepted_uplink) return .ineligible;
    if (hold) |h| {
        if (h.start < h.stop and transmission.start < h.stop and h.start < transmission.stop) return .{ .held_until = h.stop };
    }
    return .eligible;
}

fn latestEnd(handoff_us: i64, immediate_slack_us: i64, airtime_us: i64) i64 {
    return handoff_us + (immediate_slack_us + airtime_us);
}

/// Reserves the time from handoff through immediate slack, airtime and
/// guard. The sum of those durations must be positive.
pub fn reservation(handoff_us: i64, immediate_slack_us: i64, airtime_us: i64, guard_us: i64, tag: TxReservation.Tag) TxReservation.Interval {
    return .{ .start = handoff_us, .stop = latestEnd(handoff_us, immediate_slack_us, airtime_us) + guard_us, .tag = tag };
}

/// The absolute deadline for the gateway outcome, five seconds after the
/// latest possible end of transmission.
pub fn outcomeTimeout(handoff_us: i64, immediate_slack_us: i64, airtime_us: i64) i64 {
    // ADR-0015 §2.5 step 6 sets the outcome grace period.
    return latestEnd(handoff_us, immediate_slack_us, airtime_us) + 5_000_000;
}

/// Checks application FRMPayload bytes with FPort present and empty FOpts
/// at the session's RX2 data rate.
pub fn payloadFits(payload_length: i64) bool {
    return Eu868.payloadFits(0, .without_repeater, .frm_payload, JoinPolicy.rx2.dr, payload_length);
}

// PORT STATUS
// source: lib/lns_domain/class_c.ml (+ .mli)
// status: complete
// divergences: labelled arguments are positional; the `private` hold record
//   is a plain struct.
