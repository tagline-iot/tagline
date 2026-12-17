//! Pure parts of the systemd socket-activation and readiness protocols.
//!
//! Port of lib/lorawan/sd_daemon.ml. `sd_listen_fds(3)` passes inherited
//! sockets through the `LISTEN_PID`, `LISTEN_FDS` and `LISTEN_FDNAMES`
//! environment variables; `sd_notify(3)` sends `KEY=VALUE` datagrams to the
//! socket named by `NOTIFY_SOCKET`. This module only interprets and renders
//! those strings. It does no I/O and never reads the environment itself: the
//! caller passes the values in.

const std = @import("std");
const Writer = std.Io.Writer;
const Result = @import("../../result.zig").Result;
const ocaml_fmt = @import("../../compat/ocaml_fmt.zig");

pub const Error = union(enum) {
    /// Only one of `LISTEN_PID` and `LISTEN_FDS` is set; carries the name of
    /// the missing one.
    missing_variable: []const u8,
    /// Not a decimal number: empty, a sign, a prefix, a non-digit, or too
    /// large. `LISTEN_PID` must also be positive.
    invalid_number: struct { variable: []const u8, value: []const u8 },
    /// `LISTEN_PID` names another process: the descriptors were meant for a
    /// parent or a sibling.
    pid_mismatch: struct { pid: i64, listen_pid: i64 },
    /// `LISTEN_FDS` is above `max_listen_fds`.
    too_many_fds: struct { count: i64, max: i64 },
    /// `LISTEN_FDNAMES` has a different number of `:`-separated names than
    /// `LISTEN_FDS`.
    name_count_mismatch: struct { fds: i64, names: i64 },
    /// The name of descriptor `index` (0-based) is empty.
    empty_name: struct { index: i64 },
    /// Two descriptors carry the same name. systemd allows it, but a lookup
    /// by name would then be ambiguous, so it is rejected.
    duplicate_name: []const u8,
    /// `NOTIFY_SOCKET` is neither an absolute path nor `@name`, or is too
    /// long for `sun_path`.
    invalid_notify_address: []const u8,
    /// A `STATUS=` text containing a newline or a NUL byte.
    invalid_status: []const u8,

    pub fn eql(a: Error, b: Error) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .missing_variable => |v| std.mem.eql(u8, v, b.missing_variable),
            .invalid_number => |v| std.mem.eql(u8, v.variable, b.invalid_number.variable) and std.mem.eql(u8, v.value, b.invalid_number.value),
            .pid_mismatch => |v| std.meta.eql(v, b.pid_mismatch),
            .too_many_fds => |v| std.meta.eql(v, b.too_many_fds),
            .name_count_mismatch => |v| std.meta.eql(v, b.name_count_mismatch),
            .empty_name => |v| v.index == b.empty_name.index,
            .duplicate_name => |v| std.mem.eql(u8, v, b.duplicate_name),
            .invalid_notify_address => |v| std.mem.eql(u8, v, b.invalid_notify_address),
            .invalid_status => |v| std.mem.eql(u8, v, b.invalid_status),
        };
    }

    /// `error_to_string`.
    pub fn format(self: Error, w: *Writer) Writer.Error!void {
        switch (self) {
            .missing_variable => |v| try w.print("{s} is not set", .{v}),
            .invalid_number => |e| {
                try w.print("{s}=", .{e.variable});
                try ocaml_fmt.writeEscapedString(w, e.value);
                try w.writeAll(" is not a valid number");
            },
            .pid_mismatch => |e| try w.print("LISTEN_PID={d} does not match this process ({d})", .{ e.listen_pid, e.pid }),
            .too_many_fds => |e| try w.print("LISTEN_FDS={d} exceeds {d}", .{ e.count, e.max }),
            .name_count_mismatch => |e| try w.print("LISTEN_FDNAMES has {d} name(s) for LISTEN_FDS={d}", .{ e.names, e.fds }),
            .empty_name => |e| try w.print("LISTEN_FDNAMES: descriptor {d} has an empty name", .{e.index}),
            .duplicate_name => |n| {
                try w.writeAll("LISTEN_FDNAMES: duplicate name ");
                try ocaml_fmt.writeEscapedString(w, n);
            },
            .invalid_notify_address => |s| {
                try w.writeAll("NOTIFY_SOCKET=");
                try ocaml_fmt.writeEscapedString(w, s);
                try w.writeAll(" is not an absolute path or @name");
            },
            .invalid_status => |s| {
                try w.writeAll("invalid STATUS text ");
                try ocaml_fmt.writeEscapedString(w, s);
            },
        }
    }
};

