//! Process calls: starting a child by hand and confining the calling
//! process, as a sandbox needs them, plain descriptor reads and writes, and
//! the process identity and environment.
//!
//! These are raw Linux system calls, not libc. A child may make them
//! between `fork` and `execve`, and a process under a seccomp filter makes
//! exactly the system call its filter sees. Which limits, namespaces and
//! filter to apply stays with the caller.

const std = @import("std");
const linux = std.os.linux;

pub const Pid = linux.pid_t;
pub const Descriptor = linux.fd_t;

pub const stdin: Descriptor = 0;
pub const stdout: Descriptor = 1;
pub const stderr: Descriptor = 2;
pub const Signal = linux.SIG;
pub const Resource = linux.rlimit_resource;
/// A classic BPF instruction, as `struct sock_filter`.
pub const FilterInstruction = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
const FilterProgram = extern struct { len: u16, filter: [*]const FilterInstruction };

pub const Error = error{
    /// EACCES, as a seccomp filter refuses a call.
    AccessDenied,
    /// EINTR: a signal came first.
    Interrupted,
    /// EAGAIN on a non-blocking descriptor.
    WouldBlock,
    /// Any other errno.
    Failed,
};

fn check(rc: usize) Error!usize {
    return switch (linux.errno(rc)) {
        .SUCCESS => rc,
        .ACCES => error.AccessDenied,
        .INTR => error.Interrupted,
        .AGAIN => error.WouldBlock,
        else => error.Failed,
    };
}

// ------------------------------------------------------------ processes

/// `fork`: the child's pid in the parent, null in the child.
pub fn fork() Error!?Pid {
    const rc = try check(linux.fork());
    return if (rc == 0) null else @intCast(rc);
}

/// Replaces the process image. Returns only on a failure.
pub fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) Error!noreturn {
    _ = try check(linux.execve(path, argv, envp));
    unreachable;
}

/// Ends the process at once: no atexit handlers, no flushing.
pub fn exitNow(code: u8) noreturn {
    linux.exit_group(code);
}

pub fn pid() Pid {
    return linux.getpid();
}

pub fn parentPid() Pid {
    return linux.getppid();
}

pub fn uid() linux.uid_t {
    return linux.getuid();
}

pub fn effectiveUid() linux.uid_t {
    return linux.geteuid();
}

/// The process environment, as `execve` takes it. It is libc's `environ`:
/// read it before `setenv` or `unsetenv` can change it.
pub fn environ() [*:null]const ?[*:0]const u8 {
    return @ptrCast(std.c.environ);
}

/// The value of the environment variable `name`, borrowed from the
/// environment; null when it is not set.
pub fn getenv(name: []const u8) ?[:0]const u8 {
    var entry = environ();
    while (entry[0]) |item| : (entry += 1) {
        const text = std.mem.span(item);
        if (text.len > name.len and text[name.len] == '=' and std.mem.eql(u8, text[0..name.len], name)) return text[name.len + 1 ..];
    }
    return null;
}

const libc = struct {
    extern "c" fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;
    extern "c" fn unsetenv(name: [*:0]const u8) c_int;
};

/// Sets the environment variable `name` to `value`, replacing it. This is
/// libc's `setenv`, as `getenv` reads libc's `environ`.
pub fn setenv(name: [:0]const u8, value: [:0]const u8) error{SetEnvFailed}!void {
    if (libc.setenv(name.ptr, value.ptr, 1) != 0) return error.SetEnvFailed;
}

/// Removes the environment variable `name`; nothing when it is not set.
pub fn unsetenv(name: [:0]const u8) error{SetEnvFailed}!void {
    if (libc.unsetenv(name.ptr) != 0) return error.SetEnvFailed;
}

/// The current working directory, written into `buffer` (which also holds
/// a terminating NUL).
pub fn cwd(buffer: []u8) error{ NameTooLong, Failed }![]u8 {
    const rc = linux.getcwd(buffer.ptr, buffer.len);
    return switch (linux.errno(rc)) {
        .SUCCESS => buffer[0 .. std.mem.indexOfScalar(u8, buffer[0..rc], 0) orelse rc],
        .RANGE => error.NameTooLong,
        else => error.Failed,
    };
}

pub fn kill(target: Pid, signal: Signal) Error!void {
    _ = try check(linux.kill(target, signal));
}

