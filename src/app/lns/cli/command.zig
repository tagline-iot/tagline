//! `lns serve` option declarations and conversion into validated Config.
//! Runtime startup is connected by the later serve port.

const std = @import("std");
const Allocator = std.mem.Allocator;
const argv = @import("../cli_main/argv.zig");
const Config = @import("config.zig");
const ipaddr = @import("../../../lib/compat/ipaddr.zig");
const ocaml = @import("../../../lib/compat/ocaml_parse.zig");

const options = struct {
    const init_db = 0;
    const init_key_file = 1;
    const db = 0;
    const udp = 1;
    const udp_fd = 2;
    const station = 3;
    const station_uri = 4;
    const station_cert = 5;
    const station_key = 6;
    const station_mux = 7;
    const station_credentials = 8;
    const station_ca = 9;
    const station_map = 10;
    const rpc_unix = 11;
    const rpc = 12;
    const rpc_tls = 13;
    const rpc_cert = 14;
    const rpc_key = 15;
    const event_retention = 16;
    const utc_offset = 17;
    const anchor_refresh = 18;
    const anchor_skew = 19;
    const class_b_min = 20;
    const class_b_handoff = 21;
    const class_b_guard = 22;
    const join = 23;
    const join_socket = 24;
    const join_db = 25;
    const join_timeout = 26;
    const dev = 27;
    const stop_on_stdin_eof = 28;
    const drain_timeout = 29;
    const verbosity = 30;
    const metrics = 31;
    const rpc_max_connections = 32;
};

const exits = argv.withDefaults(&.{.{ .code = 1, .doc = "on startup or runtime failure." }});

pub const serve_cmd: argv.Command = .{
    .name = "serve",
    .doc = "Run the LoRaWAN network server in the foreground.",
    .exits = &exits,
    .options = &.{
        .{ .long = "db", .kind = .opt, .docv = "PATH", .doc = "LNS SQLite database." },
        .{ .long = "udp-listen", .kind = .opt, .docv = "ADDR[:PORT]", .doc = "Semtech UDP listener (default port 1700)." },
        .{ .long = "udp-listen-fd", .kind = .opt, .docv = "NAME", .doc = "Inherited systemd datagram socket name." },
        .{ .long = "station-listen", .kind = .opt, .docv = "ADDR:PORT", .doc = "Basic Station WSS listener." },
        .{ .long = "station-public-uri", .kind = .opt, .docv = "WSS_URI", .doc = "Public WSS base URI." },
        .{ .long = "station-tls-cert", .kind = .opt, .docv = "PATH", .doc = "Station TLS certificate chain." },
        .{ .long = "station-tls-key", .kind = .opt, .docv = "PATH", .doc = "Station TLS private key." },
        .{ .long = "station-mux", .kind = .opt, .docv = "EUI", .doc = "Station mux EUI." },
        .{ .long = "station-credentials", .kind = .opt, .docv = "PATH", .doc = "Station bearer credential file." },
        .{ .long = "station-client-ca", .kind = .opt, .docv = "PATH", .doc = "Station client certificate CA." },
        .{ .long = "station-client-map", .kind = .opt, .docv = "PATH", .doc = "Station certificate fingerprint map." },
        .{ .long = "rpc-unix", .kind = .opt, .docv = "PATH", .doc = "Thrift RPC Unix socket." },
        .{ .long = "rpc-listen", .kind = .opt, .docv = "ADDR:PORT", .doc = "Loopback plaintext Thrift RPC listener." },
        .{ .long = "rpc-tls-listen", .kind = .opt, .docv = "ADDR:PORT", .doc = "TLS Thrift RPC listener." },
        .{ .long = "rpc-tls-cert", .kind = .opt, .docv = "PATH", .doc = "RPC TLS certificate chain." },
        .{ .long = "rpc-tls-key", .kind = .opt, .docv = "PATH", .doc = "RPC TLS private key." },
        .{ .long = "event-retention", .kind = .opt, .docv = "SECONDS", .absent = "604800", .doc = "Application event retention period." },
        .{ .long = "utc-gps-offset-s", .kind = .opt, .docv = "SECONDS", .absent = "18", .doc = "GPS minus UTC offset." },
        .{ .long = "gps-anchor-refresh-s", .kind = .opt, .docv = "SECONDS", .absent = "60", .doc = "GPS anchor refresh interval." },
        .{ .long = "gps-anchor-max-skew-ms", .kind = .opt, .docv = "MS", .absent = "2000", .doc = "Maximum GPS anchor skew." },
        .{ .long = "class-b-min-lead-ms", .kind = .opt, .docv = "MS", .absent = "1000", .doc = "Minimum Class B ping slot lead." },
        .{ .long = "class-b-handoff-lead-ms", .kind = .opt, .docv = "MS", .absent = "3000", .doc = "Class B gateway handoff lead." },
        .{ .long = "class-b-guard-ms", .kind = .opt, .docv = "MS", .absent = "100", .doc = "Class B scheduling guard." },
        .{ .long = "join", .kind = .opt, .docv = "MODE", .absent = "socket", .doc = "Join service mode: socket or in-process." },
        .{ .long = "join-socket", .kind = .opt, .docv = "PATH", .doc = "Join service Unix socket." },
        .{ .long = "join-db", .kind = .opt, .docv = "PATH", .doc = "In-process join database." },
        .{ .long = "join-timeout", .kind = .opt, .docv = "SECONDS", .absent = "1", .doc = "Join service call timeout." },
        .{ .long = "dev", .kind = .flag_all, .doc = "Allow development-only runtime modes." },
        .{ .long = "stop-on-stdin-eof", .kind = .flag_all, .doc = "Drain and stop when standard input reaches EOF." },
        .{ .long = "drain-timeout", .kind = .opt, .docv = "SECONDS", .absent = "2", .doc = "Shutdown budget for open LNS and RPC connections." },
        .{ .long = "verbose", .short = 'v', .kind = .flag_all, .doc = "Log more: once for info, twice for debug." },
        .{ .long = "metrics-listen", .kind = .opt, .docv = "ADDR:PORT", .doc = "Loopback Prometheus metrics listener." },
        .{ .long = "rpc-max-connections", .kind = .opt, .docv = "N", .absent = "64", .doc = "Maximum simultaneous RPC connections." },
    },
};

