//! Port of test/lorawan/udp_listener_test.ml: loopback integration tests.
//! Binds 127.0.0.1 on a port chosen by the OS; never uses 1700.

const std = @import("std");
const testing = std.testing;
const C = std.c;
const c = @import("uv_c");
const uv_runtime = @import("../../../async/uv_runtime.zig");
const Gwmp = @import("../gwmp.zig");
const Json = @import("../gwmp_json.zig");
const S = @import("../udp_session.zig");
const U = @import("../udp_listener.zig");
const Listener = U.Listener;

const gw = Gwmp.GatewayEui.ofHex("aa555a0000000101").?;
const rxpk = "{\"rxpk\":[{\"tmst\":1,\"data\":\"QAE=\"}]}";
const txpk = "{\"txpk\":{\"imme\":true,\"data\":\"YA==\"}}";
const loopback = S.Address.v("\x7f\x00\x00\x01", 0).?;

fn encode(buf: []u8, p: Gwmp.Packet) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    Gwmp.write(&w, p) catch unreachable;
    return w.buffered();
}

fn sockaddrIn(port: u16) C.sockaddr.in {
    return .{ .port = std.mem.nativeToBig(u16, port), .addr = std.mem.nativeToBig(u32, 0x7f000001) };
}

/// A loopback datagram socket bound to a free port (non-blocking when
/// `nonblock`), with room for a whole client window.
fn loopbackSocket(nonblock: bool) !struct { fd: c_int, port: u16 } {
    const fd = C.socket(C.AF.INET, C.SOCK.DGRAM | @as(c_uint, if (nonblock) C.SOCK.NONBLOCK else 0), 0);
    if (fd < 0) return error.Socket;
    errdefer _ = C.close(fd);
    const size: c_int = 4 * 1024 * 1024;
    _ = C.setsockopt(fd, C.SOL.SOCKET, C.SO.RCVBUF, std.mem.asBytes(&size), @sizeOf(c_int));
    var addr = sockaddrIn(0);
    if (C.bind(fd, @ptrCast(&addr), @sizeOf(C.sockaddr.in)) != 0) return error.Bind;
    var len: C.socklen_t = @sizeOf(C.sockaddr.in);
    if (C.getsockname(fd, @ptrCast(&addr), &len) != 0) return error.Name;
    return .{ .fd = fd, .port = std.mem.bigToNative(u16, addr.port) };
}

/// A libuv loop with the run queue and clock of the port's runtime.
const Loop = struct {
    loop: c.uv_loop_t,
    rt: uv_runtime.Runtime,

    fn init(self: *Loop) !void {
        try testing.expectEqual(@as(c_int, 0), c.uv_loop_init(&self.loop));
        try self.rt.init(&self.loop);
    }

    fn options(self: *Loop, notify: ?U.TransmitReady) U.Options {
        return .{ .queue = &self.rt.queue, .clock = self.rt.clock(), .on_transmit_ready = notify };
    }

    fn pump(self: *Loop) void {
        _ = c.uv_run(&self.loop, c.UV_RUN_NOWAIT);
        _ = self.rt.queue.drain();
    }

    /// Runs every close callback, then closes the loop.
    fn deinit(self: *Loop) !void {
        self.rt.close(null);
        _ = c.uv_run(&self.loop, c.UV_RUN_DEFAULT);
        try testing.expectEqual(@as(c_int, 0), c.uv_loop_close(&self.loop));
    }
};

