//! Port of test/lorawan/systemd_test.ml: `takeListenFd` removes the
//! socket-activation variables whatever the outcome, and `Notifier` removes
//! `NOTIFY_SOCKET`. Descriptor 3 is used only when it is free in this
//! process; otherwise that part is skipped.

const std = @import("std");
const systemd = @import("../systemd.zig");
const unix = @import("../unix.zig");

fn setListen(pid: i64) void {
    var buf: [32]u8 = undefined;
    const text = std.fmt.bufPrintSentinel(&buf, "{d}", .{pid}, 0) catch unreachable;
    _ = unix.setenv("LISTEN_PID", text, 1);
    _ = unix.setenv("LISTEN_FDS", "1", 1);
    _ = unix.setenv("LISTEN_FDNAMES", "gwmp", 1);
}

fn unset() bool {
    return unix.getenv("LISTEN_PID") == null and unix.getenv("LISTEN_FDS") == null and unix.getenv("LISTEN_FDNAMES") == null;
}

fn fd3Free() bool {
    return std.c.fcntl(3, std.c.F.GETFD) < 0;
}

test "socket activation and notify variables are consumed" {
    const pid: i64 = std.c.getpid();
    // A PID mismatch is an error, and the variables are still removed.
    setListen(pid + 1);
    try std.testing.expect(systemd.takeListenFd("gwmp") == .err);
    try std.testing.expect(unset());
    try std.testing.expect(systemd.takeListenFd("gwmp") == .err);
    if (fd3Free()) {
        const s = std.c.socket(std.c.AF.INET, std.c.SOCK.DGRAM, 0);
        try std.testing.expect(s >= 0);
        var addr: std.c.sockaddr.in = .{ .port = 0, .addr = std.mem.nativeToBig(u32, 0x7f000001) };
        try std.testing.expectEqual(@as(c_int, 0), std.c.bind(s, @ptrCast(&addr), @sizeOf(std.c.sockaddr.in)));
        if (s != 3) {
            try std.testing.expectEqual(@as(c_int, 3), std.c.dup2(s, 3));
            _ = std.c.close(s);
        }
        defer _ = std.c.close(3);
        setListen(pid);
        switch (systemd.takeListenFd("gwmp")) {
            .ok => |i| {
                try std.testing.expectEqual(@as(c_int, 3), i.fd);
                try std.testing.expectEqual(@as(c_uint, std.c.AF.INET), @as(c_uint, i.address.family));
                const in: *const std.c.sockaddr.in = @ptrCast(@alignCast(&i.address));
                try std.testing.expectEqual(std.mem.nativeToBig(u32, 0x7f000001), in.addr);
            },
            .err => |m| {
                std.debug.print("takeListenFd: {s}\n", .{m.text()});
                return error.TestUnexpectedResult;
            },
        }
        try std.testing.expect(unset());
        // Taking it again fails: the environment is gone.
        try std.testing.expect(systemd.takeListenFd("gwmp") == .err);
    } else {
        std.debug.print("systemd_test: descriptor 3 in use; success case skipped\n", .{});
    }
    _ = unix.setenv("NOTIFY_SOCKET", "@lorawan-systemd-test", 1);
    var n = systemd.Notifier.init();
    defer n.deinit();
    try std.testing.expect(unix.getenv("NOTIFY_SOCKET") == null);
    // Nobody listens on that abstract name: a warning, never a failure.
    n.notifyStatus(&.{}, "active");
    n.notifyStatus(&.{}, "bad\nstatus");
}

test "takeListenFd error wording" {
    _ = unix.setenv("LISTEN_PID", "1", 1);
    _ = unix.setenv("LISTEN_FDS", "1", 1);
    _ = unix.unsetenv("LISTEN_FDNAMES");
    const got = systemd.takeListenFd("gwmp");
    try std.testing.expect(got == .err);
    try std.testing.expect(std.mem.startsWith(u8, got.err.text(), "socket activation: "));
    try std.testing.expect(unset());
    const none = systemd.takeListenFd("gwmp");
    try std.testing.expectEqualStrings("socket activation: no inherited sockets (LISTEN_FDS and LISTEN_PID are not set)", none.err.text());
}
