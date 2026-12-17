//! Entry point of the Thrift IDL code generator (tools/thrift_gen). Rooted
//! in src/ so the tool can import src/lib/thrift.

pub fn main(init: std.process.Init) !u8 {
    return thrift_gen.main(init);
}

const std = @import("std");
const thrift_gen = @import("tools/thrift_gen/thrift_gen.zig");