/// A listener on 127.0.0.1 and a client socket; `with_listener`.
const Harness = struct {
    l: Loop,
    listener: *Listener,
    client: c_int,
    port: u16,
    buf: [Gwmp.max_datagram_bytes]u8 = undefined,

    fn init(self: *Harness, config: U.Config, notify: ?U.TransmitReady) !void {
        try self.l.init();
        self.listener = try Listener.create(testing.allocator, &self.l.loop, config, self.l.options(notify), loopback);
        self.port = try self.listener.localPort();
        const client = try loopbackSocket(true);
        self.client = client.fd;
        try self.listener.run();
    }

    fn deinit(self: *Harness) !void {
        _ = C.close(self.client);
        self.listener.destroy();
        try self.l.deinit();
    }

    fn send(self: *Harness, d: []const u8) void {
        const dst = sockaddrIn(self.port);
        _ = C.sendto(self.client, d.ptr, d.len, 0, @ptrCast(&dst), @sizeOf(C.sockaddr.in));
    }

    fn sendPacket(self: *Harness, p: Gwmp.Packet) void {
        var b: [256]u8 = undefined;
        self.send(encode(&b, p));
    }

    /// The next datagram at the client, pumping the loop; 5 s timeout.
    fn recv(self: *Harness) ![]const u8 {
        return recvOn(&self.l, self.client, &self.buf);
    }
};

fn recvOn(l: *Loop, fd: c_int, buf: []u8) ![]const u8 {
    for (0..50_000) |_| {
        l.pump();
        const n = C.recvfrom(fd, buf.ptr, buf.len, 0, null, null);
        if (n >= 0) return buf[0..@intCast(n)];
        _ = C.nanosleep(&.{ .sec = 0, .nsec = 100_000 }, null);
    }
    return error.TestTimeout;
}

fn expectPacket(expected: Gwmp.Packet, raw: []const u8) !void {
    try testing.expect(Gwmp.decode(raw).ok.eql(expected));
}

test "udp listener push ack" {
    var h: Harness = undefined;
    try h.init(U.default_config, null);
    defer h.deinit() catch {};
    h.sendPacket(.{ .push_data = .{ .token = 0xBEEF, .gateway = gw, .json = rxpk } });
    try expectPacket(.{ .push_ack = .{ .token = 0xBEEF } }, try h.recv());
    const u = h.listener.uplinks.tryTake().?;
    defer u.deinit(testing.allocator);
    try testing.expect(u.uplink.push_data.gateway.eql(gw));
    try testing.expectEqualStrings(rxpk, u.uplink.push_data.json);
    // Garbage is counted and gets no reply; the loop keeps running.
    h.send("\x01garbage");
    h.sendPacket(.{ .pull_data = .{ .token = 2, .gateway = gw } });
    try expectPacket(.{ .pull_ack = .{ .token = 2 } }, try h.recv());
    try testing.expectEqual(1, h.listener.counters().decode_errors);
}

test "udp listener downlink" {
    var h: Harness = undefined;
    try h.init(U.default_config, null);
    defer h.deinit() catch {};
    try testing.expect(h.listener.sendDownlink(gw, txpk).err.downlink == .unknown_gateway);
    h.sendPacket(.{ .pull_data = .{ .token = 0x0102, .gateway = gw } });
    try expectPacket(.{ .pull_ack = .{ .token = 0x0102 } }, try h.recv());
    try testing.expect(h.listener.sendDownlink(gw, txpk) == .ok);
    try testing.expectEqualStrings(txpk, Gwmp.decode(try h.recv()).ok.pull_resp.json);
    try testing.expectEqual(1, h.listener.counters().downlinks);
    // The typed downlink is encoded and decodes back to the same txpk.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const typed = (try Json.txpk(arena.allocator(), .{
        .timing = .{ .tmst = 1_000_000 },
        .freq = 869.525,
        .rfch = 0,
        .modulation = .{ .tx_lora = .{ .data_rate = .{ .spreading_factor = .sf9, .bandwidth = .bw125 }, .coding_rate = .cr4_5 } },
        .data = "\x60\x01\x02\x03",
    })).ok;
    try testing.expect(try h.listener.sendTxpk(gw, typed) == .ok);
    const json = Gwmp.decode(try h.recv()).ok.pull_resp.json;
    try testing.expect((try Json.decodePullResp(arena.allocator(), json)).ok.eql(typed));
    try testing.expectEqual(2, h.listener.counters().downlinks);
}

