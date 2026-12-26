const std = @import("std");
const builtin = @import("builtin");

const logger_mod = @import("../lib/logger.zig");

pub const env_udp_port = "TAGLINE_UDP_PORT";
pub const env_mqtt_port = "TAGLINE_MQTT_PORT";
/// Outbound relay broker endpoint; TAGLINE_MQTT_PORT remains the inbound app listener.
pub const env_mqtt_broker_host = "TAGLINE_MQTT_BROKER_HOST";
pub const env_mqtt_broker_port = "TAGLINE_MQTT_BROKER_PORT";
/// Tenant whose durable events are serviced by the application relay. An
/// empty value leaves relay startup deferred until a tenant-specific relay is
/// composed.
pub const env_relay_tenant_id = "TAGLINE_RELAY_TENANT_ID";
/// Local Unix socket for the platform server's LNS RPC client. When unset,
/// the LNS integration remains disabled.
pub const env_lns_rpc_unix = "TAGLINE_LNS_RPC_UNIX";
pub const env_lns_rpc_timeout_ms = "TAGLINE_LNS_RPC_TIMEOUT_MS";
/// Operator API key for the platform's privileged LNS client. Never logged.
pub const env_lns_rpc_api_key = "TAGLINE_LNS_RPC_API_KEY";
pub const env_lns_station_cert_dir = "TAGLINE_LNS_STATION_CERT_DIR";
pub const env_lns_station_cert_script = "TAGLINE_LNS_STATION_CERT_SCRIPT";
/// Private reconciler OrchestratorService socket and admin key for _default Lambdas.
pub const env_orchestrator_rpc_unix = "TAGLINE_ORCHESTRATOR_RPC_UNIX";
pub const env_orchestrator_rpc_api_key = "TAGLINE_ORCHESTRATOR_RPC_API_KEY";
pub const env_orchestrator_rpc_timeout_ms = "TAGLINE_ORCHESTRATOR_RPC_TIMEOUT_MS";
pub const env_http_port = "TAGLINE_HTTP_PORT";
/// Worker threads that run function invocations (ADR-0006).
pub const env_function_workers = "TAGLINE_FUNCTION_WORKERS";
/// Where function handlers run: `thread` (in this process) or `process`
/// (a confined child process per worker, ADR-0007). Use `process` before
/// running code the operator does not trust.
pub const env_function_isolation = "TAGLINE_FUNCTION_ISOLATION";
/// Namespaces for `process` isolation: `disabled`, `optional`, `required`.
pub const env_function_namespaces = "TAGLINE_FUNCTION_NAMESPACES";
/// Key for signing stream tokens; random per process when unset, so tokens
/// do not survive a restart.
pub const env_stream_secret = "TAGLINE_STREAM_SECRET";
/// Debug sessions (ADR-0013): how many the server allows at once (1-64), and
/// how long one lasts without a client message and in total (durations such
/// as `10m` or `1h`).
pub const env_debug_max_sessions = "TAGLINE_DEBUG_MAX_SESSIONS";
pub const env_debug_idle_timeout = "TAGLINE_DEBUG_IDLE_TIMEOUT";
pub const env_debug_session_timeout = "TAGLINE_DEBUG_SESSION_TIMEOUT";
/// Explicit acknowledgement that HTTP is terminated by a TLS reverse proxy.
/// Without this setting the HTTP listener is restricted to loopback.
pub const env_trusted_reverse_proxy = "TAGLINE_TRUSTED_REVERSE_PROXY";
pub const env_db_path = "TAGLINE_DB_PATH";
pub const env_admin_user = "TAGLINE_ADMIN_USER";
pub const env_admin_pass = "TAGLINE_ADMIN_PASS";
pub const env_frontend_path = "TAGLINE_FRONTEND_PATH";
pub const env_log_level = "TAGLINE_LOG_LEVEL";
pub const env_log_dir = "TAGLINE_LOG_DIR";
pub const env_log_cleanup_period = "TAGLINE_LOG_CLEANUP_PERIOD";
pub const env_metrics_cleanup_period = "TAGLINE_METRICS_CLEANUP_PERIOD";
pub const env_tls_cert = "TAGLINE_TLS_CERT";
pub const env_tls_key = "TAGLINE_TLS_KEY";

pub const default_udp_port: u16 = 1680;
pub const default_mqtt_port: u16 = 1883;
pub const default_mqtt_broker_host = "127.0.0.1";
pub const default_mqtt_broker_port: u16 = 1883;
pub const default_http_port: u16 = 8080;
pub const default_udp_bind_address = "0.0.0.0";
pub const default_http_bind_address = "127.0.0.1";
pub const default_cleanup_period_ms: i64 = 5 * 60 * 1000; // 5 minutes
pub const default_function_workers: u16 = 2;
pub const default_debug_max_sessions: u16 = 4;
pub const default_debug_idle_timeout_ms: i64 = 10 * 60 * 1000;
pub const default_debug_session_timeout_ms: i64 = 30 * 60 * 1000;

pub const FunctionIsolation = enum { thread, process };
pub const FunctionNamespaces = enum { disabled, optional, required };

