//! `lns init`: safely create or verify the local operator credential.
const std = @import("std");
const os = @import("os").process;
const randomBytes = @import("os").randomBytes;
const Store = @import("../store.zig");
const Domain = @import("../domain.zig");
const api_key = @import("../rpc/api_key.zig");
const SecretHash = @import("../rpc/secret_hash.zig");
const filename = @import("compat").filename;
const fs = @import("os").fs;
const Allocator = std.mem.Allocator;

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
        randomBytes(out);
        return out;
    }
};

/// `lstat`, or null when the path cannot be inspected.
fn lstat(path: []const u8) ?fs.Stat {
    return fs.stat(path, .{ .follow_symlinks = false }) catch null;
}

/// A regular file of this user with mode 0600 and no other links.
fn isPrivateFile(st: fs.Stat) bool {
    return st.isReg() and st.uid == os.uid() and st.permissions() == 0o600 and st.nlink == 1;
}

fn checkAncestors(path: []const u8) anyerror!void {
    const parent = filename.dirname(path);
    if (!std.mem.eql(u8, parent, path)) try checkAncestors(parent);
    const st = lstat(path) orelse return error.UnsafeDirectoryPath;
    if (!st.isDir()) return error.UnsafeDirectoryPath;
}

fn prepareDirectory(dir: []const u8) anyerror!void {
    try checkAncestors(filename.dirname(dir));
    fs.mkdir(dir, 0o700) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return error.KeyDirectoryCreate,
    };
    const st = lstat(dir) orelse return error.UnsafeKeyDirectory;
    if (!st.isDir() or st.uid != os.uid() or st.permissions() != 0o700) return error.UnsafeKeyDirectory;
}

fn lockInitialization(arena: Allocator, dir: []const u8) !fs.File {
    const path = try std.mem.concat(arena, u8, &.{ dir, "/.operator-key.lock" });
    const file = fs.open(path, .{ .access = .read_write, .create = true, .follow_symlinks = false, .mode = 0o600 }) catch return error.InitLockOpen;
    errdefer file.close();
    const st = lstat(path) orelse return error.UnsafeInitLock;
    if (!isPrivateFile(st)) return error.UnsafeInitLock;
    os.flockExclusive(file.fd) catch return error.InitLockAcquire;
    return file;
}

fn inspectFile(path: []const u8) anyerror!?fs.Stat {
    const st = fs.stat(path, .{ .follow_symlinks = false }) catch |err| return switch (err) {
        error.FileNotFound => null,
        else => error.KeyFileStat,
    };
    if (!isPrivateFile(st)) return error.UnsafeKeyFile;
    return st;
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

fn fileMatches(path: []const u8, encoded: []const u8) !bool {
    const file = fs.open(path, .{ .nonblocking = true }) catch return error.KeyFileOpen;
    defer file.close();
    // Re-check after open to reject a path swapped between lstat and open.
    const st = lstat(path) orelse return error.UnsafeKeyFile;
    if (!isPrivateFile(st)) return error.UnsafeKeyFile;
    var buf: [api_key.max_length + 2]u8 = undefined;
    const n = file.read(&buf) catch return false;
    if (n == buf.len) return false;
    const token = std.mem.trim(u8, buf[0..n], " \t\r\n");
    const parsed_key = api_key.parse(token) orelse return false;
    if (!parsed_key.id.eql(try Domain.ResourceId.ofString("local-dev"))) return false;
    const verifier = SecretHash.parse(.api_key, encoded) orelse return false;
    const digest = try SecretHash.derive(verifier.iterations, &verifier.salt, token);
    return verifier.matches(&digest);
}

/// Removes `path`, a file that holds the operator key. One already gone is
/// fine. Any other failure leaves the key in a place it should not be, so
/// it is reported on stderr for the operator to remove by hand.
fn removeKeyCopy(path: []const u8) void {
    fs.unlink(path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => {
            var buffer: [512]u8 = undefined;
            os.writeBestEffort(os.stderr, std.fmt.bufPrint(&buffer, "lns init: warning: cannot remove {s}, which holds the operator key ({s}); remove it by hand\n", .{ path, @errorName(err) }) catch "lns init: warning: cannot remove a file that holds the operator key; check the key directory\n");
        },
    };
}

fn publish(arena: Allocator, path: []const u8, token: []const u8) !void {
    const dir = filename.dirname(path);
    var attempts: usize = 0;
    while (attempts < 16) : (attempts += 1) {
        var nonce: [8]u8 = undefined;
        randomBytes(&nonce);
        const tmp_name = try std.fmt.allocPrint(arena, ".operator-key-{x}.tmp", .{nonce});
        const tmp_path = try std.mem.concat(arena, u8, &.{ dir, "/", tmp_name });
        const file = fs.open(tmp_path, .{ .access = .write_only, .create = true, .exclusive = true, .mode = 0o600 }) catch continue;
        defer file.close();
        var linked = false;
        defer {
            if (!linked) removeKeyCopy(tmp_path);
        }
        file.writeAll(token) catch return error.KeyFileWrite;
        file.writeAll("\n") catch return error.KeyFileWrite;
        file.sync() catch return error.KeyFileSync;
        fs.link(tmp_path, path) catch return error.KeyFilePublish;
        linked = true;
        removeKeyCopy(tmp_path);
        if (fs.open(dir, .{ .directory = true })) |dir_file| {
            defer dir_file.close();
            dir_file.sync() catch {
                removeKeyCopy(path);
                return error.KeyDirectorySync;
            };
        } else |_| {}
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
    try prepareDirectory(key_dir);
    const lock = try lockInitialization(arena, key_dir);
    defer lock.close();
    const file = try inspectFile(key_path);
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
            if (try fileMatches(key_path, existing)) return;
            return error.OperatorKeyFileMismatch;
        }
        return error.OperatorKeyFileMissing;
    }
    if (file != null) return error.OperatorKeyFileWithoutDatabaseKey;

    const random = Random{};
    const key = try api_key.generate(arena, random, id);
    var salt: [SecretHash.salt_bytes]u8 = undefined;
    randomBytes(&salt);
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
    return (try fs.readFile(path, out, .{})).len;
}