/// Waits for `child` to end: its raw wait status, retried after signals.
pub fn waitStatus(child: Pid) Error!u32 {
    while (true) {
        var status: i32 = 0;
        _ = check(linux.waitpid(child, &status, 0)) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        return @bitCast(status);
    }
}

/// The raw wait status of `child` if it has ended (and reaps it), else null
/// at once.
pub fn waitStatusNow(child: Pid) Error!?u32 {
    while (true) {
        var status: i32 = 0;
        const rc = check(linux.waitpid(child, &status, linux.W.NOHANG)) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        return if (rc == 0) null else @bitCast(status);
    }
}

/// The kernel kills this process with SIGKILL when the thread that forked
/// it ends. A child checks `parentPid` afterwards: the parent may already
/// be gone.
pub fn dieWithParent() Error!void {
    _ = try check(linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0));
}

/// Gives SIGPIPE its default action. An ignored signal stays ignored
/// across `execve`: a child resets it for the program it starts.
pub fn defaultBrokenPipe() void {
    const action: linux.Sigaction = .{ .handler = .{ .handler = linux.SIG.DFL }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.PIPE, &action, null);
}

// ---------------------------------------------------------- descriptors

/// Opens `path` read-write with close-on-exec.
pub fn openReadWrite(path: [*:0]const u8) Error!Descriptor {
    return @intCast(try check(linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0)));
}

/// Opens `path` read-only, as a sandbox checks that its filter refuses
/// files.
pub fn openReadOnly(path: [*:0]const u8) Error!Descriptor {
    return @intCast(try check(linux.openat(linux.AT.FDCWD, path, .{}, 0)));
}

pub fn close(fd: Descriptor) void {
    _ = linux.close(fd);
}

/// A TCP socket, neither bound nor connected, as a sandbox checks that its
/// filter refuses sockets. The caller closes it.
pub fn openTcp() Error!Descriptor {
    return @intCast(try check(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0)));
}

/// A copy of `fd` on the lowest free descriptor, with close-on-exec set.
pub fn duplicate(fd: Descriptor) Error!Descriptor {
    return @intCast(try check(linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 0)));
}

/// Sets close-on-exec on `fd`.
pub fn closeOnExec(fd: Descriptor) Error!void {
    _ = try check(linux.fcntl(fd, linux.F.SETFD, linux.FD_CLOEXEC));
}

/// Whether `fd` is an open descriptor.
pub fn isOpen(fd: Descriptor) bool {
    _ = check(linux.fcntl(fd, linux.F.GETFD, 0)) catch return false;
    return true;
}

/// Takes the POSIX record lock on the whole of a file opened for writing,
/// as `lockf(F_TLOCK)` at offset 0: false when another process holds it.
/// The lock ends with `unlockFile`, closing any descriptor of the file, or
/// the process.
pub fn tryLockFile(fd: Descriptor) Error!bool {
    var lock: linux.Flock = .{ .type = linux.F.WRLCK, .whence = linux.SEEK.SET, .start = 0, .len = 0, .pid = 0, ._unused = {} };
    _ = check(linux.fcntl(fd, linux.F.SETLK, @intFromPtr(&lock))) catch |err| switch (err) {
        error.AccessDenied, error.WouldBlock => return false,
        else => return err,
    };
    return true;
}

/// Releases the lock `tryLockFile` took.
pub fn unlockFile(fd: Descriptor) void {
    var lock: linux.Flock = .{ .type = linux.F.UNLCK, .whence = linux.SEEK.SET, .start = 0, .len = 0, .pid = 0, ._unused = {} };
    _ = linux.fcntl(fd, linux.F.SETLK, @intFromPtr(&lock));
}

/// Takes the BSD `flock` lock on `fd`'s open file exclusively, waiting
/// while another holds it. It lasts until the file description closes.
pub fn flockExclusive(fd: Descriptor) Error!void {
    while (true) {
        _ = check(linux.flock(fd, std.posix.LOCK.EX)) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        return;
    }
}

/// The system's message for `errno`, as `strerror` gives it (libc: not
/// for a child between `fork` and `execve`).
pub fn errorMessage(errno: c_int) [:0]const u8 {
    return std.mem.span(strerror(errno));
}

