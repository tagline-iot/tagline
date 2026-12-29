//! Socket calls on bare descriptors, for what an event loop's handles do
//! not cover: a datagram socket bound and kept as a descriptor (several
//! loops adopt dups of it), what an inherited descriptor is, Unix datagram
//! sockets, and socket pairs for a child process. Code with a loop opens
//! its sockets through `uv` handles.
//!
//! A failure names the call and its errno in `Failure`, for messages that
//! quote both.

const std = @import("std");

const c = std.c;

pub const Descriptor = c.fd_t;

/// The call that failed and its errno.
pub const Failure = struct {
    call: []const u8,
    errno: c_int,

    fn last(call: []const u8) Failure {
        return .{ .call = call, .errno = c._errno().* };
    }
};

/// A socket address in the system's layout.
pub const Address = c.sockaddr.storage;

/// The IPv4 address `octets`:`port`.
pub fn ipv4Address(octets: [4]u8, port: u16) Address {
    var address: Address = std.mem.zeroes(Address);
    const in: *c.sockaddr.in = @ptrCast(@alignCast(&address));
    in.* = .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast(octets) };
    return address;
}

/// The IPv6 address `octets`:`port`.
pub fn ipv6Address(octets: [16]u8, port: u16) Address {
    var address: Address = std.mem.zeroes(Address);
    const in6: *c.sockaddr.in6 = @ptrCast(@alignCast(&address));
    in6.* = .{ .port = std.mem.nativeToBig(u16, port), .flowinfo = 0, .addr = octets, .scope_id = 0 };
    return address;
}

/// An IP address and port, read out of an `Address`.
pub const Endpoint = union(enum) {
    v4: struct { octets: [4]u8, port: u16 },
    v6: struct { octets: [16]u8, port: u16 },
};

/// The IP address and port of `address`; null when it is not IPv4 or IPv6.
pub fn endpointOf(address: *const Address) ?Endpoint {
    switch (address.family) {
        c.AF.INET => {
            const in: *const c.sockaddr.in = @ptrCast(@alignCast(address));
            return .{ .v4 = .{ .octets = @bitCast(in.addr), .port = std.mem.bigToNative(u16, in.port) } };
        },
        c.AF.INET6 => {
            const in6: *const c.sockaddr.in6 = @ptrCast(@alignCast(address));
            return .{ .v6 = .{ .octets = in6.addr, .port = std.mem.bigToNative(u16, in6.port) } };
        },
        else => return null,
    }
}

/// A blocking, close-on-exec datagram socket bound to `address`
/// (IPv4 or IPv6), without address reuse. The caller closes it.
pub fn bindDatagram(address: *const Address, failure: *Failure) ?Descriptor {
    const len: c.socklen_t = switch (address.family) {
        c.AF.INET => @sizeOf(c.sockaddr.in),
        c.AF.INET6 => @sizeOf(c.sockaddr.in6),
        else => {
            failure.* = .{ .call = "socket", .errno = @backingInt(c.E.AFNOSUPPORT) };
            return null;
        },
    };
    const fd = c.socket(address.family, c.SOCK.DGRAM | c.SOCK.CLOEXEC, 0);
    if (fd < 0) {
        failure.* = .last("socket");
        return null;
    }
    if (c.bind(fd, @ptrCast(address), len) != 0) {
        failure.* = .last("bind");
        _ = c.close(fd);
        return null;
    }
    return fd;
}

pub const SendError = error{
    /// The send buffer is full: wait until the socket is writable.
    WouldBlock,
    /// A signal came first: send again.
    Interrupted,
    /// The peer is gone or the socket failed.
    SendFailed,
};

/// Sends what a connected socket takes now, without waiting and without
/// SIGPIPE when the peer is gone: the byte count.
pub fn sendNow(fd: Descriptor, bytes: []const u8) SendError!usize {
    const sent = c.send(fd, bytes.ptr, bytes.len, c.MSG.NOSIGNAL | c.MSG.DONTWAIT);
    if (sent >= 0) return @intCast(sent);
    return switch (c.errno(sent)) {
        .AGAIN => error.WouldBlock,
        .INTR => error.Interrupted,
        else => error.SendFailed,
    };
}

