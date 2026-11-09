const std = @import("std");
const kvstore = @import("kvstore");

test "public root exports compile with SQLite FFI" {
    try std.testing.expectEqualStrings("zig-kvstore", kvstore.package_name);
    try std.testing.expectEqualStrings("0.1.0", kvstore.package_version);
    try std.testing.expect(kvstore.Store == kvstore.Store);
    try std.testing.expect(kvstore.sqliteVersion()[0] != 0);
}

test "public CRUD API owns reads, copies writes, and preserves binary keys" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "public-crud.db" });
    defer std.testing.allocator.free(path);

    var store = try kvstore.Store.open(std.testing.allocator, path, &.{});
    defer store.close();

    var mutable_key = [_]u8{ 0, 0xff, 0x01, 0x80 };
    var mutable_value = [_]u8{ 0x00, 0xfe, 0x02, 0x80 };
    try store.put(&mutable_key, &mutable_value);
    @memset(&mutable_value, 0xaa);
    try std.testing.expect(try store.exists(&mutable_key));
    const copied = (try store.get(std.testing.allocator, &mutable_key)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(copied);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x00, 0xfe, 0x02, 0x80 }, copied);

    mutable_key[0] = 0x7f;
    try std.testing.expect(!(try store.exists(&mutable_key)));
    try std.testing.expect(try store.exists(&[_]u8{ 0, 0xff, 0x01, 0x80 }));

    var too_small_storage: [1]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&too_small_storage);
    try std.testing.expectError(error.Sqlite, store.get(fixed.allocator(), &[_]u8{ 0, 0xff, 0x01, 0x80 }));
    try std.testing.expect(try store.exists(&[_]u8{ 0, 0xff, 0x01, 0x80 }));
}

test "public CRUD operations after close retain stable error behavior" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "closed-crud.db" });
    defer std.testing.allocator.free(path);

    var store = try kvstore.Store.open(std.testing.allocator, path, &.{});
    store.close();
    try std.testing.expectError(error.Sqlite, store.put(&[_]u8{1}, &[_]u8{2}));
    try std.testing.expectError(error.Sqlite, store.get(std.testing.allocator, &[_]u8{1}));
    try std.testing.expectError(error.Sqlite, store.delete(&[_]u8{1}));
    try std.testing.expectError(error.Sqlite, store.exists(&[_]u8{1}));
}
