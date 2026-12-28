//! `lns init`: safely create or verify the local operator credential.
const std = @import("std");
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const api_key = @import("../rpc/api_key.zig");
const SecretHash = @import("../rpc/secret_hash.zig");
const filename = @import("compat").filename;
const storage_db = @import("../../../lib/db/lns_storage/db.zig");
const Allocator = std.mem.Allocator;
extern "c" fn flock(fd: c_int, operation: c_int) c_int;
const lock_exclusive = 2;

pub fn message(err: anyerror) []const u8 {
    return switch (err) {
        error.UnsafeDirectoryPath => "operator key path must not traverse symlinks",
        error.UnsafeKeyDirectory => "operator key directory must be owned by the current user with mode 0700",
        error.UnsafeKeyFile => "operator key file must be a regular, private file with mode 0600",
        error.OperatorKeyFileMismatch => "operator key file does not match the database",
        error.OperatorKeyFileMissing => "operator key exists in the database but its file is missing",
        error.OperatorKeyFileWithoutDatabaseKey => "operator key file already exists without a matching database key",
        else => @errorName(err),
    };
}

const Random = struct {
    pub fn bytes(_: @This(), arena: Allocator, n: usize) Allocator.Error![]u8 {
        const out = try arena.alloc(u8, n);
        std.c.arc4random_buf(out.ptr, out.len);
        return out;
    }
};

fn zpath(arena: Allocator, path: []const u8) Allocator.Error![:0]const u8 {
    return std.mem.concatWithSentinel(arena, u8, &.{path}, 0);
}

fn checkAncestors(arena: Allocator, path: []const u8) anyerror!void {
    const parent = filename.dirname(path);
    if (!std.mem.eql(u8, parent, path)) try checkAncestors(arena, parent);
    var st: storage_db.Info = undefined;
    const z = try zpath(arena, path);
    if (storage_db.statPath(z, false, &st) != null or !st.isDir()) return error.UnsafeDirectoryPath;
}

fn prepareDirectory(arena: Allocator, dir: []const u8) anyerror!void {
    try checkAncestors(arena, filename.dirname(dir));
    const z = try zpath(arena, dir);
    if (std.c.mkdir(z, 0o700) != 0 and std.c._errno().* != @backingInt(std.c.E.EXIST)) return error.KeyDirectoryCreate;
    var st: storage_db.Info = undefined;
    if (storage_db.statPath(z, false, &st) != null or !st.isDir() or st.uid != std.c.getuid() or st.mode & 0o7777 != 0o700) return error.UnsafeKeyDirectory;
}

