//! Prometheus HTTP endpoint for `lns serve`, on the shared TCP listener.
//! Every request gets the metrics, and the connection then closes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tcp = @import("../../../lib/tcp.zig");
const uv = @import("../../../lib/uv.zig");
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
        self.tcp = try tcp.Listener.init(gpa, loop, host, endpoint.port, null, null, onData);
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