pub const AdminConfig = struct {
    const Self = @This();

    user: ?[]const u8,
    pass: ?[]const u8,

    pub fn init(user: ?[]const u8, pass: ?[]const u8) Self {
        return .{ .user = user, .pass = pass };
    }

    pub fn isConfigured(self: Self) bool {
        return self.user != null and self.pass != null;
    }
};

pub const Config = struct {
    const Self = @This();

    allocator: std.mem.Allocator,
    bind_address: []const u8,
    udp_port: u16,
    mqtt_port: u16 = default_mqtt_port,
    /// Endpoint used by the transactional outbox MQTT relay.
    mqtt_broker_host: []const u8 = default_mqtt_broker_host,
    mqtt_broker_port: u16 = default_mqtt_broker_port,
    relay_tenant_id: []const u8 = "",
    lns_rpc_unix: ?[]const u8 = null,
    lns_rpc_timeout_ms: i64 = 35_000,
    lns_rpc_api_key: ?[]const u8 = null,
    lns_station_cert_dir: ?[]const u8 = null,
    lns_station_cert_script: ?[]const u8 = null,
    orchestrator_rpc_unix: ?[]const u8 = null,
    orchestrator_rpc_api_key: ?[]const u8 = null,
    orchestrator_rpc_timeout_ms: i64 = 65_000,
    function_workers: u16 = default_function_workers,
    function_isolation: FunctionIsolation = .thread,
    function_namespaces: FunctionNamespaces = .optional,
    debug_max_sessions: u16 = default_debug_max_sessions,
    debug_idle_timeout_ms: i64 = default_debug_idle_timeout_ms,
    debug_session_timeout_ms: i64 = default_debug_session_timeout_ms,
    http_port: u16,
    db_path: []u8,
    frontend_path: []u8,
    log_dir: []u8,
    log_level: logger_mod.Level,
    log_cleanup_period_ms: i64,
    metrics_cleanup_period_ms: i64,
    admin: AdminConfig,
    trusted_reverse_proxy: bool = false,
    admin_credentials_owned: bool = false,
    tls_paths_owned: bool = false,
    mqtt_broker_host_owned: bool = false,
    relay_tenant_id_owned: bool = false,
    lns_rpc_unix_owned: bool = false,
    lns_rpc_api_key_owned: bool = false,
    lns_station_cert_dir_owned: bool = false,
    lns_station_cert_script_owned: bool = false,
    orchestrator_rpc_unix_owned: bool = false,
    orchestrator_rpc_api_key_owned: bool = false,
    stream_secret: ?[]const u8 = null,
    tls_cert_path: ?[:0]u8 = null,
    tls_key_path: ?[:0]u8 = null,

    // TODO: rename to create
    pub fn init(
        allocator: std.mem.Allocator,
        bind_address: []const u8,
        udp_port: u16,
        http_port: u16,
        db_path: []u8,
        frontend_path: []u8,
        log_dir: []u8,
        log_level: logger_mod.Level,
        log_cleanup_period_ms: i64,
        metrics_cleanup_period_ms: i64,
        admin: AdminConfig,
    ) Self {
        return .{
            .allocator = allocator,
            .bind_address = bind_address,
            .udp_port = udp_port,
            .http_port = http_port,
            .db_path = db_path,
            .frontend_path = frontend_path,
            .log_dir = log_dir,
            .log_level = log_level,
            .log_cleanup_period_ms = log_cleanup_period_ms,
            .metrics_cleanup_period_ms = metrics_cleanup_period_ms,
            .admin = admin,
        };
    }

    // TODO: rename to createWithDefaultFrontendPath
    pub fn initWithDefaultFrontendPath(
        allocator: std.mem.Allocator,
        bind_address: []const u8,
        udp_port: u16,
        http_port: u16,
        db_path: []const u8,
        admin: AdminConfig,
    ) !Self {
        const resolved_db_path = try resolveAbsolutePathValue(allocator, db_path);
        errdefer allocator.free(resolved_db_path);

        const resolved_frontend_path = try resolveAbsolutePathValue(allocator, defaultFrontendPath());
        errdefer allocator.free(resolved_frontend_path);

        const resolved_log_dir = try resolveAbsolutePathValue(allocator, defaultLogDir());
        errdefer allocator.free(resolved_log_dir);

        return Config.init(
            allocator,
            bind_address,
            udp_port,
            http_port,
            resolved_db_path,
            resolved_frontend_path,
            resolved_log_dir,
            .info,
            default_cleanup_period_ms,
            default_cleanup_period_ms,
            admin,
        );
    }

    // TODO: rename to init
    pub fn load(allocator: std.mem.Allocator) !Self {
        var env_map = try currentEnvMap(allocator);
        defer env_map.deinit();

        return loadFromEnvMap(allocator, &env_map);
    }

    fn loadFromEnvMap(allocator: std.mem.Allocator, env_map: *const std.process.Environ.Map) !Self {
        const db_path = try resolveAbsolutePathFromEnvMap(allocator, env_map, env_db_path, defaultDbPath());
        errdefer allocator.free(db_path);

        const frontend_path = try resolveAbsolutePathFromEnvMap(allocator, env_map, env_frontend_path, defaultFrontendPath());
        errdefer allocator.free(frontend_path);

        const log_dir = try resolveAbsolutePathFromEnvMap(allocator, env_map, env_log_dir, defaultLogDir());
        errdefer allocator.free(log_dir);

        var cfg = Config.init(
            allocator,
            default_udp_bind_address,
            try loadPortFromEnvMap(env_map, env_udp_port, default_udp_port),
            try loadPortFromEnvMap(env_map, env_http_port, default_http_port),
            db_path,
            frontend_path,
            log_dir,
            try loadLogLevelFromEnvMap(env_map, env_log_level, .info),
            try loadDurationMsFromEnvMap(env_map, env_log_cleanup_period, default_cleanup_period_ms),
            try loadDurationMsFromEnvMap(env_map, env_metrics_cleanup_period, default_cleanup_period_ms),
            AdminConfig.init(
                try loadOptionalStringFromEnvMap(allocator, env_map, env_admin_user),
                try loadOptionalStringFromEnvMap(allocator, env_map, env_admin_pass),
            ),
        );
        cfg.mqtt_port = try loadPortFromEnvMap(env_map, env_mqtt_port, default_mqtt_port);
        cfg.function_workers = try loadPortFromEnvMap(env_map, env_function_workers, default_function_workers);
        if (cfg.function_workers == 0 or cfg.function_workers > 64) return error.InvalidFunctionWorkers;
        cfg.function_isolation = try loadEnumFromEnvMap(FunctionIsolation, env_map, env_function_isolation, .thread);
        cfg.function_namespaces = try loadEnumFromEnvMap(FunctionNamespaces, env_map, env_function_namespaces, .optional);
        cfg.debug_max_sessions = try loadPortFromEnvMap(env_map, env_debug_max_sessions, default_debug_max_sessions);
        cfg.debug_idle_timeout_ms = try loadDurationMsFromEnvMap(env_map, env_debug_idle_timeout, default_debug_idle_timeout_ms);
        cfg.debug_session_timeout_ms = try loadDurationMsFromEnvMap(env_map, env_debug_session_timeout, default_debug_session_timeout_ms);
        cfg.mqtt_broker_host = try loadOwnedStringFromEnvMap(allocator, env_map, env_mqtt_broker_host, default_mqtt_broker_host);
        errdefer allocator.free(cfg.mqtt_broker_host);
        cfg.mqtt_broker_port = try loadPortFromEnvMap(env_map, env_mqtt_broker_port, default_mqtt_broker_port);
        cfg.mqtt_broker_host_owned = true;
        const relay_tenant_id = try loadOptionalStringFromEnvMap(allocator, env_map, env_relay_tenant_id);
        errdefer if (relay_tenant_id) |value| allocator.free(value);
        if (relay_tenant_id) |value| {
            cfg.relay_tenant_id = value;
            cfg.relay_tenant_id_owned = true;
        }
        cfg.lns_rpc_unix = try loadOptionalStringFromEnvMap(allocator, env_map, env_lns_rpc_unix);
        errdefer if (cfg.lns_rpc_unix) |value| allocator.free(value);
        cfg.lns_rpc_unix_owned = cfg.lns_rpc_unix != null;
        cfg.lns_rpc_timeout_ms = try loadDurationMsFromEnvMap(env_map, env_lns_rpc_timeout_ms, 35_000);
        cfg.lns_rpc_api_key = try loadOptionalStringFromEnvMap(allocator, env_map, env_lns_rpc_api_key);
        errdefer if (cfg.lns_rpc_api_key) |value| allocator.free(value);
        cfg.lns_rpc_api_key_owned = cfg.lns_rpc_api_key != null;
        cfg.lns_station_cert_dir = try loadOptionalStringFromEnvMap(allocator, env_map, env_lns_station_cert_dir);
        errdefer if (cfg.lns_station_cert_dir) |value| allocator.free(value);
        cfg.lns_station_cert_dir_owned = cfg.lns_station_cert_dir != null;
        cfg.lns_station_cert_script = try loadOptionalStringFromEnvMap(allocator, env_map, env_lns_station_cert_script);
        errdefer if (cfg.lns_station_cert_script) |value| allocator.free(value);
        cfg.lns_station_cert_script_owned = cfg.lns_station_cert_script != null;
        cfg.orchestrator_rpc_unix = try loadOptionalStringFromEnvMap(allocator, env_map, env_orchestrator_rpc_unix);
        errdefer if (cfg.orchestrator_rpc_unix) |value| allocator.free(value);
        cfg.orchestrator_rpc_unix_owned = cfg.orchestrator_rpc_unix != null;
        cfg.orchestrator_rpc_api_key = try loadOptionalStringFromEnvMap(allocator, env_map, env_orchestrator_rpc_api_key);
        errdefer if (cfg.orchestrator_rpc_api_key) |value| allocator.free(value);
        cfg.orchestrator_rpc_api_key_owned = cfg.orchestrator_rpc_api_key != null;
        cfg.orchestrator_rpc_timeout_ms = try loadDurationMsFromEnvMap(env_map, env_orchestrator_rpc_timeout_ms, 65_000);
        cfg.stream_secret = try loadOptionalStringFromEnvMap(allocator, env_map, env_stream_secret);
        errdefer if (cfg.stream_secret) |value| allocator.free(value);
        cfg.admin_credentials_owned = true;
        errdefer {
            if (cfg.admin.user) |value| allocator.free(value);
            if (cfg.admin.pass) |value| allocator.free(value);
        }
        cfg.trusted_reverse_proxy = try loadBoolFromEnvMap(env_map, env_trusted_reverse_proxy, false);
        cfg.tls_cert_path = try loadOptionalSentinelStringFromEnvMap(allocator, env_map, env_tls_cert);
        errdefer if (cfg.tls_cert_path) |value| allocator.free(value);
        cfg.tls_key_path = try loadOptionalSentinelStringFromEnvMap(allocator, env_map, env_tls_key);
        errdefer if (cfg.tls_key_path) |value| allocator.free(value);
        cfg.tls_paths_owned = true;

        try cfg.validate();
        return cfg;
    }

    pub fn deinit(self: *Config) void {
        self.allocator.free(self.db_path);
        self.allocator.free(self.frontend_path);
        self.allocator.free(self.log_dir);
        if (self.admin_credentials_owned) {
            if (self.admin.user) |value| self.allocator.free(value);
            if (self.admin.pass) |value| self.allocator.free(value);
        }
        if (self.tls_paths_owned) {
            if (self.tls_cert_path) |value| self.allocator.free(value);
            if (self.tls_key_path) |value| self.allocator.free(value);
        }
        if (self.mqtt_broker_host_owned) self.allocator.free(self.mqtt_broker_host);
        if (self.relay_tenant_id_owned) self.allocator.free(self.relay_tenant_id);
        if (self.lns_rpc_unix_owned) if (self.lns_rpc_unix) |value| self.allocator.free(value);
        if (self.lns_rpc_api_key_owned) if (self.lns_rpc_api_key) |value| self.allocator.free(value);
        if (self.lns_station_cert_dir_owned) if (self.lns_station_cert_dir) |value| self.allocator.free(value);
        if (self.lns_station_cert_script_owned) if (self.lns_station_cert_script) |value| self.allocator.free(value);
        if (self.orchestrator_rpc_unix_owned) if (self.orchestrator_rpc_unix) |value| self.allocator.free(value);
        if (self.orchestrator_rpc_api_key_owned) if (self.orchestrator_rpc_api_key) |value| self.allocator.free(value);
        if (self.stream_secret) |value| self.allocator.free(value);
    }

    pub fn validate(self: *Config) !void {
        if (!self.admin.isConfigured()) {
            logger_mod.err("config", "invalid_admin_configuration", "admin auth config is incomplete", .{
                .required_env = .{ env_admin_user, env_admin_pass },
            });
            return error.AdminAuthenticationRequired;
        }
        if (self.debug_max_sessions == 0 or self.debug_max_sessions > 64) return error.InvalidDebugMaxSessions;
        if ((self.tls_cert_path == null) != (self.tls_key_path == null)) {
            return error.TlsCertificateAndKeyRequiredTogether;
        }
        if (self.lns_rpc_unix) |path| {
            if (path.len == 0 or path.len >= 108 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidLnsRpcSocket;
        }
        if ((self.lns_rpc_unix == null) != (self.lns_rpc_api_key == null)) return error.LnsRpcSocketAndApiKeyRequiredTogether;
        if (self.lns_rpc_api_key) |key| if (key.len == 0) return error.InvalidLnsRpcApiKey;
        if (self.lns_rpc_timeout_ms < 100 or self.lns_rpc_timeout_ms > 60_000) return error.InvalidLnsRpcTimeout;
        if (self.orchestrator_rpc_unix) |path| {
            if (path.len == 0 or path.len >= 108 or std.mem.indexOfScalar(u8, path, 0) != null) return error.InvalidOrchestratorRpcSocket;
        }
        if ((self.orchestrator_rpc_unix == null) != (self.orchestrator_rpc_api_key == null)) return error.OrchestratorRpcSocketAndApiKeyRequiredTogether;
        if (self.orchestrator_rpc_api_key) |key| if (key.len == 0) return error.InvalidOrchestratorRpcApiKey;
        if (self.orchestrator_rpc_timeout_ms < 100 or self.orchestrator_rpc_timeout_ms > 70_000) return error.InvalidOrchestratorRpcTimeout;
    }

    pub fn logSummary(self: Config) void {
        logger_mod.info("config", "loaded", "runtime configuration loaded", .{
            .udp_port = self.udp_port,
            .http_port = self.http_port,
            .db_path = self.db_path,
            .frontend_path = self.frontend_path,
            .log_dir = self.log_dir,
            .udp_bind_address = self.bind_address,
            .http_bind_address = self.httpBindAddress(),
            .trusted_reverse_proxy = self.trusted_reverse_proxy,
            .log_level = @tagName(self.log_level),
            .log_cleanup_period_ms = self.log_cleanup_period_ms,
            .metrics_cleanup_period_ms = self.metrics_cleanup_period_ms,
            .admin_auth = if (self.admin.isConfigured()) "enabled" else "disabled",
            .function_workers = self.function_workers,
            .function_isolation = @tagName(self.function_isolation),
            .function_namespaces = @tagName(self.function_namespaces),
            .lns_rpc = if (self.lns_rpc_unix != null) "configured" else "disabled",
            .lns_rpc_timeout_ms = self.lns_rpc_timeout_ms,
            .debug_max_sessions = self.debug_max_sessions,
            .debug_idle_timeout_ms = self.debug_idle_timeout_ms,
            .debug_session_timeout_ms = self.debug_session_timeout_ms,
        });
    }

    /// This server does not terminate TLS itself. HTTP is therefore private by
    /// default. Set TAGLINE_TRUSTED_REVERSE_PROXY=true only when a TLS
    /// reverse proxy and network policy prevent direct public access to this
    /// listener.
    /// Tenant databases live next to the control database, in `tenants/`.
    pub fn tenantDirectoryAlloc(self: Self, allocator: std.mem.Allocator) ![]u8 {
        const parent = std.fs.path.dirname(self.db_path) orelse ".";
        return std.fs.path.join(allocator, &.{ parent, "tenants" });
    }

    pub fn httpBindAddress(self: Self) []const u8 {
        return if (self.trusted_reverse_proxy) self.bind_address else default_http_bind_address;
    }
};

// The system (FHS) defaults are only for the embedded Linux target image
// (the Buildroot arm/aarch64-linux build). A development host — notably an
// Apple Silicon Mac, which is also aarch64 — must not fall into these paths
// (e.g. /var/log is not writable), so gate them on a Linux OS as well.
fn isEmbeddedTarget() bool {
    return builtin.os.tag == .linux and switch (builtin.cpu.arch) {
        .arm, .aarch64 => true,
        else => false,
    };
}

fn defaultDbPath() []const u8 {
    return if (isEmbeddedTarget()) "/var/lib/tagline/tagline.db" else "data/tagline.db";
}

fn defaultFrontendPath() []const u8 {
    return if (isEmbeddedTarget()) "/usr/share/tagline/frontend" else "frontend";
}

fn defaultLogDir() []const u8 {
    return if (isEmbeddedTarget()) "/var/log/tagline" else "data/logs/tagline";
}

pub fn currentEnvMap(allocator: std.mem.Allocator) !std.process.Environ.Map {
    const environ = switch (builtin.os.tag) {
        .windows => std.process.Environ{ .block = .global },
        else => std.process.Environ{ .block = .{ .slice = std.mem.span(std.c.environ) } },
    };
    return std.process.Environ.createMap(environ, allocator);
}

fn loadPortFromEnvMap(env_map: *const std.process.Environ.Map, name: []const u8, fallback: u16) !u16 {
    const raw = env_map.get(name) orelse return fallback;
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0) return fallback;

    return std.fmt.parseInt(u16, value, 10);
}