/// `SD_LISTEN_FDS_START`: the first inherited descriptor.
pub const listen_fds_start = 3;

/// The largest `LISTEN_FDS` accepted. The CLI needs one socket; the bound
/// only keeps a mistaken value from producing a huge list.
pub const max_listen_fds = 64;

/// Plain decimal digits only (no signs, prefixes or underscores), bounded
/// so the value cannot overflow.
fn decimal(variable: []const u8, value: []const u8) Result(i64, Error) {
    const bad: Result(i64, Error) = .{ .err = .{ .invalid_number = .{ .variable = variable, .value = value } } };
    if (value.len == 0 or value.len > 18) return bad;
    var acc: i64 = 0;
    for (value) |c| {
        if (c < '0' or c > '9') return bad;
        acc = acc * 10 + (c - '0');
    }
    return .{ .ok = acc };
}

/// A named inherited descriptor; `name` borrows from `LISTEN_FDNAMES` (or
/// is the static `"unknown"`).
pub const ListenFd = struct { name: []const u8, fd: i32 };

pub const ListenFdsOptions = struct {
    pid: i64,
    listen_pid: ?[]const u8,
    listen_fds: ?[]const u8,
    listen_fdnames: ?[]const u8,
};

/// Interprets the socket-activation variables for the process `pid` and
/// returns `(name, descriptor)` pairs in descriptor order, starting at
/// `listen_fds_start`, written into `out`.
///
/// - `listen_pid` and `listen_fds` both null: empty (not socket-activated;
///   `listen_fdnames` is ignored). Exactly one of them null:
///   `missing_variable`.
/// - Numbers are plain decimal digits only.
/// - `LISTEN_FDS=0` gives an empty list.
/// - `listen_fdnames` null: every descriptor is named `"unknown"`, as
///   systemd does. More than one such descriptor is therefore
///   `duplicate_name "unknown"`. An empty `LISTEN_FDNAMES` means zero names.
///
/// Checks are made in this order: numbers, PID, count bound, names.
pub fn listenFds(o: ListenFdsOptions, out: *[max_listen_fds]ListenFd) Result([]ListenFd, Error) {
    const p = o.listen_pid orelse {
        if (o.listen_fds == null) return .{ .ok = out[0..0] };
        return .{ .err = .{ .missing_variable = "LISTEN_PID" } };
    };
    const f = o.listen_fds orelse return .{ .err = .{ .missing_variable = "LISTEN_FDS" } };
    const listen_pid = switch (decimal("LISTEN_PID", p)) {
        .ok => |n| n,
        .err => |e| return .{ .err = e },
    };
    const count = switch (decimal("LISTEN_FDS", f)) {
        .ok => |n| n,
        .err => |e| return .{ .err = e },
    };
    if (listen_pid == 0) return .{ .err = .{ .invalid_number = .{ .variable = "LISTEN_PID", .value = p } } };
    if (listen_pid != o.pid) return .{ .err = .{ .pid_mismatch = .{ .pid = o.pid, .listen_pid = listen_pid } } };
    if (count > max_listen_fds) return .{ .err = .{ .too_many_fds = .{ .count = count, .max = max_listen_fds } } };
    // Collect the names (up to one more than allowed, to count a mismatch).
    var found: i64 = 0;
    if (o.listen_fdnames) |names| {
        if (names.len > 0) {
            var it = std.mem.splitScalar(u8, names, ':');
            while (it.next()) |n| : (found += 1) {
                if (found < count) out[@intCast(found)] = .{ .name = n, .fd = @intCast(listen_fds_start + found) };
            }
        }
    } else {
        while (found < count) : (found += 1) out[@intCast(found)] = .{ .name = "unknown", .fd = @intCast(listen_fds_start + found) };
    }
    if (found != count) return .{ .err = .{ .name_count_mismatch = .{ .fds = count, .names = found } } };
    const list = out[0..@intCast(count)];
    for (list, 0..) |entry, index| {
        if (entry.name.len == 0) return .{ .err = .{ .empty_name = .{ .index = @intCast(index) } } };
        for (list[0..index]) |seen| if (std.mem.eql(u8, seen.name, entry.name)) return .{ .err = .{ .duplicate_name = entry.name } };
    }
    return .{ .ok = list };
}

