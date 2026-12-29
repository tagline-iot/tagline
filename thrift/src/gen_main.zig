//! Entry point of the Thrift IDL code generator (gen/thrift_gen.zig). Rooted
//! in src/ so the generator can import idl.zig.

pub fn main(init: std.process.Init) !u8 {
    return thrift_gen.main(init);
}

const std = @import("std");
const thrift_gen = @import("gen/thrift_gen.zig");
