//! Green/blue handover (ADR-0003): the role lock on `DIR/active.lock` and
//! the gateway snapshot `DIR/gateways.snapshot`.
//!
//! - `checkDir`: `DIR` must be a directory that is neither group- nor
//!   world-writable.
//! - `Lock`: `lockf` on the whole file; `tryLock` never waits.
//! - `bootId`: the trimmed first line of `/proc/sys/kernel/random/boot_id`,
//!   or "" when it cannot be read.
//! - `readSnapshot`: null when there is no snapshot; at most
//!   `max_snapshot_bytes` of a regular file.
//! - `writeSnapshot`: written to a mode 0600 temporary file, synced, renamed
//!   over the snapshot, and the directory synced; the temporary file is
//!   removed after a failure.
//!
//! Failures are returned as messages (Allocated in the caller's allocator)
//! with OCaml's `Unix.Unix_error` wording.

const std = @import("std");
const os = @import("os").process;
const Allocator = std.mem.Allocator;
const unix = @import("unix.zig");
const fs = @import("os").fs;
const gateway_snapshot = @import("lorawan").gateway_snapshot;

pub const max_bytes = gateway_snapshot.max_snapshot_bytes;
pub const snapshot_name = "gateways.snapshot";
pub const lock_name = "active.lock";

/// A failure message, or nothing.
pub const Message = @import("compat").message.Message(512);

/// `check_dir`: false with `msg` set when `dir` cannot be used.
pub fn checkDir(dir: []const u8, msg: *Message) bool {
    const st = fs.stat(dir, .{}) catch |err| {
        if (err == error.NameTooLong) {
            msg.set("handover directory: stat {s}: File name too long", .{dir});
        } else msg.set("handover directory: {f}", .{unix.Error.of(err, "stat", dir)});
        return false;
    };
    if (!st.isDir()) {
        msg.set("handover directory {s} is not a directory", .{dir});
        return false;
    }
    const perm: u32 = st.permissions();
    if (perm & 0o022 != 0) {
        msg.set("handover directory {s} is group- or world-writable (mode {o:0>3})", .{ dir, perm });
        return false;
    }
    return true;
}

pub const Lock = struct {
    file: fs.File,
    closed: bool = false,

    /// `open_lock`: `DIR/active.lock`, created with mode 0600.
    pub fn open(dir: []const u8, failure: *unix.Error, path_buf: *[std.fs.max_path_bytes]u8) ?Lock {
        const path = unix.joinZ(path_buf, dir, lock_name) catch {
            failure.* = unix.Error.of(error.NameTooLong, "open", dir);
            return null;
        };
        const file = fs.open(path, .{ .access = .read_write, .create = true, .mode = 0o600 }) catch |err| {
            failure.* = unix.Error.of(err, "open", path);
            return null;
        };
        return .{ .file = file };
    }

    /// True once this process holds the lock; false if another does.
    /// Other failures count as not holding it.
    pub fn tryLock(self: *Lock) bool {
        return os.tryLockFile(self.file.fd) catch false;
    }

    /// Unlocks and closes; idempotent and never fails.
    pub fn release(self: *Lock) void {
        if (self.closed) return;
        self.closed = true;
        os.unlockFile(self.file.fd);
        self.file.close();
    }
};

/// `boot_id`: written into `buf`, "" when unknown.
pub fn bootId(buf: *[64]u8) []const u8 {
    const data = fs.readFile("/proc/sys/kernel/random/boot_id", buf, .{}) catch return "";
    const line = data[0 .. std.mem.indexOfScalar(u8, data, '\n') orelse data.len];
    return std.mem.trim(u8, line, " \t\r\n\x0c");
}

/// `snapshot_file`.
pub fn snapshotFile(buf: *[std.fs.max_path_bytes]u8, dir: []const u8) error{NameTooLong}![:0]const u8 {
    return unix.joinZ(buf, dir, snapshot_name);
}

pub const ReadResult = union(enum) {
    none,
    /// Owned by the caller's allocator.
    some: []u8,
    err: Message,
};

/// `read_snapshot`.
pub fn readSnapshot(gpa: Allocator, dir: []const u8) Allocator.Error!ReadResult {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var msg: Message = .{};
    const path = snapshotFile(&path_buf, dir) catch {
        msg.set("open {s}/{s}: File name too long", .{ dir, snapshot_name });
        return .{ .err = msg };
    };
    const file = fs.open(path, .{ .nonblocking = true }) catch |err| {
        if (err == error.FileNotFound) return .none;
        msg.set("{f}", .{unix.Error.of(err, "open", path)});
        return .{ .err = msg };
    };
    defer file.close();
    const st = file.stat() catch |err| {
        msg.set("{f}", .{unix.Error.of(err, "fstat", "")});
        return .{ .err = msg };
    };
    if (!st.isReg()) {
        msg.set("{s} is not a regular file", .{path});
        return .{ .err = msg };
    }
    if (st.size > max_bytes) {
        msg.set("{s} is {d} bytes, more than {d}", .{ path, st.size, max_bytes });
        return .{ .err = msg };
    }
    // One byte more than the bound, in case the file grew after fstat.
    const buf = try gpa.alloc(u8, max_bytes + 1);
    errdefer gpa.free(buf);
    const off = file.readAll(buf) catch |err| {
        msg.set("{f}", .{unix.Error.of(err, "read", "")});
        gpa.free(buf);
        return .{ .err = msg };
    };
    if (off > max_bytes) {
        gpa.free(buf);
        msg.set("{s} is larger than {d} bytes", .{ path, max_bytes });
        return .{ .err = msg };
    }
    return .{ .some = try gpa.realloc(buf, off) };
}

