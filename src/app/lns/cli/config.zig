//! Validated LNS listener and runtime configuration.
//! Port of `bin/lns/config.ml`; input strings are borrowed.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("../../../lib/result.zig").Result;
const Domain = @import("../domain.zig");
const Station = @import("../station_server.zig");
const Ipaddr = @import("../../../lib/compat/ipaddr.zig");

pub const IpAddress = Ipaddr.Ip;
pub const Endpoint = struct { host: IpAddress, port: u16 };
pub const Udp = union(enum) { bind: Endpoint, fd: []const u8 };
pub const Rpc = union(enum) { unix: []const u8, tcp: Endpoint, tls: struct { endpoint: Endpoint, cert: []const u8, key: []const u8 } };
pub const JoinMode = enum { socket, in_process };
pub const Join = union(enum) { socket: []const u8, in_process: struct { db: []const u8 } };

pub const StationConfig = struct {
    bind: Endpoint,
    public_wss_base: []const u8,
    tls_cert: []const u8,
    tls_key: []const u8,
    mux: Domain.Eui64,
    credentials: ?[]const u8,
    client_ca: ?[]const u8,
    client_map: ?[]const u8,
};

pub const Raw = struct {
    db: ?[]const u8 = null,
    udp_listen: ?Endpoint = null,
    udp_listen_fd: ?[]const u8 = null,
    station_listen: ?Endpoint = null,
    station_public_uri: ?[]const u8 = null,
    station_tls_cert: ?[]const u8 = null,
    station_tls_key: ?[]const u8 = null,
    station_mux: ?[]const u8 = null,
    station_credentials: ?[]const u8 = null,
    station_client_ca: ?[]const u8 = null,
    station_client_map: ?[]const u8 = null,
    rpc_unix: ?[]const u8 = null,
    rpc_listen: ?Endpoint = null,
    rpc_tls_listen: ?Endpoint = null,
    rpc_tls_cert: ?[]const u8 = null,
    rpc_tls_key: ?[]const u8 = null,
    join_mode: JoinMode = .socket,
    join_socket: ?[]const u8 = null,
    join_db: ?[]const u8 = null,
    join_timeout: f64 = 1,
    stop_on_stdin_eof: bool = false,
    drain_timeout: f64 = 2,
    metrics_listen: ?Endpoint = null,
    rpc_max_connections: i64 = 64,
    event_retention: f64 = default_event_retention,
    utc_gps_offset_s: i64 = 18,
    gps_anchor_refresh_s: i64 = 60,
    gps_anchor_max_skew_ms: i64 = 2000,
    class_b_min_lead_ms: i64 = 1000,
    class_b_handoff_lead_ms: i64 = 3000,
    class_b_guard_ms: i64 = 100,
    dev: bool = false,
};

pub const Config = struct {
    db: []const u8,
    udp: ?Udp,
    station: ?StationConfig,
    rpc: []const Rpc,
    join: Join,
    join_timeout: f64,
    stop_on_stdin_eof: bool,
    drain_timeout: f64,
    metrics_listen: ?Endpoint,
    rpc_max_connections: usize,
    event_retention: f64,
    utc_gps_offset_s: i64,
    gps_anchor_refresh_s: i64,
    gps_anchor_max_skew_ms: i64,
    class_b_min_lead_ms: i64,
    class_b_handoff_lead_ms: i64,
    class_b_guard_ms: i64,
    dev: bool,

    pub const Error = Allocator.Error;
};

pub const default_event_retention: f64 = 7 * 24 * 60 * 60;
pub const max_socket_path: usize = 107;

const Path = struct { option: []const u8, value: []const u8 };

fn addDistinctPath(arena: Allocator, paths: *[12]Path, count: *usize, option: []const u8, value: []const u8) Allocator.Error!?[]const u8 {
    for (paths[0..count.*]) |prior| if (std.mem.eql(u8, prior.value, value)) {
        return try fail(arena, "{s} and {s} name the same path \"{s}\"", .{ option, prior.option, value });
    };
    paths[count.*] = .{ .option = option, .value = value };
    count.* += 1;
    return null;
}

fn fail(arena: Allocator, comptime format: []const u8, args: anytype) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, format, args);
}

fn checkPath(arena: Allocator, option: []const u8, path: []const u8) Allocator.Error!?[]const u8 {
    if (path.len == 0) return try fail(arena, "{s}: empty path", .{option});
    if (std.mem.indexOfScalar(u8, path, 0) != null) return try fail(arena, "{s}: path contains a NUL byte", .{option});
    if (std.mem.endsWith(u8, path, "/")) return try fail(arena, "{s}: \"{s}\" is a directory, expected a file path", .{ option, path });
    return null;
}

