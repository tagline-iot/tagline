//! Downlink lifecycle and counter commitment (LID-006, ADR-0006 §8.3).
//!
//! Port of lib/lns_domain/downlink_queue.ml.

pub const Status = enum {
    queued,
    claimed,
    scheduled,
    sent,
    acknowledged,
    failed,
    expired,
    cancelled,
};

pub const Event = union(enum) {
    claim,
    schedule: i64,
    send,
    acknowledge,
    fail,
    expire,
    cancel,
};

pub const Error = error{ IllegalTransition, InvalidCounter };

const DownlinkQueue = @This();

status: Status,
/// The committed unsigned 32-bit frame counter, retained in every later
/// state.
consumed_counter: ?i64,

pub const queued: DownlinkQueue = .{ .status = .queued, .consumed_counter = null };

/// The normal sequence is claim, schedule, send, acknowledge. Expiry and
/// cancellation are allowed in any active state. Failure is allowed after
/// claim, including a missed RX1 before scheduling. Sending records
/// handoff, and acknowledgement records gateway acceptance. Terminal states
/// reject every event.
pub fn transition(self: DownlinkQueue, event: Event) Error!DownlinkQueue {
    // LID-006 and ADR-0006 §8.3: scheduling commits the counter before
    // handoff.
    const next: Status = switch (self.status) {
        .acknowledged, .failed, .expired, .cancelled => return error.IllegalTransition,
        .queued => switch (event) {
            .claim => .claimed,
            .expire => .expired,
            .cancel => .cancelled,
            .schedule, .send, .acknowledge, .fail => return error.IllegalTransition,
        },
        .claimed => switch (event) {
            .schedule => |counter| {
                if (counter < 0 or counter > 0xffff_ffff) return error.InvalidCounter;
                return .{ .status = .scheduled, .consumed_counter = counter };
            },
            .fail => .failed,
            .expire => .expired,
            .cancel => .cancelled,
            .claim, .send, .acknowledge => return error.IllegalTransition,
        },
        .scheduled => switch (event) {
            .send => .sent,
            .fail => .failed,
            .expire => .expired,
            .cancel => .cancelled,
            .claim, .schedule, .acknowledge => return error.IllegalTransition,
        },
        .sent => switch (event) {
            .acknowledge => .acknowledged,
            .fail => .failed,
            .expire => .expired,
            .cancel => .cancelled,
            .claim, .schedule, .send => return error.IllegalTransition,
        },
    };
    return .{ .status = next, .consumed_counter = self.consumed_counter };
}

// PORT STATUS
// source: lib/lns_domain/downlink_queue.ml (+ .mli)
// status: complete
// divergences: the abstract `t` is a plain struct (`status`,
//   `consumed_counter` are fields instead of accessors).
