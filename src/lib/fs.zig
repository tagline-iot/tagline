//! File-system calls for code that needs what `std.Io.Dir` cannot give:
//! the owner of a file, exact creation modes, `O_NOFOLLOW`/`O_EXCL`, and
//! `fsync` on a directory. It is the only module that calls libc for
//! files; everything else imports it instead of `std.c`.
//!
//! The calls block, so keep them off the libuv loop's hot path, as the
//! callers' startup and worker code does. Paths are plain slices; they are
//! copied into a NUL-terminated stack buffer per call. Descriptors are
//! close-on-exec, and `read`/`write`/`open` retry on `EINTR`.

const std = @import("std");

const c = std.c;
const E = c.E;

pub const Mode = c.mode_t;

pub const max_path_bytes = std.fs.max_path_bytes;

/// A failure, named after its `errno`. `errnoOf` gives the code back, for
/// messages that name it (OCaml's `Unix_error`, `strerror`).
pub const Error = error{
    AccessDenied,
    PermissionDenied,
    FileNotFound,
    PathAlreadyExists,
    NotDir,
    IsDir,
    SymLinkLoop,
    NameTooLong,
    BadPathName,
    NoSpaceLeft,
    DiskQuota,
    ReadOnlyFileSystem,
    InputOutput,
    DirNotEmpty,
    FileBusy,
    TextFileBusy,
    WouldBlock,
    CrossDevice,
    SystemResources,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
    InvalidArgument,
    BadFileDescriptor,
    FileTooBig,
    NoDevice,
    LinkQuotaExceeded,
    Unseekable,
    Overflow,
    Unexpected,
};

const errnos = .{
    .{ error.AccessDenied, E.ACCES },
    .{ error.PermissionDenied, E.PERM },
    .{ error.FileNotFound, E.NOENT },
    .{ error.PathAlreadyExists, E.EXIST },
    .{ error.NotDir, E.NOTDIR },
    .{ error.IsDir, E.ISDIR },
    .{ error.SymLinkLoop, E.LOOP },
    .{ error.NameTooLong, E.NAMETOOLONG },
    .{ error.NoSpaceLeft, E.NOSPC },
    .{ error.DiskQuota, E.DQUOT },
    .{ error.ReadOnlyFileSystem, E.ROFS },
    .{ error.InputOutput, E.IO },
    .{ error.DirNotEmpty, E.NOTEMPTY },
    .{ error.FileBusy, E.BUSY },
    .{ error.TextFileBusy, E.TXTBSY },
    .{ error.WouldBlock, E.AGAIN },
    .{ error.CrossDevice, E.XDEV },
    .{ error.SystemResources, E.NOMEM },
    .{ error.ProcessFdQuotaExceeded, E.MFILE },
    .{ error.SystemFdQuotaExceeded, E.NFILE },
    .{ error.InvalidArgument, E.INVAL },
    .{ error.BadFileDescriptor, E.BADF },
    .{ error.FileTooBig, E.FBIG },
    .{ error.NoDevice, E.NXIO },
    .{ error.LinkQuotaExceeded, E.MLINK },
    .{ error.Unseekable, E.SPIPE },
    .{ error.Overflow, E.OVERFLOW },
};

/// The code of the last `error.Unexpected` on this thread.
threadlocal var unexpected_errno: E = .SUCCESS;

fn errnoError(e: E) Error {
    inline for (errnos) |pair| if (e == pair[1]) return pair[0];
    if (e == .NODEV) return error.NoDevice;
    unexpected_errno = e;
    return error.Unexpected;
}

/// The `errno` behind `err`. A path containing NUL reports `EINVAL`.
pub fn errnoOf(err: Error) E {
    inline for (errnos) |pair| if (err == pair[0]) return pair[1];
    return switch (err) {
        error.BadPathName => .INVAL,
        else => unexpected_errno,
    };
}

fn lastError() Error {
    return errnoError(@fromBackingInt(@as(u16, @intCast(c._errno().*))));
}

fn interrupted() bool {
    return c._errno().* == @backingInt(E.INTR);
}

const PathZ = struct {
    buf: [max_path_bytes:0]u8 = undefined,

    fn of(self: *PathZ, path: []const u8) Error![:0]const u8 {
        if (path.len >= self.buf.len) return error.NameTooLong;
        if (std.mem.indexOfScalar(u8, path, 0) != null) return error.BadPathName;
        @memcpy(self.buf[0..path.len], path);
        self.buf[path.len] = 0;
        return self.buf[0..path.len :0];
    }
};

