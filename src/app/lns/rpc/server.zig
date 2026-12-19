//! LNS RPC listener and server configuration.
//! OCaml `lib/lns_rpc/server.ml`.
//!
//! The current Thrift transport exposes a Unix listener. TCP and TLS listener
//! support belongs in `lib/thrift/transport.zig` and remains a migration gap.

const std = @import("std");
const Allocator = std.mem.Allocator;
const AsyncCore = @import("../../../lib/async/async_core.zig");
const c = @import("uv_c");
const Thrift = @import("../../../lib/thrift/transport.zig");
const Wire = @import("../../../lib/thrift/wire.zig");
const AuthLimit = @import("auth_limit.zig");

pub const Listener = union(enum) {
    unix_socket: []const u8,
    tcp: struct { host: []const u8, port: u16 },
    tls_tcp: struct { host: []const u8, port: u16, config: *anyopaque },
};

pub const ListenError = error{ PlaintextNonLoopback, UnsupportedListener } || Thrift.ListenError;

/// IPv4 loopback (127/8) and the IPv6 loopback address (::1).
pub fn isLoopback(host: []const u8) bool {
    if (std.Io.net.Ip4Address.parse(host, 0)) |ip| return ip.bytes[0] == 127 else |_| {}
    if (std.Io.net.Ip6Address.parse(host, 0)) |ip| {
        const loopback: [16]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
        return std.mem.eql(u8, &ip.bytes, &loopback);
    } else |_| {}
    return false;
}

/// Bind Unix sockets using the transport's directory and mode checks.
/// TCP variants are represented for API parity, but need a TCP transport.
pub fn listen(allocator: Allocator, loop: *c.uv_loop_t, backlog: c_int, listener: Listener) ListenError!*Thrift.Listener {
    return switch (listener) {
        .unix_socket => |path| Thrift.listenUnix(allocator, loop, path, backlog),
        .tcp => |tcp| if (isLoopback(tcp.host)) error.UnsupportedListener else error.PlaintextNonLoopback,
        .tls_tcp => error.UnsupportedListener,
    };
}

pub const Limits = struct {
    wire: Wire.Limits = Wire.default_limits,
    max_connections: usize,
    idle_timeout_ns: u64,
    request_timeout_ns: u64,
    auth_failures: AuthLimit.Config,

    pub fn check(self: Limits) error{InvalidArgument}!void {
        if (self.max_connections == 0 or self.idle_timeout_ns == 0 or self.request_timeout_ns == 0)
            return error.InvalidArgument;
        try self.auth_failures.check();
    }
};

pub const ServeError = error{InvalidArgument, OutOfMemory};

/// Start the bounded Thrift server on a previously bound Unix listener.
/// Per-connection auth limiter injection and TLS handshake bounds require
/// transport hooks that are not available in the Zig listener yet.
pub fn serve(
    allocator: Allocator,
    loop: *c.uv_loop_t,
    clock: AsyncCore.Clock,
    limits: Limits,
    listener: *Thrift.Listener,
    dispatch: Thrift.Dispatch,
) ServeError!*Thrift.Server {
    try limits.check();
    return Thrift.Server.start(allocator, loop, clock, .{
        .limits = limits.wire,
        .max_connections = limits.max_connections,
        .idle_timeout_ns = limits.idle_timeout_ns,
        .request_timeout_ns = limits.request_timeout_ns,
    }, listener, dispatch);
}

// PORT STATUS
// source: lib/lns_rpc/server.ml (+ .mli)
// status: Unix serving wrapper and validation ported; TCP/TLS, semaphore
//         limiting, and per-connection auth limiter wiring await transport APIs.