fn loadBoolFromEnvMap(env_map: *const std.process.Environ.Map, name: []const u8, fallback: bool) !bool {
    const raw = env_map.get(name) orelse return fallback;
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0) return fallback;
    if (std.ascii.eqlIgnoreCase(value, "true") or std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "yes")) return true;
    if (std.ascii.eqlIgnoreCase(value, "false") or std.mem.eql(u8, value, "0") or std.ascii.eqlIgnoreCase(value, "no")) return false;
    return error.InvalidBoolean;
}

fn loadEnumFromEnvMap(comptime E: type, env_map: *const std.process.Environ.Map, name: []const u8, fallback: E) !E {
    const raw = env_map.get(name) orelse return fallback;
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0) return fallback;
    return std.meta.stringToEnum(E, value) orelse error.InvalidEnvironmentValue;
}

fn loadLogLevelFromEnvMap(env_map: *const std.process.Environ.Map, name: []const u8, fallback: logger_mod.Level) !logger_mod.Level {
    const raw = env_map.get(name) orelse return fallback;
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0) return fallback;

    if (std.ascii.eqlIgnoreCase(value, "debug")) return .debug;
    if (std.ascii.eqlIgnoreCase(value, "info")) return .info;
    if (std.ascii.eqlIgnoreCase(value, "warn")) return .warn;
    if (std.ascii.eqlIgnoreCase(value, "error") or std.ascii.eqlIgnoreCase(value, "err")) return .err;
    return error.InvalidLogLevel;
}

