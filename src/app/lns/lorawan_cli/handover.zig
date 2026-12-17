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
const Allocator = std.mem.Allocator;
const unix = @import("unix.zig");
const gateway_snapshot = @import("../../../lib/lorawan/gwmp/gateway_snapshot.zig");

pub const max_bytes = gateway_snapshot.max_snapshot_bytes;
pub const snapshot_name = "gateways.snapshot";
pub const lock_name = "active.lock";

/// A failure message, or nothing.
pub const Message = struct {
    buf: [512]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const Message) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn set(self: *Message, comptime fmt: []const u8, args: anytype) void {
        self.len = if (std.fmt.bufPrint(&self.buf, fmt, args)) |t| t.len else |_| self.buf.len;
    }
};

const S_IFMT = 0o170000;
const S_IFDIR = 0o040000;
const S_IFREG = 0o100000;

fn statKind(mode: u32) u32 {
    return mode & S_IFMT;
}

/// `check_dir`: false with `msg` set when `dir` cannot be used.
pub fn checkDir(dir: []const u8, msg: *Message) bool {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = unix.pathZ(&path_buf, dir) catch {
        msg.set("handover directory: stat {s}: File name too long", .{dir});
        return false;
    };
    const st = unix.stat(path) orelse {
        msg.set("handover directory: {f}", .{unix.Error.last("stat", dir)});
        return false;
    };
    if (statKind(st.mode) != S_IFDIR) {
        msg.set("handover directory {s} is not a directory", .{dir});
        return false;
    }
    const perm: u32 = st.mode & 0o7777;
    if (perm & 0o022 != 0) {
        msg.set("handover directory {s} is group- or world-writable (mode {o:0>3})", .{ dir, perm });
        return false;
    }
    return true;
}

pub const Lock = struct {
    fd: c_int,
    closed: bool = false,

    /// `open_lock`: `DIR/active.lock`, created with mode 0600.
    pub fn open(dir: []const u8, failure: *unix.Error, path_buf: *[std.fs.max_path_bytes]u8) ?Lock {
        const path = unix.joinZ(path_buf, dir, lock_name) catch {
            failure.* = .{ .code = @backingInt(std.c.E.NAMETOOLONG), .function = "open", .arg = dir };
            return null;
        };
        const fd = std.c.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
        if (fd < 0) {
            failure.* = unix.Error.last("open", path);
            return null;
        }
        return .{ .fd = fd };
    }

    /// True once this process holds the lock; false if another does.
    /// Other failures count as not holding it.
    pub fn tryLock(self: *Lock) bool {
        // `lockf` locks from the current position; length 0 is "to the end".
        _ = std.c.lseek(self.fd, 0, std.c.SEEK.SET);
        return unix.lockf(self.fd, unix.F_TLOCK, 0) == 0;
    }

    /// Unlocks and closes; idempotent and never fails.
    pub fn release(self: *Lock) void {
        if (self.closed) return;
        self.closed = true;
        _ = std.c.lseek(self.fd, 0, std.c.SEEK.SET);
        _ = unix.lockf(self.fd, unix.F_ULOCK, 0);
        _ = std.c.close(self.fd);
    }
};

/// `boot_id`: written into `buf`, "" when unknown.
pub fn bootId(buf: *[64]u8) []const u8 {
    const fd = std.c.open("/proc/sys/kernel/random/boot_id", .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
    if (fd < 0) return "";
    defer _ = std.c.close(fd);
    const n = std.c.read(fd, buf, buf.len);
    if (n <= 0) return "";
    const data = buf[0..@intCast(n)];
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
    const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true });
    if (fd < 0) {
        const e = unix.Error.last("open", path);
        if (e.code == @backingInt(std.c.E.NOENT)) return .none;
        msg.set("{f}", .{e});
        return .{ .err = msg };
    }
    defer _ = std.c.close(fd);
    const st = unix.fstat(fd) orelse {
        msg.set("{f}", .{unix.Error.last("fstat", "")});
        return .{ .err = msg };
    };
    if (statKind(st.mode) != S_IFREG) {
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
    var off: usize = 0;
    while (off <= max_bytes) {
        const n = std.c.read(fd, buf[off..].ptr, max_bytes + 1 - off);
        if (n < 0) {
            msg.set("{f}", .{unix.Error.last("read", "")});
            gpa.free(buf);
            return .{ .err = msg };
        }
        if (n == 0) break;
        off += @intCast(n);
    }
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
    const name = std.fmt.bufPrint(&tmp_name, ".{s}.{d}.tmp", .{ snapshot_name, std.c.getpid() }) catch unreachable;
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
        const fd = std.c.open(tmp, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
        if (fd < 0) break :attempt unix.Error.last("open", tmp);
        const written: ?unix.Error = body: {
            // O_CREAT applies the mode only to a new file; enforce it anyway.
            if (std.c.fchmod(fd, 0o600) != 0) break :body unix.Error.last("fchmod", "");
            var off: usize = 0;
            while (off < contents.len) {
                const n = std.c.write(fd, contents[off..].ptr, contents.len - off);
                if (n < 0) {
                    if (unix.errno() == @backingInt(std.c.E.INTR)) continue;
                    break :body unix.Error.last("write", "");
                }
                off += @intCast(n);
            }
            if (std.c.fsync(fd) != 0) break :body unix.Error.last("fsync", "");
            break :body null;
        };
        if (written) |e| {
            _ = std.c.close(fd);
            break :attempt e;
        }
        if (std.c.close(fd) != 0) break :attempt unix.Error.last("close", "");
        if (std.c.rename(tmp, final) != 0) break :attempt unix.Error.last("rename", tmp);
        // Make the rename durable.
        var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (unix.pathZ(&dir_buf, dir)) |dir_z| {
            const d = std.c.open(dir_z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true });
            if (d >= 0) {
                _ = std.c.fsync(d);
                _ = std.c.close(d);
            }
        } else |_| {}
        return true;
    };
    _ = std.c.unlink(tmp);
    msg.set("{f}", .{failure});
    return false;
}

// PORT STATUS
// source: bin/lns-basic/handover.ml
// status: complete
// divergences: messages are formatted into fixed buffers (truncated past
//   512 bytes); `open_lock` reports its failure instead of raising
