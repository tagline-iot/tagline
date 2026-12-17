//! Port of test/lorawan/sd_daemon_test.ml: no environment, sockets or I/O.

const std = @import("std");
const testing = std.testing;
const D = @import("../sd_daemon.zig");

const Opts = struct {
    pid: i64 = 42,
    listen_pid: ?[]const u8 = null,
    listen_fds: ?[]const u8 = null,
    listen_fdnames: ?[]const u8 = null,
};

var buf: [D.max_listen_fds]D.ListenFd = undefined;

fn fds(o: Opts) @import("../../../result.zig").Result([]D.ListenFd, D.Error) {
    return D.listenFds(.{ .pid = o.pid, .listen_pid = o.listen_pid, .listen_fds = o.listen_fds, .listen_fdnames = o.listen_fdnames }, &buf);
}

fn expectOk(expected: []const D.ListenFd, o: Opts) !void {
    const got = fds(o).ok;
    try testing.expectEqual(expected.len, got.len);
    for (expected, got) |e, g| {
        try testing.expectEqualStrings(e.name, g.name);
        try testing.expectEqual(e.fd, g.fd);
    }
}

fn expectErr(expected: D.Error, o: Opts) !void {
    const e = fds(o).err;
    if (!e.eql(expected)) {
        std.debug.print("got {f}, expected {f}\n", .{ e, expected });
        return error.TestUnexpectedResult;
    }
}

test "sd daemon absent" {
    try expectOk(&.{}, .{});
    try expectOk(&.{}, .{ .listen_fdnames = "gwmp" });
    try expectErr(.{ .missing_variable = "LISTEN_PID" }, .{ .listen_fds = "1" });
    try expectErr(.{ .missing_variable = "LISTEN_FDS" }, .{ .listen_pid = "42" });
}

test "sd daemon ok" {
    try expectOk(&.{.{ .name = "gwmp", .fd = 3 }}, .{ .listen_pid = "42", .listen_fds = "1", .listen_fdnames = "gwmp" });
    try expectOk(&.{ .{ .name = "a", .fd = 3 }, .{ .name = "b", .fd = 4 }, .{ .name = "c", .fd = 5 } }, .{ .listen_pid = "42", .listen_fds = "3", .listen_fdnames = "a:b:c" });
    try expectOk(&.{.{ .name = "unknown", .fd = 3 }}, .{ .listen_pid = "42", .listen_fds = "1" });
    try expectOk(&.{}, .{ .listen_pid = "42", .listen_fds = "0" });
    try expectOk(&.{}, .{ .listen_pid = "42", .listen_fds = "0", .listen_fdnames = "" });
    var names: std.Io.Writer.Allocating = .init(testing.allocator);
    defer names.deinit();
    for (0..64) |i| try names.writer.print("{s}n{d}", .{ if (i == 0) "" else ":", i });
    const l = fds(.{ .listen_pid = "42", .listen_fds = "64", .listen_fdnames = names.written() }).ok;
    try testing.expectEqual(64, l.len);
    try testing.expectEqualStrings("n63", l[63].name);
    try testing.expectEqual(@as(i32, 66), l[63].fd);
    try expectOk(&.{.{ .name = "x", .fd = 3 }}, .{ .listen_pid = "042", .listen_fds = "01", .listen_fdnames = "x" });
}

test "sd daemon numbers" {
    for ([_][]const u8{ "", "-1", "+1", "0x1", "1_0", " 1", "1 ", "abc", "1\n", "99999999999999999999999" }) |v| {
        try expectErr(.{ .invalid_number = .{ .variable = "LISTEN_PID", .value = v } }, .{ .listen_pid = v, .listen_fds = "1" });
        try expectErr(.{ .invalid_number = .{ .variable = "LISTEN_FDS", .value = v } }, .{ .listen_pid = "42", .listen_fds = v });
    }
    try expectErr(.{ .invalid_number = .{ .variable = "LISTEN_PID", .value = "0" } }, .{ .pid = 0, .listen_pid = "0", .listen_fds = "1" });
}

test "sd daemon pid" {
    try expectErr(.{ .pid_mismatch = .{ .pid = 42, .listen_pid = 41 } }, .{ .listen_pid = "41", .listen_fds = "1", .listen_fdnames = "gwmp" });
    // The PID is checked before the names.
    try expectErr(.{ .pid_mismatch = .{ .pid = 42, .listen_pid = 41 } }, .{ .listen_pid = "41", .listen_fds = "1", .listen_fdnames = "a:b" });
}

