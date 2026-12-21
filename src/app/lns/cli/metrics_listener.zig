//! Small Prometheus HTTP endpoint for `lns serve`.
const std = @import("std");
const c = @import("uv_c");
const Allocator = std.mem.Allocator;
const Cli = @import("config.zig");

const body = "" ++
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

const Client = struct {
    gpa: Allocator,
    listener: *Listener,
    tcp: c.uv_tcp_t = undefined,
    write: c.uv_write_t = undefined,
    bytes: [8192]u8 = undefined,
    len: usize = 0,
};

pub const Listener = struct {
    gpa: Allocator,
    tcp: c.uv_tcp_t = undefined,
    initialized: bool = false,
    render: ?Render = null,
    pub fn start(self: *Listener, gpa: Allocator, loop: *c.uv_loop_t, endpoint: Cli.Endpoint, render: ?Render) !void {
        self.* = .{ .gpa = gpa, .render = render };
        if (c.uv_tcp_init(loop, &self.tcp) != 0) return error.Uv;
        self.initialized = true;
        self.tcp.data = self;
        const host = switch (endpoint.host) {
            .v4 => |ip| try std.fmt.allocPrint(gpa, "{d}.{d}.{d}.{d}", .{ ip[0], ip[1], ip[2], ip[3] }),
            .v6 => return error.InvalidArgument,
        };
        defer gpa.free(host);
        const host_z = try gpa.dupeSentinel(u8, host, 0);
        defer gpa.free(host_z);
        var address: c.struct_sockaddr_in = undefined;
        if (c.uv_ip4_addr(host_z.ptr, endpoint.port, &address) != 0 or c.uv_tcp_bind(&self.tcp, @ptrCast(&address), 0) != 0 or c.uv_listen(@ptrCast(&self.tcp), 64, onConnection) != 0) return error.Uv;
    }
    pub fn close(self: *Listener) void {
        if (!self.initialized) return;
        self.initialized = false;
        c.uv_close(@ptrCast(&self.tcp), null);
    }
};

fn onConnection(stream: [*c]c.uv_stream_t, status: c_int) callconv(.c) void {
    if (status < 0) return;
    const listener: *Listener = @ptrCast(@alignCast(stream.*.data));
    const client = listener.gpa.create(Client) catch return;
    client.* = .{ .gpa = listener.gpa, .listener = listener };
    if (c.uv_tcp_init(stream.*.loop, &client.tcp) != 0) {
        listener.gpa.destroy(client);
        return;
    }
    client.tcp.data = client;
    if (c.uv_accept(stream, @ptrCast(&client.tcp)) != 0) {
        c.uv_close(@ptrCast(&client.tcp), onClientClose);
        return;
    }
    if (c.uv_read_start(@ptrCast(&client.tcp), onAlloc, onRead) != 0) c.uv_close(@ptrCast(&client.tcp), onClientClose);
}
fn onAlloc(_: [*c]c.uv_handle_t, _: usize, buffer: [*c]c.uv_buf_t) callconv(.c) void {
    const Scratch = struct {
        var bytes: [1024]u8 = undefined;
    };
    buffer.*.base = &Scratch.bytes;
    buffer.*.len = Scratch.bytes.len;
}
fn onRead(stream: [*c]c.uv_stream_t, nread: isize, _: [*c]const c.uv_buf_t) callconv(.c) void {
    if (nread <= 0) {
        if (nread < 0) c.uv_close(@ptrCast(stream), onClientClose);
        return;
    }
    _ = c.uv_read_stop(stream);
    const client: *Client = @ptrCast(@alignCast(stream.*.data));
    var payload: std.Io.Writer.Allocating = .init(client.gpa);
    defer payload.deinit();
    payload.writer.writeAll(body) catch {
        c.uv_close(@ptrCast(&client.tcp), onClientClose);
        return;
    };
    if (client.listener.render) |render| render.write(render.context, &payload.writer) catch {
        c.uv_close(@ptrCast(&client.tcp), onClientClose);
        return;
    };
    const body_bytes = payload.written();
    const split = std.fmt.bufPrint(&client.bytes, "HTTP/1.1 200 OK\r\nContent-Type: text/plain; version=0.0.4\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body_bytes.len}) catch {
        c.uv_close(@ptrCast(&client.tcp), onClientClose);
        return;
    };
    if (split.len + body_bytes.len > client.bytes.len) {
        c.uv_close(@ptrCast(&client.tcp), onClientClose);
        return;
    }
    @memcpy(client.bytes[split.len..][0..body_bytes.len], body_bytes);
    const header = client.bytes[0 .. split.len + body_bytes.len];
    client.len = header.len;
    client.write.data = client;
    var buffer: c.uv_buf_t = .{ .base = &client.bytes, .len = client.len };
    if (c.uv_write(&client.write, @ptrCast(&client.tcp), &buffer, 1, onWritten) != 0) c.uv_close(@ptrCast(&client.tcp), onClientClose);
}
fn onWritten(req: [*c]c.uv_write_t, _: c_int) callconv(.c) void {
    const client: *Client = @ptrCast(@alignCast(req.*.data));
    c.uv_close(@ptrCast(&client.tcp), onClientClose);
}
fn onClientClose(handle: [*c]c.uv_handle_t) callconv(.c) void {
    const client: *Client = @ptrCast(@alignCast(handle.*.data));
    client.gpa.destroy(client);
}
