//! systemd socket activation and readiness notification for `lorawan
//! serve`, on top of the pure `sd_daemon` module.
//!
//! - `takeListenFd(name)`: the inherited datagram socket named `name`.
//!   `LISTEN_PID`, `LISTEN_FDS` and `LISTEN_FDNAMES` are removed from the
//!   environment whatever the outcome, and every inherited descriptor gets
//!   close-on-exec.
//! - `Notifier`: reads and removes `NOTIFY_SOCKET`; `notify` sends one
//!   datagram on a non-blocking socket and only ever logs failures.

const std = @import("std");
const unix = @import("unix.zig");
const sd = @import("../../../lib/lorawan/gwmp/sd_daemon.zig");
const logger = @import("../../../lib/logger.zig");
const ocaml_parse = @import("../../../lib/compat/ocaml_parse.zig");

pub const log_source = "lorawan.systemd";

/// An inherited socket: the descriptor and its bound address.
pub const Inherited = struct {
    fd: c_int,
    address: std.c.sockaddr.storage,
};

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

pub const Taken = union(enum) { ok: Inherited, err: Message };

const env_names = [_][*:0]const u8{ "LISTEN_PID", "LISTEN_FDS", "LISTEN_FDNAMES" };

/// `take_listen_fd`.
pub fn takeListenFd(name: []const u8) Taken {
    return takeListenFdImpl(name, true);
}

/// Like `takeListenFd`, but leaves socket activation variables in the
/// process environment for runtimes that scan it lazily from worker threads.
pub fn takeListenFdPreservingEnvironment(name: []const u8) Taken {
    return takeListenFdImpl(name, false);
}

