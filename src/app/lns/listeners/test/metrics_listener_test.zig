//! The metrics endpoint and the shared TCP listener under it, over real
//! sockets.

const std = @import("std");
const testing = std.testing;
const tcp = @import("../../../../lib/tcp.zig");
const H = @import("../../station_server/test/station_tls_fixture.zig");
const Metrics = @import("../metrics_listener.zig");

const Source = struct {
    renders: usize = 0,
    bytes: usize = 0,

    fn write(context: *anyopaque, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const self: *Source = @ptrCast(@alignCast(context));
        self.renders += 1;
        try writer.splatByteAll('x', self.bytes);
        try writer.writeAll("\nlast 1\n");
    }
};

fn startMetrics(listener: *Metrics.Listener, loop: *H.Loop, source: *Source) !void {
    try listener.start(testing.allocator, loop.loop, .{ .host = .{ .v4 = .{ 127, 0, 0, 1 } }, .port = 0 }, .{ .context = source, .write = Source.write });
}

test "metrics are written whole and the connection then closes" {
    var loop: H.Loop = .{};
    try loop.init();
    defer loop.deinit();
    // More than one socket buffer, so the close must wait for the write.
    var source: Source = .{ .bytes = 8 * 1024 * 1024 };
    var listener: Metrics.Listener = undefined;
    try startMetrics(&listener, &loop, &source);
    defer listener.close();
    const client = try H.Client.open(testing.allocator, &loop, try listener.tcp.listener.port(), null);
    defer client.close();
    try client.raw("GET /metrics HTTP/1.1\r\n\r\n");
    const response = try client.readToEof();
    try testing.expect(std.mem.startsWith(u8, response, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(std.mem.endsWith(u8, response, "\nlast 1\n"));
    const split = std.mem.indexOf(u8, response, "\r\n\r\n").? + 4;
    var length: [64]u8 = undefined;
    const expected = try std.fmt.bufPrint(&length, "Content-Length: {d}\r\n", .{response.len - split});
    try testing.expect(std.mem.indexOf(u8, response[0..split], expected) != null);
    try testing.expectEqual(@as(usize, 1), source.renders);
}

test "closing the metrics listener closes its open connections" {
    var loop: H.Loop = .{};
    try loop.init();
    defer loop.deinit();
    var source: Source = .{};
    var listener: Metrics.Listener = undefined;
    try startMetrics(&listener, &loop, &source);
    const client = try H.Client.open(testing.allocator, &loop, try listener.tcp.listener.port(), null);
    defer client.close();
    try H.waitUntil(&loop, listener.tcp, hasConnection);
    listener.close();
    client.raw("GET /metrics HTTP/1.1\r\n\r\n") catch {};
    _ = try client.readToEof();
    try testing.expectEqual(@as(usize, 0), source.renders);
}

fn hasConnection(listener: *tcp.Listener) bool {
    return listener.connections.first != null;
}

fn hasNoConnection(listener: *tcp.Listener) bool {
    return listener.connections.first == null;
}

fn ignoreData(_: *tcp.Connection, _: i64, _: []const u8) void {}

test "a TLS peer that disconnects releases its connection" {
    var loop: H.Loop = .{};
    try loop.init();
    defer loop.deinit();
    const id = try H.serverIdentity();
    defer id.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "cert.pem", .data = id.cert });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "key.pem", .data = id.key });
    const cert = try tmp.dir.realPathFileAlloc(testing.io, "cert.pem", testing.allocator);
    defer testing.allocator.free(cert);
    const key = try tmp.dir.realPathFileAlloc(testing.io, "key.pem", testing.allocator);
    defer testing.allocator.free(key);
    const listener = try tcp.Listener.init(testing.allocator, loop.loop, "127.0.0.1", 0, cert, key, ignoreData);
    defer listener.deinit();

    // Once after the handshake, once before it.
    for ([_]bool{ true, false }) |handshake| {
        const client = try H.Client.open(testing.allocator, &loop, try listener.listener.port(), .{});
        if (handshake) client.handshake() catch |err| {
            client.close();
            return err;
        };
        H.waitUntil(&loop, listener, hasConnection) catch |err| {
            client.close();
            return err;
        };
        client.close();
        try H.waitUntil(&loop, listener, hasNoConnection);
    }
}