fn checkSocketPath(arena: Allocator, option: []const u8, path: []const u8) Allocator.Error!?[]const u8 {
    if (try checkPath(arena, option, path)) |err| return err;
    if (path.len > max_socket_path) return try fail(arena, "{s}: socket path is longer than {d} bytes", .{ option, max_socket_path });
    return null;
}

pub fn endpointToString(arena: Allocator, endpoint: Endpoint) Allocator.Error![]const u8 {
    return switch (endpoint.host) {
        .v4 => fail(arena, "{f}:{d}", .{ endpoint.host, endpoint.port }),
        .v6 => fail(arena, "[{f}]:{d}", .{ endpoint.host, endpoint.port }),
    };
}

pub fn isLoopback(host: IpAddress) bool {
    return switch (host) {
        .v4 => |ip| ip[0] == 127,
        .v6 => |ip| std.mem.eql(u16, &ip, &.{ 0, 0, 0, 0, 0, 0, 0, 1 }),
    };
}

/// Parse RPC `ADDR:PORT`; unlike other listeners there is no default port.
pub fn parseRpcListen(arena: Allocator, input: []const u8) Allocator.Error!Result(Endpoint, []const u8) {
    switch (Ipaddr.withPortOfString(-1, input)) {
        .err => |message| return .{ .err = try arena.dupe(u8, message.text()) },
        .ok => |value| {
            if (value.port == -1) return .{ .err = "a port is required (there is no default RPC port)" };
            if (value.port < 1 or value.port > 65535) return .{ .err = try fail(arena, "port {d} is not in 1..65535", .{value.port}) };
            return .{ .ok = .{ .host = value.ip, .port = @intCast(value.port) } };
        },
    }
}

fn stationOf(arena: Allocator, raw: Raw) Allocator.Error!Result(?StationConfig, []const u8) {
    const absent = raw.station_listen == null and raw.station_public_uri == null and raw.station_tls_cert == null and raw.station_tls_key == null and raw.station_mux == null and raw.station_credentials == null and raw.station_client_ca == null and raw.station_client_map == null;
    if (absent) return .{ .ok = null };
    const bind = raw.station_listen orelse return .{ .err = "required option --station-listen is missing" };
    if (bind.port == 0) return .{ .err = "--station-listen: port must be in 1..65535" };
    const public_uri = raw.station_public_uri orelse return .{ .err = "required option --station-public-uri is missing" };
    if (!Station.WssBase.valid(public_uri)) return .{ .err = "--station-public-uri: expected a public WSS base URI" };
    const cert = raw.station_tls_cert orelse return .{ .err = "required option --station-tls-cert is missing" };
    const key = raw.station_tls_key orelse return .{ .err = "required option --station-tls-key is missing" };
    if (try checkPath(arena, "--station-tls-cert", cert)) |err| return .{ .err = err };
    if (try checkPath(arena, "--station-tls-key", key)) |err| return .{ .err = err };
    if (raw.station_credentials != null and (raw.station_client_ca != null or raw.station_client_map != null)) return .{ .err = "--station-credentials: cannot be combined with client-certificate options" };
    if (raw.station_credentials == null) {
        if (raw.station_client_ca != null and raw.station_client_map == null) return .{ .err = "--station-client-map: required with --station-client-ca" };
        if (raw.station_client_ca == null and raw.station_client_map != null) return .{ .err = "--station-client-ca: required with --station-client-map" };
        if (raw.station_client_ca == null and raw.station_client_map == null) return .{ .err = "use --station-credentials or both --station-client-ca and --station-client-map" };
    }
    if (raw.station_credentials) |path| if (try checkPath(arena, "--station-credentials", path)) |err| return .{ .err = err };
    if (raw.station_client_ca) |path| if (try checkPath(arena, "--station-client-ca", path)) |err| return .{ .err = err };
    if (raw.station_client_map) |path| if (try checkPath(arena, "--station-client-map", path)) |err| return .{ .err = err };
    const mux_text = raw.station_mux orelse return .{ .err = "required option --station-mux is missing" };
    const mux = Domain.Eui64.ofString(mux_text) catch return .{ .err = "--station-mux: expected 16 hexadecimal digits" };
    return .{ .ok = .{ .bind = bind, .public_wss_base = public_uri, .tls_cert = cert, .tls_key = key, .mux = mux, .credentials = raw.station_credentials, .client_ca = raw.station_client_ca, .client_map = raw.station_client_map } };
}

