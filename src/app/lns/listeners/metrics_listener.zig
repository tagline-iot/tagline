//! Prometheus HTTP endpoint for `lns serve`, on the shared TCP listener.
//! Every request gets the metrics, and the connection then closes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tcp = @import("../../../lib/tcp.zig");
const uv = @import("uv");
const Cli = @import("../cli/config.zig");

const static_metrics = "" ++
    "# TYPE lorawan_uplinks_total counter\nlorawan_uplinks_total 0\n" ++
    "lns_class_b_uplinks_seen_total 0\n" ++
    "lns_class_b_unexpected_bit_total 0\n" ++
    "lns_class_b_ping_slots_scheduled_total 0\n" ++
    "lns_class_b_ping_slots_sent_total 0\n" ++
    "lns_class_b_ping_slots_missed_total 0\n" ++
    "lns_class_b_ping_slots_failed_total 0\n" ++
    "lns_class_b_no_gateway_total 0\n" ++
    "lns_mac_answers_sent_total 0\nlns_mac_answers_dropped_total 0\n" ++
    "lns_gps_anchor_refreshes_total 0\nlns_gps_anchor_step_seconds 0\n";

pub const Render = struct {
    context: *anyopaque,
    write: *const fn (*anyopaque, *std.Io.Writer) std.Io.Writer.Error!void,
};

/// Must not move while it listens.
pub const Listener = struct {
    gpa: Allocator,
    render: ?Render,
    tcp: *tcp.Listener,

    pub fn start(self: *Listener, gpa: Allocator, loop: uv.Loop, endpoint: Cli.Endpoint, render: ?Render) !void {
        const ip = switch (endpoint.host) {
            .v4 => |ip| ip,
            .v6 => return error.InvalidArgument,
        };
        var text: [16]u8 = undefined;
        const host = std.fmt.bufPrintSentinel(&text, "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }, 0) catch unreachable;
        self.* = .{ .gpa = gpa, .render = render, .tcp = undefined };
        self.tcp = try tcp.Listener.init(gpa, loop, host, endpoint.port, onData);
        self.tcp.data = self;
    }

    /// Closes the listener and its connections: the render context may go
    /// away afterwards.
    pub fn close(self: *Listener) void {
        self.tcp.deinit();
    }

    fn onData(connection: *tcp.Connection, _: i64, _: []const u8) void {
        const self = connection.getData(Listener).?;
        const response = self.respond() catch return connection.close();
        defer self.gpa.free(response);
        connection.sendAndClose(response);
    }

    fn respond(self: *Listener) ![]u8 {
        var body: std.Io.Writer.Allocating = .init(self.gpa);
        defer body.deinit();
        try body.writer.writeAll(static_metrics);
        if (self.render) |render| try render.write(render.context, &body.writer);
        return std.fmt.allocPrint(self.gpa, "HTTP/1.1 200 OK\r\nContent-Type: text/plain; version=0.0.4\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.written().len, body.written() });
    }
};

// The metrics endpoint and the shared TCP listener under it, over real
// sockets.
const testing = std.testing;
const H = @import("../station_server/test/station_tls_fixture.zig");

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

fn startMetrics(listener: *Listener, loop: *H.Loop, source: *Source) !void {
    try listener.start(testing.allocator, loop.loop, .{ .host = .{ .v4 = .{ 127, 0, 0, 1 } }, .port = 0 }, .{ .context = source, .write = Source.write });
}

test "metrics are written whole and the connection then closes" {
    var loop: H.Loop = .{};
    try loop.init();
    defer loop.deinit();
    // More than one socket buffer, so the close must wait for the write.
    var source: Source = .{ .bytes = 8 * 1024 * 1024 };
    var listener: Listener = undefined;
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
    var listener: Listener = undefined;
    try startMetrics(&listener, &loop, &source);
    const client = try H.Client.open(testing.allocator, &loop, try listener.tcp.listener.port(), null);
    defer client.close();
    try H.waitUntil(&loop, listener.tcp, hasConnection);
    listener.close();
    // The closing listener may already have dropped the connection, so the
    // request may not be written: either way nothing renders.
    client.raw("GET /metrics HTTP/1.1\r\n\r\n") catch {};
    _ = try client.readToEof();
    try testing.expectEqual(@as(usize, 0), source.renders);
}

fn hasConnection(listener: *tcp.Listener) bool {
    return listener.connections.first != null;
}