pub const init_cmd: argv.Command = .{
    .name = "init",
    .doc = "Initialize the database and its local operator key.",
    .exits = &exits,
    .options = &.{
        .{ .long = "db", .kind = .opt, .docv = "PATH", .doc = "LNS SQLite database." },
        .{ .long = "operator-key-file", .kind = .opt, .docv = "PATH", .doc = "Private local operator key file." },
    },
};

pub const InitArgs = struct { db: []const u8, key_file: []const u8 };
pub fn initArgs(m: *argv.Matches) argv.Matches.Error!InitArgs {
    return .{ .db = (try m.single(options.init_db, {}, stringConv)) orelse {
        m.message = "required option --db is missing";
        return error.Usage;
    }, .key_file = (try m.single(options.init_key_file, {}, stringConv)) orelse {
        m.message = "required option --operator-key-file is missing";
        return error.Usage;
    } };
}

pub const cmd: argv.Command = .{
    .name = "lns",
    .doc = "LoRaWAN network server with storage, join service and RPC",
    .children = &.{ &init_cmd, &serve_cmd },
};

const Conv = argv.Matches.Converted;

fn stringConv(_: void, _: Allocator, value: []const u8) Allocator.Error!Conv([]const u8) {
    return .{ .ok = value };
}

fn endpointConv(_: void, arena: Allocator, value: []const u8) Allocator.Error!Conv(Config.Endpoint) {
    const parsed = try Config.parseRpcListen(arena, value);
    return switch (parsed) {
        .ok => |endpoint| .{ .ok = endpoint },
        .err => |message| .{ .err = try std.fmt.allocPrint(arena, "invalid address {f}: {s}", .{ ocaml.quoted(value), message }) },
    };
}

fn udpConv(_: void, arena: Allocator, value: []const u8) Allocator.Error!Conv(Config.Endpoint) {
    switch (ipaddr.withPortOfString(1700, value)) {
        .err => |message| return .{ .err = try std.fmt.allocPrint(arena, "invalid address {f}: {s}", .{ ocaml.quoted(value), message.text() }) },
        .ok => |parsed| {
            if (parsed.port < 1 or parsed.port > 65535) return .{ .err = try std.fmt.allocPrint(arena, "invalid address {f}: port {d} is not in 1..65535", .{ ocaml.quoted(value), parsed.port }) };
            return .{ .ok = .{ .host = parsed.ip, .port = @intCast(parsed.port) } };
        },
    }
}

fn intConv(_: void, _: Allocator, value: []const u8) Allocator.Error!Conv(i64) {
    return .{ .ok = ocaml.intOfString(value) orelse return .{ .err = "expected an integer" } };
}