fn appendRpc(arena: Allocator, list: *std.ArrayList(Rpc), item: Rpc) Allocator.Error!void {
    try list.append(arena, item);
}

/// Apply the same cross-option, path and timing validation as Config.validate
/// in the reference LNS CLI. Input values and successful output borrow strings
/// from the caller; error text is allocated in `arena`.
pub fn validate(arena: Allocator, raw: Raw) Allocator.Error!Result(Config, []const u8) {
    var udp: ?Udp = null;
    if (raw.udp_listen != null and raw.udp_listen_fd != null) return .{ .err = "options --udp-listen and --udp-listen-fd are exclusive" };
    if (raw.udp_listen) |endpoint| {
        if (endpoint.port == 0) return .{ .err = "--udp-listen: port must be in 1..65535" };
        udp = .{ .bind = endpoint };
    } else if (raw.udp_listen_fd) |name| {
        if (name.len == 0) return .{ .err = "--udp-listen-fd: empty socket name" };
        udp = .{ .fd = name };
    }
    const station = switch (try stationOf(arena, raw)) {
        .ok => |s| s,
        .err => |err| return .{ .err = err },
    };
    if (udp == null and station == null) return .{ .err = "configure --udp-listen or --udp-listen-fd, or supply the Station options" };

    var rpc: std.ArrayList(Rpc) = .empty;
    if (raw.rpc_unix) |path| {
        if (try checkSocketPath(arena, "--rpc-unix", path)) |err| return .{ .err = err };
        try appendRpc(arena, &rpc, .{ .unix = path });
    }
    if (raw.rpc_listen) |endpoint| {
        if (endpoint.port == 0) return .{ .err = "--rpc-listen: port must be in 1..65535" };
        if (!isLoopback(endpoint.host)) {
            const text = try endpointToString(arena, endpoint);
            return .{ .err = try fail(arena, "--rpc-listen {s}: plaintext TCP must use a loopback address", .{text}) };
        }
        try appendRpc(arena, &rpc, .{ .tcp = endpoint });
    }
    if (raw.rpc_tls_listen) |endpoint| {
        if (endpoint.port == 0) return .{ .err = "--rpc-tls-listen: port must be in 1..65535" };
        const cert = raw.rpc_tls_cert orelse return .{ .err = "required option --rpc-tls-cert is missing" };
        const key = raw.rpc_tls_key orelse return .{ .err = "required option --rpc-tls-key is missing" };
        if (try checkPath(arena, "--rpc-tls-cert", cert)) |err| return .{ .err = err };
        if (try checkPath(arena, "--rpc-tls-key", key)) |err| return .{ .err = err };
        try appendRpc(arena, &rpc, .{ .tls = .{ .endpoint = endpoint, .cert = cert, .key = key } });
    } else if (raw.rpc_tls_cert != null or raw.rpc_tls_key != null) return .{ .err = "options --rpc-tls-listen, --rpc-tls-cert and --rpc-tls-key must be supplied together" };
    if (rpc.items.len == 0) return .{ .err = "--rpc-unix, --rpc-listen or --rpc-tls-listen is missing" };

    const join: Join = switch (raw.join_mode) {
        .socket => blk: {
            if (raw.join_db != null) return .{ .err = "--join-db is only used with --join=in-process" };
            const path = raw.join_socket orelse return .{ .err = "required option --join-socket is missing" };
            if (try checkSocketPath(arena, "--join-socket", path)) |err| return .{ .err = err };
            break :blk .{ .socket = path };
        },
        .in_process => blk: {
            if (raw.join_socket != null) return .{ .err = "options --join=in-process and --join-socket are exclusive" };
            if (!raw.dev) return .{ .err = "--join=in-process keeps AppKeys in the LNS process and is accepted only with --dev" };
            const db = raw.join_db orelse return .{ .err = "required option --join-db is missing" };
            if (try checkPath(arena, "--join-db", db)) |err| return .{ .err = err };
            break :blk .{ .in_process = .{ .db = db } };
        },
    };
    const db = raw.db orelse return .{ .err = "required option --db is missing" };
    if (try checkPath(arena, "--db", db)) |err| return .{ .err = err };

    var paths: [12]Path = undefined;
    var path_count: usize = 0;
    if (try addDistinctPath(arena, &paths, &path_count, "--db", db)) |err| return .{ .err = err };
    if (raw.rpc_unix) |path| if (try addDistinctPath(arena, &paths, &path_count, "--rpc-unix", path)) |err| return .{ .err = err };
    switch (join) {
        .socket => |path| if (try addDistinctPath(arena, &paths, &path_count, "--join-socket", path)) |err| return .{ .err = err },
        .in_process => |value| if (try addDistinctPath(arena, &paths, &path_count, "--join-db", value.db)) |err| return .{ .err = err },
    }
    for (rpc.items) |listener| switch (listener) {
        .tls => |value| {
            if (try addDistinctPath(arena, &paths, &path_count, "--rpc-tls-cert", value.cert)) |err| return .{ .err = err };
            if (try addDistinctPath(arena, &paths, &path_count, "--rpc-tls-key", value.key)) |err| return .{ .err = err };
        },
        .unix, .tcp => {},
    };
    if (station) |value| {
        if (try addDistinctPath(arena, &paths, &path_count, "--station-tls-cert", value.tls_cert)) |err| return .{ .err = err };
        if (try addDistinctPath(arena, &paths, &path_count, "--station-tls-key", value.tls_key)) |err| return .{ .err = err };
        if (value.credentials) |path| if (try addDistinctPath(arena, &paths, &path_count, "--station-credentials", path)) |err| return .{ .err = err };
        if (value.client_ca) |path| if (try addDistinctPath(arena, &paths, &path_count, "--station-client-ca", path)) |err| return .{ .err = err };
        if (value.client_map) |path| if (try addDistinctPath(arena, &paths, &path_count, "--station-client-map", path)) |err| return .{ .err = err };
    }

    if (!(std.math.isFinite(raw.join_timeout) and raw.join_timeout > 0 and raw.join_timeout < 5)) return .{ .err = "--join-timeout must be greater than 0 and less than 5 seconds" };
    if (!(std.math.isFinite(raw.drain_timeout) and raw.drain_timeout > 0)) return .{ .err = "--drain-timeout must be a positive number of seconds" };
    if (raw.rpc_max_connections <= 0) return .{ .err = "--rpc-max-connections must be a positive integer" };
    if (raw.metrics_listen) |endpoint| if (!isLoopback(endpoint.host)) return .{ .err = "--metrics-listen must use a loopback address" };
    if (raw.utc_gps_offset_s < 0) return .{ .err = "--utc-gps-offset-s must be non-negative" };
    if (raw.gps_anchor_refresh_s <= 0 or raw.gps_anchor_refresh_s > 9_223_372_036) return .{ .err = "--gps-anchor-refresh-s must be positive and fit in monotonic nanoseconds" };
    if (raw.gps_anchor_max_skew_ms <= 0) return .{ .err = "--gps-anchor-max-skew-ms must be positive" };
    if (raw.class_b_guard_ms <= 0) return .{ .err = "--class-b-guard-ms must be positive" };
    if (raw.class_b_min_lead_ms <= raw.class_b_guard_ms or raw.class_b_min_lead_ms > 9_223_372_036_854) return .{ .err = "--class-b-min-lead-ms must exceed the guard and fit in monotonic nanoseconds" };
    if (raw.class_b_handoff_lead_ms <= raw.class_b_guard_ms or raw.class_b_handoff_lead_ms > 512_000) return .{ .err = "--class-b-handoff-lead-ms must exceed the guard and be at most 512000" };
    if (!(std.math.isFinite(raw.event_retention) and raw.event_retention > 0)) return .{ .err = "--event-retention must be positive and finite" };

    return .{ .ok = .{
        .db = db,
        .udp = udp,
        .station = station,
        .rpc = try rpc.toOwnedSlice(arena),
        .join = join,
        .join_timeout = raw.join_timeout,
        .stop_on_stdin_eof = raw.stop_on_stdin_eof,
        .drain_timeout = raw.drain_timeout,
        .metrics_listen = raw.metrics_listen,
        .rpc_max_connections = @intCast(raw.rpc_max_connections),
        .event_retention = raw.event_retention,
        .utc_gps_offset_s = raw.utc_gps_offset_s,
        .gps_anchor_refresh_s = raw.gps_anchor_refresh_s,
        .gps_anchor_max_skew_ms = raw.gps_anchor_max_skew_ms,
        .class_b_min_lead_ms = raw.class_b_min_lead_ms,
        .class_b_handoff_lead_ms = raw.class_b_handoff_lead_ms,
        .class_b_guard_ms = raw.class_b_guard_ms,
        .dev = raw.dev,
    } };
}

// PORT STATUS
// source: bin/lns/config.ml
// status: typed validation and listener/join/timing invariants ported; argv
//         parsing is handled by cli/command.zig.
