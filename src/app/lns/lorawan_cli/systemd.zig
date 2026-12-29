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
const os = @import("os").process;
const os_socket = @import("os").socket;
const unix = @import("unix.zig");
const uv = @import("uv");
const UnixDatagram = os_socket.UnixDatagram;
const sd = @import("../../../lib/sd_daemon.zig");
const logger = @import("../../../lib/logger.zig");
const parse = @import("compat").parse;

pub const log_source = "lorawan.systemd";

/// An inherited socket: the descriptor and its bound address.
pub const Inherited = struct {
    fd: c_int,
    address: os_socket.Address,
};

pub const Message = @import("handover.zig").Message;

pub const Taken = union(enum) { ok: Inherited, err: Message };

const env_names = [_][*:0]const u8{ "LISTEN_PID", "LISTEN_FDS", "LISTEN_FDNAMES" };

/// The names of `fds`, quoted and separated by commas.
const QuotedNames = struct {
    fds: []const sd.ListenFd,

    pub fn format(self: QuotedNames, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.fds, 0..) |f, i| {
            if (i > 0) try w.writeAll(", ");
            try w.print("{f}", .{parse.quoted(f.name)});
        }
    }
};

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
    const fds = switch (sd.listenFds(.{ .pid = os.pid(), .listen_pid = values[0], .listen_fds = values[1], .listen_fdnames = values[2] }, &out)) {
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
    // Like sd_listen_fds(3): none of them leaks into child processes. It
    // fails only on a descriptor that is not open, which cannot leak; the
    // one taken is checked below.
    for (fds) |f| os.closeOnExec(f.fd) catch {};
    const found = for (fds) |f| {
        if (std.mem.eql(u8, f.name, name)) break f;
    } else {
        msg.set("socket activation: no inherited socket named {f} (LISTEN_FDNAMES has {f})", .{ parse.quoted(name), QuotedNames{ .fds = fds } });
        return .{ .err = msg };
    };
    const n = found.fd;
    const q = parse.quoted(name);
    var failure: os_socket.Failure = undefined;
    const seen = os_socket.inspect(n, &failure) orelse {
        const e: unix.Error = .{ .code = failure.errno, .function = failure.call };
        msg.set("socket activation: descriptor {d} ({f}): {s}: {s}", .{ n, q, failure.call, e.message() });
        return .{ .err = msg };
    };
    if (!seen.datagram) {
        msg.set("socket activation: descriptor {d} ({f}) is not a datagram socket", .{ n, q });
        return .{ .err = msg };
    }
    const storage = seen.address;
    if (os_socket.endpointOf(&storage) == null) {
        msg.set("socket activation: descriptor {d} ({f}) is not an inet socket", .{ n, q });
        return .{ .err = msg };
    }
    return .{ .ok = .{ .fd = n, .address = storage } };
}

