//! Entry point of the thrift_gen interop server (gen/test/interop_server.zig).
//! Rooted in src/ so the server can import the wire and the transport.

pub fn main(init: std.process.Init) !u8 {
    @import("uv").ignoreBrokenPipe();
    return interop_server.main(init);
}

const std = @import("std");
const interop_server = @import("gen/test/interop_server.zig");
