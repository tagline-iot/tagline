const benchmark = @import("app/outbox/benchmark.zig");

pub fn main(init: std.process.Init) !void {
    @import("os").process.ignoreBrokenPipe();
    return benchmark.main(init);
}

const std = @import("std");