fn lockInitialization(arena: Allocator, dir: []const u8) !c_int {
    const path = try std.mem.concat(arena, u8, &.{ dir, "/.operator-key.lock" });
    const z = try zpath(arena, path);
    const fd = std.c.open(z, .{ .CREAT = true, .ACCMODE = .RDWR, .CLOEXEC = true, .NOFOLLOW = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.InitLockOpen;
    errdefer _ = std.c.close(fd);
    var st: storage_db.Info = undefined;
    if (storage_db.statPath(z, false, &st) != null or !st.isReg() or st.uid != std.c.getuid() or st.mode & 0o7777 != 0o600 or st.nlink != 1) return error.UnsafeInitLock;
    if (flock(fd, lock_exclusive) != 0) return error.InitLockAcquire;
    return fd;
}

const FileStat = struct { mode: u32, uid: u32, nlink: u32 };
fn inspectFile(arena: Allocator, path: []const u8) anyerror!?FileStat {
    var st: storage_db.Info = undefined;
    const z = try zpath(arena, path);
    if (storage_db.statPath(z, false, &st)) |e| return if (e == .NOENT) null else error.KeyFileStat;
    if (!st.isReg() or st.uid != std.c.getuid() or st.mode & 0o7777 != 0o600 or st.nlink != 1) return error.UnsafeKeyFile;
    return .{ .mode = st.mode, .uid = st.uid, .nlink = st.nlink };
}

fn queryVerifier(db: *Store.T, arena: Allocator) !?[]const u8 {
    var rows = try db.query("SELECT secret_hash FROM api_keys WHERE id = 'local-dev' AND tenant_id = 'ops'", &.{});
    defer rows.deinit();
    if (!try rows.next()) return null;
    const data = rows.columnData(0);
    const encoded = switch (data) {
        .blob => |b| try arena.dupe(u8, b),
        else => return error.InvalidKeyVerifier,
    };
    if (try rows.next()) return error.DuplicateKeyVerifier;
    return encoded;
}

fn fileMatches(arena: Allocator, path: []const u8, encoded: []const u8) !bool {
    const z = try zpath(arena, path);
    const fd = std.c.open(z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true }, @as(std.c.mode_t, 0));
    if (fd < 0) return error.KeyFileOpen;
    defer _ = std.c.close(fd);
    var st: storage_db.Info = undefined;
    // Re-check after open to reject a path swapped between lstat and open.
    if (storage_db.statPath(z, false, &st) != null or !st.isReg() or st.uid != std.c.getuid() or st.mode & 0o7777 != 0o600 or st.nlink != 1) return error.UnsafeKeyFile;
    var buf: [api_key.max_length + 2]u8 = undefined;
    const n = std.c.read(fd, &buf, buf.len);
    if (n < 0 or n == buf.len) return false;
    const token = std.mem.trim(u8, buf[0..@intCast(n)], " \t\r\n");
    const parsed_key = api_key.parse(token) orelse return false;
    if (!parsed_key.id.eql(try Domain.ResourceId.ofString("local-dev"))) return false;
    const verifier = SecretHash.parse(.api_key, encoded) orelse return false;
    const digest = try SecretHash.derive(verifier.iterations, &verifier.salt, token);
    return verifier.matches(&digest);
}

fn writeAll(fd: c_int, data: []const u8) !void {
    var off: usize = 0;
    while (off < data.len) {
        const n = std.c.write(fd, data[off..].ptr, data.len - off);
        if (n <= 0) return error.KeyFileWrite;
        off += @intCast(n);
    }
}

fn publish(arena: Allocator, path: []const u8, token: []const u8) !void {
    const dir = filename.dirname(path);
    var attempts: usize = 0;
    while (attempts < 16) : (attempts += 1) {
        var nonce: [8]u8 = undefined;
        std.c.arc4random_buf(&nonce, nonce.len);
        const tmp_name = try std.fmt.allocPrint(arena, ".operator-key-{x}.tmp", .{nonce});
        const tmp_path = try std.mem.concat(arena, u8, &.{ dir, "/", tmp_name });
        const tmp_z = try zpath(arena, tmp_path);
        const fd = std.c.open(tmp_z, .{ .CREAT = true, .EXCL = true, .ACCMODE = .WRONLY, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
        if (fd < 0) continue;
        defer _ = std.c.close(fd);
        var linked = false;
        defer {
            if (!linked) _ = std.c.unlink(tmp_z);
        }
        try writeAll(fd, token);
        try writeAll(fd, "\n");
        if (std.c.fsync(fd) != 0) return error.KeyFileSync;
        const dest_z = try zpath(arena, path);
        if (std.c.link(tmp_z, dest_z) != 0) return error.KeyFilePublish;
        linked = true;
        _ = std.c.unlink(tmp_z);
        const dir_z = try zpath(arena, dir);
        const dfd = std.c.open(dir_z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, @as(std.c.mode_t, 0));
        if (dfd >= 0) {
            defer _ = std.c.close(dfd);
            if (std.c.fsync(dfd) != 0) {
                _ = std.c.unlink(dest_z);
                return error.KeyDirectorySync;
            }
        }
        return;
    }
    return error.KeyFileTempCreate;
}

pub fn run(gpa: Allocator, db_path: []const u8, key_path: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tenant = try Domain.TenantId.ofString("ops");
    const id = try Domain.ResourceId.ofString("local-dev");
    const key_dir = filename.dirname(key_path);
    try prepareDirectory(arena, key_dir);
    const lock_fd = try lockInitialization(arena, key_dir);
    defer _ = std.c.close(lock_fd);
    const file = try inspectFile(arena, key_path);
    var opened = Store.openDb(gpa, db_path);
    var db = switch (opened) {
        .ok => |*v| v,
        .err => return error.DatabaseOpen,
    };
    defer db.close();
    const encoded = try queryVerifier(db, arena);
    if (encoded) |existing| {
        if (file) |stat| {
            _ = stat;
            if (try fileMatches(arena, key_path, existing)) return;
            return error.OperatorKeyFileMismatch;
        }
        return error.OperatorKeyFileMissing;
    }
    if (file != null) return error.OperatorKeyFileWithoutDatabaseKey;

    const random = Random{};
    const key = try api_key.generate(arena, random, id);
    var salt: [SecretHash.salt_bytes]u8 = undefined;
    std.c.arc4random_buf(&salt, salt.len);
    const digest = try SecretHash.derive(SecretHash.default_iterations, &salt, key.token);
    const verifier = try SecretHash.Verifier.make(.api_key, SecretHash.default_iterations, &salt, &digest);
    const encoded_new = try verifier.encode(arena);
    const context: Store.Management.Context = .{ .key_id = id, .request_id = "lns-init", .correlation_id = try Domain.CorrelationId.ofInt64(1), .now_ms = 1 };
    switch (Store.Tenant.get(db, arena, tenant, tenant)) {
        .ok => {},
        .err => |e| switch (e) {
            .not_found => switch (Store.Tenant.create(db, arena, tenant, context, null, .{ .name = "Local development operators", .enabled = true })) {
                .ok => {},
                .err => return error.TenantCreate,
            },
            else => return error.TenantLookup,
        },
    }
    const created = switch (Store.ApiKeys.create(db, arena, tenant, context, null, id, .{ .user_id = null, .name = "Local development operator", .key_prefix = try api_key.keyPrefix(arena, id), .secret_hash = encoded_new, .scopes_json = "[\"operator\"]", .expires_at = null })) {
        .ok => |value| value,
        .err => return error.ApiKeyCreate,
    };
    publish(arena, key_path, key.token) catch |err| {
        _ = Store.ApiKeys.delete(db, arena, tenant, context, id, created.revision);
        return err;
    };
}

const support = @import("../store/test/support.zig");

const runInit = run;

const Concurrent = struct {
    db: []const u8,
    key: []const u8,
    err: ?anyerror = null,
    fn run(self: *Concurrent) void {
        runInit(std.heap.page_allocator, self.db, self.key) catch |err| {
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
    try run(std.testing.allocator, tmp.path, path);
    var first: [128]u8 = undefined;
    const first_len = try readFile(path, &first);
    try std.testing.expect(first_len > 70);
    var st: @import("../../../lib/db/lns_storage/db.zig").Info = undefined;
    try std.testing.expect(@import("../../../lib/db/lns_storage/db.zig").statPath(path, false, &st) == null);
    try std.testing.expectEqual(@as(u32, 0o600), st.mode & 0o7777);
    try run(std.testing.allocator, tmp.path, path);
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
    try run(std.testing.allocator, tmp.path, path);
    try std.testing.expectEqual(@as(c_int, 0), std.c.unlink(path.ptr));
    try std.testing.expectError(error.OperatorKeyFileMissing, run(std.testing.allocator, tmp.path, path));
    const fd = std.c.open(path.ptr, .{ .CREAT = true, .EXCL = true, .ACCMODE = .WRONLY }, @as(std.c.mode_t, 0o600));
    try std.testing.expect(fd >= 0);
    defer _ = std.c.close(fd);
    try std.testing.expectEqual(@as(isize, 9), std.c.write(fd, "tampered\n", 9));
    try std.testing.expectError(error.OperatorKeyFileMismatch, run(std.testing.allocator, tmp.path, path));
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
    try std.testing.expectError(error.UnsafeKeyDirectory, run(std.testing.allocator, tmp.path, key_path));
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
    try std.testing.expectError(error.OperatorKeyFileWithoutDatabaseKey, run(std.testing.allocator, tmp.path, path));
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
