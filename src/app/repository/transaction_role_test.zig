const std = @import("std");
const db_mod = @import("../../lib/db.zig");
const app_transaction = @import("transaction.zig");

test "transaction role rejects operations after commit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "role.db" });
    defer std.testing.allocator.free(path);
    var store = try db_mod.KvStore.open(std.testing.allocator, path, &.{});
    defer store.close();
    var transaction = try app_transaction.Transaction.begin(&store);
    try transaction.commit();
    try std.testing.expectError(error.TransactionNotActive, transaction.insert(.{ .key = "tenant/a/fixture/one", .kind = "fixture", .tenant_id = "a", .schema_version = 2, .payload = "{}" }));
}