fn loadDurationMsFromEnvMap(env_map: *const std.process.Environ.Map, name: []const u8, fallback: i64) !i64 {
    const raw = env_map.get(name) orelse return fallback;
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0) return fallback;

    return parseDurationMs(value);
}

fn parseDurationMs(value: []const u8) !i64 {
    var number_len: usize = 0;
    while (number_len < value.len and std.ascii.isDigit(value[number_len])) {
        number_len += 1;
    }
    if (number_len == 0) return error.InvalidDuration;

    const amount = try std.fmt.parseInt(i64, value[0..number_len], 10);
    if (amount <= 0) return error.InvalidDuration;

    const suffix = std.mem.trim(u8, value[number_len..], " \t\r\n");
    const multiplier: i64 = if (suffix.len == 0 or std.ascii.eqlIgnoreCase(suffix, "d") or std.ascii.eqlIgnoreCase(suffix, "day") or std.ascii.eqlIgnoreCase(suffix, "days"))
        24 * 60 * 60 * 1000
    else if (std.ascii.eqlIgnoreCase(suffix, "mo") or std.ascii.eqlIgnoreCase(suffix, "month") or std.ascii.eqlIgnoreCase(suffix, "months"))
        default_cleanup_period_ms
    else if (std.ascii.eqlIgnoreCase(suffix, "h") or std.ascii.eqlIgnoreCase(suffix, "hour") or std.ascii.eqlIgnoreCase(suffix, "hours"))
        60 * 60 * 1000
    else if (std.ascii.eqlIgnoreCase(suffix, "m") or std.ascii.eqlIgnoreCase(suffix, "min") or std.ascii.eqlIgnoreCase(suffix, "minute") or std.ascii.eqlIgnoreCase(suffix, "minutes"))
        60 * 1000
    else if (std.ascii.eqlIgnoreCase(suffix, "s") or std.ascii.eqlIgnoreCase(suffix, "sec") or std.ascii.eqlIgnoreCase(suffix, "second") or std.ascii.eqlIgnoreCase(suffix, "seconds"))
        1000
    else
        return error.InvalidDuration;

    return std.math.mul(i64, amount, multiplier) catch error.InvalidDuration;
}

