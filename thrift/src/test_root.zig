//! The tests of the package. They have their own root because they import
//! code generated from the test IDL, which users of the package do not need.

test {
    const std = @import("std");
    std.testing.refAllDecls(@import("root.zig"));
    _ = @import("buffer.zig");
    _ = @import("test/equal.zig");
    _ = @import("test/wire_test.zig");
    _ = @import("idl/test/thrift_idl_test.zig");
    _ = @import("gen/thrift_gen.zig");
    _ = @import("gen/test/compat_test.zig");
}
