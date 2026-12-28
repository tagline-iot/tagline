//! Helpers shared by the application and the in-repo packages: a result type
//! whose errors carry data, and formatting and parsing that match the OCaml
//! code tagline was ported from. No I/O, logging or application policy.

pub const Result = @import("result.zig").Result;

pub const buffer = @import("buffer.zig");
pub const equal = @import("equal.zig");
pub const filename = @import("filename.zig");
pub const ipaddr = @import("ipaddr.zig");
pub const message = @import("message.zig");
pub const fmt = @import("fmt.zig");
pub const parse = @import("parse.zig");
pub const yojson = @import("yojson.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("result.zig");
    _ = @import("test/golden_test.zig");
}