const Notifications = struct {
    seen: [8]Gwmp.GatewayEui = undefined,
    n: usize = 0,
    fn call(ctx: ?*anyopaque, g: Gwmp.GatewayEui) void {
        const self: *Notifications = @ptrCast(@alignCast(ctx.?));
        self.seen[self.n] = g;
        self.n += 1;
    }
};

test "udp listener transmit ready" {
    var notes: Notifications = .{};
    var h: Harness = undefined;
    try h.init(U.default_config, .{ .ctx = &notes, .call = Notifications.call });
    defer h.deinit() catch {};
    for ([_]u16{ 1, 2 }) |value| {
        h.sendPacket(.{ .pull_data = .{ .token = value, .gateway = gw } });
        try expectPacket(.{ .pull_ack = .{ .token = value } }, try h.recv());
        // The first PULL_DATA notifies; a fresh path does not notify twice.
        try testing.expectEqual(1, notes.n);
        try testing.expect(notes.seen[0].eql(gw));
    }
}

test "udp listener full queue" {
    var config = U.default_config;
    config.queue_capacity = 1;
    var h: Harness = undefined;
    try h.init(config, null);
    defer h.deinit() catch {};
    for ([_]u16{ 1, 2, 3 }) |t| {
        h.sendPacket(.{ .push_data = .{ .token = t, .gateway = gw, .json = rxpk } });
        // PUSH_ACK even when the queue is full.
        try expectPacket(.{ .push_ack = .{ .token = t } }, try h.recv());
    }
    const cs = h.listener.counters();
    try testing.expectEqual(2, cs.uplinks_dropped);
    try testing.expectEqual(3, cs.push_data);
    try testing.expectEqual(1, h.listener.uplinks.length());
}

test "udp listener allowlist" {
    const other = Gwmp.GatewayEui.ofHex("aa555a0000000202").?;
    var config = U.default_config;
    config.allowlist = &.{gw};
    var h: Harness = undefined;
    try h.init(config, null);
    defer h.deinit() catch {};
    // The rejected datagrams get no reply: the next reply is for gw.
    h.sendPacket(.{ .pull_data = .{ .token = 9, .gateway = other } });
    h.sendPacket(.{ .push_data = .{ .token = 8, .gateway = other, .json = rxpk } });
    h.sendPacket(.{ .pull_data = .{ .token = 10, .gateway = gw } });
    try expectPacket(.{ .pull_ack = .{ .token = 10 } }, try h.recv());
    try testing.expectEqual(2, h.listener.counters().rejected_gateways);
    try testing.expectEqual(0, h.listener.uplinks.length());
    try testing.expect(h.listener.sendDownlink(other, txpk).err.downlink == .gateway_not_allowed);
    try testing.expect(h.listener.sendDownlink(gw, txpk) == .ok);
}

test "udp listener config rejects" {
    var l: Loop = undefined;
    try l.init();
    const d = U.default_config;
    for ([_]U.Config{
        .{ .queue_capacity = 0 },
        .{ .recv_buffer_bytes = 0 },
        .{ .recv_buffer_bytes = Gwmp.max_datagram_bytes + 1 },
        .{ .gateway_timeout_s = 0 },
    }) |config| try testing.expectError(error.InvalidArgument, Listener.create(testing.allocator, &l.loop, config, l.options(null), loopback));
    _ = d;
    try l.deinit();
}

// Tests on an existing socket (`Listener.ofSocket`).

fn exchange(l: *Loop, client: c_int, port: u16, p: Gwmp.Packet, buf: []u8) !Gwmp.Packet {
    var b: [256]u8 = undefined;
    const d = encode(&b, p);
    const dst = sockaddrIn(port);
    _ = C.sendto(client, d.ptr, d.len, 0, @ptrCast(&dst), @sizeOf(C.sockaddr.in));
    return Gwmp.decode(try recvOn(l, client, buf)).ok;
}

