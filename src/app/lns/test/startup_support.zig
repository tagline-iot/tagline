//! Support for the LNS startup tests: runs `tagline` and `tagline-lns-join`
//! as child processes and reads the JSON log records they write to stderr.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;

const paths = @import("lns_test_paths");
const fs = @import("../../../lib/fs.zig");

pub const tagline_exe: []const u8 = paths.tagline_exe;
pub const lns_join_exe: []const u8 = paths.lns_join_exe;

/// How long a test waits for a process to log or exit.
const timeout_ms = 10_000;
const poll_ms = 5;

fn sleepMs(ms: u32) void {
    _ = std.c.nanosleep(&.{ .sec = 0, .nsec = @as(c_long, ms) * std.time.ns_per_ms }, null);
}

/// A fresh directory with mode 0700 from `std.testing.tmpDir`. Its path is
/// relative to the working directory, which the children inherit, so Unix
/// socket paths in it stay short.
pub const TempDir = struct {
    tmp: testing.TmpDir = undefined,
    buf: [64]u8 = undefined,
    path: [:0]const u8 = "",

    pub fn init(self: *TempDir) !void {
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.path = try std.fmt.bufPrintSentinel(&self.buf, ".zig-cache/tmp/{s}", .{self.tmp.sub_path}, 0);
        try fs.chmod(self.path, 0o700);
    }

    pub fn file(self: *const TempDir, arena: Allocator, name: []const u8) ![:0]const u8 {
        return std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ self.path, name }, 0);
    }

    pub fn deinit(self: *TempDir) void {
        self.tmp.cleanup();
    }
};

pub const Kind = enum { udp, tcp };

/// A socket bound to an ephemeral loopback port.
pub const Bound = struct {
    fd: c_int,
    port: u16,

    pub fn loopback(kind: Kind) !Bound {
        const sock_type: c_uint = switch (kind) {
            .udp => std.c.SOCK.DGRAM,
            .tcp => std.c.SOCK.STREAM,
        };
        const fd = std.c.socket(std.c.AF.INET, sock_type | std.c.SOCK.CLOEXEC, 0);
        if (fd < 0) return error.SocketFailed;
        errdefer _ = std.c.close(fd);
        var address: std.c.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f00_0001) };
        if (std.c.bind(fd, @ptrCast(&address), @sizeOf(std.c.sockaddr.in)) != 0) return error.BindFailed;
        var len: std.c.socklen_t = @sizeOf(std.c.sockaddr.in);
        if (std.c.getsockname(fd, @ptrCast(&address), &len) != 0) return error.GetSockNameFailed;
        return .{ .fd = fd, .port = std.mem.bigToNative(u16, address.port) };
    }

    pub fn close(self: Bound) void {
        _ = std.c.close(self.fd);
    }
};

/// A loopback port that was free a moment ago.
pub fn freePort(kind: Kind) !u16 {
    const bound = try Bound.loopback(kind);
    defer bound.close();
    return bound.port;
}

