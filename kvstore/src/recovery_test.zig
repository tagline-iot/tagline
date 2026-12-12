const std = @import("std");
const kvstore = @import("kvstore");

const allocator = std.heap.page_allocator;

fn pathFor(name: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "/tmp/zig-kvstore-{d}-{s}.db", .{ std.c.getpid(), name });
}

fn removeArtifacts(path: []const u8) void {
    const path_z = allocator.dupeSentinel(u8, path, 0) catch return;
    defer allocator.free(path_z);
    _ = std.c.unlink(path_z.ptr);
    const wal = std.fmt.allocPrint(allocator, "{s}-wal", .{path}) catch return;
    defer allocator.free(wal);
    const wal_z = allocator.dupeSentinel(u8, wal, 0) catch return;
    defer allocator.free(wal_z);
    _ = std.c.unlink(wal_z.ptr);
    const shm = std.fmt.allocPrint(allocator, "{s}-shm", .{path}) catch return;
    defer allocator.free(shm);
    const shm_z = allocator.dupeSentinel(u8, shm, 0) catch return;
    defer allocator.free(shm_z);
    _ = std.c.unlink(shm_z.ptr);
}

fn artifactExists(path: []const u8, suffix: []const u8) bool {
    const full = std.fmt.allocPrint(allocator, "{s}{s}", .{ path, suffix }) catch return false;
    defer allocator.free(full);
    const full_z = allocator.dupeSentinel(u8, full, 0) catch return false;
    defer allocator.free(full_z);
    return std.c.access(full_z.ptr, 0) == 0;
}

fn childCrash(path: []const u8) noreturn {
    var store = kvstore.Store.open(allocator, path, &.{}) catch std.c.exit(10);
    store.putRaw("committed", "durable") catch std.c.exit(11);
    _ = store.increment("counter", 1) catch std.c.exit(12);
    store.exec("BEGIN IMMEDIATE;") catch std.c.exit(13);
    store.exec("INSERT INTO kvstore_entries(key,value,version,counter,expires_at_ms,updated_at_ms) VALUES ('incomplete','lost',1,NULL,NULL,0);") catch std.c.exit(14);
    // Deliberately skip Store.close: the parent must observe SQLite recovery.
    _ = std.c.kill(std.c.getpid(), .KILL);
    std.c.exit(15);
    unreachable;
}

fn assertRecovery() !void {
    const path = try pathFor("recovery");
    defer allocator.free(path);
    removeArtifacts(path);
    defer removeArtifacts(path);

    const pid = std.c.fork();
    if (pid == 0) childCrash(path);
    var status: c_int = 0;
    _ = std.c.waitpid(pid, &status, 0);
    try std.testing.expectEqual(@as(c_int, 9), status & 0x7f);
    try std.testing.expect(artifactExists(path, "-wal"));
    try std.testing.expect(artifactExists(path, "-shm"));

    var store = try kvstore.Store.open(allocator, path, &.{});
    try std.testing.expect(try store.exists("committed"));
    const value = (try store.getRaw(allocator, "committed")) orelse return error.TestUnexpectedResult;
    defer allocator.free(value);
    try std.testing.expectEqualStrings("durable", value);
    try std.testing.expectEqual(@as(?u64, 1), try store.version("committed"));
    try std.testing.expectEqual(@as(?u64, 1), try store.version("counter"));
    const counter = (try store.getRaw(allocator, "counter")) orelse return error.TestUnexpectedResult;
    defer allocator.free(counter);
    try std.testing.expectEqual(@as(usize, 8), counter.len);
    try std.testing.expectEqual(@as(i64, 1), std.mem.readInt(i64, counter[0..8], .big));
    try std.testing.expect(!(try store.exists("incomplete")));
    try store.exec("PRAGMA wal_checkpoint(TRUNCATE);");
    store.close();
    try std.testing.expectError(error.Sqlite, store.exec("SELECT 1;"));
    try std.testing.expect(!artifactExists(path, "-wal"));
    try std.testing.expect(!artifactExists(path, "-shm"));
}

fn failingMigration(_: *kvstore.Store) anyerror!void {
    return error.SyntheticFailure;
}

fn assertFailureRecovery() !void {
    const path = try pathFor("faults");
    defer allocator.free(path);
    removeArtifacts(path);
    defer removeArtifacts(path);
    try std.testing.expectError(error.MigrationFailed, kvstore.Store.open(allocator, path, &.{.{ .version = 1, .apply = failingMigration }}));
    var store = try kvstore.Store.open(allocator, path, &.{});
    defer store.close();
    try store.putRaw("after-failure", "ok");
    try std.testing.expect(try store.exists("after-failure"));
}

fn assertTransactionFaultRollback() !void {
    const path = try pathFor("transaction-fault");
    defer allocator.free(path);
    removeArtifacts(path);
    defer removeArtifacts(path);

    var store = try kvstore.Store.open(allocator, path, &.{});
    try std.testing.expectError(error.CasMismatch, store.applyBatch(&.{
        .{ .put = .{ .key = "must-rollback", .value = "not-durable" } },
        .{ .compare_and_swap = .{ .key = "missing", .expected_version = 1, .value = "fail" } },
    }));
    try std.testing.expect(!(try store.exists("must-rollback")));
    store.close();

    var reopened = try kvstore.Store.open(allocator, path, &.{});
    defer reopened.close();
    try std.testing.expect(!(try reopened.exists("must-rollback")));
}

const CommitFault = struct {
    calls: usize = 0,

    fn inject(context: ?*anyopaque, point: kvstore.FaultPoint) kvstore.Error!void {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        if (point == .commit) {
            self.calls += 1;
            return error.FaultInjected;
        }
    }
};

fn assertCommitFaultRollback() !void {
    const path = try pathFor("commit-fault");
    defer allocator.free(path);
    removeArtifacts(path);
    defer removeArtifacts(path);

    var fault = CommitFault{};
    var store = try kvstore.Store.openWithFaultHook(allocator, path, &.{}, CommitFault.inject, &fault);
    try std.testing.expectError(error.FaultInjected, store.putRaw("not-committed", "value"));
    try std.testing.expectEqual(@as(usize, 1), fault.calls);
    try std.testing.expect(!(try store.exists("not-committed")));
    store.close();

    var reopened = try kvstore.Store.open(allocator, path, &.{});
    defer reopened.close();
    try std.testing.expect(!(try reopened.exists("not-committed")));
}

pub fn main() !void {
    try assertRecovery();
    try assertFailureRecovery();
    try assertTransactionFaultRollback();
    try assertCommitFaultRollback();
    std.debug.print("recovery: crash/restart, WAL replay, checkpoint, transaction rollback, migration failure, and commit fault passed\n", .{});
}