fn loadOwnedStringFromEnvMap(allocator: std.mem.Allocator, env_map: *const std.process.Environ.Map, name: []const u8, fallback: []const u8) ![]u8 {
    const raw = env_map.get(name) orelse return allocator.dupe(u8, fallback);
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0) {
        return allocator.dupe(u8, fallback);
    }
    return allocator.dupe(u8, value);
}

fn resolveAbsolutePathFromEnvMap(allocator: std.mem.Allocator, env_map: *const std.process.Environ.Map, name: []const u8, fallback: []const u8) ![]u8 {
    const path = try loadOwnedStringFromEnvMap(allocator, env_map, name, fallback);
    defer allocator.free(path);

    return resolveAbsolutePathValue(allocator, path);
}

fn resolveAbsolutePathValue(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(path)) return allocator.dupe(u8, path);

    const cwd = try currentPathAlloc(allocator);
    defer allocator.free(cwd);

    return std.fs.path.resolve(allocator, &.{ cwd, path });
}

fn currentPathAlloc(allocator: std.mem.Allocator) ![]u8 {
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const raw = std.c.getcwd(&buffer, buffer.len) orelse return error.Unexpected;
    return allocator.dupe(u8, std.mem.sliceTo(raw, 0));
}

fn loadOptionalStringFromEnvMap(allocator: std.mem.Allocator, env_map: *const std.process.Environ.Map, name: []const u8) !?[]u8 {
    const raw = env_map.get(name) orelse return null;
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0) {
        return null;
    }
    return try allocator.dupe(u8, value);
}