/// A child process with stdin and stdout on /dev/null and stderr in a log
/// file.
pub const Process = struct {
    pid: std.c.pid_t,
    log_path: [:0]const u8,
    status: ?c_int = null,

    /// `argv[0]` is the executable's path. Everything the child touches is
    /// prepared before `fork`.
    pub fn spawn(arena: Allocator, argv: []const []const u8, log_path: [:0]const u8) !Process {
        const args = try arena.allocSentinel(?[*:0]const u8, argv.len, null);
        for (argv, 0..) |arg, i| args[i] = (try arena.dupeSentinel(u8, arg, 0)).ptr;
        const pid = std.c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) {
            // `dup2` clears close-on-exec on the copies.
            if (fs.open(log_path, .{ .access = .write_only, .create = true, .truncate = true, .mode = 0o600 })) |log_file| {
                _ = std.c.dup2(log_file.fd, std.posix.STDERR_FILENO);
            } else |_| {}
            if (fs.open("/dev/null", .{ .access = .read_write })) |null_file| {
                _ = std.c.dup2(null_file.fd, std.posix.STDIN_FILENO);
                _ = std.c.dup2(null_file.fd, std.posix.STDOUT_FILENO);
            } else |_| {}
            _ = std.c.execve(args[0].?, args.ptr, std.c.environ);
            std.c._exit(127);
        }
        return .{ .pid = pid, .log_path = log_path };
    }

    /// True once the process has exited (and been reaped).
    fn ended(self: *Process) bool {
        if (self.status != null) return true;
        var status: c_int = 0;
        if (std.c.waitpid(self.pid, &status, std.c.W.NOHANG) != self.pid) return false;
        self.status = status;
        return true;
    }

    /// The exit code, or null when a signal ended the process.
    fn exitCode(self: *const Process) ?u8 {
        const s: u32 = @bitCast(self.status.?);
        return if (s & 0x7f == 0) @intCast((s >> 8) & 0xff) else null;
    }

    /// Waits for the process to exit; kills it after the timeout.
    pub fn wait(self: *Process) !?u8 {
        var waited: u32 = 0;
        while (!self.ended()) : (waited += poll_ms) {
            if (waited >= timeout_ms) {
                self.kill();
                return error.TestTimeout;
            }
            sleepMs(poll_ms);
        }
        return self.exitCode();
    }

    /// SIGTERM, then `wait`.
    pub fn stop(self: *Process) !?u8 {
        if (self.status == null) _ = std.c.kill(self.pid, std.posix.SIG.TERM);
        return self.wait();
    }

    /// Ends the process if it still runs; for `defer`.
    pub fn kill(self: *Process) void {
        if (self.ended()) return;
        _ = std.c.kill(self.pid, std.posix.SIG.KILL);
        var status: c_int = 0;
        _ = std.c.waitpid(self.pid, &status, 0);
        self.status = status;
    }

    /// The log written so far.
    pub fn log(self: *const Process, arena: Allocator) ![]const u8 {
        const file = fs.open(self.log_path, .{}) catch return "";
        defer file.close();
        var bytes: std.ArrayList(u8) = .empty;
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = file.read(&buf) catch break;
            if (n == 0) break;
            try bytes.appendSlice(arena, buf[0..n]);
        }
        return bytes.items;
    }

    /// Waits until the log has the record `scope`/`event` and returns it.
    /// Fails, printing the log, if the process exits or the timeout passes
    /// first.
    pub fn awaitEvent(self: *Process, arena: Allocator, scope: []const u8, event: []const u8) !Record {
        var waited: u32 = 0;
        while (true) : (waited += poll_ms) {
            var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
            defer scratch.deinit();
            const text = try self.log(scratch.allocator());
            if (try find(arena, text, scope, event)) |record| return record;
            if (self.ended() or waited >= timeout_ms) {
                std.debug.print("no {s} {s} event; log:\n{s}\n", .{ scope, event, text });
                return error.EventNotLogged;
            }
            sleepMs(poll_ms);
        }
    }

    /// The record `scope`/`event` of a process that has exited.
    pub fn expectEvent(self: *const Process, arena: Allocator, scope: []const u8, event: []const u8) !Record {
        const text = try self.log(arena);
        return try find(arena, text, scope, event) orelse {
            std.debug.print("no {s} {s} event; log:\n{s}\n", .{ scope, event, text });
            return error.EventNotLogged;
        };
    }

    pub fn hasEvent(self: *const Process, arena: Allocator, scope: []const u8, event: []const u8) !bool {
        return try find(arena, try self.log(arena), scope, event) != null;
    }
};

/// One `lib/logger` JSON record.
pub const Record = struct {
    level: []const u8,
    message: []const u8,
    fields: std.json.Value,

    pub fn string(self: Record, name: []const u8) ?[]const u8 {
        const value = self.field(name) orelse return null;
        return if (value == .string) value.string else null;
    }

    pub fn integer(self: Record, name: []const u8) ?i64 {
        const value = self.field(name) orelse return null;
        return if (value == .integer) value.integer else null;
    }

    fn field(self: Record, name: []const u8) ?std.json.Value {
        return if (self.fields == .object) self.fields.object.get(name) else null;
    }
};

/// The first record of `log` with this scope and event.
fn find(arena: Allocator, text: []const u8, scope: []const u8, event: []const u8) !?Record {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch continue;
        if (value != .object) continue;
        const object = value.object;
        if (!stringIs(object.get("scope"), scope) or !stringIs(object.get("event"), event)) continue;
        return .{
            .level = text: {
                const level = object.get("level") orelse break :text "";
                break :text if (level == .string) level.string else "";
            },
            .message = text: {
                const message = object.get("message") orelse break :text "";
                break :text if (message == .string) message.string else "";
            },
            .fields = object.get("fields") orelse .null,
        };
    }
    return null;
}

fn stringIs(value: ?std.json.Value, expected: []const u8) bool {
    const v = value orelse return false;
    return v == .string and std.mem.eql(u8, v.string, expected);
}