/// Creates `path` with mode 0600 holding `contents`.
fn writeNew(path: []const u8, contents: []const u8) !void {
    const file = try fs.open(path, .{ .access = .write_only, .create = true, .exclusive = true, .mode = 0o600 });
    defer file.close();
    try file.writeAll(contents);
}

test "lns init creates private operator key and verifies idempotent rerun" {
    var tmp: support.TempPath = undefined;
    try tmp.init();
    defer tmp.deinit();
    var path_buf: [192]u8 = undefined;
    const path = keyPath(&tmp, &path_buf);
    try run(std.testing.allocator, tmp.path, path);
    var first: [128]u8 = undefined;
    const first_len = try readFile(path, &first);
    try std.testing.expect(first_len > 70);
    const st = try fs.stat(path, .{ .follow_symlinks = false });
    try std.testing.expectEqual(@as(u32, 0o600), st.permissions());
    try run(std.testing.allocator, tmp.path, path);
    var second: [128]u8 = undefined;
    const second_len = try readFile(path, &second);
    try std.testing.expectEqual(first_len, second_len);
    try std.testing.expectEqualSlices(u8, first[0..first_len], second[0..second_len]);
}

test "lns init rejects missing and mismatched operator key files" {
    var tmp: support.TempPath = undefined;
    try tmp.init();
    defer tmp.deinit();
    var path_buf: [192]u8 = undefined;
    const path = keyPath(&tmp, &path_buf);
    try run(std.testing.allocator, tmp.path, path);
    try fs.unlink(path);
    try std.testing.expectError(error.OperatorKeyFileMissing, run(std.testing.allocator, tmp.path, path));
    try writeNew(path, "tampered\n");
    try std.testing.expectError(error.OperatorKeyFileMismatch, run(std.testing.allocator, tmp.path, path));
}

test "lns init rejects symlinked key directory" {
    var tmp: support.TempPath = undefined;
    try tmp.init();
    defer tmp.deinit();
    try tmp.tmp.dir.createDir(std.testing.io, "real", .fromMode(0o700));
    try tmp.tmp.dir.symLink(std.testing.io, "real", "linked", .{});
    var link_buf: [192]u8 = undefined;
    const link_path = std.fmt.bufPrint(&link_buf, "{s}/linked", .{tmp.dir}) catch unreachable;
    var key_buf: [192]u8 = undefined;
    const key_path = std.fmt.bufPrintSentinel(&key_buf, "{s}/operator.key", .{link_path}, 0) catch unreachable;
    try std.testing.expectError(error.UnsafeKeyDirectory, run(std.testing.allocator, tmp.path, key_path));
}

test "lns init rejects a private key file with no database row" {
    var tmp: support.TempPath = undefined;
    try tmp.init();
    defer tmp.deinit();
    var dir_buf: [192]u8 = undefined;
    const dir = std.fmt.bufPrintSentinel(&dir_buf, "{s}/operator-key", .{tmp.dir}, 0) catch unreachable;
    try fs.mkdir(dir, 0o700);
    var path_buf: [192]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "{s}/key", .{dir}, 0) catch unreachable;
    try writeNew(path, "orphan-key");
    try std.testing.expectError(error.OperatorKeyFileWithoutDatabaseKey, run(std.testing.allocator, tmp.path, path));
}

test "concurrent lns init calls converge on one operator key" {
    var tmp: support.TempPath = undefined;
    try tmp.init();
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