fn loadOptionalSentinelStringFromEnvMap(allocator: std.mem.Allocator, env_map: *const std.process.Environ.Map, name: []const u8) !?[:0]u8 {
    const raw = env_map.get(name) orelse return null;
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len == 0) {
        return null;
    }
    return try allocator.dupeSentinel(u8, value, 0);
}

test "validate accepts config even when frontend root is missing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const tmp_root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(tmp_root);

    const frontend_path = try std.fs.path.resolve(std.testing.allocator, &.{ tmp_root, "missing-frontend" });
    defer std.testing.allocator.free(frontend_path);

    var cfg = Config.init(
        std.testing.allocator,
        default_udp_bind_address,
        default_udp_port,
        default_http_port,
        try std.testing.allocator.dupe(u8, "data/test.db"),
        try std.testing.allocator.dupe(u8, frontend_path),
        try std.testing.allocator.dupe(u8, "data/logs/tagline"),
        .info,
        default_cleanup_period_ms,
        default_cleanup_period_ms,
        AdminConfig.init("test-admin", "test-password"),
    );
    defer cfg.deinit();

    try cfg.validate();
    try std.testing.expect(std.fs.path.isAbsolute(cfg.frontend_path));
}

test "initWithDefaultFrontendRoot stores an absolute frontend path" {
    var cfg = try Config.initWithDefaultFrontendPath(
        std.testing.allocator,
        default_udp_bind_address,
        default_udp_port,
        default_http_port,
        "data/test.db",
        AdminConfig.init(null, null),
    );
    defer cfg.deinit();

    try std.testing.expect(std.fs.path.isAbsolute(cfg.db_path));
    try std.testing.expect(std.fs.path.isAbsolute(cfg.frontend_path));
    try std.testing.expect(std.fs.path.isAbsolute(cfg.log_dir));
}