test "sd daemon bounds and names" {
    try expectErr(.{ .too_many_fds = .{ .count = 65, .max = 64 } }, .{ .listen_pid = "42", .listen_fds = "65" });
    try expectErr(.{ .name_count_mismatch = .{ .fds = 2, .names = 1 } }, .{ .listen_pid = "42", .listen_fds = "2", .listen_fdnames = "a" });
    try expectErr(.{ .name_count_mismatch = .{ .fds = 1, .names = 2 } }, .{ .listen_pid = "42", .listen_fds = "1", .listen_fdnames = "a:b" });
    try expectErr(.{ .name_count_mismatch = .{ .fds = 1, .names = 0 } }, .{ .listen_pid = "42", .listen_fds = "1", .listen_fdnames = "" });
    try expectErr(.{ .empty_name = .{ .index = 1 } }, .{ .listen_pid = "42", .listen_fds = "2", .listen_fdnames = "a:" });
    try expectErr(.{ .empty_name = .{ .index = 0 } }, .{ .listen_pid = "42", .listen_fds = "2", .listen_fdnames = ":a" });
    try expectErr(.{ .duplicate_name = "a" }, .{ .listen_pid = "42", .listen_fds = "3", .listen_fdnames = "a:b:a" });
    // Unnamed descriptors share "unknown": several of them are ambiguous.
    try expectErr(.{ .duplicate_name = "unknown" }, .{ .listen_pid = "42", .listen_fds = "2" });
}

fn expectRendered(expected: []const u8, messages: []const D.Message) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try D.render(&out.writer, messages);
    try testing.expectEqualStrings(expected, out.written());
}

test "sd daemon messages" {
    try expectRendered("READY=1", &.{D.ready});
    try expectRendered("STOPPING=1", &.{D.stopping});
    try expectRendered("STATUS=active", &.{D.status("active").ok});
    try expectRendered("STATUS=", &.{D.status("").ok});
    try testing.expect(D.status("a\nb").err.eql(.{ .invalid_status = "a\nb" }));
    try testing.expect(D.status("a\x00") == .err);
    const s = D.status("standby").ok;
    try expectRendered("READY=1\nSTATUS=standby", &.{ D.ready, s });
    try expectRendered("STOPPING=1", &.{D.stopping});
    try expectRendered("", &.{});
}

test "sd daemon notify address" {
    try testing.expectEqualStrings("/run/systemd/notify", D.notifyAddress("/run/systemd/notify").ok.path);
    var sun: [D.max_notify_address_bytes + 1]u8 = undefined;
    try testing.expectEqualStrings("\x00sd-notify/1", D.notifyAddress("@sd-notify/1").ok.sunPath(&sun));
    const x107: [107]u8 = @splat('x');
    const x106: [106]u8 = @splat('x');
    for ([_][]const u8{ "", "@", "relative/path", "vsock:2:1234", "/a\x00b", "/" ++ x107, "@" ++ x107 }) |s|
        try testing.expect(D.notifyAddress(s).err.eql(.{ .invalid_notify_address = s }));
    try testing.expect(D.notifyAddress("/" ++ x106) == .ok);
    try testing.expect(D.notifyAddress("@" ++ x106) == .ok);
}

test "sd daemon error strings" {
    for ([_]D.Error{
        .{ .missing_variable = "LISTEN_PID" },
        .{ .invalid_number = .{ .variable = "LISTEN_FDS", .value = "x" } },
        .{ .pid_mismatch = .{ .pid = 1, .listen_pid = 2 } },
        .{ .too_many_fds = .{ .count = 65, .max = 64 } },
        .{ .name_count_mismatch = .{ .fds = 1, .names = 2 } },
        .{ .empty_name = .{ .index = 0 } },
        .{ .duplicate_name = "a" },
        .{ .invalid_notify_address = "x" },
        .{ .invalid_status = "a\nb" },
    }) |e| {
        var b: [128]u8 = undefined;
        try testing.expect((try std.fmt.bufPrint(&b, "{f}", .{e})).len > 0);
    }
}

// PORT STATUS
// source: test/lorawan/sd_daemon_test.ml
// status: complete