/// The `stat` fields the callers check.
pub const Stat = struct {
    mode: u32,
    uid: u32,
    nlink: u32,
    size: u64,

    pub fn isDir(self: Stat) bool {
        return self.mode & c.S.IFMT == c.S.IFDIR;
    }

    pub fn isReg(self: Stat) bool {
        return self.mode & c.S.IFMT == c.S.IFREG;
    }

    /// The permission and set-id bits (`mode & 0o7777`).
    pub fn permissions(self: Stat) u32 {
        return self.mode & 0o7777;
    }
};

const statx_mask: std.os.linux.STATX = .{ .TYPE = true, .MODE = true, .NLINK = true, .UID = true, .SIZE = true };

fn statxAt(dir_fd: c.fd_t, path: [*:0]const u8, flags: u32) Error!Stat {
    var buf: std.os.linux.Statx = undefined;
    if (c.statx(dir_fd, path, flags, statx_mask, &buf) != 0) return lastError();
    return .{ .mode = buf.mode, .uid = buf.uid, .nlink = buf.nlink, .size = buf.size };
}

pub const StatOptions = struct {
    /// False stats a symlink itself (`lstat`).
    follow_symlinks: bool = true,
};

/// `stat(2)`, or `lstat(2)` without `follow_symlinks`.
pub fn stat(path: []const u8, options: StatOptions) Error!Stat {
    var z: PathZ = .{};
    const flags: u32 = if (options.follow_symlinks) 0 else std.os.linux.AT.SYMLINK_NOFOLLOW;
    return statxAt(std.os.linux.AT.FDCWD, try z.of(path), flags);
}

pub const Access = enum { read_only, write_only, read_write };

pub const OpenOptions = struct {
    access: Access = .read_only,
    create: bool = false,
    /// With `create`: fail with `PathAlreadyExists` instead of opening.
    exclusive: bool = false,
    truncate: bool = false,
    append: bool = false,
    /// False fails with `SymLinkLoop` when the last component is a symlink.
    follow_symlinks: bool = true,
    nonblocking: bool = false,
    /// Fail with `NotDir` unless the path is a directory.
    directory: bool = false,
    /// The mode of a created file, before the umask.
    mode: Mode = 0o600,
};

/// `open(2)`, close-on-exec.
pub fn open(path: []const u8, options: OpenOptions) Error!File {
    var z: PathZ = .{};
    const path_z = try z.of(path);
    const flags: c.O = .{
        .ACCMODE = switch (options.access) {
            .read_only => .RDONLY,
            .write_only => .WRONLY,
            .read_write => .RDWR,
        },
        .CREAT = options.create,
        .EXCL = options.exclusive,
        .TRUNC = options.truncate,
        .APPEND = options.append,
        .NOFOLLOW = !options.follow_symlinks,
        .NONBLOCK = options.nonblocking,
        .DIRECTORY = options.directory,
        .CLOEXEC = true,
    };
    while (true) {
        const fd = c.open(path_z, flags, options.mode);
        if (fd >= 0) return .{ .fd = fd };
        if (!interrupted()) return lastError();
    }
}

/// An open descriptor; release it with `close`.
pub const File = struct {
    fd: c.fd_t,

    pub fn close(self: File) void {
        _ = c.close(self.fd);
    }

    /// `close`, reporting a failure (a write error the kernel deferred).
    pub fn closeChecked(self: File) Error!void {
        if (c.close(self.fd) != 0) return lastError();
    }

    /// One `read(2)`; 0 at end of file.
    pub fn read(self: File, buf: []u8) Error!usize {
        while (true) {
            const n = c.read(self.fd, buf.ptr, buf.len);
            if (n >= 0) return @intCast(n);
            if (!interrupted()) return lastError();
        }
    }

    /// Reads until `buf` is full or the file ends; the bytes read.
    pub fn readAll(self: File, buf: []u8) Error!usize {
        var len: usize = 0;
        while (len < buf.len) {
            const n = try self.read(buf[len..]);
            if (n == 0) break;
            len += n;
        }
        return len;
    }

    pub fn writeAll(self: File, bytes: []const u8) Error!void {
        var off: usize = 0;
        while (off < bytes.len) {
            const n = c.write(self.fd, bytes[off..].ptr, bytes.len - off);
            if (n < 0) {
                if (interrupted()) continue;
                return lastError();
            }
            if (n == 0) return error.InputOutput;
            off += @intCast(n);
        }
    }

    /// `fsync(2)`: data and metadata reach the disk.
    pub fn sync(self: File) Error!void {
        if (c.fsync(self.fd) != 0) return lastError();
    }

    /// `fchmod(2)`.
    pub fn chmod(self: File, mode: Mode) Error!void {
        if (c.fchmod(self.fd, mode) != 0) return lastError();
    }

    /// `fstat(2)`.
    pub fn stat(self: File) Error!Stat {
        return statxAt(self.fd, "", std.os.linux.AT.EMPTY_PATH);
    }

    pub fn seekToStart(self: File) Error!void {
        if (c.lseek(self.fd, 0, c.SEEK.SET) < 0) return lastError();
    }
};

