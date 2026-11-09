const app_mod = @import("../app.zig");
const http_mod = @import("../lib/http/server.zig");
const logger_mod = @import("../lib/logger.zig");
const mqtt_mod = @import("mqtt/handler.zig");
const tcp_mod = @import("../lib/tcp.zig");
const udp_mod = @import("../lib/udp.zig");
const lorawan_mod = @import("lorawan/handler.zig");
const routes_mod = @import("http/routes.zig");
const uv_mod = @import("../lib/uv.zig");

fn handleMqttData(connection: *tcp_mod.Connection, status: i64, data: []const u8) void {
    mqtt_mod.handle(connection, status, data);
}

pub const StartupError = error{ ServerStartupFailed, TlsUnavailable };

/// Runs the user-management HTTP API.
pub fn run(app: *app_mod.App, runtime_config: *const app_mod.Config, udp_port: u16) !void {
    const loop = uv_mod.Loop.default() catch return error.ServerStartupFailed;
    defer drainClosedHandles(loop);

    const udp_listener = udp_mod.Listener.init(
        app.allocator,
        loop,
        "0.0.0.0",
        udp_port,
        lorawan_mod.pingPong,
    ) catch return error.ServerStartupFailed;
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
        else => return error.ServerStartupFailed,
    };
    defer mqtt_listener.deinit();
    logger_mod.info("mqtt", "listener_started", "mqtt tcp listener started", .{
        .bind_address = "0.0.0.0",
        .port = runtime_config.mqtt_port,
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