fn takeListenFdImpl(name: []const u8, clear_environment: bool) Taken {
    // Copy the values before unsetting them: unsetenv may free them.
    var copies: [3][4096]u8 = undefined;
    var values: [3]?[]const u8 = undefined;
    for (env_names, 0..) |n, i| {
        values[i] = if (unix.getenv(n)) |v| blk: {
            const len = @min(v.len, copies[i].len);
            @memcpy(copies[i][0..len], v[0..len]);
            break :blk copies[i][0..len];
        } else null;
    }
    if (clear_environment) for (env_names) |n| unix.unset(n);
    var msg: Message = .{};
    var out: [sd.max_listen_fds]sd.ListenFd = undefined;
    const fds = switch (sd.listenFds(.{ .pid = std.c.getpid(), .listen_pid = values[0], .listen_fds = values[1], .listen_fdnames = values[2] }, &out)) {
        .ok => |l| l,
        .err => |e| {
            msg.set("socket activation: {f}", .{e});
            return .{ .err = msg };
        },
    };
    if (fds.len == 0) {
        msg.set("socket activation: no inherited sockets (LISTEN_FDS and LISTEN_PID are not set)", .{});
        return .{ .err = msg };
    }
    // Like sd_listen_fds(3): none of them leaks into child processes.
    for (fds) |f| _ = std.c.fcntl(f.fd, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    const found = for (fds) |f| {
        if (std.mem.eql(u8, f.name, name)) break f;
    } else {
        var w: std.Io.Writer = .fixed(&msg.buf);
        w.print("socket activation: no inherited socket named {f} (LISTEN_FDNAMES has ", .{ocaml_parse.quoted(name)}) catch {};
        for (fds, 0..) |f, i| {
            if (i > 0) w.writeAll(", ") catch {};
            w.print("{f}", .{ocaml_parse.quoted(f.name)}) catch {};
        }
        w.writeAll(")") catch {};
        msg.len = w.end;
        return .{ .err = msg };
    };
    const n = found.fd;
    const q = ocaml_parse.quoted(name);
    var so_type: c_int = 0;
    var len: std.c.socklen_t = @sizeOf(c_int);
    if (std.c.getsockopt(n, std.c.SOL.SOCKET, std.c.SO.TYPE, &so_type, &len) != 0) {
        msg.set("socket activation: descriptor {d} ({f}): {s}: {s}", .{ n, q, "getsockopt", unix.Error.last("", "").message() });
        return .{ .err = msg };
    }
    if (so_type != std.c.SOCK.DGRAM) {
        msg.set("socket activation: descriptor {d} ({f}) is not a datagram socket", .{ n, q });
        return .{ .err = msg };
    }
    var storage: std.c.sockaddr.storage = undefined;
    var alen: std.c.socklen_t = @sizeOf(std.c.sockaddr.storage);
    if (std.c.getsockname(n, @ptrCast(&storage), &alen) != 0) {
        msg.set("socket activation: descriptor {d} ({f}): {s}: {s}", .{ n, q, "getsockname", unix.Error.last("", "").message() });
        return .{ .err = msg };
    }
    if (storage.family != std.c.AF.INET and storage.family != std.c.AF.INET6) {
        msg.set("socket activation: descriptor {d} ({f}) is not an inet socket", .{ n, q });
        return .{ .err = msg };
    }
    return .{ .ok = .{ .fd = n, .address = storage } };
}

/// `notifier`: the target of `NOTIFY_SOCKET` (removed from the
/// environment), and a socket opened on first use.
pub const Notifier = struct {
    target: ?std.c.sockaddr.un = null,
    target_len: std.c.socklen_t = 0,
    socket: ?c_int = null,

    pub fn init() Notifier {
        return initWithEnvironmentCleanup(true);
    }

    /// Read `NOTIFY_SOCKET` without mutating environ. Useful when a threaded
    /// std.Io backend may initialize its environment view after this call.
    pub fn initPreservingEnvironment() Notifier {
        return initWithEnvironmentCleanup(false);
    }

    fn initWithEnvironmentCleanup(clear_environment: bool) Notifier {
        var self: Notifier = .{};
        var copy: [sd.max_notify_address_bytes + 2]u8 = undefined;
        const value: ?[]const u8 = if (unix.getenv("NOTIFY_SOCKET")) |v| blk: {
            const len = @min(v.len, copy.len);
            @memcpy(copy[0..len], v[0..len]);
            break :blk copy[0..len];
        } else null;
        if (clear_environment) unix.unset("NOTIFY_SOCKET");
        const v = value orelse return self;
        switch (sd.notifyAddress(v)) {
            .ok => |a| {
                var path: [sd.max_notify_address_bytes + 1]u8 = undefined;
                const sun = a.sunPath(&path);
                var addr: std.c.sockaddr.un = .{ .path = @splat(0) };
                @memcpy(addr.path[0..sun.len], sun);
                self.target = addr;
                self.target_len = @intCast(@offsetOf(std.c.sockaddr.un, "path") + sun.len);
            },
            .err => |e| {
                var buf: [256]u8 = undefined;
                logger.warn(log_source, "notify_disabled", std.fmt.bufPrint(&buf, "notifications disabled: {f}", .{e}) catch "notifications disabled", .{});
            },
        }
        return self;
    }

    pub fn deinit(self: *Notifier) void {
        if (self.socket) |s| _ = std.c.close(s);
        self.socket = null;
    }

    fn openSocket(self: *Notifier) ?c_int {
        if (self.socket) |s| return s;
        // Never block the server on a slow or full notify socket.
        const s = std.c.socket(std.c.AF.UNIX, std.c.SOCK.DGRAM | std.c.SOCK.CLOEXEC | std.c.SOCK.NONBLOCK, 0);
        if (s < 0) return null;
        self.socket = s;
        return s;
    }

    /// `notify`.
    pub fn notify(self: *Notifier, messages: []const sd.Message) void {
        const dst = self.target orelse return;
        var buf: [1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        sd.render(&w, messages) catch {};
        const payload = w.buffered();
        var text: [1200]u8 = undefined;
        const s = self.openSocket() orelse {
            const e = unix.Error.last("socket", "");
            logger.warn(log_source, "notify_failed", std.fmt.bufPrint(&text, "notify {f} failed: socket: {s}", .{ ocaml_parse.quoted(payload), e.message() }) catch "notify failed", .{});
            return;
        };
        const sent = std.c.sendto(s, payload.ptr, payload.len, 0, @ptrCast(&dst), self.target_len);
        if (sent < 0) {
            const e = unix.Error.last("sendto", "");
            logger.warn(log_source, "notify_failed", std.fmt.bufPrint(&text, "notify {f} failed: sendto: {s}", .{ ocaml_parse.quoted(payload), e.message() }) catch "notify failed", .{});
        } else if (@as(usize, @intCast(sent)) != payload.len) {
            logger.warn(log_source, "notify_short", std.fmt.bufPrint(&text, "notify: short send ({d} bytes)", .{sent}) catch "notify: short send", .{});
        } else {
            logger.debug(log_source, "notify", std.fmt.bufPrint(&text, "notify: {f}", .{ocaml_parse.quoted(payload)}) catch "notify", .{});
        }
    }

    /// `notify_status`: `extra` then `STATUS=text`.
    pub fn notifyStatus(self: *Notifier, extra: []const sd.Message, text: []const u8) void {
        var all: [8]sd.Message = undefined;
        const n = @min(extra.len, all.len - 1);
        @memcpy(all[0..n], extra[0..n]);
        switch (sd.status(text)) {
            .ok => |s| {
                all[n] = s;
                self.notify(all[0 .. n + 1]);
            },
            .err => |e| {
                var buf: [256]u8 = undefined;
                logger.warn(log_source, "notify_invalid", std.fmt.bufPrint(&buf, "notify: {f}", .{e}) catch "notify: invalid status", .{});
                self.notify(all[0..n]);
            },
        }
    }
};

// PORT STATUS
// source: bin/lns-basic/systemd.ml
// status: complete
// divergences: `SO_TYPE` is compared with `SOCK_DGRAM` directly (Zig's
//   constant is the platform's); environment values longer than 4096
//   bytes are truncated before parsing
