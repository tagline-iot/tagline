const std = @import("std");
const Init = @import("init.zig");
const support = @import("../store/test/support.zig");

const Concurrent = struct {
    db: []const u8,
    key: []const u8,
    err: ?anyerror = null,
    fn run(self: *Concurrent) void {
        Init.run(std.heap.page_allocator, self.db, self.key) catch |err| {
            self.err = err;
        };
    }
};

fn keyPath(tmp: *support.TempPath, buf: *[192]u8) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "{s}/operator-key/key", .{tmp.dir}, 0) catch unreachable;
}

fn readFile(path: [:0]const u8, out: []u8) !usize {
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .RDONLY }, @as(std.c.mode_t, 0));
    if (fd < 0) return error.OpenFailed;
    defer _ = std.c.close(fd);
    const n = std.c.read(fd, out.ptr, out.len);
    if (n < 0) return error.ReadFailed;
    return @intCast(n);
}

test "lns init creates private operator key and verifies idempotent rerun" {
    var tmp: support.TempPath = undefined;
    try tmp.init("cli-init");
    defer tmp.deinit();
    var path_buf: [192]u8 = undefined;
    const path = keyPath(&tmp, &path_buf);
    try Init.run(std.testing.allocator, tmp.path, path);
    var first: [128]u8 = undefined;
    const first_len = try readFile(path, &first);
    try std.testing.expect(first_len > 70);
    var st: @import("../../../lib/db/lns_storage/db.zig").Info = undefined;
    try std.testing.expect(@import("../../../lib/db/lns_storage/db.zig").statPath(path, false, &st) == null);
    try std.testing.expectEqual(@as(u32, 0o600), st.mode & 0o7777);
    try Init.run(std.testing.allocator, tmp.path, path);
    var second: [128]u8 = undefined;
    const second_len = try readFile(path, &second);
    try std.testing.expectEqual(first_len, second_len);
    try std.testing.expectEqualSlices(u8, first[0..first_len], second[0..second_len]);
}

test "lns init rejects missing and mismatched operator key files" {
    var tmp: support.TempPath = undefined;
    try tmp.init("cli-init-mismatch");
    defer tmp.deinit();
    var path_buf: [192]u8 = undefined;
    const path = keyPath(&tmp, &path_buf);
    try Init.run(std.testing.allocator, tmp.path, path);
    try std.testing.expectEqual(@as(c_int, 0), std.c.unlink(path.ptr));
    try std.testing.expectError(error.OperatorKeyFileMissing, Init.run(std.testing.allocator, tmp.path, path));
    const fd = std.c.open(path.ptr, .{ .CREAT = true, .EXCL = true, .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(fd >= 0);
    defer _ = std.c.close(fd);
    try std.testing.expectEqual(@as(isize, 9), std.c.write(fd, "tampered\n", 9));
    try std.testing.expectError(error.OperatorKeyFileMismatch, Init.run(std.testing.allocator, tmp.path, path));
}

test "lns init rejects symlinked key directory" {
    var tmp: support.TempPath = undefined;
    try tmp.init("cli-init-symlink");
    defer tmp.deinit();
    var real_buf: [192]u8 = undefined;
    const real_dir = std.fmt.bufPrintSentinel(&real_buf, "{s}/real", .{tmp.dir}, 0) catch unreachable;
    try std.testing.expectEqual(@as(c_int, 0), std.c.mkdir(real_dir.ptr, 0o700));
    var link_buf: [192]u8 = undefined;
    const link_path = std.fmt.bufPrintSentinel(&link_buf, "{s}/linked", .{tmp.dir}, 0) catch unreachable;
    try std.testing.expectEqual(@as(c_int, 0), std.c.symlink(real_dir.ptr, link_path.ptr));
    defer _ = std.c.unlink(link_path.ptr);
    var key_buf: [192]u8 = undefined;
    const key_path = std.fmt.bufPrintSentinel(&key_buf, "{s}/operator.key", .{link_path}, 0) catch unreachable;
    try std.testing.expectError(error.UnsafeKeyDirectory, Init.run(std.testing.allocator, tmp.path, key_path));
}

test "lns init rejects a private key file with no database row" {
    var tmp: support.TempPath = undefined;
    try tmp.init("cli-init-orphan");
    defer tmp.deinit();
    var dir_buf: [192]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}/operator-key", .{tmp.dir}, 0) catch unreachable;
    try std.testing.expectEqual(@as(c_int, 0), std.c.mkdir(dir.ptr, 0o700));
    var path_buf: [192]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/key", .{dir}, 0) catch unreachable;
    const fd = std.c.open(path.ptr, .{ .CREAT = true, .EXCL = true, .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(fd >= 0);
    defer _ = std.c.close(fd);
    try std.testing.expectEqual(@as(isize, 10), std.c.write(fd, "orphan-key\n", 10));
    try std.testing.expectError(error.OperatorKeyFileWithoutDatabaseKey, Init.run(std.testing.allocator, tmp.path, path));
}

test "concurrent lns init calls converge on one operator key" {
    var tmp: support.TempPath = undefined;
    try tmp.init("cli-init-concurrent");
    defer tmp.deinit();
    var path_buf: [192]u8 = undefined;
    const path = keyPath(&tmp, &path_buf);
    var first: Concurrent = .{ .db = tmp.path, .key = path };
    var second: Concurrent = .{ .db = tmp.path, .key = path };
    const t1 = try std.Thread.spawn(.{}, Concurrent.run, .{&first});
    const t2 = try std.Thread.spawn(.{}, Concurrent.run, .{&second});
    t1.join();
    t2.join();
    try std.testing.expect(first.err == null);
    try std.testing.expect(second.err == null);
    var db = try support.openDb(tmp.path);
    defer db.close();
    try std.testing.expectEqual(@as(i64, 1), try support.scalar(&db, "SELECT count(*) FROM api_keys WHERE id = 'local-dev' AND tenant_id = 'ops'", &.{}));
    try std.testing.expectEqual(@as(i64, 1), try support.scalar(&db, "SELECT count(*) FROM tenants WHERE tenant_id = 'ops'", &.{}));
}
