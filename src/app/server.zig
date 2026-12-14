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

fn handleMqttData(connection: *tcp_mod.Connection, status: i64, data: []const u8) void {
    mqtt_mod.handle(connection, status, data);
}

pub const StartupError = error{ ServerStartupFailed, TlsUnavailable };

fn relayTenantId(configured_tenant_id: []const u8) ?[]const u8 {
    return if (configured_tenant_id.len == 0) null else configured_tenant_id;
}

/// Runs the user-management HTTP API.
pub fn run(app: *app_mod.App, runtime_config: *const app_mod.Config, udp_port: u16) !void {
    const loop = uv_mod.Loop.default() catch return error.ServerStartupFailed;
    defer drainClosedHandles(loop);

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