/// Sends one datagram to `address` without waiting: the byte count.
pub fn sendTo(fd: Descriptor, address: *const Address, bytes: []const u8) SendError!usize {
    const len: c.socklen_t = if (address.family == c.AF.INET6) @sizeOf(c.sockaddr.in6) else @sizeOf(c.sockaddr.in);
    const sent = c.sendto(fd, bytes.ptr, bytes.len, c.MSG.NOSIGNAL | c.MSG.DONTWAIT, @ptrCast(address), len);
    if (sent >= 0) return @intCast(sent);
    return switch (c.errno(sent)) {
        .AGAIN => error.WouldBlock,
        .INTR => error.Interrupted,
        else => error.SendFailed,
    };
}

pub const ReceiveError = error{
    /// Nothing has arrived.
    WouldBlock,
    /// A signal came first: receive again.
    Interrupted,
    ReceiveFailed,
};

/// Receives one datagram (or what a stream has) into `buffer` without
/// waiting: the byte count.
pub fn receiveNow(fd: Descriptor, buffer: []u8) ReceiveError!usize {
    const n = c.recv(fd, buffer.ptr, buffer.len, c.MSG.DONTWAIT);
    if (n >= 0) return @intCast(n);
    return switch (c.errno(n)) {
        .AGAIN => error.WouldBlock,
        .INTR => error.Interrupted,
        else => error.ReceiveFailed,
    };
}

/// Asks the kernel for a receive buffer of `bytes` (`SO_RCVBUF`; the
/// kernel may cap or double it).
pub fn setReceiveBufferSize(fd: Descriptor, bytes: u31) error{SetOptionFailed}!void {
    const size: c_int = bytes;
    if (c.setsockopt(fd, c.SOL.SOCKET, c.SO.RCVBUF, std.mem.asBytes(&size), @sizeOf(c_int)) != 0) return error.SetOptionFailed;
}

/// The port an IPv4 or IPv6 socket is bound to.
pub fn localPort(fd: Descriptor) error{ NotInet, InspectFailed }!u16 {
    var failure: Failure = undefined;
    const seen = inspect(fd, &failure) orelse return error.InspectFailed;
    return switch (endpointOf(&seen.address) orelse return error.NotInet) {
        inline else => |endpoint| endpoint.port,
    };
}

pub const Readiness = enum { readable, writable };

/// Waits up to `timeout_ms` (negative: without a limit) until `fd` is
/// `readiness` or hung up: true then, false on a timeout or a signal. The
/// read or write that follows tells readiness from a hangup.
pub fn wait(fd: Descriptor, readiness: Readiness, timeout_ms: i32) error{PollFailed}!bool {
    const events: i16 = switch (readiness) {
        .readable => c.POLL.IN,
        .writable => c.POLL.OUT,
    };
    var fds = [_]c.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    const rc = c.poll(&fds, 1, timeout_ms);
    if (rc >= 0) return rc > 0;
    return switch (c.errno(rc)) {
        .INTR => false,
        else => error.PollFailed,
    };
}

/// What a descriptor is: whether it is a datagram socket, and its bound
/// address (`family` tells IPv4, IPv6 or Unix).
pub const Inspection = struct {
    datagram: bool,
    address: Address,
};

/// `getsockopt(SO_TYPE)` then `getsockname`, as socket activation checks an
/// inherited descriptor.
pub fn inspect(fd: Descriptor, failure: *Failure) ?Inspection {
    var so_type: c_int = 0;
    var len: c.socklen_t = @sizeOf(c_int);
    if (c.getsockopt(fd, c.SOL.SOCKET, c.SO.TYPE, &so_type, &len) != 0) {
        failure.* = .last("getsockopt");
        return null;
    }
    var result: Inspection = .{ .datagram = so_type == c.SOCK.DGRAM, .address = undefined };
    var address_len: c.socklen_t = @sizeOf(Address);
    if (c.getsockname(fd, @ptrCast(&result.address), &address_len) != 0) {
        failure.* = .last("getsockname");
        return null;
    }
    return result;
}

