//! Entry point of the thrift_gen interop server (test/thrift_gen). Rooted in
//! src/ so it can import src/lib/thrift.

pub fn main(init: std.process.Init) !u8 {
    @import("uv").ignoreBrokenPipe();
    return interop_server.main(init);
}

const std = @import("std");
const interop_server = @import("tools/thrift_gen/test/interop_server.zig");
