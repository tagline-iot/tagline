const std = @import("std");
const kvstore = @import("kvstore");

test "public root exports compile with SQLite FFI" {
    try std.testing.expectEqualStrings("zig-kvstore", kvstore.package_name);
    try std.testing.expectEqualStrings("0.1.0", kvstore.package_version);
    try std.testing.expect(kvstore.Store == kvstore.Store);
    try std.testing.expect(kvstore.sqliteVersion()[0] != 0);
}