/// Reads the start of the file at `path` into `buf`: at most `buf.len`
/// bytes, fewer at end of file.
pub fn readFile(path: []const u8, buf: []u8, options: OpenOptions) Error![]u8 {
    const file = try open(path, options);
    defer file.close();
    return buf[0..try file.readAll(buf)];
}

/// `mkdir(2)`; the mode is masked by the umask, so `chmod` it if exact.
pub fn mkdir(path: []const u8, mode: Mode) Error!void {
    var z: PathZ = .{};
    if (c.mkdir(try z.of(path), mode) != 0) return lastError();
}

/// `chmod(2)`; follows symlinks.
pub fn chmod(path: []const u8, mode: Mode) Error!void {
    var z: PathZ = .{};
    if (c.chmod(try z.of(path), mode) != 0) return lastError();
}

/// `unlink(2)`.
pub fn unlink(path: []const u8) Error!void {
    var z: PathZ = .{};
    if (c.unlink(try z.of(path)) != 0) return lastError();
}

/// `rmdir(2)`: the directory must be empty.
pub fn rmdir(path: []const u8) Error!void {
    var z: PathZ = .{};
    if (c.rmdir(try z.of(path)) != 0) return lastError();
}

/// `link(2)`: a hard link; `PathAlreadyExists` if `new_path` exists.
pub fn link(existing: []const u8, new_path: []const u8) Error!void {
    var a: PathZ = .{};
    var b: PathZ = .{};
    if (c.link(try a.of(existing), try b.of(new_path)) != 0) return lastError();
}

/// `rename(2)`: replaces `new_path` atomically.
pub fn rename(old_path: []const u8, new_path: []const u8) Error!void {
    var a: PathZ = .{};
    var b: PathZ = .{};
    if (c.rename(try a.of(old_path), try b.of(new_path)) != 0) return lastError();
}