/// A connected pair of Unix stream sockets, both close-on-exec, for a
/// process and the child it starts. `nonblocking[i]` makes end `i`
/// non-blocking; the flag belongs to that end only.
pub fn pair(nonblocking: [2]bool) error{SocketFailed}![2]Descriptor {
    var fds: [2]Descriptor = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM | c.SOCK.CLOEXEC, 0, &fds) != 0) return error.SocketFailed;
    errdefer for (fds) |fd| {
        _ = c.close(fd);
    };
    for (fds, nonblocking) |fd, on| {
        if (!on) continue;
        const flags = c.fcntl(fd, c.F.GETFL);
        if (flags < 0) return error.SocketFailed;
        if (c.fcntl(fd, c.F.SETFL, flags | @as(c_int, @bitCast(c.O{ .NONBLOCK = true }))) < 0) return error.SocketFailed;
    }
    return fds;
}

/// A non-blocking, close-on-exec Unix datagram socket, for messages such
/// as systemd notifications: a send never waits.
pub const UnixDatagram = struct {
    fd: Descriptor,

    /// The longest `sendTo` path.
    pub const max_path = @sizeOf(@FieldType(c.sockaddr.un, "path"));

    pub fn open(failure: *Failure) ?UnixDatagram {
        const fd = c.socket(c.AF.UNIX, c.SOCK.DGRAM | c.SOCK.CLOEXEC | c.SOCK.NONBLOCK, 0);
        if (fd < 0) {
            failure.* = .last("socket");
            return null;
        }
        return .{ .fd = fd };
    }

    pub fn close(self: UnixDatagram) void {
        _ = c.close(self.fd);
    }

    /// Sends `payload` to the socket at `path`, the `sun_path` bytes
    /// (a leading NUL names an abstract socket; no terminating NUL): the
    /// byte count sent.
    pub fn sendTo(self: UnixDatagram, path: []const u8, payload: []const u8, failure: *Failure) ?usize {
        std.debug.assert(path.len <= max_path);
        var address: c.sockaddr.un = .{ .path = @splat(0) };
        @memcpy(address.path[0..path.len], path);
        const len: c.socklen_t = @intCast(@offsetOf(c.sockaddr.un, "path") + path.len);
        const sent = c.sendto(self.fd, payload.ptr, payload.len, 0, @ptrCast(&address), len);
        if (sent < 0) {
            failure.* = .last("sendto");
            return null;
        }
        return @intCast(sent);
    }
};

// ---------------------------------------------------------------- tests

const testing = std.testing;

test "a socket pair carries bytes and makes only the chosen end non-blocking" {
    const ends = try pair(.{ false, true });
    defer for (ends) |fd| {
        _ = c.close(fd);
    };
    try testing.expectEqual(@as(usize, 2), try sendNow(ends[0], "hi"));
    var buffer: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 2), try receiveNow(ends[1], &buffer));
    try testing.expectError(error.WouldBlock, std.posix.read(ends[1], &buffer));
}

fn loopback(port: u16) Address {
    return ipv4Address(.{ 127, 0, 0, 1 }, port);
}

test "addresses round-trip through endpointOf" {
    const v4 = ipv4Address(.{ 192, 0, 2, 7 }, 1700);
    try testing.expectEqualDeep(Endpoint{ .v4 = .{ .octets = .{ 192, 0, 2, 7 }, .port = 1700 } }, endpointOf(&v4).?);
    const octets: [16]u8 = .{ 0x20, 0x01, 0x0d, 0xb8 } ++ @as([11]u8, @splat(0)) ++ .{1};
    const v6 = ipv6Address(octets, 443);
    try testing.expectEqualDeep(Endpoint{ .v6 = .{ .octets = octets, .port = 443 } }, endpointOf(&v6).?);
    var unix_address: Address = std.mem.zeroes(Address);
    unix_address.family = c.AF.UNIX;
    try testing.expectEqual(@as(?Endpoint, null), endpointOf(&unix_address));
}