test "load resolves db and frontend paths from env map consistently" {
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();

    try env_map.put(env_db_path, "data/runtime.db");
    try env_map.put(env_frontend_path, "dist/frontend");
    try env_map.put(env_log_dir, "runtime/logs");
    try env_map.put(env_admin_user, "test-admin");
    try env_map.put(env_admin_pass, "test-password");

    var cfg = try Config.loadFromEnvMap(std.testing.allocator, &env_map);
    defer cfg.deinit();

    const cwd = try currentPathAlloc(std.testing.allocator);
    defer std.testing.allocator.free(cwd);

    const expected_db_path = try std.fs.path.resolve(std.testing.allocator, &.{ cwd, "data/runtime.db" });
    defer std.testing.allocator.free(expected_db_path);

    const expected_frontend_path = try std.fs.path.resolve(std.testing.allocator, &.{ cwd, "dist/frontend" });
    defer std.testing.allocator.free(expected_frontend_path);

    const expected_log_dir = try std.fs.path.resolve(std.testing.allocator, &.{ cwd, "runtime/logs" });
    defer std.testing.allocator.free(expected_log_dir);

    try std.testing.expectEqualStrings(expected_db_path, cfg.db_path);
    try std.testing.expectEqualStrings(expected_frontend_path, cfg.frontend_path);
    try std.testing.expectEqualStrings(expected_log_dir, cfg.log_dir);
}

test "load parses cleanup retention periods from env map" {
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();

    try env_map.put(env_log_cleanup_period, "7d");
    try env_map.put(env_metrics_cleanup_period, "12h");
    try env_map.put(env_admin_user, "test-admin");
    try env_map.put(env_admin_pass, "test-password");

    var cfg = try Config.loadFromEnvMap(std.testing.allocator, &env_map);
    defer cfg.deinit();

    try std.testing.expectEqual(@as(i64, 7 * 24 * 60 * 60 * 1000), cfg.log_cleanup_period_ms);
    try std.testing.expectEqual(@as(i64, 12 * 60 * 60 * 1000), cfg.metrics_cleanup_period_ms);
}

test "debug session limits default to the ADR's and load from the env map" {
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    try env_map.put(env_admin_user, "test-admin");
    try env_map.put(env_admin_pass, "test-password");

    var defaults = try Config.loadFromEnvMap(std.testing.allocator, &env_map);
    defer defaults.deinit();
    try std.testing.expectEqual(@as(u16, 4), defaults.debug_max_sessions);
    try std.testing.expectEqual(@as(i64, 10 * 60 * 1000), defaults.debug_idle_timeout_ms);
    try std.testing.expectEqual(@as(i64, 30 * 60 * 1000), defaults.debug_session_timeout_ms);

    try env_map.put(env_debug_max_sessions, "2");
    try env_map.put(env_debug_idle_timeout, "5m");
    try env_map.put(env_debug_session_timeout, "1h");
    var cfg = try Config.loadFromEnvMap(std.testing.allocator, &env_map);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(u16, 2), cfg.debug_max_sessions);
    try std.testing.expectEqual(@as(i64, 5 * 60 * 1000), cfg.debug_idle_timeout_ms);
    try std.testing.expectEqual(@as(i64, 60 * 60 * 1000), cfg.debug_session_timeout_ms);

    try env_map.put(env_debug_max_sessions, "0");
    try std.testing.expectError(error.InvalidDebugMaxSessions, Config.loadFromEnvMap(std.testing.allocator, &env_map));
}

test "load requires complete admin credentials and keeps HTTP on loopback by default" {
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();

    try std.testing.expectError(error.AdminAuthenticationRequired, Config.loadFromEnvMap(std.testing.allocator, &env_map));

    try env_map.put(env_admin_user, "test-admin");
    try env_map.put(env_admin_pass, "test-password");
    var cfg = try Config.loadFromEnvMap(std.testing.allocator, &env_map);
    defer cfg.deinit();

    try std.testing.expectEqualStrings(default_http_bind_address, cfg.httpBindAddress());
}

test "trusted reverse proxy mode must be explicitly enabled" {
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();

    try env_map.put(env_admin_user, "test-admin");
    try env_map.put(env_admin_pass, "test-password");
    try env_map.put(env_trusted_reverse_proxy, "true");
    var cfg = try Config.loadFromEnvMap(std.testing.allocator, &env_map);
    defer cfg.deinit();

    try std.testing.expect(cfg.trusted_reverse_proxy);
    try std.testing.expectEqualStrings(default_udp_bind_address, cfg.httpBindAddress());
}

test "TLS is disabled by default and keeps the MQTT default port" {
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    try env_map.put(env_admin_user, "test-admin");
    try env_map.put(env_admin_pass, "test-password");

    var cfg = try Config.loadFromEnvMap(std.testing.allocator, &env_map);
    defer cfg.deinit();
    try std.testing.expectEqual(default_mqtt_port, cfg.mqtt_port);
    try std.testing.expectEqualStrings(default_mqtt_broker_host, cfg.mqtt_broker_host);
    try std.testing.expectEqual(default_mqtt_broker_port, cfg.mqtt_broker_port);
    try std.testing.expect(cfg.tls_cert_path == null);
    try std.testing.expect(cfg.tls_key_path == null);
}

