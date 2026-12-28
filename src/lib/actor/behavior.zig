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

// Port of test/eio_actor/behavior_test.ml: the ADR §5.4 counter.
const testing = std.testing;
const Command = enum { increment, decrement, get, stop };
const Effect = union(enum) { reply: i64 };
const T = Transition(i64, Effect);

const Counter = struct {
    buf: [1]Effect = undefined,
    fn handle(self: *Counter, state: i64, msg: Command) anyerror!T {
        return switch (msg) {
            .increment => .{ .@"continue" = state + 1 },
            .decrement => .{ .@"continue" = state - 1 },
            .get => blk: {
                self.buf[0] = .{ .reply = state };
                break :blk .{ .continue_with = .{ .state = state, .effects = &self.buf } };
            },
            .stop => .{ .stop = "requested" },
        };
    }
};

test "actor behavior" {
    var c: Counter = .{};
    try testing.expectEqual(@as(?i64, 2), (try c.handle(1, .increment)).state());
    try testing.expectEqual(@as(usize, 0), (try c.handle(1, .increment)).effects().len);
    try testing.expectEqualSlices(Effect, &.{.{ .reply = 3 }}, (try c.handle(3, .get)).effects());
    try testing.expectEqual(@as(?i64, null), (try c.handle(3, .stop)).state());
    try testing.expectEqualStrings("requested", (try c.handle(3, .stop)).stop);

    const gpa = testing.allocator;
    const r1 = try run(i64, Command, Effect, gpa, &c, Counter.handle, 0, &.{ .increment, .get, .increment, .increment, .get, .decrement });
    defer gpa.free(r1.effects);
    try testing.expectEqual(@as(i64, 2), r1.outcome.ok);
    try testing.expectEqualSlices(Effect, &.{ .{ .reply = 1 }, .{ .reply = 3 } }, r1.effects);

    const r2 = try run(i64, Command, Effect, gpa, &c, Counter.handle, 0, &.{ .increment, .get, .stop, .increment, .get });
    defer gpa.free(r2.effects);
    try testing.expectEqualStrings("requested", r2.outcome.stopped);
    try testing.expectEqualSlices(Effect, &.{.{ .reply = 1 }}, r2.effects);

    const r3 = try run(i64, Command, Effect, gpa, &c, Counter.handle, 5, &.{});
    defer gpa.free(r3.effects);
    try testing.expectEqual(@as(i64, 5), r3.outcome.ok);

    const Boom = struct {
        fn handle(_: void, _: i64, _: void) anyerror!Transition(i64, void) {
            return error.Boom;
        }
    };
    try testing.expectError(error.Boom, run(i64, void, void, gpa, {}, Boom.handle, 0, &.{{}}));
}