test "udp listener of socket" {
    var l: Loop = undefined;
    try l.init();
    const raw = try loopbackSocket(false);
    defer _ = C.close(raw.fd);
    const listener = try Listener.ofSocket(testing.allocator, &l.loop, U.default_config, l.options(null), null, raw.fd);
    const client = try loopbackSocket(true);
    defer _ = C.close(client.fd);
    var buf: [1024]u8 = undefined;
    try listener.run();
    try testing.expect((try exchange(&l, client.fd, raw.port, .{ .push_data = .{ .token = 0x0A01, .gateway = gw, .json = rxpk } }, &buf)).eql(.{ .push_ack = .{ .token = 0x0A01 } }));
    try testing.expect((try exchange(&l, client.fd, raw.port, .{ .pull_data = .{ .token = 0x0A02, .gateway = gw } }, &buf)).eql(.{ .pull_ack = .{ .token = 0x0A02 } }));
    try testing.expect(listener.sendDownlink(gw, txpk) == .ok);
    listener.stop();
    // Stopping did not close the socket: a second run still serves.
    try listener.run();
    _ = try recvOn(&l, client.fd, &buf); // the PULL_RESP from above
    try testing.expect((try exchange(&l, client.fd, raw.port, .{ .pull_data = .{ .token = 0x0A03, .gateway = gw } }, &buf)).eql(.{ .pull_ack = .{ .token = 0x0A03 } }));
    listener.destroy();
    try l.deinit();
}

test "udp listener of socket session" {
    var l: Loop = undefined;
    try l.init();
    const raw = try loopbackSocket(false);
    defer _ = C.close(raw.fd);
    const gpa = testing.allocator;
    const d = U.default_config;
    var bad = d;
    bad.queue_capacity = 0;
    try testing.expectError(error.InvalidArgument, Listener.ofSocket(gpa, &l.loop, bad, l.options(null), null, raw.fd));
    var session = try U.newSession(gpa, d);
    defer session.deinit();
    // A matching session is accepted (the listener takes over a clone).
    const matching = try Listener.ofSocket(gpa, &l.loop, d, l.options(null), try session.clone(), raw.fd);
    matching.destroy();
    var timeout = d;
    timeout.gateway_timeout_s = 31;
    var bound = d;
    bound.max_gateways = 1;
    var allow = d;
    allow.allowlist = &.{gw};
    for ([_]U.Config{ timeout, bound, allow }) |config|
        try testing.expectError(error.InvalidArgument, Listener.ofSocket(gpa, &l.loop, config, l.options(null), session, raw.fd));
    // A restored session is used as given: the downlink path is known.
    const now: S.Time = @intCast(l.rt.clock().now());
    var restored = try session.clone();
    const stats = try restored.restore(now, &.{.{ .gateway = gw, .address = S.Address.v("\x7f\x00\x00\x01", 9).?, .last_pull = now }});
    try testing.expectEqual(1, stats.restored);
    const listener = try Listener.ofSocket(gpa, &l.loop, d, l.options(null), restored, raw.fd);
    try testing.expect(listener.sendDownlink(gw, txpk) == .ok);
    listener.destroy();
    try l.deinit();
}

// Shared-queue handover. A client thread (plain blocking sockets) streams
// `count` numbered PUSH_DATA without pause, keeping at most `window`
// unacknowledged so the kernel queue never overflows. Meanwhile two
// listeners on dups of one socket take turns: the active one is stopped
// every `every` datagrams and the other started. Every token must get
// exactly one PUSH_ACK. See ADR-0003, "Implementation status".

const count = 6000;
const every = 300;
const window = 64;