test "outbound MQTT broker endpoint is configurable independently from inbound listener" {
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    try env_map.put(env_admin_user, "test-admin");
    try env_map.put(env_admin_pass, "test-password");
    try env_map.put(env_mqtt_port, "1884");
    try env_map.put(env_mqtt_broker_host, "broker.internal");
    try env_map.put(env_mqtt_broker_port, "2883");

    var cfg = try Config.loadFromEnvMap(std.testing.allocator, &env_map);
    defer cfg.deinit();
    try std.testing.expectEqual(@as(u16, 1884), cfg.mqtt_port);
    try std.testing.expectEqualStrings("broker.internal", cfg.mqtt_broker_host);
    try std.testing.expectEqual(@as(u16, 2883), cfg.mqtt_broker_port);
}

test "relay tenant is explicit and optional" {
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    try env_map.put(env_admin_user, "test-admin");
    try env_map.put(env_admin_pass, "test-password");

    var cfg = try Config.loadFromEnvMap(std.testing.allocator, &env_map);
    defer cfg.deinit();
    try std.testing.expectEqualStrings("", cfg.relay_tenant_id);

    try env_map.put(env_relay_tenant_id, "tenant-a");
    var configured = try Config.loadFromEnvMap(std.testing.allocator, &env_map);
    defer configured.deinit();
    try std.testing.expectEqualStrings("tenant-a", configured.relay_tenant_id);
    try std.testing.expect(configured.relay_tenant_id_owned);
}

test "private OrchestratorService RPC requires and retains its socket and key" {
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    try env_map.put(env_admin_user, "test-admin");
    try env_map.put(env_admin_pass, "test-password");
    try env_map.put(env_orchestrator_rpc_unix, "/run/tagline-reconciler/admin.sock");
    try env_map.put(env_orchestrator_rpc_api_key, "tgl_admin-test_secret");
    try env_map.put(env_orchestrator_rpc_timeout_ms, "65s");

    var cfg = try Config.loadFromEnvMap(std.testing.allocator, &env_map);
    defer cfg.deinit();
    try std.testing.expectEqualStrings("/run/tagline-reconciler/admin.sock", cfg.orchestrator_rpc_unix.?);
    try std.testing.expectEqualStrings("tgl_admin-test_secret", cfg.orchestrator_rpc_api_key.?);
    try std.testing.expect(cfg.orchestrator_rpc_unix_owned);
    try std.testing.expect(cfg.orchestrator_rpc_api_key_owned);
    try std.testing.expectEqual(@as(i64, 65_000), cfg.orchestrator_rpc_timeout_ms);
}

test "private OrchestratorService RPC rejects an unpaired socket or key" {
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    try env_map.put(env_admin_user, "test-admin");
    try env_map.put(env_admin_pass, "test-password");
    try env_map.put(env_orchestrator_rpc_unix, "/run/tagline-reconciler/admin.sock");
    try std.testing.expectError(error.OrchestratorRpcSocketAndApiKeyRequiredTogether, Config.loadFromEnvMap(std.testing.allocator, &env_map));
}

test "TLS requires certificate and key together" {
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    try env_map.put(env_admin_user, "test-admin");
    try env_map.put(env_admin_pass, "test-password");
    try env_map.put(env_tls_cert, "server.crt");

    try std.testing.expectError(error.TlsCertificateAndKeyRequiredTogether, Config.loadFromEnvMap(std.testing.allocator, &env_map));
}

test "TLS paths are NUL terminated for the C transport boundary" {
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();

    try env_map.put(env_admin_user, "test-admin");
    try env_map.put(env_admin_pass, "test-password");
    try env_map.put(env_tls_cert, "/tmp/nontrivial/server-certificate.pem");
    try env_map.put(env_tls_key, "/tmp/nontrivial/server-private-key.pem");

    var cfg = try Config.loadFromEnvMap(std.testing.allocator, &env_map);
    defer cfg.deinit();

    try std.testing.expectEqual(@as(u8, 0), cfg.tls_cert_path.?[cfg.tls_cert_path.?.len]);
    try std.testing.expectEqual(@as(u8, 0), cfg.tls_key_path.?[cfg.tls_key_path.?.len]);
}

test "TLS keeps both configured paths owned by the runtime config" {
    var env_map = std.process.Environ.Map.init(std.testing.allocator);
    defer env_map.deinit();
    try env_map.put(env_admin_user, "test-admin");
    try env_map.put(env_admin_pass, "test-password");
    try env_map.put(env_tls_cert, "server.crt");
    try env_map.put(env_tls_key, "server.key");

    var cfg = try Config.loadFromEnvMap(std.testing.allocator, &env_map);
    defer cfg.deinit();
    try std.testing.expectEqualStrings("server.crt", cfg.tls_cert_path.?);
    try std.testing.expectEqualStrings("server.key", cfg.tls_key_path.?);
    try std.testing.expect(cfg.tls_paths_owned);
}
