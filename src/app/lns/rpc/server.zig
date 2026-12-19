//! LNS RPC listener and server configuration.
//! OCaml `lib/lns_rpc/server.ml`.
//!
//! Unix, TCP, and TLS listeners use the shared Thrift transport.

const std = @import("std");
const Allocator = std.mem.Allocator;
const AsyncCore = @import("../../../lib/async/async_core.zig");
const c = @import("uv_c");
const Thrift = @import("../../../lib/thrift/transport.zig");
const Wire = @import("../../../lib/thrift/wire.zig");
const TcpNet = @import("../../../lib/tcp/stream_listener.zig");
const AuthLimit = @import("auth_limit.zig");

pub const Listener = union(enum) {
    unix_socket: []const u8,
    tcp: struct { host: []const u8, port: u16 },
    tls_tcp: struct { host: []const u8, port: u16, config: TcpNet.TlsServer },
};

pub const ListenError = error{PlaintextNonLoopback} || Thrift.ListenError;

/// IPv4 loopback (127/8) and the IPv6 loopback address (::1).
pub fn isLoopback(host: []const u8) bool {
    if (std.Io.net.Ip4Address.parse(host, 0)) |ip| return ip.bytes[0] == 127 else |_| {}
    if (std.Io.net.Ip6Address.parse(host, 0)) |ip| {
        const loopback: [16]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
        return std.mem.eql(u8, &ip.bytes, &loopback);
    } else |_| {}
    return false;
}

/// Bind Unix, TCP, or TLS TCP sockets. Plain TCP is loopback-only.
pub fn listen(allocator: Allocator, loop: *c.uv_loop_t, backlog: c_int, listener: Listener) ListenError!*Thrift.Listener {
    return switch (listener) {
        .unix_socket => |path| Thrift.listenUnix(allocator, loop, path, backlog),
        .tcp => |tcp| if (isLoopback(tcp.host)) Thrift.listenTcp(allocator, loop, tcp.host, tcp.port, backlog) else error.PlaintextNonLoopback,
        .tls_tcp => |tcp| Thrift.listenTlsTcp(allocator, loop, tcp.host, tcp.port, backlog, tcp.config),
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

pub const ServeError = error{ InvalidArgument, OutOfMemory };

const AuthPayload = struct { max_failures: i64, window: f64 };
fn createLimiter(allocator: Allocator, bytes: []const u8) anyerror!*anyopaque {
    if (bytes.len != @sizeOf(AuthPayload)) return error.InvalidArgument;
    var config: AuthPayload = undefined;
    @memcpy(std.mem.asBytes(&config), bytes);
    const limiter = try allocator.create(AuthLimit.Limiter);
    errdefer allocator.destroy(limiter);
    limiter.* = try AuthLimit.Limiter.init(.{ .max_failures = config.max_failures, .window = config.window });
    return limiter;
}
fn destroyLimiter(allocator: Allocator, context: *anyopaque) void {
    const limiter: *AuthLimit.Limiter = @ptrCast(@alignCast(context));
    allocator.destroy(limiter);
}
fn limiterFactory(config: AuthLimit.Config) Thrift.ConnectionContextFactory {
    const payload = AuthPayload{ .max_failures = config.max_failures, .window = config.window };
    var factory: Thrift.ConnectionContextFactory = .{ .create = createLimiter, .destroy = destroyLimiter };
    @memcpy(factory.payload[0..@sizeOf(AuthPayload)], std.mem.asBytes(&payload));
    factory.payload_len = @intCast(@sizeOf(AuthPayload));
    return factory;
}

/// Start the bounded Thrift server on a previously bound listener.
/// Per-connection authentication limiting is attached to each accepted call.
/// TLS handshakes share the idle timeout and close after protocol errors.
pub fn serve(
    allocator: Allocator,
    loop: *c.uv_loop_t,
    clock: AsyncCore.Clock,
    limits: Limits,
    listener: *Thrift.Listener,
    dispatch: Thrift.Dispatch,
    connection_limit: ?*Thrift.ConnectionSemaphore,
) ServeError!*Thrift.Server {
    try limits.check();
    return Thrift.Server.start(allocator, loop, clock, .{
        .limits = limits.wire,
        .max_connections = limits.max_connections,
        .idle_timeout_ns = limits.idle_timeout_ns,
        .request_timeout_ns = limits.request_timeout_ns,
        .connection_context = limiterFactory(limits.auth_failures),
        .connection_semaphore = connection_limit,
    }, listener, dispatch);
}

// PORT STATUS
// source: lib/lns_rpc/server.ml (+ .mli)
// status: Unix/TCP/TLS serving, shared connection limits, and per-connection
//         authentication limiter ported.