/// `fsync` on a directory, so that entries created, linked or renamed in
/// it survive a crash.
pub fn syncDir(path: []const u8) Error!void {
    const dir = try open(path, .{ .directory = true });
    defer dir.close();
    try dir.sync();
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const TestDir = struct {
    tmp: testing.TmpDir,

    fn init() TestDir {
        return .{ .tmp = testing.tmpDir(.{}) };
    }

    fn deinit(self: *TestDir) void {
        self.tmp.cleanup();
    }

    /// `name` inside the directory, NUL-terminated in `buf`.
    fn path(self: *const TestDir, buf: *[128]u8, name: []const u8) [:0]const u8 {
        return std.fmt.bufPrintSentinel(buf, ".zig-cache/tmp/{s}/{s}", .{ self.tmp.sub_path, name }, 0) catch unreachable;
    }
};

test "open creates a file with the requested mode, exclusively" {
    var dir: TestDir = .init();
    defer dir.deinit();
    var buf: [128]u8 = undefined;
    const path = dir.path(&buf, "key");
    const file = try open(path, .{ .access = .write_only, .create = true, .exclusive = true, .mode = 0o600 });
    try file.writeAll("secret\n");
    try file.sync();
    try file.closeChecked();

    const st = try stat(path, .{ .follow_symlinks = false });
    try testing.expect(st.isReg() and !st.isDir());
    try testing.expectEqual(@as(u32, 0o600), st.permissions());
    try testing.expectEqual(@as(u32, 1), st.nlink);
    try testing.expectEqual(@as(u64, 7), st.size);
    try testing.expectEqual(c.getuid(), st.uid);

    try testing.expectError(error.PathAlreadyExists, open(path, .{ .access = .write_only, .create = true, .exclusive = true }));
    var data: [16]u8 = undefined;
    try testing.expectEqualStrings("secret\n", try readFile(path, &data, .{}));
    try testing.expectEqualStrings("sec", try readFile(path, data[0..3], .{}));
}

test "symlinks are refused when not followed" {
    var dir: TestDir = .init();
    defer dir.deinit();
    var target_buf: [128]u8 = undefined;
    var link_buf: [128]u8 = undefined;
    const target = dir.path(&target_buf, "target");
    const link_path = dir.path(&link_buf, "link");
    (try open(target, .{ .access = .write_only, .create = true })).close();
    try testing.expectEqual(@as(c_int, 0), c.symlink("target", link_path));
    try testing.expectError(error.SymLinkLoop, open(link_path, .{ .follow_symlinks = false }));
    try testing.expect(!(try stat(link_path, .{ .follow_symlinks = false })).isReg());
    try testing.expect((try stat(link_path, .{})).isReg());
}

test "directories: mkdir, chmod, syncDir, rmdir" {
    var dir: TestDir = .init();
    defer dir.deinit();
    var sub_buf: [128]u8 = undefined;
    var file_buf: [128]u8 = undefined;
    const sub = dir.path(&sub_buf, "sub");
    const file = dir.path(&file_buf, "sub/f");
    try mkdir(sub, 0o700);
    try testing.expectError(error.PathAlreadyExists, mkdir(sub, 0o700));
    try chmod(sub, 0o750);
    try testing.expectEqual(@as(u32, 0o750), (try stat(sub, .{})).permissions());
    try syncDir(sub);

    (try open(file, .{ .access = .write_only, .create = true })).close();
    try testing.expectError(error.NotDir, syncDir(file));
    try testing.expectError(error.DirNotEmpty, rmdir(sub));
    try unlink(file);
    try rmdir(sub);
    try testing.expectError(error.FileNotFound, stat(sub, .{}));
}

test "link and rename publish a file" {
    var dir: TestDir = .init();
    defer dir.deinit();
    var tmp_buf: [128]u8 = undefined;
    var final_buf: [128]u8 = undefined;
    const tmp = dir.path(&tmp_buf, "tmp");
    const final = dir.path(&final_buf, "final");
    (try open(tmp, .{ .access = .write_only, .create = true })).close();
    try link(tmp, final);
    try testing.expectEqual(@as(u32, 2), (try stat(final, .{})).nlink);
    try testing.expectError(error.PathAlreadyExists, link(tmp, final));
    try unlink(tmp);
    try testing.expectEqual(@as(u32, 1), (try stat(final, .{})).nlink);

    // Renaming between two links to one file does nothing (POSIX), so
    // replace the published file with a new one.
    const next = try open(tmp, .{ .access = .write_only, .create = true });
    try next.writeAll("v2");
    next.close();
    try rename(tmp, final);
    try testing.expectError(error.FileNotFound, stat(tmp, .{}));
    try testing.expectEqual(@as(u64, 2), (try stat(final, .{})).size);
}

test "File.stat, chmod and seekToStart" {
    var dir: TestDir = .init();
    defer dir.deinit();
    var buf: [128]u8 = undefined;
    const file = try open(dir.path(&buf, "f"), .{ .access = .read_write, .create = true });
    defer file.close();
    try file.writeAll("abc");
    try file.chmod(0o640);
    const st = try file.stat();
    try testing.expectEqual(@as(u64, 3), st.size);
    try testing.expectEqual(@as(u32, 0o640), st.permissions());
    try file.seekToStart();
    var data: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 3), try file.readAll(&data));
}

test "errors map back to their errno" {
    try testing.expectEqual(E.NOENT, errnoOf(error.FileNotFound));
    try testing.expectEqual(E.EXIST, errnoOf(error.PathAlreadyExists));
    try testing.expectEqual(E.INVAL, errnoOf(error.BadPathName));
    try testing.expectEqual(error.NoDevice, errnoError(.NODEV));
    try testing.expectEqual(error.Unexpected, errnoError(.STALE));
    try testing.expectEqual(E.STALE, errnoOf(error.Unexpected));
}

test "paths are checked before the call" {
    try testing.expectError(error.BadPathName, stat("a\x00b", .{}));
    const long: [max_path_bytes]u8 = @splat('a');
    try testing.expectError(error.NameTooLong, unlink(&long));
}
