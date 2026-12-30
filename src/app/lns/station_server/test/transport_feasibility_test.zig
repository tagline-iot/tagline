//! Port of test/basic_station_server/transport_feasibility_test.ml: the
//! building blocks of the Station transport (the lw_uv TLS listener of D6,
//! the upgrade parser and the WebSocket framing) without the service.
//!
//! OCaml exercised Tls_eio and ocaml-websocket over a socketpair; here the
//! server side is `uv.listenTcp` on a libuv loop and the client the
//! OpenSSL test fixture (station_tls_fixture.zig).

const std = @import("std");
const testing = std.testing;
const gpa = testing.allocator;
const uv = @import("uv");
const Server = @import("../../station_server.zig");
const Ws = Server.WebSocket;
const Http = Server.UpgradeRequest;
const H = @import("station_tls_fixture.zig");

const upgrade_request = "GET /router-info HTTP/1.1\r\n" ++
    "Host: station.test\r\n" ++
    "Authorization: Bearer feasibility-fixture\r\n" ++
    "Connection: Upgrade\r\n" ++
    "Upgrade: websocket\r\n" ++
    "Sec-WebSocket-Version: 13\r\n" ++
    "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
    "\r\n";

const reply = "{\"router\":\"::1\",\"muxs\":\"::2\",\"uri\":\"wss://station.test/gateway/1\"}";

/// The server half of `wss ()`: upgrade, one text frame, the reply, the
/// peer's close, then close_notify and shutdown.
const WssServer = struct {
    stream: ?uv.Tcp = null,
    input: std.ArrayList(u8) = .empty,
    upgraded: bool = false,
    got_text: bool = false,
    got_close: bool = false,
    shut_down: bool = false,
    closed: bool = false,
    failure: ?anyerror = null,

    fn onAccept(s: uv.Tcp) void {
        const self = s.getData(WssServer).?;
        self.stream = s;
        s.readStart(onRead) catch |err| {
            self.failure = err;
        };
    }

    fn onRead(tcp: uv.Tcp, result: uv.ReadResult) void {
        const self = tcp.getData(WssServer).?;
        const data = switch (result) {
            .data => |bytes| bytes,
            .end, .failed => return,
        };
        self.input.appendSlice(gpa, data) catch unreachable;
        self.step() catch |err| {
            self.failure = err;
        };
    }

    fn consume(self: *WssServer, n: usize) void {
        const rest = self.input.items.len - n;
        std.mem.copyForwards(u8, self.input.items[0..rest], self.input.items[n..]);
        self.input.shrinkRetainingCapacity(rest);
    }

    fn step(self: *WssServer) !void {
        const s = self.stream.?;
        if (!self.upgraded) {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            switch (try Http.parse(arena.allocator(), self.input.items)) {
                .partial => return,
                .invalid => return error.ExpectedUpgradeRequest,
                .ok => |ok| {
                    try testing.expectEqualStrings("/router-info", ok.request.resource);
                    try testing.expectEqualStrings("Bearer feasibility-fixture", ok.request.single("authorization").?);
                    try testing.expect(ok.request.upgradePresent());
                    const accept = Ws.acceptKey(ok.request.single("sec-websocket-key").?);
                    var buf: [256]u8 = undefined;
                    try s.write(try std.fmt.bufPrint(&buf, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{&accept}));
                    self.consume(ok.consumed);
                    self.upgraded = true;
                },
            }
        }
        while (true) switch (Ws.parse(self.input.items, false, 32)) {
            .partial => return,
            .eof => return error.UnexpectedEof,
            .failed => return error.ProtocolError,
            .frame => |f| {
                const opcode = f.frame.opcode;
                const content_ok = std.mem.eql(u8, f.frame.content, "{\"router\":\"::1\"}");
                const close_code = if (f.frame.content.len >= 2) std.mem.readInt(u16, f.frame.content[0..2], .big) else 0;
                self.consume(f.consumed);
                if (!self.got_text) {
                    try testing.expect(opcode == .text and content_ok);
                    self.got_text = true;
                    var out: std.ArrayList(u8) = .empty;
                    defer out.deinit(gpa);
                    try Ws.appendFrame(&out, gpa, .text, reply);
                    try s.write(out.items);
                } else {
                    try testing.expect(opcode == .close and close_code == 1000);
                    self.got_close = true;
                    var out: std.ArrayList(u8) = .empty;
                    defer out.deinit(gpa);
                    try Ws.appendFrame(&out, gpa, .close, &Ws.closePayload(1000));
                    try s.write(out.items);
                    try s.shutdown(onShutdown);
                    return;
                }
            },
        };
    }

    fn onShutdown(tcp: uv.Tcp, _: uv.Error!void) void {
        tcp.getData(WssServer).?.shut_down = true;
        tcp.close(onClosed);
    }

    fn onClosed(tcp: uv.Tcp) void {
        tcp.getData(WssServer).?.closed = true;
    }
};