/// Loads the local time zone into libc now (`tzset`), so later local-time
/// conversions need no file: a sandbox calls it before it may no longer
/// open /etc/localtime. libc: not for a child between `fork` and `execve`.
pub fn loadTimeZone() void {
    tzset();
}

extern "c" fn strerror(errnum: c_int) [*:0]const u8;
extern "c" fn tzset() void;

/// Closes every descriptor from `first` on.
pub fn closeFrom(first: Descriptor) void {
    _ = linux.close_range(first, std.math.maxInt(Descriptor), .{ .UNSHARE = false, .CLOEXEC = false });
}

/// Makes `target` a copy of `fd` (without close-on-exec), closing what
/// `target` was.
pub fn duplicateTo(fd: Descriptor, target: Descriptor) Error!void {
    _ = try check(linux.dup2(fd, target));
}

/// Clears close-on-exec on `fd`, so the program `execve` starts inherits
/// it.
pub fn inheritOnExec(fd: Descriptor) Error!void {
    _ = try check(linux.fcntl(fd, linux.F.SETFD, 0));
}

/// Reads into `buffer`: the byte count, 0 at the end of the stream.
pub fn read(fd: Descriptor, buffer: []u8) Error!usize {
    return check(linux.read(fd, buffer.ptr, buffer.len));
}

/// Writes from `bytes`: the byte count written.
pub fn write(fd: Descriptor, bytes: []const u8) Error!usize {
    return check(linux.write(fd, bytes.ptr, bytes.len));
}

/// Writes all of `bytes` to a blocking descriptor, such as `stdout` or
/// `stderr`, again after a signal. Stops at the first failure.
pub fn writeAll(fd: Descriptor, bytes: []const u8) Error!void {
    var rest = bytes;
    while (rest.len > 0) {
        const n = write(fd, rest) catch |err| switch (err) {
            error.Interrupted => continue,
            else => return err,
        };
        if (n == 0) return error.Failed;
        rest = rest[n..];
    }
}

/// `writeAll` for a process's own output: help text, usage errors, log
/// lines. A failure is dropped, as there is nowhere left to report it: a
/// closed stdout (`| head`) or a full disk behind stderr must neither stop
/// the program nor change its exit status.
pub fn writeBestEffort(fd: Descriptor, bytes: []const u8) void {
    writeAll(fd, bytes) catch {};
}

// -------------------------------------------------------------- signals

/// Ignores SIGPIPE in this process, so that writing to a connection the
/// peer closed fails with `EPIPE` instead of ending the process (libuv
/// writes with plain `write` on Linux). Call it once at startup. Ignored
/// signals stay ignored across `execve`: a child that wants the default
/// resets it (`restoreBrokenPipe`) between `fork` and `execve`.
pub fn ignoreBrokenPipe() void {
    setBrokenPipe(std.posix.SIG.IGN);
}

/// SIGPIPE's default action again; async-signal-safe.
pub fn restoreBrokenPipe() void {
    setBrokenPipe(std.posix.SIG.DFL);
}

fn setBrokenPipe(handler: ?std.posix.Sigaction.handler_fn) void {
    const action: std.posix.Sigaction = .{ .handler = .{ .handler = handler }, .mask = std.posix.sigemptyset(), .flags = 0 };
    std.posix.sigaction(.PIPE, &action, null);
}

// ---------------------------------------------------------- confinement

/// Sets both the soft and the hard limit of `resource`.
pub fn setLimit(resource: Resource, value: u64) Error!void {
    const limit = linux.rlimit{ .cur = value, .max = value };
    _ = try check(linux.setrlimit(resource, &limit));
}

/// Moves the process into new namespaces: `flags` of `linux.CLONE`.
pub fn unshare(flags: usize) Error!void {
    _ = try check(linux.unshare(flags));
}

/// `no_new_privs`: `execve` never grants privileges again.
pub fn noNewPrivileges() Error!void {
    _ = try check(linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0));
}

/// No core dumps and no ptrace attach by other processes of the user.
pub fn notDumpable() void {
    _ = linux.prctl(@backingInt(linux.PR.SET_DUMPABLE), 0, 0, 0, 0);
}

/// Installs a seccomp filter program; `noNewPrivileges` comes first.
pub fn installSeccomp(filter: []const FilterInstruction) Error!void {
    const program = FilterProgram{ .len = @intCast(filter.len), .filter = filter.ptr };
    _ = try check(linux.seccomp(linux.SECCOMP.SET_MODE_FILTER, 0, &program));
}