/// One `KEY=VALUE` assignment for `sd_notify`.
pub const Message = union(enum) {
    /// `READY=1`.
    ready,
    /// `STOPPING=1`.
    stopping,
    /// `STATUS=text`; build it with `status`.
    status: []const u8,

    /// `message_to_string`: the exact bytes of one assignment.
    pub fn format(self: Message, w: *Writer) Writer.Error!void {
        switch (self) {
            .ready => try w.writeAll("READY=1"),
            .stopping => try w.writeAll("STOPPING=1"),
            .status => |text| try w.print("STATUS={s}", .{text}),
        }
    }
};

pub const ready: Message = .ready;
pub const stopping: Message = .stopping;

/// `STATUS=text` (borrowing `text`). A newline or NUL in `text` is
/// rejected, since the notify protocol separates assignments with newlines.
pub fn status(text: []const u8) Result(Message, Error) {
    if (std.mem.indexOfAny(u8, text, "\n\x00") != null) return .{ .err = .{ .invalid_status = text } };
    return .{ .ok = .{ .status = text } };
}

/// Assignments joined with `"\n"`, the payload of one notify datagram.
pub fn render(w: *Writer, messages: []const Message) Writer.Error!void {
    for (messages, 0..) |m, i| {
        if (i > 0) try w.writeByte('\n');
        try m.format(w);
    }
}

/// The longest path or abstract name accepted (the size of `sun_path`, 108,
/// minus one byte kept for a path's terminating NUL).
pub const max_notify_address_bytes = 107;

pub const NotifyAddress = union(enum) {
    /// A filesystem socket path, starting with `/`.
    path: []const u8,
    /// A Linux abstract socket name, without its leading `@`.
    abstract: []const u8,

    /// The `sockaddr_un.sun_path` bytes: the path, or a NUL byte followed by
    /// the abstract name (OCaml's `Abstract` payload).
    pub fn sunPath(self: NotifyAddress, buf: *[max_notify_address_bytes + 1]u8) []const u8 {
        switch (self) {
            .path => |p| {
                @memcpy(buf[0..p.len], p);
                return buf[0..p.len];
            },
            .abstract => |name| {
                buf[0] = 0;
                @memcpy(buf[1 .. name.len + 1], name);
                return buf[0 .. name.len + 1];
            },
        }
    }
};

/// Interprets `NOTIFY_SOCKET` (borrowing `s`). A value starting with `/` is
/// a `path`; `@name` is `abstract` with a non-empty `name`. Anything else
/// (relative paths, `vsock:` addresses, an empty string, values containing
/// NUL or longer than `max_notify_address_bytes`) is
/// `invalid_notify_address`.
pub fn notifyAddress(s: []const u8) Result(NotifyAddress, Error) {
    const bad: Result(NotifyAddress, Error) = .{ .err = .{ .invalid_notify_address = s } };
    if (s.len == 0 or s.len > max_notify_address_bytes or std.mem.indexOfScalar(u8, s, 0) != null) return bad;
    return switch (s[0]) {
        '/' => .{ .ok = .{ .path = s } },
        '@' => if (s.len > 1) .{ .ok = .{ .abstract = s[1..] } } else bad,
        else => bad,
    };
}

// PORT STATUS
// source: lib/lorawan/sd_daemon.ml (+ .mli)
// status: complete
// divergences: labelled arguments → `ListenFdsOptions`; `listen_fds`
//   writes into a caller `[max_listen_fds]ListenFd` buffer; `message` is a
//   union rendered by `format`/`render` (no allocation); `Abstract` keeps
//   the name without the leading NUL, which `NotifyAddress.sunPath` adds;
//   `error_to_string` → `Error.format`.