fn closeListener(listener: uv.TcpListener, loop: *H.Loop) void {
    var done = false;
    listener.setData(&done);
    listener.close(struct {
        fn closed(l: uv.TcpListener) void {
            l.getData(bool).?.* = true;
        }
    }.closed);
    while (!done) loop.pump();
}

test "transport wss" {
    var loop: H.Loop = .{};
    try loop.init();
    defer loop.deinit();
    const id = try H.serverIdentity();
    defer id.deinit();
    const tls = try uv.TlsServer.init(.{ .cert_pem = id.cert, .key_pem = id.key });
    defer tls.deinit();
    var server: WssServer = .{};
    defer server.input.deinit(gpa);
    const listener = try uv.listenTcp(loop.loop, "127.0.0.1", 0, 4, tls, WssServer.onAccept);
    listener.setData(&server);
    defer closeListener(listener, &loop);
    const client = try H.Client.connect(gpa, &loop, try listener.port(), .{}, upgrade_request);
    defer client.close();
    try testing.expectEqual(@as(u16, 101), client.status);
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &Ws.acceptKey("dGhlIHNhbXBsZSBub25jZQ=="));
    try client.sendText("{\"router\":\"::1\"}");
    try testing.expectEqualStrings(reply, try client.recvText());
    try client.sendClose(1000);
    try client.recvClose(1000);
    try client.expectEof();
    try H.waitUntil(&loop, &server, struct {
        fn done(s: *WssServer) bool {
            return s.closed;
        }
    }.done);
    try testing.expect(server.failure == null);
}

/// `invalid_frame`: the reader's reason and the close code it sends.
fn invalidFrame(bytes: []const u8, code: u16, reason: []const u8) !void {
    const buf = try gpa.dupe(u8, bytes);
    defer gpa.free(buf);
    switch (Ws.parse(buf, true, 32)) {
        .failed => |failure| {
            var text: [64]u8 = undefined;
            try testing.expectEqualStrings(reason, try std.fmt.bufPrint(&text, "{f}", .{failure}));
            try testing.expectEqual(@as(?u16, code), failure.closeCode());
        },
        else => return error.TestUnexpectedResult,
    }
}

test "transport invalid frames" {
    try invalidFrame("\xc1\x80", 1002, "unsupported extension");
    try invalidFrame("\x81\x00", 1002, "unmasked frame from client");
    try invalidFrame("\x81\xff\x80\x00\x00\x00\x00\x00\x00\x00", 1002, "payload length overflow");
    try invalidFrame("\x81\xa1", 1009, "frame payload too big");
}

test "transport peer EOF" {
    try testing.expect(Ws.parse(&.{}, true, null) == .eof);
}

/// The server half of `mutual_tls`: the handshake result as seen from the
/// first byte the client sends after it.
const MutualServer = struct {
    stream: ?uv.Tcp = null,
    result: enum { waiting, rejected, handshake } = .waiting,
    peer: [4096]u8 = undefined,
    peer_len: usize = 0,
    closed: bool = false,

    fn onAccept(s: uv.Tcp) void {
        const self = s.getData(MutualServer).?;
        self.stream = s;
        s.readStart(onRead) catch {
            self.result = .rejected;
        };
    }

    fn onRead(tcp: uv.Tcp, result: uv.ReadResult) void {
        const self = tcp.getData(MutualServer).?;
        if (self.result != .waiting) return;
        if (result != .data) {
            self.result = .rejected;
        } else {
            self.result = .handshake;
            if (self.stream.?.peerCertificateDer(&self.peer) catch null) |der| self.peer_len = der.len;
        }
        self.stream.?.close(struct {
            fn closed(closing: uv.Tcp) void {
                closing.getData(MutualServer).?.closed = true;
            }
        }.closed);
    }
};