// ---------------------------------------------------------------- time

/// Monotonic nanoseconds, for deadlines (`clock_gettime`, which a seccomp
/// filter may allow where other clocks are not).
pub fn monotonicNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Sleeps the calling thread for `ns` nanoseconds (`nanosleep`); a signal
/// may end it early.
pub fn sleepNs(ns: u64) void {
    var remaining: linux.timespec = .{ .sec = @intCast(ns / std.time.ns_per_s), .nsec = @intCast(ns % std.time.ns_per_s) };
    _ = linux.nanosleep(&remaining, null);
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "writeBestEffort drops a write to a closed pipe" {
    var fds: [2]Descriptor = undefined;
    _ = try check(linux.pipe2(&fds, .{ .CLOEXEC = true }));
    close(fds[0]);
    defer close(fds[1]);
    // A pipe without a reader: Zig's start code ignores SIGPIPE, so the
    // write fails with EPIPE instead of ending the process.
    try testing.expectError(error.Failed, writeAll(fds[1], "lost"));
    writeBestEffort(fds[1], "lost");
}

test "setenv and unsetenv change the environment" {
    try setenv("TAGLINE_OS_TEST_VARIABLE", "one");
    try testing.expectEqualStrings("one", getenv("TAGLINE_OS_TEST_VARIABLE").?);
    try setenv("TAGLINE_OS_TEST_VARIABLE", "two");
    try testing.expectEqualStrings("two", getenv("TAGLINE_OS_TEST_VARIABLE").?);
    try unsetenv("TAGLINE_OS_TEST_VARIABLE");
    try testing.expect(getenv("TAGLINE_OS_TEST_VARIABLE") == null);
    try unsetenv("TAGLINE_OS_TEST_VARIABLE");
}

test "cwd is an absolute path" {
    var buffer: [4096]u8 = undefined;
    const path = try cwd(&buffer);
    try testing.expect(path.len > 0 and path[0] == '/');
    try testing.expect(std.mem.indexOfScalar(u8, path, 0) == null);
    var small: [1]u8 = undefined;
    try testing.expectError(error.NameTooLong, cwd(&small));
}

test "a forked child's exit status reaches the parent" {
    const child = try fork() orelse exitNow(7);
    const status = try waitStatus(child);
    try testing.expect(linux.W.IFEXITED(status));
    try testing.expectEqual(@as(u32, 7), linux.W.EXITSTATUS(status));
}

test "a killed child reports its signal" {
    const child = try fork() orelse {
        sleepNs(10 * std.time.ns_per_s);
        exitNow(0);
    };
    try kill(child, .KILL);
    const status = try waitStatus(child);
    try testing.expect(linux.W.IFSIGNALED(status));
    try testing.expectEqual(linux.SIG.KILL, linux.W.TERMSIG(status));
    try testing.expectError(error.Failed, waitStatus(child));
}

test "a failed execve returns its error" {
    const argv = [_:null]?[*:0]const u8{"/nonexistent/tagline-uv"};
    const envp = [_:null]?[*:0]const u8{};
    try testing.expectError(error.Failed, execve(argv[0].?, &argv, &envp));
}

test "descriptors: open, duplicate, read and write" {
    const fd = try openReadWrite("/dev/null");
    defer close(fd);
    try testing.expectEqual(@as(usize, 3), try write(fd, "abc"));
    var buffer: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try read(fd, &buffer));
    try testing.expectError(error.Failed, read(-1, &buffer));

    const other = try openReadOnly("/dev/null");
    try duplicateTo(fd, other);
    try testing.expectEqual(@as(usize, 0), linux.fcntl(other, linux.F.GETFD, 0) & linux.FD_CLOEXEC);
    close(other);
    try testing.expect(linux.fcntl(fd, linux.F.GETFD, 0) & linux.FD_CLOEXEC != 0);
    try inheritOnExec(fd);
    try testing.expectEqual(@as(usize, 0), linux.fcntl(fd, linux.F.GETFD, 0) & linux.FD_CLOEXEC);
    try testing.expectError(error.Failed, inheritOnExec(-1));
    try testing.expect(pid() > 0 and parentPid() > 0);
}

