const std = @import("std");
const app_mod = @import("../app.zig");
const http_mod = @import("../lib/http/server.zig");
const logger_mod = @import("../lib/logger.zig");
const mqtt_mod = @import("mqtt/handler.zig");
const mqtt_outbox_mod = @import("outbox/mqtt.zig");
const relay_mod = @import("outbox/relay.zig");
const functions = @import("functions");
const functions_service_mod = @import("functions/service.zig");
const tcp_mod = @import("../lib/tcp.zig");
const udp_mod = @import("../lib/udp.zig");
const lorawan_mod = @import("lorawan/handler.zig");
const routes_mod = @import("http/routes.zig");
const uv_mod = @import("../lib/uv.zig");
const UvRuntime = @import("../lib/async/uv_runtime.zig").Runtime;
const LnsRpcClient = @import("lns_rpc_client.zig");
const LnsEventRelay = @import("lns/event_relay.zig").Relay;
const LnsRpcDispatcher = @import("functions/lns_rpc_dispatcher.zig").Dispatcher;
const LnsRpcBridge = @import("functions/rpc_bridge.zig").Bridge;
const OrchestratorRpcDispatcher = @import("functions/orchestrator_rpc_dispatcher.zig").Dispatcher;

fn handleMqttData(connection: *tcp_mod.Connection, status: i64, data: []const u8) void {
    mqtt_mod.handle(connection, status, data);
}

pub const StartupError = error{ ServerStartupFailed, TlsUnavailable };

fn relayTenantId(configured_tenant_id: []const u8) ?[]const u8 {
    return if (configured_tenant_id.len == 0) null else configured_tenant_id;
}

fn onLnsServerInfo(_: ?*anyopaque, result: std.mem.Allocator.Error!LnsRpcClient.ServerInfoResult) void {
    const response = result catch |err| {
        logger_mod.err("lns_rpc", "server_info_failed", "could not decode the LNS server info response", .{ .error_name = @errorName(err) });
        return;
    };
    switch (response) {
        .ok => |info| logger_mod.info("lns_rpc", "server_info_received", "connected to the LNS RPC service", .{ .api_version = info.api_version }),
        .err => |err| logger_mod.err("lns_rpc", "server_info_failed", "the LNS RPC service rejected the platform connection", .{ .error_name = @tagName(err) }),
    }
}