test "datagrams between two loopback sockets" {
    var failure: Failure = undefined;
    const a = bindDatagram(&loopback(0), &failure) orelse return error.TestUnexpectedResult;
    defer _ = c.close(a);
    const b = bindDatagram(&loopback(0), &failure) orelse return error.TestUnexpectedResult;
    defer _ = c.close(b);
    try setReceiveBufferSize(b, 1 << 20);
    var buffer: [16]u8 = undefined;
    try testing.expectError(error.WouldBlock, receiveNow(b, &buffer));
    try testing.expectEqual(@as(usize, 4), try sendTo(a, &loopback(try localPort(b)), "ping"));
    try testing.expect(try wait(b, .readable, 1_000));
    try testing.expectEqualStrings("ping", buffer[0..try receiveNow(b, &buffer)]);
    try testing.expectError(error.InspectFailed, localPort(-1));
}

test "a bound datagram socket inspects as datagram with its address" {
    var failure: Failure = undefined;
    const fd = bindDatagram(&loopback(0), &failure) orelse return error.TestUnexpectedResult;
    defer _ = c.close(fd);
    const seen = inspect(fd, &failure) orelse return error.TestUnexpectedResult;
    try testing.expect(seen.datagram);
    try testing.expectEqual(@as(c.sa_family_t, c.AF.INET), seen.address.family);
    const in: *const c.sockaddr.in = @ptrCast(@alignCast(&seen.address));
    try testing.expect(in.port != 0);

    // The port is taken: no address reuse.
    try testing.expectEqual(@as(?Descriptor, null), bindDatagram(&seen.address, &failure));
    try testing.expectEqualStrings("bind", failure.call);
    try testing.expectEqual(@as(c_int, @backingInt(c.E.ADDRINUSE)), failure.errno);
}

test "sendNow reports a full buffer and a gone peer" {
    const ends = try pair(.{ false, false });
    defer _ = c.close(ends[0]);
    try testing.expectEqual(@as(usize, 4), try sendNow(ends[0], "ping"));
    const chunk: [4096]u8 = @splat(0);
    while (true) _ = sendNow(ends[0], &chunk) catch |err| {
        try testing.expectEqual(error.WouldBlock, err);
        break;
    };
    _ = c.close(ends[1]);
    try testing.expectError(error.SendFailed, sendNow(ends[0], "late"));
}

test "wait sees a readable socket, a timeout and a hangup" {
    const ends = try pair(.{ false, false });
    defer _ = c.close(ends[0]);
    try testing.expect(!try wait(ends[0], .readable, 0));
    try testing.expect(try wait(ends[0], .writable, 0));
    _ = try sendNow(ends[1], "x");
    try testing.expect(try wait(ends[0], .readable, 1_000));
    _ = c.close(ends[1]);
    try testing.expect(try wait(ends[0], .readable, 1_000));
}

test "inspect names the call that failed" {
    var failure: Failure = undefined;
    try testing.expectEqual(@as(?Inspection, null), inspect(-1, &failure));
    try testing.expectEqualStrings("getsockopt", failure.call);
    try testing.expectEqual(@as(c_int, @backingInt(c.E.BADF)), failure.errno);
}

test "a unix datagram reaches its abstract address" {
    var failure: Failure = undefined;
    const receiver = c.socket(c.AF.UNIX, c.SOCK.DGRAM | c.SOCK.CLOEXEC, 0);
    try testing.expect(receiver >= 0);
    defer _ = c.close(receiver);
    const name = "\x00tagline-uv-os-socket-test";
    var address: c.sockaddr.un = .{ .path = @splat(0) };
    @memcpy(address.path[0..name.len], name);
    try testing.expectEqual(@as(c_int, 0), c.bind(receiver, @ptrCast(&address), @intCast(@offsetOf(c.sockaddr.un, "path") + name.len)));

    const sender = UnixDatagram.open(&failure) orelse return error.TestUnexpectedResult;
    defer sender.close();
    try testing.expectEqual(@as(?usize, 5), sender.sendTo(name, "READY", &failure));
    var buffer: [16]u8 = undefined;
    const n = c.recv(receiver, &buffer, buffer.len, 0);
    try testing.expectEqualStrings("READY", buffer[0..@intCast(n)]);

    try testing.expectEqual(@as(?usize, null), sender.sendTo("\x00tagline-uv-nobody-listens", "x", &failure));
    try testing.expectEqualStrings("sendto", failure.call);
}