test "openTcp gives a stream socket" {
    const fd = try openTcp();
    defer close(fd);
    var so_type: i32 = 0;
    var len: linux.socklen_t = @sizeOf(i32);
    try testing.expectEqual(@as(usize, 0), linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.TYPE, @ptrCast(&so_type), &len));
    try testing.expectEqual(@as(i32, linux.SOCK.STREAM), so_type);
}

test "writeAll writes everything and reports a bad descriptor" {
    const fd = try openReadWrite("/dev/null");
    defer close(fd);
    try writeAll(fd, "a line\n");
    try testing.expectError(error.Failed, writeAll(-1, "x"));
}

test "waitStatusNow returns null while the child runs" {
    const child = try fork() orelse {
        sleepNs(10 * std.time.ns_per_s);
        exitNow(0);
    };
    try testing.expectEqual(@as(?u32, null), try waitStatusNow(child));
    try kill(child, .KILL);
    while (try waitStatusNow(child) == null) sleepNs(std.time.ns_per_ms);
}

test "duplicate, closeOnExec and isOpen" {
    const fd = try openReadWrite("/dev/null");
    const copy = try duplicate(fd);
    try testing.expect(copy != fd and isOpen(copy));
    try testing.expect(linux.fcntl(copy, linux.F.GETFD, 0) & linux.FD_CLOEXEC != 0);
    try inheritOnExec(copy);
    try closeOnExec(copy);
    try testing.expect(linux.fcntl(copy, linux.F.GETFD, 0) & linux.FD_CLOEXEC != 0);
    close(copy);
    close(fd);
    try testing.expect(!isOpen(copy));
}

test "getenv finds a set variable and nothing else" {
    try testing.expect(getenv("PATH") != null);
    try testing.expectEqual(@as(?[:0]const u8, null), getenv("TAGLINE_UV_SURELY_UNSET"));
    try testing.expectEqual(@as(?[:0]const u8, null), getenv("PAT"));
    try testing.expect(uid() == linux.getuid() and effectiveUid() == linux.geteuid());
}

test "a file lock excludes another process until it is released" {
    var path_buffer: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "/tmp/tagline-uv-lock-{d}", .{pid()}, 0);
    const fd = @as(Descriptor, @intCast(try check(linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600))));
    defer _ = linux.unlinkat(linux.AT.FDCWD, path, 0);
    defer close(fd);
    try testing.expect(try tryLockFile(fd));
    // POSIX record locks belong to the process: ask from a child.
    const child = try fork() orelse {
        const other = openReadWrite(path) catch exitNow(2);
        const locked = tryLockFile(other) catch exitNow(3);
        exitNow(if (locked) 1 else 0);
    };
    try testing.expectEqual(@as(u32, 0), linux.W.EXITSTATUS(try waitStatus(child)));
    unlockFile(fd);
    const again = try fork() orelse {
        const other = openReadWrite(path) catch exitNow(2);
        const locked = tryLockFile(other) catch exitNow(3);
        exitNow(if (locked) 0 else 1);
    };
    try testing.expectEqual(@as(u32, 0), linux.W.EXITSTATUS(try waitStatus(again)));
}

test "flockExclusive excludes another open file description" {
    var path_buffer: [64]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "/tmp/tagline-uv-flock-{d}", .{pid()}, 0);
    const fd = @as(Descriptor, @intCast(try check(linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600))));
    defer _ = linux.unlinkat(linux.AT.FDCWD, path, 0);
    try flockExclusive(fd);
    const other = try openReadWrite(path);
    defer close(other);
    try testing.expectEqual(linux.E.AGAIN, linux.errno(linux.flock(other, std.posix.LOCK.EX | std.posix.LOCK.NB)));
    close(fd);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(other, std.posix.LOCK.EX | std.posix.LOCK.NB)));
}

test "loadTimeZone can be called again" {
    loadTimeZone();
    loadTimeZone();
}

test "errorMessage gives the system's text" {
    try testing.expectEqualStrings("No such file or directory", errorMessage(@backingInt(linux.E.NOENT)));
}

test "monotonicNs advances across sleepNs" {
    const start = monotonicNs();
    sleepNs(2 * std.time.ns_per_ms);
    try testing.expect(monotonicNs() - start >= 2 * std.time.ns_per_ms);
}
