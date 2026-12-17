//! Port of test/eio_actor/behavior_test.ml: the ADR §5.4 counter.

const std = @import("std");
const testing = std.testing;
const B = @import("../behavior.zig");

const Command = enum { increment, decrement, get, stop };
const Effect = union(enum) { reply: i64 };
const T = B.Transition(i64, Effect);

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

test "loop_actor behavior" {
    var c: Counter = .{};
    try testing.expectEqual(@as(?i64, 2), (try c.handle(1, .increment)).state());
    try testing.expectEqual(@as(usize, 0), (try c.handle(1, .increment)).effects().len);
    try testing.expectEqualSlices(Effect, &.{.{ .reply = 3 }}, (try c.handle(3, .get)).effects());
    try testing.expectEqual(@as(?i64, null), (try c.handle(3, .stop)).state());
    try testing.expectEqualStrings("requested", (try c.handle(3, .stop)).stop);

    const gpa = testing.allocator;
    const r1 = try B.run(i64, Command, Effect, gpa, &c, Counter.handle, 0, &.{ .increment, .get, .increment, .increment, .get, .decrement });
    defer gpa.free(r1.effects);
    try testing.expectEqual(@as(i64, 2), r1.outcome.ok);
    try testing.expectEqualSlices(Effect, &.{ .{ .reply = 1 }, .{ .reply = 3 } }, r1.effects);

    const r2 = try B.run(i64, Command, Effect, gpa, &c, Counter.handle, 0, &.{ .increment, .get, .stop, .increment, .get });
    defer gpa.free(r2.effects);
    try testing.expectEqualStrings("requested", r2.outcome.stopped);
    try testing.expectEqualSlices(Effect, &.{.{ .reply = 1 }}, r2.effects);

    const r3 = try B.run(i64, Command, Effect, gpa, &c, Counter.handle, 5, &.{});
    defer gpa.free(r3.effects);
    try testing.expectEqual(@as(i64, 5), r3.outcome.ok);

    const Boom = struct {
        fn handle(_: void, _: i64, _: void) anyerror!B.Transition(i64, void) {
            return error.Boom;
        }
    };
    try testing.expectError(error.Boom, B.run(i64, void, void, gpa, {}, Boom.handle, 0, &.{{}}));
}
