//! Port of test/thrift_gen/fixture_values.ml: the sample value shared by the
//! thrift_gen tests (and the interop server).

const wire = @import("../../../lib/thrift/wire.zig");
pub const common = @import("thrift_gen_common").Define(wire, .{});
pub const sample = @import("thrift_gen_sample").Define(wire, .{ .common = common });

const child: sample.Child = .{ .parent = null };

pub const value: sample.Sample = .{
    .id = 0x123456789,
    .enabled = true,
    .tiny = -127,
    .short = -32000,
    .count = 123_456,
    .ratio = 0.125,
    .label = "sensor",
    .bytes = "\x00\xff",
    .payloads = &.{
        .{ .key = .Ready, .value = &.{ "", "\x00\xff" } },
        .{ .key = .Stopped, .value = &.{} },
    },
    .seen = &.{ -2, 0, 8 },
    .mode = .On,
    .empty = .{},
    .child = &child,
    .level = null,
};