fn mutualTls(client_certificate: bool, trust_client: bool, verification_time: i64, expect_peer: bool) !void {
    var loop: H.Loop = .{};
    try loop.init();
    defer loop.deinit();
    const server_id = try H.serverIdentity();
    defer server_id.deinit();
    const client_id = try H.Identity.generate("gateway.test", 0, 2_000_000_000);
    defer client_id.deinit();
    const other = try H.Identity.generate("other.test", 0, 2_000_000_000);
    defer other.deinit();
    const anchor = if (trust_client) client_id else other;
    const tls = try uv.TlsServer.init(.{
        .cert_pem = server_id.cert,
        .key_pem = server_id.key,
        .client_ca_pem = anchor.cert,
        .verify_time = verification_time,
    });
    defer tls.deinit();
    var server: MutualServer = .{};
    const listener = try uv.listenTcp(loop.loop, "127.0.0.1", 0, 4, tls, MutualServer.onAccept);
    listener.setData(&server);
    defer closeListener(listener, &loop);
    const client = try H.Client.open(gpa, &loop, try listener.port(), if (client_certificate) .{ .cert = client_id.cert, .key = client_id.key } else .{});
    defer client.close();
    // TLS 1.3 clients finish before the server has checked their
    // certificate: send a byte and let the server decide.
    if (client.handshake()) |_| {
        // A server that refused the certificate may have closed already.
        client.raw("x") catch {};
    } else |_| {}
    try H.waitUntil(&loop, &server, struct {
        fn decided(s: *MutualServer) bool {
            return s.result != .waiting;
        }
    }.decided);
    if (expect_peer) {
        try testing.expect(server.result == .handshake);
        var expected: [4096]u8 = undefined;
        try testing.expectEqualSlices(u8, client_id.der(&expected), server.peer[0..server.peer_len]);
    } else {
        try testing.expect(server.result == .rejected);
    }
    try H.waitUntil(&loop, &server, struct {
        fn closed(s: *MutualServer) bool {
            return s.closed;
        }
    }.closed);
}

test "transport mutual TLS" {
    try mutualTls(true, true, 1_800_000_000, true);
    try mutualTls(false, true, 1_800_000_000, false); // missing client certificate
    try mutualTls(true, false, 1_800_000_000, false); // unknown client CA
    try mutualTls(true, true, 2_100_000_000, false); // expired client certificate
}

/// `cancellation`: closing a connection whose read (a frame, or the TLS
/// handshake) is pending ends it without a read callback.
const Idle = struct {
    stream: ?uv.Tcp = null,
    reads: usize = 0,
    closed: bool = false,

    fn onAccept(s: uv.Tcp) void {
        const self = s.getData(Idle).?;
        self.stream = s;
        s.readStart(struct {
            fn read(tcp: uv.Tcp, _: uv.ReadResult) void {
                tcp.getData(Idle).?.reads += 1;
            }
        }.read) catch unreachable;
    }
};

fn cancellation(tls: ?uv.TlsServer) !void {
    var loop: H.Loop = .{};
    try loop.init();
    defer loop.deinit();
    var server: Idle = .{};
    const listener = try uv.listenTcp(loop.loop, "127.0.0.1", 0, 4, tls, Idle.onAccept);
    listener.setData(&server);
    defer closeListener(listener, &loop);
    const client = try H.Client.open(gpa, &loop, try listener.port(), null);
    defer client.close();
    try H.waitUntil(&loop, &server, struct {
        fn accepted(s: *Idle) bool {
            return s.stream != null;
        }
    }.accepted);
    server.stream.?.close(struct {
        fn closed(tcp: uv.Tcp) void {
            tcp.getData(Idle).?.closed = true;
        }
    }.closed);
    try H.waitUntil(&loop, &server, struct {
        fn closed(s: *Idle) bool {
            return s.closed;
        }
    }.closed);
    try testing.expectEqual(@as(usize, 0), server.reads);
}

test "transport cancellation" {
    try cancellation(null); // cancel frame read
    const id = try H.serverIdentity();
    defer id.deinit();
    const tls = try uv.TlsServer.init(.{ .cert_pem = id.cert, .key_pem = id.key });
    defer tls.deinit();
    try cancellation(tls); // cancel TLS handshake
}