/// `write_snapshot`: true when written, otherwise false with `msg` set.
pub fn writeSnapshot(dir: []const u8, contents: []const u8, msg: *Message) bool {
    var tmp_name: [64]u8 = undefined;
    const name = std.fmt.bufPrint(&tmp_name, ".{s}.{d}.tmp", .{ snapshot_name, os.pid() }) catch unreachable;
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    var final_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp = unix.joinZ(&tmp_buf, dir, name) catch {
        msg.set("open {s}: File name too long", .{dir});
        return false;
    };
    const final = snapshotFile(&final_buf, dir) catch {
        msg.set("rename {s}: File name too long", .{tmp});
        return false;
    };
    const failure: unix.Error = attempt: {
        const file = fs.open(tmp, .{ .access = .write_only, .create = true, .truncate = true, .mode = 0o600 }) catch |err|
            break :attempt unix.Error.of(err, "open", tmp);
        const written: ?unix.Error = body: {
            // O_CREAT applies the mode only to a new file; enforce it anyway.
            file.chmod(0o600) catch |err| break :body unix.Error.of(err, "fchmod", "");
            file.writeAll(contents) catch |err| break :body unix.Error.of(err, "write", "");
            file.sync() catch |err| break :body unix.Error.of(err, "fsync", "");
            break :body null;
        };
        if (written) |e| {
            file.close();
            break :attempt e;
        }
        file.closeChecked() catch |err| break :attempt unix.Error.of(err, "close", "");
        fs.rename(tmp, final) catch |err| break :attempt unix.Error.of(err, "rename", tmp);
        // Make the rename durable. Its failure is no failure of the
        // handover: the next process of this boot reads the renamed file
        // either way, and only a power loss could undo the rename, after
        // which a snapshot from the previous boot is discarded anyway.
        fs.syncDir(dir) catch {};
        return true;
    };
    // Named after this process, a temporary file left here is never
    // replaced: say so with the failure.
    fs.unlink(tmp) catch |err| switch (err) {
        error.FileNotFound => {},
        else => {
            msg.set("{f}; {s} is left behind: {f}", .{ failure, tmp, unix.Error.of(err, "unlink", tmp) });
            return false;
        },
    };
    msg.set("{f}", .{failure});
    return false;
}

// PORT STATUS
// source: bin/lns-basic/handover.ml
// status: complete
// divergences: messages are formatted into fixed buffers (truncated past
//   512 bytes); `open_lock` reports its failure instead of raising

test "writeSnapshot replaces the snapshot and leaves no temporary file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);

    var msg: Message = .{};
    try std.testing.expect(writeSnapshot(dir, "first", &msg));
    try std.testing.expect(writeSnapshot(dir, "second", &msg));
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var read_buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("second", try fs.readFile(try snapshotFile(&path_buf, dir), &read_buf, .{}));
    try std.testing.expectEqual(@as(u32, 0o600), (try fs.stat(try snapshotFile(&path_buf, dir), .{})).permissions());

    var tmp_name: [std.fs.max_path_bytes]u8 = undefined;
    const name = try std.fmt.bufPrint(&tmp_name, "{s}/.{s}.{d}.tmp", .{ dir, snapshot_name, os.pid() });
    try std.testing.expectError(error.FileNotFound, fs.stat(name, .{}));
}

test "writeSnapshot reports a failed rename and removes its temporary file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    // A non-empty directory where the snapshot goes: rename cannot replace it.
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const final = try snapshotFile(&path_buf, dir);
    try fs.mkdir(final, 0o700);
    var inner_buf: [std.fs.max_path_bytes]u8 = undefined;
    try fs.mkdir(try std.fmt.bufPrint(&inner_buf, "{s}/inner", .{final}), 0o700);

    var msg: Message = .{};
    try std.testing.expect(!writeSnapshot(dir, "contents", &msg));
    try std.testing.expect(std.mem.startsWith(u8, msg.text(), "rename "));
    try std.testing.expect(std.mem.indexOf(u8, msg.text(), "left behind") == null);
    var tmp_name: [std.fs.max_path_bytes]u8 = undefined;
    const name = try std.fmt.bufPrint(&tmp_name, "{s}/.{s}.{d}.tmp", .{ dir, snapshot_name, os.pid() });
    try std.testing.expectError(error.FileNotFound, fs.stat(name, .{}));
}