/// Runs the user-management HTTP API.
pub fn run(app: *app_mod.App, runtime_config: *const app_mod.Config, udp_port: u16) !void {
    const loop = uv_mod.Loop.default() catch return error.ServerStartupFailed;
    defer drainClosedHandles(loop);

    var lns_uv_runtime: UvRuntime = undefined;
    var lns_uv_runtime_initialized = false;
    defer if (lns_uv_runtime_initialized) lns_uv_runtime.close(null);
    var lns_rpc_connection: ?*@import("lns_rpc_client.zig").Connection = null;
    defer if (lns_rpc_connection) |connection| {
        app.lns_rpc = null;
        connection.destroy();
    };
    var lns_event_relay: ?*LnsEventRelay = null;
    defer if (lns_event_relay) |relay| relay.deinit();
    var orchestrator_rpc_connection: ?*@import("lns_rpc_client.zig").Connection = null;
    defer if (orchestrator_rpc_connection) |connection| connection.destroy();
    var lns_rpc_dispatcher: LnsRpcDispatcher = undefined;
    var lns_rpc_bridge: ?*LnsRpcBridge = null;
    defer if (lns_rpc_bridge) |bridge| bridge.deinit();
    var orchestrator_rpc_dispatcher: OrchestratorRpcDispatcher = undefined;
    var orchestrator_rpc_bridge: ?*LnsRpcBridge = null;
    defer if (orchestrator_rpc_bridge) |bridge| bridge.deinit();
    if (runtime_config.lns_rpc_unix != null or runtime_config.orchestrator_rpc_unix != null) {
        lns_uv_runtime.init(loop.handle) catch return error.ServerStartupFailed;
        lns_uv_runtime_initialized = true;
    }
    if (runtime_config.lns_rpc_unix) |socket_path| {
        lns_rpc_connection = @import("lns_rpc_client.zig").Connection.connect(
            app.allocator,
            loop.handle,
            lns_uv_runtime.clock(),
            socket_path,
            @as(u64, @intCast(runtime_config.lns_rpc_timeout_ms)) * std.time.ns_per_ms,
            true,
        ) catch |err| {
            logger_mod.err("lns_rpc", "client_start_failed", "could not initialize the LNS RPC client", .{ .error_name = @errorName(err) });
            return error.ServerStartupFailed;
        };
        app.lns_rpc = lns_rpc_connection;
        if (runtime_config.function_isolation == .thread) {
            lns_rpc_dispatcher = .{ .allocator = app.allocator, .connection = lns_rpc_connection.?, .api_key = runtime_config.lns_rpc_api_key.? };
            lns_rpc_bridge = LnsRpcBridge.init(app.allocator, loop, .{ .context = &lns_rpc_dispatcher, .dispatch = LnsRpcDispatcher.dispatch }) catch |err| {
                logger_mod.err("lns_rpc", "lambda_bridge_start_failed", "could not initialize the Lambda LNS RPC bridge", .{ .error_name = @errorName(err) });
                return error.ServerStartupFailed;
            };
        }
        logger_mod.info("lns_rpc", "client_configured", "platform LNS RPC client configured", .{});
        lns_rpc_connection.?.getServerInfo(app.allocator, runtime_config.lns_rpc_api_key.?, "platform-server-startup", null, onLnsServerInfo) catch |err| {
            logger_mod.err("lns_rpc", "health_request_failed", "could not queue the LNS RPC startup check", .{ .error_name = @errorName(err) });
            return error.ServerStartupFailed;
        };
    }
    if (runtime_config.orchestrator_rpc_unix) |socket_path| {
        orchestrator_rpc_connection = @import("lns_rpc_client.zig").Connection.connect(
            app.allocator,
            loop.handle,
            lns_uv_runtime.clock(),
            socket_path,
            @as(u64, @intCast(runtime_config.orchestrator_rpc_timeout_ms)) * std.time.ns_per_ms,
            false,
        ) catch |err| {
            logger_mod.err("orchestrator_rpc", "client_start_failed", "could not initialize the private OrchestratorService client", .{ .error_name = @errorName(err) });
            return error.ServerStartupFailed;
        };
        logger_mod.info("orchestrator_rpc", "client_configured", "private OrchestratorService client configured", .{});
    }
    // The Lambda admin bridge also carries cross-tenant LNS operations. Keep
    // it available when LNS RPC is configured even if the optional
    // OrchestratorService socket is absent.
    if (runtime_config.function_isolation == .thread and (lns_rpc_connection != null or orchestrator_rpc_connection != null)) {
        orchestrator_rpc_dispatcher = .{
            .connection = orchestrator_rpc_connection,
            .api_key = runtime_config.orchestrator_rpc_api_key,
            .lns_connection = lns_rpc_connection,
            .lns_api_key = runtime_config.lns_rpc_api_key,
        };
        orchestrator_rpc_bridge = LnsRpcBridge.init(app.allocator, loop, .{ .context = &orchestrator_rpc_dispatcher, .dispatch = OrchestratorRpcDispatcher.dispatch }) catch |err| {
            logger_mod.err("orchestrator_rpc", "lambda_bridge_start_failed", "could not initialize the Lambda admin RPC bridge", .{ .error_name = @errorName(err) });
            return error.ServerStartupFailed;
        };
    }

    var broker = mqtt_outbox_mod.Broker{
        .allocator = app.allocator,
        .host = runtime_config.mqtt_broker_host,
        .port = runtime_config.mqtt_broker_port,
    };
    var publisher = mqtt_outbox_mod.Publisher{
        .factory = mqtt_outbox_mod.socketFactory,
        .factory_context = &broker,
    };
    var relay: ?relay_mod.Relay = null;
    defer if (relay) |*value| value.deinit();
    if (relayTenantId(runtime_config.relay_tenant_id)) |tenant_id| {
        relay = relay_mod.Relay.init(app.allocator, loop, app.db(), publisher.transport(), .{ .tenant_id = tenant_id }) catch return error.ServerStartupFailed;
        relay.?.start() catch return error.ServerStartupFailed;
    }

    const udp_listener = udp_mod.Listener.init(
        app.allocator,
        loop,
        "0.0.0.0",
        udp_port,
        lorawan_mod.pingPong,
    ) catch |err| {
        logger_mod.err("lorawan", "listener_failed", "could not start the lorawan udp listener; is the port in use?", .{
            .port = udp_port,
            .error_name = @errorName(err),
        });
        return error.ServerStartupFailed;
    };
    defer udp_listener.deinit();
    logger_mod.info("lorawan", "listener_started", "lorawan udp listener started", .{
        .bind_address = "0.0.0.0",
        .port = udp_port,
    });

    const mqtt_listener = tcp_mod.Listener.init(
        app.allocator,
        loop,
        "0.0.0.0",
        runtime_config.mqtt_port,
        runtime_config.tls_cert_path,
        runtime_config.tls_key_path,
        handleMqttData,
    ) catch |err| switch (err) {
        error.TlsUnavailable => return error.TlsUnavailable,
        else => {
            logger_mod.err("mqtt", "listener_failed", "could not start the mqtt tcp listener; is the port in use?", .{
                .port = runtime_config.mqtt_port,
                .error_name = @errorName(err),
            });
            return error.ServerStartupFailed;
        },
    };
    defer mqtt_listener.deinit();
    logger_mod.info("mqtt", "listener_started", "mqtt tcp listener started", .{
        .bind_address = "0.0.0.0",
        .port = runtime_config.mqtt_port,
    });

    // Declared before the HTTP listener so it is torn down after the
    // listener has detached pending responses from closed connections.
    const tenant_directory = runtime_config.tenantDirectoryAlloc(app.allocator) catch return error.ServerStartupFailed;
    defer app.allocator.free(tenant_directory);
    const sandbox_config = functions.sandbox.Config{
        .namespaces = switch (runtime_config.function_namespaces) {
            .disabled => .disabled,
            .optional => .optional,
            .required => .required,
        },
    };
    if (runtime_config.function_isolation == .process) {
        // Fail closed: never run functions unconfined when isolation was asked for.
        functions.sandbox.selftest(sandbox_config) catch |err| {
            logger_mod.err("functions", "sandbox_unavailable", "process isolation was requested but the sandbox policy is not enforced", .{ .error_name = @errorName(err) });
            return error.ServerStartupFailed;
        };
    }
    const functions_service = functions_service_mod.Service.init(app.allocator, app.db(), .{
        .workers = runtime_config.function_workers,
        .tenant_directory = tenant_directory,
        .isolation = switch (runtime_config.function_isolation) {
            .thread => .thread,
            .process => .process,
        },
        .sandbox = sandbox_config,
        .lns_rpc_bridge = lns_rpc_bridge,
        .admin_rpc_bridge = orchestrator_rpc_bridge,
        .stream_secret = runtime_config.stream_secret,
        .debug_sessions = .{
            .max_sessions = runtime_config.debug_max_sessions,
            .idle_ms = runtime_config.debug_idle_timeout_ms,
            .total_ms = runtime_config.debug_session_timeout_ms,
        },
    }, publisher.transport()) catch |err| {
        logger_mod.err("functions", "startup_failed", "the functions runtime could not start", .{ .error_name = @errorName(err) });
        return error.ServerStartupFailed;
    };
    defer {
        app.functions = null;
        functions_service.deinit();
    }
    functions_service.start(loop) catch |err| {
        logger_mod.err("functions", "startup_failed", "the functions runtime could not start", .{ .error_name = @errorName(err) });
        return error.ServerStartupFailed;
    };
    app.functions = functions_service;
    logger_mod.info("functions", "started", "functions runtime started", .{
        .workers = runtime_config.function_workers,
        .isolation = @tagName(runtime_config.function_isolation),
        .tenant_directory = tenant_directory,
    });
    if (lns_rpc_connection) |connection| if (runtime_config.lns_rpc_api_key) |api_key| {
        lns_event_relay = LnsEventRelay.init(app.allocator, loop, connection, functions_service, api_key) catch |err| {
            logger_mod.err("lns_rpc", "event_relay_start_failed", "could not start the LNS to Lambda event relay", .{ .error_name = @errorName(err) });
            return error.ServerStartupFailed;
        };
    };

    var http_listener = http_mod.Listener.init(app, loop, runtime_config, &routes_mod.dispatcher);
    defer http_listener.deinit();

    http_listener.start(app.allocator) catch return error.ServerStartupFailed;
    defer if (http_listener.serverSocket) |socket| socket.close();

    try loop.run(.default);
}

fn drainClosedHandles(loop: uv_mod.Loop) void {
    loop.run(.nowait) catch {};
}

test "relay composition defers startup without an explicit tenant" {
    try std.testing.expect(relayTenantId("") == null);
    try std.testing.expectEqualStrings("tenant-a", relayTenantId("tenant-a").?);
}
