//! Bind an RPC listener from the validated `lns serve` CLI configuration.
//! TLS material is loaded into the transport's owned TLS context before the
//! temporary PEM buffers are released.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Cli = @import("../cli/config.zig");
const Server = @import("server.zig");
const Tcp = @import("../../../lib/tcp/stream_listener.zig");
const Thrift = @import("../../../lib/thrift/transport.zig");
const uv_c = @import("uv_c");
const storage_db = @import("../../../lib/db/lns_storage/db.zig");

const max_pem_bytes = 1_048_576;

fn readPrivateKey(io: std.Io, gpa: Allocator, path: []const u8) ![]u8 {
    const z = try gpa.dupeSentinel(u8, path, 0);
    defer gpa.free(z);
    var st: storage_db.Info = undefined;
    if (storage_db.statPath(z, false, &st) != null or !st.isReg() or st.uid != std.c.geteuid() or st.mode & 0o077 != 0) return error.PrivateKeyPermissions;
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_pem_bytes));
}

fn hostText(gpa: Allocator, endpoint: Cli.Endpoint) Allocator.Error![]u8 {
    return switch (endpoint.host) {
        .v4 => |ip| std.fmt.allocPrint(gpa, "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }),
        .v6 => std.fmt.allocPrint(gpa, "{f}", .{endpoint.host}),
    };
}

/// Bind one configured Unix, loopback TCP, or TLS TCP RPC listener.
/// The returned listener owns its socket and TLS reference; close it only
/// after stopping the server that serves it.
pub fn listen(gpa: Allocator, loop: *uv_c.uv_loop_t, config: Cli.Rpc, backlog: c_int) !*Thrift.Listener {
    return switch (config) {
        .unix => |path| Server.listen(gpa, loop, backlog, .{ .unix_socket = path }),
        .tcp => |endpoint| blk: {
            const host = try hostText(gpa, endpoint);
            defer gpa.free(host);
            break :blk Server.listen(gpa, loop, backlog, .{ .tcp = .{ .host = host, .port = endpoint.port } });
        },
        .tls => |tls_config| blk: {
            var io_backend = std.Io.Threaded.init(gpa, .{});
            defer io_backend.deinit();
            const cert = try std.Io.Dir.cwd().readFileAlloc(io_backend.io(), tls_config.cert, gpa, .limited(max_pem_bytes));
            defer gpa.free(cert);
            const key = try readPrivateKey(io_backend.io(), gpa, tls_config.key);
            defer gpa.free(key);
            const tls = try Tcp.TlsServer.init(.{ .cert_pem = cert, .key_pem = key });
            defer tls.deinit();
            const host = try hostText(gpa, tls_config.endpoint);
            defer gpa.free(host);
            break :blk Server.listen(gpa, loop, backlog, .{ .tls_tcp = .{
                .host = host,
                .port = tls_config.endpoint.port,
                .config = tls,
            } });
        },
    };
}
