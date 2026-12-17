//! Gateway handoff and its terminal transport outcome (LID-006, LID-007).
//!
//! Port of lib/lns_domain/attempt.ml.

const std = @import("std");

pub const Rejection = union(enum) {
    too_late,
    too_early,
    collision_packet,
    collision_beacon,
    tx_freq,
    tx_power,
    gps_unlocked,
    /// The protocol code, verbatim. Borrows the decoded message.
    unknown: []const u8,

    pub fn eql(a: Rejection, b: Rejection) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .unknown => |code| std.mem.eql(u8, code, b.unknown),
            else => true,
        };
    }
};

pub const Outcome = union(enum) {
    /// Gateway acceptance of the request.
    accepted,
    rejected: Rejection,
    timeout,

    pub fn eql(a: Outcome, b: Outcome) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .rejected => |r| r.eql(b.rejected),
            else => true,
        };
    }
};

pub const State = union(enum) {
    planned,
    submitted,
    finished: Outcome,

    pub fn eql(a: State, b: State) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .finished => |o| o.eql(b.finished),
            else => true,
        };
    }
};

pub const Event = union(enum) { submit, complete: Outcome };
pub const Error = error{IllegalTransition};

/// Only a submitted attempt can receive an outcome. A finished attempt
/// rejects duplicate outcomes, late outcomes and resubmission.
pub fn transition(state: State, event: Event) Error!State {
    // LID-007: only the first outcome for a submitted attempt takes effect.
    return switch (state) {
        .planned => switch (event) {
            .submit => .submitted,
            .complete => error.IllegalTransition,
        },
        .submitted => switch (event) {
            .complete => |outcome| .{ .finished = outcome },
            .submit => error.IllegalTransition,
        },
        .finished => error.IllegalTransition,
    };
}

// PORT STATUS
// source: lib/lns_domain/attempt.ml (+ .mli)
// status: complete
// divergences: `t` → `State`; `Unknown of string` borrows its code.