/// `notifier`: the target of `NOTIFY_SOCKET` (removed from the
/// environment), and a socket opened on first use.
pub const Notifier = struct {
    /// The `sun_path` bytes of the target.
    target: ?[UnixDatagram.max_path]u8 = null,
    target_len: usize = 0,
    socket: ?UnixDatagram = null,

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
                var target: [UnixDatagram.max_path]u8 = @splat(0);
                @memcpy(target[0..sun.len], sun);
                self.target = target;
                self.target_len = sun.len;
            },
            .err => |e| {
                var buf: [256]u8 = undefined;
                logger.warn(log_source, "notify_disabled", std.fmt.bufPrint(&buf, "notifications disabled: {f}", .{e}) catch "notifications disabled", .{});
            },
        }
        return self;
    }

    pub fn deinit(self: *Notifier) void {
        if (self.socket) |s| s.close();
        self.socket = null;
    }

    fn openSocket(self: *Notifier, failure: *os_socket.Failure) ?UnixDatagram {
        if (self.socket) |s| return s;
        // Never block the server on a slow or full notify socket.
        const s = UnixDatagram.open(failure) orelse return null;
        self.socket = s;
        return s;
    }

    /// `notify`.
    pub fn notify(self: *Notifier, messages: []const sd.Message) void {
        const dst = &(self.target orelse return);
        var buf: [1024]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        var text: [1200]u8 = undefined;
        // A cut payload would tell systemd something else: send nothing.
        sd.render(&w, messages) catch {
            logger.warn(log_source, "notify_too_long", std.fmt.bufPrint(&text, "notify: the message is longer than {d} bytes; not sent", .{buf.len}) catch "notify: message too long", .{});
            return;
        };
        const payload = w.buffered();
        var failure: os_socket.Failure = undefined;
        const s = self.openSocket(&failure) orelse {
            const e: unix.Error = .{ .code = failure.errno, .function = failure.call };
            logger.warn(log_source, "notify_failed", std.fmt.bufPrint(&text, "notify {f} failed: socket: {s}", .{ parse.quoted(payload), e.message() }) catch "notify failed", .{});
            return;
        };
        const sent = s.sendTo(dst[0..self.target_len], payload, &failure) orelse {
            const e: unix.Error = .{ .code = failure.errno, .function = failure.call };
            logger.warn(log_source, "notify_failed", std.fmt.bufPrint(&text, "notify {f} failed: sendto: {s}", .{ parse.quoted(payload), e.message() }) catch "notify failed", .{});
            return;
        };
        if (sent != payload.len) {
            logger.warn(log_source, "notify_short", std.fmt.bufPrint(&text, "notify: short send ({d} bytes)", .{sent}) catch "notify: short send", .{});
        } else {
            logger.debug(log_source, "notify", std.fmt.bufPrint(&text, "notify: {f}", .{parse.quoted(payload)}) catch "notify", .{});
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

// Port of test/lorawan/systemd_test.ml: `takeListenFd` removes the
// socket-activation variables whatever the outcome, and `Notifier` removes
// `NOTIFY_SOCKET`. Descriptor 3 is used only when it is free in this
// process; otherwise that part is skipped.
fn setListen(pid: i64) !void {
    var buf: [32]u8 = undefined;
    const text = try std.fmt.bufPrintSentinel(&buf, "{d}", .{pid}, 0);
    try os.setenv("LISTEN_PID", text);
    try os.setenv("LISTEN_FDS", "1");
    try os.setenv("LISTEN_FDNAMES", "gwmp");
}

fn unset() bool {
    return unix.getenv("LISTEN_PID") == null and unix.getenv("LISTEN_FDS") == null and unix.getenv("LISTEN_FDNAMES") == null;
}

fn fd3Free() bool {
    return !os.isOpen(3);
}

test "socket activation and notify variables are consumed" {
    const pid: i64 = os.pid();
    // A PID mismatch is an error, and the variables are still removed.
    try setListen(pid + 1);
    try std.testing.expect(takeListenFd("gwmp") == .err);
    try std.testing.expect(unset());
    try std.testing.expect(takeListenFd("gwmp") == .err);
    // Socket activation passes descriptors from 3 on. A copy of the bound
    // socket outlives the private loop that made it, and the check for a
    // free 3 follows: libuv keeps descriptors open after its first loop.
    const bound = try uv.Socket.bindLoopback(std.testing.allocator, .udp);
    const copy = try os.duplicate(bound.descriptor());
    bound.close();
    defer os.close(copy);
    if (fd3Free()) {
        try os.duplicateTo(copy, 3);
        defer os.close(3);
        try setListen(pid);
        switch (takeListenFd("gwmp")) {
            .ok => |i| {
                try std.testing.expectEqual(@as(c_int, 3), i.fd);
                const endpoint = os_socket.endpointOf(&i.address).?;
                try std.testing.expectEqual([4]u8{ 127, 0, 0, 1 }, endpoint.v4.octets);
            },
            .err => |m| {
                std.debug.print("takeListenFd: {s}\n", .{m.text()});
                return error.TestUnexpectedResult;
            },
        }
        try std.testing.expect(unset());
        // Taking it again fails: the environment is gone.
        try std.testing.expect(takeListenFd("gwmp") == .err);
    } else {
        std.debug.print("systemd_test: descriptor 3 in use; success case skipped\n", .{});
    }
    try os.setenv("NOTIFY_SOCKET", "@lorawan-systemd-test");
    var n = Notifier.init();
    defer n.deinit();
    try std.testing.expect(unix.getenv("NOTIFY_SOCKET") == null);
    // Nobody listens on that abstract name: a warning, never a failure.
    n.notifyStatus(&.{}, "active");
    n.notifyStatus(&.{}, "bad\nstatus");
}

test "takeListenFd error wording" {
    try os.setenv("LISTEN_PID", "1");
    try os.setenv("LISTEN_FDS", "1");
    try os.unsetenv("LISTEN_FDNAMES");
    const got = takeListenFd("gwmp");
    try std.testing.expect(got == .err);
    try std.testing.expect(std.mem.startsWith(u8, got.err.text(), "socket activation: "));
    try std.testing.expect(unset());
    const none = takeListenFd("gwmp");
    try std.testing.expectEqualStrings("socket activation: no inherited sockets (LISTEN_FDS and LISTEN_PID are not set)", none.err.text());
}

test "takeListenFd names the sockets it found when the wanted one is missing" {
    var buf: [32]u8 = undefined;
    try os.setenv("LISTEN_PID", try std.fmt.bufPrintSentinel(&buf, "{d}", .{os.pid()}, 0));
    try os.setenv("LISTEN_FDS", "2");
    try os.setenv("LISTEN_FDNAMES", "web:metrics");
    const got = takeListenFd("gwmp");
    try std.testing.expectEqualStrings(
        "socket activation: no inherited socket named \"gwmp\" (LISTEN_FDNAMES has \"web\", \"metrics\")",
        got.err.text(),
    );
    try std.testing.expect(unset());
}