const HandoverClient = struct {
    port: u16,
    sent: std.atomic.Value(usize) = .init(0),
    done: std.atomic.Value(bool) = .init(false),
    acks: [count]u16 = @splat(0),

    fn run(self: *HandoverClient) void {
        defer self.done.store(true, .release);
        const sock = loopbackSocket(false) catch return;
        defer _ = C.close(sock.fd);
        const dst = sockaddrIn(self.port);
        var received: usize = 0;
        var next: usize = 0;
        var buf: [64]u8 = undefined;
        while (true) {
            if (next < count and next - received < window) {
                var b: [64]u8 = undefined;
                const d = encode(&b, .{ .push_data = .{ .token = @intCast(next), .gateway = gw, .json = "{}" } });
                _ = C.sendto(sock.fd, d.ptr, d.len, 0, @ptrCast(&dst), @sizeOf(C.sockaddr.in));
                next += 1;
                self.sent.store(next, .release);
                _ = drain(sock.fd, 0, &buf, &self.acks, &received);
            } else if (!drain(sock.fd, if (next < count) 10 else 2000, &buf, &self.acks, &received)) {
                if (next >= count) return;
            }
        }
    }

    fn drain(fd: c_int, timeout_ms: c_int, buf: []u8, acks: *[count]u16, received: *usize) bool {
        var pfd = [_]C.pollfd{.{ .fd = fd, .events = C.POLL.IN, .revents = 0 }};
        if (C.poll(&pfd, 1, timeout_ms) <= 0) return false;
        const n = C.recvfrom(fd, buf.ptr, buf.len, 0, null, null);
        if (n < 0) return false;
        switch (Gwmp.decode(buf[0..@intCast(n)])) {
            .ok => |p| if (p == .push_ack) {
                if (p.push_ack.token < count) acks[p.push_ack.token] += 1;
                received.* += 1;
            },
            .err => {},
        }
        return true;
    }
};

test "udp listener handover" {
    var l: Loop = undefined;
    try l.init();
    const raw = try loopbackSocket(false);
    defer _ = C.close(raw.fd);
    const listeners = [2]*Listener{
        try Listener.ofSocket(testing.allocator, &l.loop, U.default_config, l.options(null), null, raw.fd),
        try Listener.ofSocket(testing.allocator, &l.loop, U.default_config, l.options(null), null, raw.fd),
    };
    const client = try testing.allocator.create(HandoverClient);
    defer testing.allocator.destroy(client);
    client.* = .{ .port = raw.port };
    const thread = try std.Thread.spawn(.{}, HandoverClient.run, .{client});
    var handovers: usize = 0;
    var i: usize = 0;
    var threshold: usize = every;
    while (threshold < count) : (threshold += every) {
        try listeners[i].run();
        while (client.sent.load(.acquire) < threshold and !client.done.load(.acquire)) {
            l.pump();
            _ = C.nanosleep(&.{ .sec = 0, .nsec = 200_000 }, null);
        }
        listeners[i].stop();
        handovers += 1;
        i = 1 - i;
    }
    try listeners[i].run();
    while (!client.done.load(.acquire)) {
        l.pump();
        _ = C.nanosleep(&.{ .sec = 0, .nsec = 200_000 }, null);
    }
    thread.join();
    var missing: usize = 0;
    var dup: usize = 0;
    for (client.acks) |n| {
        if (n == 0) missing += 1 else if (n > 1) dup += 1;
    }
    const c0 = listeners[0].counters();
    const c1 = listeners[1].counters();
    for (listeners) |x| x.destroy();
    try l.deinit();
    if (missing != 0 or dup != 0)
        std.debug.print("handover: {d} handovers, {d}+{d} received, {d} without PUSH_ACK, {d} with several\n", .{ handovers, c0.push_data, c1.push_data, missing, dup });
    // Both listeners served, no datagram was read twice, and every token has
    // exactly one PUSH_ACK.
    try testing.expect(c0.push_data > 0 and c1.push_data > 0);
    try testing.expect(c0.push_data + c1.push_data <= count);
    try testing.expectEqual(0, missing);
    try testing.expectEqual(0, dup);
}

// PORT STATUS
// source: test/lorawan/udp_listener_test.ml
// status: complete
// divergences: one libuv backend instead of eio_posix and eio_linux (the
//   existing-socket suite runs once); listeners bind port 0 and read it
//   back (`localPort`) instead of probing a free port; cancelling `run`
//   with `Fiber.first` → `stop`; the client thread is a `std.Thread` with
//   poll(2) timeouts.