fn positiveIntConv(_: void, _: Allocator, value: []const u8) Allocator.Error!Conv(i64) {
    const number = ocaml.intOfString(value) orelse return .{ .err = "must be a positive integer" };
    if (number <= 0 or number > 1_000_000) return .{ .err = "must be a positive integer" };
    return .{ .ok = number };
}

fn secondsConv(_: void, _: Allocator, value: []const u8) Allocator.Error!Conv(f64) {
    const number = ocaml.floatOfString(value) orelse return .{ .err = "must be a positive number of seconds" };
    if (!std.math.isFinite(number) or number <= 0) return .{ .err = "must be a positive number of seconds" };
    return .{ .ok = number };
}

fn modeConv(_: void, _: Allocator, value: []const u8) Allocator.Error!Conv(Config.JoinMode) {
    if (std.mem.eql(u8, value, "socket")) return .{ .ok = .socket };
    if (std.mem.eql(u8, value, "in-process")) return .{ .ok = .in_process };
    return .{ .err = "invalid value (must be one of socket or in-process)" };
}

pub fn serveArgs(m: *argv.Matches) argv.Matches.Error!Config.Config {
    var raw: Config.Raw = .{};
    raw.db = try m.single(options.db, {}, stringConv);
    raw.udp_listen = try m.single(options.udp, {}, udpConv);
    raw.udp_listen_fd = try m.single(options.udp_fd, {}, stringConv);
    raw.station_listen = try m.single(options.station, {}, endpointConv);
    raw.station_public_uri = try m.single(options.station_uri, {}, stringConv);
    raw.station_tls_cert = try m.single(options.station_cert, {}, stringConv);
    raw.station_tls_key = try m.single(options.station_key, {}, stringConv);
    raw.station_mux = try m.single(options.station_mux, {}, stringConv);
    raw.station_credentials = try m.single(options.station_credentials, {}, stringConv);
    raw.station_client_ca = try m.single(options.station_ca, {}, stringConv);
    raw.station_client_map = try m.single(options.station_map, {}, stringConv);
    raw.rpc_unix = try m.single(options.rpc_unix, {}, stringConv);
    raw.rpc_listen = try m.single(options.rpc, {}, endpointConv);
    raw.rpc_tls_listen = try m.single(options.rpc_tls, {}, endpointConv);
    raw.rpc_tls_cert = try m.single(options.rpc_cert, {}, stringConv);
    raw.rpc_tls_key = try m.single(options.rpc_key, {}, stringConv);
    raw.event_retention = (try m.single(options.event_retention, {}, secondsConv)) orelse Config.default_event_retention;
    raw.utc_gps_offset_s = (try m.single(options.utc_offset, {}, intConv)) orelse 18;
    raw.gps_anchor_refresh_s = (try m.single(options.anchor_refresh, {}, intConv)) orelse 60;
    raw.gps_anchor_max_skew_ms = (try m.single(options.anchor_skew, {}, intConv)) orelse 2000;
    raw.class_b_min_lead_ms = (try m.single(options.class_b_min, {}, intConv)) orelse 1000;
    raw.class_b_handoff_lead_ms = (try m.single(options.class_b_handoff, {}, intConv)) orelse 3000;
    raw.class_b_guard_ms = (try m.single(options.class_b_guard, {}, intConv)) orelse 100;
    raw.join_mode = (try m.single(options.join, {}, modeConv)) orelse .socket;
    raw.join_socket = try m.single(options.join_socket, {}, stringConv);
    raw.join_db = try m.single(options.join_db, {}, stringConv);
    raw.join_timeout = (try m.single(options.join_timeout, {}, secondsConv)) orelse 1;
    raw.dev = (try m.flagCount(options.dev)) != 0;
    raw.stop_on_stdin_eof = (try m.flagCount(options.stop_on_stdin_eof)) != 0;
    raw.drain_timeout = (try m.single(options.drain_timeout, {}, secondsConv)) orelse 2;
    _ = try m.flagCount(options.verbosity);
    raw.metrics_listen = try m.single(options.metrics, {}, endpointConv);
    raw.rpc_max_connections = (try m.single(options.rpc_max_connections, {}, positiveIntConv)) orelse 64;
    return switch (try Config.validate(m.arena, raw)) {
        .ok => |config| config,
        .err => |message| {
            m.message = message;
            return error.Usage;
        },
    };
}

// PORT STATUS
// source: bin/lns/command.ml
// status: Config.Raw option parsing and validation are ported; serve lifecycle
//         and runtime-only options remain to be ported.
