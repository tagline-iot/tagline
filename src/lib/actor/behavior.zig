//! Port of lib/eio_actor/behavior.ml: pure actor behaviors (ADR-0004 §5.2).
//!
//! A behavior maps the current state and one message to an explicit
//! `Transition`. It performs no I/O; effects are values of the application's
//! `Eff` type, interpreted by the runtime's `onEffect` hook. No dependency on
//! the event loop and no mutable state.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn Transition(comptime State: type, comptime Eff: type) type {
    return union(enum) {
        /// Keep running with the new state.
        @"continue": State,
        /// Keep running; the effects are interpreted in order before the
        /// next message is handled. The slice must stay valid until the next
        /// call of the behavior (it is the behavior's to own).
        continue_with: struct { state: State, effects: []const Eff },
        /// Stop normally with this reason (a lifecycle transition, not a
        /// failure). The reason must outlive the actor (normally a literal).
        stop: []const u8,

        const Self = @This();

        /// The next state, or null for `stop`.
        pub fn state(self: Self) ?State {
            return switch (self) {
                .@"continue" => |s| s,
                .continue_with => |c| c.state,
                .stop => null,
            };
        }

        /// The effects to interpret, in order; empty for continue and stop.
        pub fn effects(self: Self) []const Eff {
            return switch (self) {
                .continue_with => |c| c.effects,
                else => &.{},
            };
        }
    };
}

pub fn RunResult(comptime State: type, comptime Eff: type) type {
    return struct {
        /// `Ok final_state` or `Error reason` at the first stop.
        outcome: union(enum) { ok: State, stopped: []const u8 },
        /// Every effect produced, in order (allocated with the caller's
        /// allocator).
        effects: []Eff,
    };
}

/// `run behavior state msgs`: folds `handle(context, state, msg)` over
/// `msgs` without any runtime, for deterministic tests of state machines.
/// Stops at the first `stop` (later messages are not handled). Errors
/// returned by the behavior propagate (OCaml: exceptions propagate).
pub fn run(
    comptime State: type,
    comptime Msg: type,
    comptime Eff: type,
    gpa: Allocator,
    context: anytype,
    comptime handle: fn (@TypeOf(context), State, Msg) anyerror!Transition(State, Eff),
    initial: State,
    msgs: []const Msg,
) anyerror!RunResult(State, Eff) {
    var effects: std.ArrayList(Eff) = .empty;
    errdefer effects.deinit(gpa);
    var state = initial;
    for (msgs) |msg| {
        switch (try handle(context, state, msg)) {
            .@"continue" => |s| state = s,
            .continue_with => |c| {
                try effects.appendSlice(gpa, c.effects);
                state = c.state;
            },
            .stop => |reason| return .{ .outcome = .{ .stopped = reason }, .effects = try effects.toOwnedSlice(gpa) },
        }
    }
    return .{ .outcome = .{ .ok = state }, .effects = try effects.toOwnedSlice(gpa) };
}

// PORT STATUS
// source: lib/eio_actor/behavior.ml
// status: complete
// deviations: a behavior is `fn (context, State, Msg) anyerror!Transition`
//   (closure → explicit context); `run` returns effects in a caller-owned
//   slice; exceptions → Zig errors.
