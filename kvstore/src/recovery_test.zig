const std = @import("std");
const kvstore = @import("kvstore");

const allocator = std.heap.page_allocator;
const Io = std.Io;

/// The argument that runs `childCrash` in a re-executed copy of this
/// program.
const crash_child_flag = "--crash-child";

/// A fresh directory for the databases, removed by `main` at the end.
const Scratch = struct {
    io: Io,
    dir: []u8,

    fn init(io: Io) !Scratch {
        var random: [8]u8 = undefined;
        io.random(&random);
        const dir = try std.fmt.allocPrint(allocator, "/tmp/zig-kvstore-{x}", .{random});
        errdefer allocator.free(dir);
        try Io.Dir.cwd().createDir(io, dir, .fromMode(0o700));
        return .{ .io = io, .dir = dir };
    }

    fn deinit(self: *Scratch) void {
        Io.Dir.cwd().deleteTree(self.io, self.dir) catch {};
        allocator.free(self.dir);
    }

    fn pathFor(self: *const Scratch, name: []const u8) ![]u8 {
        return std.fmt.allocPrint(allocator, "{s}/{s}.db", .{ self.dir, name });
    }

    fn artifactExists(self: *const Scratch, path: []const u8, suffix: []const u8) bool {
        const full = std.fmt.allocPrint(allocator, "{s}{s}", .{ path, suffix }) catch return false;
        defer allocator.free(full);
        Io.Dir.cwd().access(self.io, full, .{}) catch return false;
        return true;
    }
};

/// Runs in a child process (see `crash_child_flag`): commits two writes,
/// leaves a transaction open, and dies by SIGKILL without closing.
fn childCrash(path: []const u8) noreturn {
    var store = kvstore.Store.open(allocator, path, &.{}) catch std.process.exit(10);
    store.putRaw("committed", "durable") catch std.process.exit(11);
    _ = store.increment("counter", 1) catch std.process.exit(12);
    store.exec("BEGIN IMMEDIATE;") catch std.process.exit(13);
    store.exec("INSERT INTO kvstore_entries(key,value,version,counter,expires_at_ms,updated_at_ms) VALUES ('incomplete','lost',1,NULL,NULL,0);") catch std.process.exit(14);
    // Deliberately skip Store.close: the parent must observe SQLite recovery.
    std.posix.raise(.KILL) catch {};
    std.process.exit(15);
}

fn assertRecovery(scratch: *const Scratch) !void {
    const io = scratch.io;
    const path = try scratch.pathFor("recovery");
    defer allocator.free(path);

    const self_exe = try std.process.executablePathAlloc(io, allocator);
    defer allocator.free(self_exe);
    var child = try std.process.spawn(io, .{ .argv = &.{ self_exe, crash_child_flag, path } });
    const term = try child.wait(io);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .KILL }, term);
    try std.testing.expect(scratch.artifactExists(path, "-wal"));
    try std.testing.expect(scratch.artifactExists(path, "-shm"));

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
    try std.testing.expect(!scratch.artifactExists(path, "-wal"));
    try std.testing.expect(!scratch.artifactExists(path, "-shm"));
}

fn failingMigration(_: *kvstore.Store) anyerror!void {
    return error.SyntheticFailure;
}

fn assertFailureRecovery(scratch: *const Scratch) !void {
    const path = try scratch.pathFor("faults");
    defer allocator.free(path);
    try std.testing.expectError(error.MigrationFailed, kvstore.Store.open(allocator, path, &.{.{ .version = 1, .apply = failingMigration }}));
    var store = try kvstore.Store.open(allocator, path, &.{});
    defer store.close();
    try store.putRaw("after-failure", "ok");
    try std.testing.expect(try store.exists("after-failure"));
}

fn assertTransactionFaultRollback(scratch: *const Scratch) !void {
    const path = try scratch.pathFor("transaction-fault");
    defer allocator.free(path);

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

fn assertCommitFaultRollback(scratch: *const Scratch) !void {
    const path = try scratch.pathFor("commit-fault");
    defer allocator.free(path);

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

pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.next();
    if (args.next()) |arg| {
        if (!std.mem.eql(u8, arg, crash_child_flag)) return error.InvalidArgument;
        childCrash(args.next() orelse return error.InvalidArgument);
    }

    var scratch = try Scratch.init(init.io);
    defer scratch.deinit();
    try assertRecovery(&scratch);
    try assertFailureRecovery(&scratch);
    try assertTransactionFaultRollback(&scratch);
    try assertCommitFaultRollback(&scratch);
    std.debug.print("recovery: crash/restart, WAL replay, checkpoint, transaction rollback, migration failure, and commit fault passed\n", .{});
}
