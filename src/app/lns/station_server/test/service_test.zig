//! Port of test/basic_station_server/service_test.ml.
//!
//! The scenarios run the service on a libuv loop with a mock clock and a
//! raw-socket client (station_tls_fixture.zig); each waits at most five real seconds.

const std = @import("std");
const testing = std.testing;
const gpa = testing.allocator;
const Bs = @import("../../../../lib/lorawan/basic_station.zig");
const GatewayCore = @import("../../../../lib/lorawan/gateway_core.zig");
const Server = @import("../../station_server.zig");
const ClassBDispatch = @import("../../runtime/class_b_dispatch.zig");
const StationTxOutcome = @import("../../runtime/station_tx_outcome.zig");
const Domain = @import("../../domain.zig");
const Store = @import("../../store.zig");
const P = Server.Policy;
const Service = Server.Service;
const H = @import("station_tls_fixture.zig");

const ReservationProbe = struct {
    calls: usize = 0,
    gateway: ?Domain.Eui64 = null,
    tenant: ?Domain.TenantId = null,
    downlink_id: ?i64 = null,

    fn release(context: *anyopaque, gateway: Domain.Eui64, tenant: Domain.TenantId, downlink_id: i64) void {
        const self: *@This() = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.gateway = gateway;
        self.tenant = tenant;
        self.downlink_id = downlink_id;
    }
};

fn version(arena: std.mem.Allocator, protocol: i64) !Bs.Incoming {
    const text = try std.fmt.allocPrint(arena, "{{\"msgtype\":\"version\",\"station\":\"fixture\",\"firmware\":\"\",\"package\":\"\",\"model\":\"\",\"protocol\":{d},\"features\":\"\"}}", .{protocol});
    return switch (try Bs.decodeGatewayMessage(arena, Bs.default_limits, text)) {
        .ok => |m| m,
        .err => error.TestUnexpectedResult,
    };
}

const timesync = "{\"msgtype\":\"timesync\",\"txtime\":17}";

fn eqlString(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

test "service policy" {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const t = switch (try Bs.decodeGatewayMessage(arena, Bs.default_limits, timesync)) {
        .ok => |m| m,
        .err => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(P.Decision.configure, P.receive(.await_version, try version(arena, 2)));
    const unsupported: Bs.Incoming = .{ .version = .{ .station = "fixture", .firmware = "", .package = "", .model = "", .features = "", .protocol = 1 } };
    try testing.expectEqual(P.Decision.unsupported_version, P.receive(.await_version, unsupported));
    try testing.expectEqual(P.Decision.unexpected_message, P.receive(.await_version, t));
    try testing.expectEqual(P.Decision.unexpected_message, P.receive(.active, try version(arena, 2)));
    try testing.expectEqual(P.Decision.deliver, P.receive(.active, t));

    const router: u64 = 1;
    var routes: P.Routes([]const u8) = .empty;
    defer routes.deinit(gpa);
    try testing.expectEqual(@as(?[]const u8, null), try routes.install(gpa, router, "old"));
    try testing.expectEqualStrings("old", (try routes.install(gpa, router, "new")).?);
    routes.removeCurrent(router, "old", eqlString);
    try testing.expectEqualStrings("new", routes.find(router).?);
    routes.removeCurrent(router, "new", eqlString);
    try testing.expectEqual(@as(?[]const u8, null), routes.find(router));

    var pending = try P.Pending([]const u8).empty(gpa, 1);
    defer pending.deinit(gpa);
    try pending.add(1, "first");
    try testing.expectError(error.Duplicate, pending.add(1, "other"));
    try testing.expectError(error.Full, pending.add(2, "other"));
    try testing.expectEqual(@as(?[]const u8, null), pending.take(2));
    try testing.expectEqualStrings("first", pending.take(1).?);
    try testing.expectEqual(@as(?[]const u8, null), pending.take(1));
    try pending.add(2, "other");
    try testing.expectError(error.InvalidArgument, P.Pending(u8).empty(gpa, 0));
}

test "service pending order" {
    // OCaml `Map` iterates in signed key order; the sorted store keeps it.
    var pending = try P.Pending(u8).empty(gpa, 4);
    defer pending.deinit(gpa);
    for ([_]i64{ 5, -3, 9, 0 }, 0..) |id, i| try pending.add(id, @intCast(i));
    try testing.expectEqualSlices(i64, &.{ -3, 0, 5, 9 }, pending.ids());
    try testing.expectEqual(@as(?u8, 0), pending.take(5));
    pending.filter({}, struct {
        fn keep(_: void, id: i64, _: u8) bool {
            return id != 0;
        }
    }.keep);
    try testing.expectEqualSlices(i64, &.{ -3, 9 }, pending.ids());
}

// ---------------------------------------------------------------- scenarios

fn downlink(diid: i64) !Server.Outbound {
    const message = switch (try Bs.dnmsg(gpa, 1, diid, 0, .{ .class_a = .{
        .rx_delay = 1,
        .windows = .{ .rx1 = .{ .dr = 0, .freq = 868100000 } },
        .xtime = 1,
        .rctx = 0,
    } }, "a")) {
        .ok => |m| m,
        .err => return error.TestUnexpectedResult,
    };
    return .{ .downlink = .{ .diid = diid, .message = message } };
}

/// `Server.send server ~router (downlink diid)`, freeing the message.
fn sendDownlink(service: *Service, diid: i64) !void {
    const out = try downlink(diid);
    defer out.downlink.message.deinit(gpa);
    return service.send(H.router, out);
}

fn sendVia(sender: Service.Sender, options: Service.Sender.Options, diid: i64) !void {
    const out = try downlink(diid);
    defer out.downlink.message.deinit(gpa);
    return sender.send(options, out);
}

fn txConfirmation(buffer: []u8, diid: i64) []const u8 {
    return std.fmt.bufPrint(buffer, "{{\"msgtype\":\"dntxed\",\"diid\":{d},\"DevEui\":\"00-00-00-00-00-00-00-01\",\"rctx\":0,\"xtime\":1,\"txtime\":1,\"gpstime\":0}}", .{diid}) catch unreachable;
}

fn rejected(err: Server.Error) Server.Termination {
    return .{ .rejected = err };
}

test "service WSS and discovery" {
    var f: H.Fixture = undefined;
    try f.init(gpa, .{ .tls = true });
    defer f.deinit();
    const Case = struct { token: []const u8, payload: []const u8, expected: []const u8, reason: Server.Termination };
    const cases = [_]Case{
        .{ .token = "test-router", .payload = "{\"router\":\"::1\"}", .expected = "{\"router\":\"0:0:0:1\",\"muxs\":\"0:0:0:2\",\"uri\":\"wss://station.test/lns/gateway/0000000000000001\"}", .reason = .closed },
        .{ .token = "test-router", .payload = "{\"router\":\"::3\"}", .expected = "{\"router\":\"0:0:0:3\",\"error\":\"Router identity mismatch\"}", .reason = rejected(.router_mismatch) },
        .{ .token = "unknown", .payload = "{\"router\":\"::3\"}", .expected = "{\"router\":\"0:0:0:3\",\"error\":\"Unknown router\"}", .reason = rejected(.unknown_router) },
    };
    for (cases) |case| {
        const client = try f.connect(H.discovery_path, case.token);
        defer client.close();
        try testing.expectEqual(@as(u16, 101), client.status);
        try client.sendText(case.payload);
        const actual = try client.recvText();
        const a = try std.json.parseFromSlice(std.json.Value, gpa, actual, .{});
        defer a.deinit();
        const e = try std.json.parseFromSlice(std.json.Value, gpa, case.expected, .{});
        defer e.deinit();
        try testing.expect(jsonEql(a.value, e.value));
        try client.recvClose(1000);
        try client.sendClose(1000);
        try client.expectEof();
        const close = try f.recorder.event(&f.loop);
        try testing.expect(close.termination.eql(case.reason));
    }
    {
        const client = try f.connect(H.data_path, "test-router");
        defer client.close();
        try H.enableConfig(client, f.router_config.json);
        try client.closeNormally();
    }
    try f.recorder.expectEvent(&f.loop, H.router, .closed);
    {
        const client = try f.connect(H.discovery_path, "test-router");
        defer client.close();
        try client.sendText("{\"router\":1}");
        _ = try client.recvText();
        try client.recvClose(1000);
        try client.sendText("unexpected after server close");
        try client.expectEof();
    }
    try f.recorder.expectEvent(&f.loop, H.router, rejected(.invalid_close));
}

fn jsonEql(a: std.json.Value, b: std.json.Value) bool {
    switch (a) {
        .object => |ao| {
            if (b != .object or ao.count() != b.object.count()) return false;
            var it = ao.iterator();
            while (it.next()) |entry| {
                const other = b.object.get(entry.key_ptr.*) orelse return false;
                if (!jsonEql(entry.value_ptr.*, other)) return false;
            }
            return true;
        },
        .array => |aa| {
            if (b != .array or aa.items.len != b.array.items.len) return false;
            for (aa.items, b.array.items) |x, y| if (!jsonEql(x, y)) return false;
            return true;
        },
        .string => |s| return b == .string and std.mem.eql(u8, s, b.string),
        .integer => |i| return b == .integer and i == b.integer,
        .number_string => |s| return b == .number_string and std.mem.eql(u8, s, b.number_string),
        else => return std.meta.eql(a, b),
    }
}

test "service upgrade and frame rejection" {
    var f: H.Fixture = undefined;
    try f.init(gpa, .{});
    defer f.deinit();
    const port = f.service.listeningPort();
    var buf: [512]u8 = undefined;
    const Http = struct {
        fn run(fx: *H.Fixture, p: u16, req: []const u8, status: u16, reason: Server.Error) !void {
            const client = try H.Client.connect(gpa, &fx.loop, p, null, req);
            defer client.close();
            try testing.expectEqual(status, client.status);
            const close = try fx.recorder.event(&fx.loop);
            try testing.expect(close.termination.eql(rejected(reason)));
        }
    };
    try Http.run(&f, port, H.request(&buf, H.data_path, "bad", "13"), 401, .unauthorized);
    try Http.run(&f, port, H.request(&buf, "/lns/gateway/0000000000000003", "test-router", "13"), 403, .router_mismatch);
    try Http.run(&f, port, H.request(&buf, H.data_path, "test-router", "12"), 400, .invalid_upgrade);
    {
        const long = try gpa.alloc(u8, 5 + 8192);
        defer gpa.free(long);
        @memcpy(long[0..5], "GET /");
        @memset(long[5..], 'a');
        try Http.run(&f, port, long, 400, .invalid_upgrade);
    }
    const WithHeaders = struct {
        fn make(out: *std.ArrayList(u8), headers: []const u8) ![]const u8 {
            var b: [512]u8 = undefined;
            const upgrade = H.request(&b, H.data_path, "test-router", "13");
            out.clearRetainingCapacity();
            try out.appendSlice(gpa, upgrade[0 .. upgrade.len - 2]);
            try out.appendSlice(gpa, headers);
            try out.appendSlice(gpa, "\r\n");
            return out.items;
        }
    };
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(gpa);
    {
        var headers: std.ArrayList(u8) = .empty;
        defer headers.deinit(gpa);
        const a60: [60]u8 = @splat('a');
        for (0..140) |i| try headers.print(gpa, "X-Station-{d}: {s}\r\n", .{ i, &a60 });
        try Http.run(&f, port, try WithHeaders.make(&scratch, headers.items), 400, .invalid_upgrade);
    }
    try Http.run(&f, port, try WithHeaders.make(&scratch, "Content-Length: 1\r\n"), 400, .invalid_upgrade);
    try Http.run(&f, port, try WithHeaders.make(&scratch, "Transfer-Encoding: chunked\r\n"), 400, .invalid_upgrade);

    const Ws = struct {
        fn run(fx: *H.Fixture, active: bool, comptime send: fn (*H.Client) anyerror!void, code: u16, reason: Server.Error) !void {
            const client = try fx.connect(H.data_path, "test-router");
            defer client.close();
            try testing.expectEqual(@as(u16, 101), client.status);
            if (active) try H.enableConfig(client, fx.router_config.json);
            try send(client);
            try client.recvClose(code);
            try fx.recorder.expectEvent(&fx.loop, H.router, rejected(reason));
        }
    };
    try Ws.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            try c.sendText(timesync);
        }
    }.s, 1002, .unexpected_message);
    try Ws.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            var b: [256]u8 = undefined;
            try c.sendText(H.version(&b, 1));
        }
    }.s, 1002, .unsupported_version);
    try Ws.run(&f, true, struct {
        fn s(c: *H.Client) !void {
            var b: [256]u8 = undefined;
            try c.sendText(H.version(&b, 2));
        }
    }.s, 1002, .unexpected_message);
    try Ws.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            try c.sendText("{");
        }
    }.s, 1007, .malformed_message);
    try Ws.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            try c.sendFrame(2, true, "x");
        }
    }.s, 1003, .binary_frame);
    try Ws.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            try c.raw("\x81\xfe\x04\x01");
        }
    }.s, 1009, .oversized_frame);
    try Ws.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            try c.sendClose(1005);
        }
    }.s, 1002, .invalid_close);
    try Ws.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            try c.sendFrame(8, true, "x");
        }
    }.s, 1002, .invalid_close);
    try Ws.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            try c.sendFrame(8, true, "\x03\xe8\xff");
        }
    }.s, 1002, .invalid_close);
    try Ws.run(&f, false, struct {
        fn s(c: *H.Client) !void {
            try c.sendFrame(1, false, "x");
        }
    }.s, 1002, .invalid_frame);
    {
        const client = try f.connect(H.data_path, "test-router");
        defer client.close();
        try H.enableConfig(client, f.router_config.json);
        try client.closeNormally();
    }
    try f.recorder.expectEvent(&f.loop, H.router, .closed);
    {
        const client = try f.connect(H.data_path, "test-router");
        try H.enableConfig(client, f.router_config.json);
        client.close();
    }
    try f.recorder.expectEvent(&f.loop, H.router, .peer_eof);
}

test "service connection and handshake limits" {
    var f: H.Fixture = undefined;
    var cfg = H.config(.loopback_plaintext);
    cfg.max_connections = 1;
    try f.init(gpa, .{ .config = cfg });
    defer f.deinit();
    {
        const first = try f.connect(H.data_path, "test-router");
        defer first.close();
        try testing.expectEqual(@as(u16, 101), first.status);
        const extra = try H.Client.open(gpa, &f.loop, f.service.listeningPort(), null);
        try f.recorder.expectEvent(&f.loop, null, rejected(.connection_limit));
        extra.close();
        f.loop.advance();
        try f.recorder.expectEvent(&f.loop, H.router, rejected(.handshake_timeout));
    }
    {
        const client = try f.connect(H.data_path, "test-router");
        defer client.close();
        try H.enableConfig(client, f.router_config.json);
        try client.closeNormally();
    }
    try f.recorder.expectEvent(&f.loop, H.router, .closed);
}

fn expectOutcome(f: *H.Fixture, diid: i64, outcome: Server.Outcome) !void {
    const event = try f.recorder.nextOutcome(&f.loop);
    try testing.expectEqual(H.router, event.router);
    try testing.expectEqual(diid, event.diid);
    try testing.expect(std.meta.activeTag(outcome) == std.meta.activeTag(event.outcome));
    if (outcome == .failed) try testing.expect(outcome.failed.eql(event.outcome.failed));
}

test "service replacement and outbound bounds" {
    var f: H.Fixture = undefined;
    try f.init(gpa, .{ .tls = true, .transmit_ready = true });
    defer f.deinit();
    const s = &f.service;
    var buf: [256]u8 = undefined;
    try testing.expectError(error.Offline, sendDownlink(s, 1));
    {
        const old = try f.connect(H.data_path, "test-router");
        defer old.close();
        try H.enableConfig(old, f.router_config.json);
        try testing.expectEqual(@as(usize, 1), f.recorder.transmit_ready);
        try sendDownlink(s, 1);
        try testing.expectError(error.DuplicateDiid, sendDownlink(s, 1));
        try sendDownlink(s, 2);
        try testing.expectError(error.QueueFull, sendDownlink(s, 3));
        _ = try old.recvText();
        _ = try old.recvText();
        try sendDownlink(s, 3);
        _ = try old.recvText();
        try testing.expectError(error.PendingFull, sendDownlink(s, 4));
        try old.sendText(txConfirmation(&buf, 1));
        {
            const event = try f.recorder.nextOutcome(&f.loop);
            try testing.expectEqual(@as(i64, 1), event.diid);
            try testing.expect(event.outcome == .confirmed);
            try testing.expectEqual(H.router, event.router);
        }
        try sendDownlink(s, 4);
        {
            const invalid = try f.connect(H.data_path, "test-router");
            defer invalid.close();
            try invalid.sendText(H.version(&buf, 1));
            try invalid.recvClose(1002);
        }
        try f.recorder.expectEvent(&f.loop, H.router, rejected(.unsupported_version));
        try testing.expectEqual(@as(usize, 1), f.recorder.transmit_ready);
        _ = try old.recvText();
        {
            const replacement = try f.connect(H.data_path, "test-router");
            defer replacement.close();
            try H.enableConfig(replacement, f.router_config.json);
            try testing.expectEqual(@as(usize, 1), f.recorder.transmit_ready);
            for ([_]i64{ 2, 3, 4 }) |diid| try expectOutcome(&f, diid, .{ .failed = .replaced });
            try f.recorder.expectEvent(&f.loop, H.router, .replaced);
            try old.expectEof();
            try sendDownlink(s, 2);
            _ = try replacement.recvText();
            try replacement.closeNormally();
            try expectOutcome(&f, 2, .{ .failed = .closed });
            try f.recorder.expectEvent(&f.loop, H.router, .closed);
        }
        try testing.expectError(error.Offline, sendDownlink(s, 2));
    }
    {
        const reconnected = try f.connect(H.data_path, "test-router");
        defer reconnected.close();
        try H.enableConfig(reconnected, f.router_config.json);
        try testing.expectEqual(@as(usize, 2), f.recorder.transmit_ready);
    }
}

test "service downlink confirmations and deadlines" {
    var f: H.Fixture = undefined;
    try f.init(gpa, .{});
    defer f.deinit();
    f.recorder.confirmations_auth = true;
    f.recorder.any_router = true;
    var buf: [256]u8 = undefined;
    const first = try f.connect(H.data_path, "test-router");
    defer first.close();
    try H.enableConfig(first, f.router_config.json);
    const sender = f.service.sender(H.router).?;
    const confirm = f.recorder.confirmHook();
    try sendVia(sender, .{ .handoff_deadline_mono_ms = 10, .expires_mono_ms = 1000, .on_confirm = confirm }, 1);
    f.loop.setMs(10);
    try H.barrier(first, "barrier");
    try testing.expectError(error.TooLate, sendVia(sender, .{ .handoff_deadline_mono_ms = 10, .expires_mono_ms = 1000, .on_confirm = confirm }, 2));
    try first.sendText(txConfirmation(&buf, 1));
    try H.barrier(first, "barrier");
    try testing.expectEqual(@as(u62, 1), f.service.confirmationCounts().expired);
    try sendVia(sender, .{ .expires_mono_ms = 1000, .on_confirm = confirm }, 2);
    _ = try first.recvText();
    {
        const second = try f.connect("/lns/gateway/0000000000000002", "second");
        defer second.close();
        try H.enableConfig(second, f.router_config.json);
        try second.sendText(txConfirmation(&buf, 2));
        try H.barrier(second, "barrier");
        try testing.expectEqual(@as(u62, 1), f.service.confirmationCounts().cross_gateway);
        try testing.expectEqual(@as(usize, 0), f.recorder.confirmed);
        try second.closeNormally();
    }
    _ = try f.recorder.event(&f.loop);
    try first.sendText(txConfirmation(&buf, 2));
    try first.sendText(txConfirmation(&buf, 2));
    try first.sendText(txConfirmation(&buf, 99));
    try H.barrier(first, "barrier");
    try testing.expectEqual(@as(usize, 1), f.recorder.confirmed);
    try testing.expectEqual(@as(u62, 1), f.service.confirmationCounts().duplicate);
    try testing.expectEqual(@as(u62, 1), f.service.confirmationCounts().unknown);
    try sendVia(sender, .{ .expires_mono_ms = 30, .on_confirm = confirm }, 3);
    _ = try first.recvText();
    f.loop.setMs(30);
    try first.sendText(txConfirmation(&buf, 3));
    try H.barrier(first, "barrier");
    try testing.expectEqual(@as(u62, 2), f.service.confirmationCounts().expired);
    try testing.expectEqual(@as(usize, 1), f.recorder.confirmed);
    try sendVia(sender, .{ .expires_mono_ms = 1000, .on_confirm = confirm }, 4);
    _ = try first.recvText();
    try first.closeNormally();
    _ = try f.recorder.event(&f.loop);
    try testing.expectError(error.Offline, sendVia(sender, .{ .expires_mono_ms = 1000, .on_confirm = confirm }, 5));
    try testing.expectEqual(@as(usize, 1), f.recorder.confirmed);
}

/// The Eio_mock flow of `blocked_writer`: input is the upgrade and the
/// version; the first write after the upgrade never completes.
const BlockedTransport = struct {
    conn: ?*Service.Connection = null,
    writes: usize = 0,
    blocked: bool = false,
    closed: bool = false,

    const vtable: Service.Transport.VTable = .{
        .read_start = readStart,
        .read_stop = noop,
        .write = write,
        .unflushed = unflushed,
        .shutdown = shutdown,
        .peer_certificate = peer,
        .close = close,
    };

    fn of(ctx: *anyopaque) *BlockedTransport {
        return @ptrCast(@alignCast(ctx));
    }

    fn readStart(ctx: *anyopaque, conn: *Service.Connection) void {
        const self = of(ctx);
        if (self.conn != null) return;
        self.conn = conn;
        var buf: [512]u8 = undefined;
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(gpa);
        input.appendSlice(gpa, H.request(&buf, H.data_path, "test-router", "13")) catch unreachable;
        var vbuf: [256]u8 = undefined;
        H.appendClientFrame(gpa, &input, 1, true, H.version(&vbuf, 2)) catch unreachable;
        conn.received(input.items, @intCast(input.items.len));
    }

    fn noop(_: *anyopaque) void {}

    fn write(ctx: *anyopaque, data: []const u8) bool {
        const self = of(ctx);
        _ = data;
        self.writes += 1;
        // The 101 response and router_config pass; the writer's first
        // frame blocks.
        if (self.writes > 2) self.blocked = true;
        return true;
    }

    fn unflushed(ctx: *anyopaque) usize {
        return if (of(ctx).blocked) 1 else 0;
    }

    fn shutdown(_: *anyopaque, conn: *Service.Connection) void {
        conn.shutdownDone(0);
    }

    fn peer(_: *anyopaque, _: []u8) ?[]const u8 {
        return null;
    }

    fn close(ctx: *anyopaque, conn: *Service.Connection) void {
        of(ctx).closed = true;
        conn.transportClosed();
    }
};

test "service blocked WebSocket writer" {
    var loop: H.Loop = .{};
    try loop.init();
    defer loop.deinit();
    const rc = try H.routerConfigFixture(gpa);
    defer rc.deinit(gpa);
    var recorder: H.Recorder = .{ .gpa = gpa, .setup = .{ .config = rc, .data_rates = &H.unavailable_rates } };
    defer recorder.deinit();
    var service: Service = undefined;
    try service.init(gpa, null, H.config(.loopback_plaintext), recorder.callbacks(), .{
        .queue = &loop.runtime.queue,
        .clock = loop.mock.clock(),
        .wall_now = H.wallNow,
    });
    var transport: BlockedTransport = .{};
    try testing.expect(service.adopt(.{ .context = &transport, .vtable = &BlockedTransport.vtable }));
    const sender = service.sender(H.router).?;
    try sendVia(sender, .{}, 1);
    try H.waitUntil(&loop, &transport, struct {
        fn started(t: *BlockedTransport) bool {
            return t.blocked;
        }
    }.started);
    try sendVia(sender, .{}, 2);
    try sendVia(sender, .{}, 3);
    try testing.expectError(error.QueueFull, sendVia(sender, .{}, 4));
    service.cancel();
    try testing.expect(transport.closed);
    loop.pump();
    service.deinit();
}

fn enqueueOnTimesync(recorder: *H.Recorder, router: u64) void {
    const out = downlink(33) catch unreachable;
    defer out.downlink.message.deinit(gpa);
    recorder.service.?.send(router, out) catch @panic("enqueue while processing input");
}

test "service queued close" {
    var f: H.Fixture = undefined;
    try f.init(gpa, .{ .tls = true });
    defer f.deinit();
    f.recorder.on_timesync = enqueueOnTimesync;
    const client = try f.connect(H.data_path, "test-router");
    defer client.close();
    try H.enableConfig(client, f.router_config.json);
    var frames: std.ArrayList(u8) = .empty;
    defer frames.deinit(gpa);
    try H.appendClientFrame(gpa, &frames, 1, true, timesync);
    try H.appendClientFrame(gpa, &frames, 8, true, &std.mem.toBytes(std.mem.nativeToBig(u16, 1000)));
    try client.raw(frames.items);
    try client.recvClose(1000);
    try expectOutcome(&f, 33, .{ .failed = .closed });
    try f.recorder.expectEvent(&f.loop, H.router, .closed);
}

fn cancelOnTimesync(recorder: *H.Recorder, _: u64) void {
    recorder.service.?.cancel();
}

test "service cancellation" {
    var f: H.Fixture = undefined;
    try f.init(gpa, .{});
    defer f.deinit();
    f.recorder.on_timesync = cancelOnTimesync;
    const client = try f.connect(H.data_path, "test-router");
    defer client.close();
    try H.enableConfig(client, f.router_config.json);
    try sendDownlink(&f.service, 22);
    try client.sendText(timesync);
    try expectOutcome(&f, 22, .{ .failed = .cancelled });
    try f.recorder.expectEvent(&f.loop, H.router, .cancelled);
    try testing.expectError(error.Offline, sendDownlink(&f.service, 22));
}

const radio = "\"Freq\":868100000,\"upinfo\":{\"rctx\":2,\"xtime\":9223372036854775807,\"gpstime\":123000001,\"rssi\":-73,\"snr\":-1.25}";

fn updf(buffer: []u8, dr: u8) []const u8 {
    return std.fmt.bufPrint(buffer, "{{\"msgtype\":\"updf\",\"MHdr\":64,\"DevAddr\":-2147483647,\"FCtrl\":129,\"FCnt\":65535,\"FOpts\":\"02\",\"FPort\":42,\"FRMPayload\":\"aBcD\",\"MIC\":-2147483648,\"DR\":{d},{s}}}", .{ dr, radio }) catch unreachable;
}

const jreq = "{\"msgtype\":\"jreq\",\"MHdr\":4,\"JoinEui\":\"00-0F-A1-23-00-F8-01-00\",\"DevEui\":\"ff-01-02-03-04-05-06-07\",\"DevNonce\":4660,\"MIC\":-1,\"DR\":7," ++ radio ++ "}";
const propdf = "{\"msgtype\":\"propdf\",\"FRMPayload\":\"e0ab01020304\",\"DR\":5," ++ radio ++ "}";

fn ingressConfig() !Server.RouterConfig.Built {
    return Server.RouterConfig.build(gpa, "EU868", "000013");
}

test "service Class B beacon configuration and downlink" {
    const enabled = try Server.RouterConfig.buildWithBeacon(gpa, true, "EU868", "000013");
    defer enabled.deinit(gpa);
    var f: H.Fixture = undefined;
    try f.init(gpa, .{ .setup = .{ .config = enabled.config, .data_rates = &enabled.data_rates } });
    defer f.deinit();
    const client = try f.connect(H.data_path, "test-router");
    defer client.close();
    try H.enableConfig(client, enabled.config.json);
    const sender = f.service.sender(H.router).?;
    const class_b_downlink: GatewayCore.Downlink = .{
        .gateway = H.router,
        .phy_payload = "\x01\x02",
        .frequency_hz = 869_525_000,
        .data_rate = .{ .lora = .{ .spreading_factor = 9, .bandwidth_hz = 125_000 } },
        .timing = .{ .gps = 1_384_035_213_125_000 },
    };
    const message = switch (try ClassBDispatch.stationMessage(gpa, sender, .{ .bits = H.router }, 73, class_b_downlink)) {
        .ok => |m| m,
        .err => return error.TestUnexpectedResult,
    };
    defer message.deinit(gpa);
    try sender.send(.{}, .{ .downlink = .{ .diid = 73, .message = message } });
    const json = try std.json.parseFromSlice(std.json.Value, gpa, try client.recvText(), .{});
    defer json.deinit();
    try testing.expectEqual(@as(i64, 73), json.value.object.get("diid").?.integer);
    try testing.expectEqual(@as(i64, 1), json.value.object.get("dC").?.integer);
    try testing.expectEqual(@as(i64, 1_384_035_213_125_000), json.value.object.get("gpstime").?.integer);
    try testing.expectEqual(@as(i64, 3), json.value.object.get("DR").?.integer);
    try testing.expectEqual(@as(i64, 869_525_000), json.value.object.get("Freq").?.integer);

    var confirm_buffer: [256]u8 = undefined;
    try client.sendText(txConfirmation(&confirm_buffer, 73));
    const confirmed = try f.recorder.nextOutcome(&f.loop);
    try testing.expectEqual(H.router, confirmed.router);
    try testing.expectEqual(@as(i64, 73), confirmed.diid);
    try testing.expect(confirmed.outcome == .confirmed);
    var reservation_probe: ReservationProbe = .{};
    const tenant = try Domain.TenantId.ofString("alpha");
    const confirmed_attempt: Store.DownlinkTx.GatewayAttempt = .{ .tenant = tenant, .downlink_id = 73 };
    StationTxOutcome.complete(.accepted, confirmed_attempt, .{ .bits = H.router }, .{ .context = &reservation_probe, .call = ReservationProbe.release });
    try testing.expectEqual(@as(usize, 0), reservation_probe.calls);

    const failed_message = switch (try ClassBDispatch.stationMessage(gpa, sender, .{ .bits = H.router }, 74, class_b_downlink)) {
        .ok => |m| m,
        .err => return error.TestUnexpectedResult,
    };
    defer failed_message.deinit(gpa);
    try sender.send(.{}, .{ .downlink = .{ .diid = 74, .message = failed_message } });
    _ = try client.recvText();
    try client.closeNormally();
    const failed = try f.recorder.nextOutcome(&f.loop);
    try testing.expectEqual(H.router, failed.router);
    try testing.expectEqual(@as(i64, 74), failed.diid);
    try testing.expect(failed.outcome == .failed);
    const failed_attempt: Store.DownlinkTx.GatewayAttempt = .{ .tenant = tenant, .downlink_id = 74 };
    StationTxOutcome.complete(.{ .rejected = .{ .unknown = "STATION_FAILED" } }, failed_attempt, .{ .bits = H.router }, .{ .context = &reservation_probe, .call = ReservationProbe.release });
    try testing.expectEqual(@as(usize, 1), reservation_probe.calls);
    try testing.expect(reservation_probe.gateway.?.eql(.{ .bits = H.router }));
    try testing.expect(reservation_probe.tenant.?.eql(tenant));
    try testing.expectEqual(@as(i64, 74), reservation_probe.downlink_id.?);
}

test "service Class C immediate downlink and confirmation" {
    const enabled = try ingressConfig();
    defer enabled.deinit(gpa);
    var f: H.Fixture = undefined;
    try f.init(gpa, .{ .setup = .{ .config = enabled.config, .data_rates = &enabled.data_rates } });
    defer f.deinit();
    const client = try f.connect(H.data_path, "test-router");
    defer client.close();
    try H.enableConfig(client, enabled.config.json);
    const sender = f.service.sender(H.router).?;
    try testing.expectEqual(@as(usize, 16), sender.dataRates().len);
    // `Lns_cli.Downlink_dispatch.to_station` of an Immediate RX2 downlink
    // (EU868 RX2: DR0, 869.525 MHz) with rctx 17; that module is ported
    // with lorawan_cli, so the Station timing is given directly.
    const message = switch (try Bs.dnmsg(gpa, H.router, 74, 0, .{ .class_c = .{
        .rx2 = .{ .dr = 0, .freq = 869_525_000 },
        .rctx = 17,
    } }, "\x01\x02")) {
        .ok => |m| m,
        .err => return error.TestUnexpectedResult,
    };
    defer message.deinit(gpa);
    try sender.send(.{ .on_confirm = f.recorder.confirmHook() }, .{ .downlink = .{ .diid = 74, .message = message } });
    try testing.expectEqualStrings(
        "{\"msgtype\":\"dnmsg\",\"DevEui\":\"00-00-00-00-00-00-00-01\",\"diid\":74,\"pdu\":\"0102\",\"priority\":0,\"dC\":2,\"RX2DR\":0,\"RX2Freq\":869525000,\"rctx\":17}",
        try client.recvText(),
    );
    var buf: [256]u8 = undefined;
    try client.sendText(txConfirmation(&buf, 74));
    try client.sendText(txConfirmation(&buf, 74));
    try H.barrier(client, "confirmed");
    try testing.expectEqual(@as(usize, 1), f.recorder.confirmed);
    try testing.expectEqual(@as(u62, 1), f.service.confirmationCounts().duplicate);
    try client.closeNormally();
}

fn expectUplink(actual: @import("../../../../lib/lorawan/gateway_core.zig").Uplink, data_rate: @import("../../../../lib/lorawan/gateway_core.zig").DataRate, payload: []const u8) !void {
    try testing.expectEqual(H.router, actual.gateway);
    try testing.expectEqualSlices(u8, payload, actual.phy_payload);
    try testing.expectEqual(@as(i64, 868_100_000), actual.frequency_hz);
    try testing.expectEqual(data_rate, actual.data_rate);
    try testing.expectEqual(@as(?f64, -73), actual.rssi_dbm);
    try testing.expectEqual(@as(?f64, -1.25), actual.snr_db);
    try testing.expectEqual(std.math.maxInt(i64), actual.counter.?.xtime.xtime);
    try testing.expectEqual(@as(i64, 2), actual.counter.?.xtime.rctx);
    try testing.expectEqual(@as(?i64, 123_000_001), actual.gps_time_us);
}

test "service uplink normalization and timesync" {
    const enabled = try ingressConfig();
    defer enabled.deinit(gpa);
    var f: H.Fixture = undefined;
    try f.init(gpa, .{ .utc_gps_offset_s = 13, .setup = .{ .config = enabled.config, .data_rates = &enabled.data_rates } });
    defer f.deinit();
    var buf: [512]u8 = undefined;
    {
        const client = try f.connect(H.data_path, "test-router");
        defer client.close();
        try H.enableConfig(client, enabled.config.json);
        try client.sendText(updf(&buf, 5));
        try expectUplink(try f.recorder.nextSubmission(&f.loop), .{ .lora = .{ .spreading_factor = 7, .bandwidth_hz = 125_000 } }, "\x40\x01\x00\x00\x80\x81\xff\xff\x02\x2a\xab\xcd\x00\x00\x00\x80");
        try client.sendText(jreq);
        try expectUplink(try f.recorder.nextSubmission(&f.loop), .{ .fsk = .{ .bitrate = 50_000 } }, "\x04\x00\x01\xf8\x00\x23\xa1\x0f\x00\x07\x06\x05\x04\x03\x02\x01\xff\x34\x12\xff\xff\xff\xff");
        try client.sendText(propdf);
        try client.sendText(updf(&buf, 15));
        try client.sendText(timesync);
        try testing.expectEqualStrings("{\"msgtype\":\"timesync\",\"txtime\":17,\"gpstime\":1384035213125000}", try client.recvText());
        try client.sendText("{\"msgtype\":\"future_station_message\"}");
        try client.recvClose(1007);
    }
    try f.recorder.expectEvent(&f.loop, H.router, rejected(.malformed_message));
    try testing.expectEqual(@as(usize, 2), f.recorder.submitted);
    try testing.expectEqual(Server.IngressCounts{ .unsupported_messages = 2, .rejected_uplinks = 1, .dropped_timesync = 0 }, f.service.ingressCounts());
}

test "service ingress saturation and cancellation" {
    const enabled = try ingressConfig();
    defer enabled.deinit(gpa);
    var f: H.Fixture = undefined;
    try f.init(gpa, .{ .setup = .{ .config = enabled.config, .data_rates = &enabled.data_rates } });
    defer f.deinit();
    f.recorder.submit_mode = .isolated;
    f.recorder.any_router = true;
    var buf: [512]u8 = undefined;
    const first = try f.connect(H.data_path, "test-router");
    defer first.close();
    try H.enableConfig(first, enabled.config.json);
    try first.sendText(updf(&buf, 5));
    try first.sendText(updf(&buf, 5));
    try H.waitUntil(&f.loop, &f.recorder, struct {
        fn entered(r: *H.Recorder) bool {
            return r.blocked != null;
        }
    }.entered);
    {
        const other = try f.connect("/lns/gateway/0000000000000003", "unknown");
        defer other.close();
        try H.enableConfig(other, enabled.config.json);
        try other.sendText(updf(&buf, 5));
        try other.sendText(timesync);
        _ = try other.recvText();
        // The single-slot stream holds router 1's first uplink; router 3's
        // submission waits behind it without blocking router 3's reader.
        try testing.expectEqual(H.router, (try f.recorder.nextSubmission(&f.loop)).gateway);
        try testing.expectEqual(@as(u64, 3), (try f.recorder.nextSubmission(&f.loop)).gateway);
        try other.sendText(updf(&buf, 5));
        try testing.expectEqual(@as(u64, 3), (try f.recorder.nextSubmission(&f.loop)).gateway);
        {
            const replacement = try f.connect(H.data_path, "test-router");
            defer replacement.close();
            try H.enableConfig(replacement, enabled.config.json);
        }
        try H.waitUntil(&f.loop, &f.recorder, struct {
            fn cancelled(r: *H.Recorder) bool {
                return r.blocked_cancelled;
            }
        }.cancelled);
        try other.sendText(timesync);
        _ = try other.recvText();
    }
}

test "service graceful drain" {
    const enabled = try ingressConfig();
    defer enabled.deinit(gpa);
    var f: H.Fixture = undefined;
    try f.init(gpa, .{ .setup = .{ .config = enabled.config, .data_rates = &enabled.data_rates } });
    defer f.deinit();
    f.recorder.submit_mode = .block;
    var buf: [512]u8 = undefined;
    const client = try f.connect(H.data_path, "test-router");
    defer client.close();
    try H.enableConfig(client, enabled.config.json);
    try client.sendText(updf(&buf, 5));
    try H.waitUntil(&f.loop, &f.recorder, struct {
        fn entered(r: *H.Recorder) bool {
            return r.blocked != null;
        }
    }.entered);
    f.service.stopAccepting();
    try testing.expectEqual(@as(usize, 1), f.service.ingressWork());
    f.recorder.release();
    try H.waitUntil(&f.loop, &f.service, struct {
        fn idle(s: *Service) bool {
            return s.ingressWork() == 0;
        }
    }.idle);
    try sendDownlink(&f.service, 51);
    try H.waitUntil(&f.loop, &f.service, struct {
        fn idle(s: *Service) bool {
            return s.outboundWork() == 0;
        }
    }.idle);
    const reply = try std.json.parseFromSlice(std.json.Value, gpa, try client.recvText(), .{});
    defer reply.deinit();
    try testing.expectEqual(@as(i64, 51), reply.value.object.get("diid").?.integer);
    try client.sendText(updf(&buf, 5));
    try client.sendText(txConfirmation(&buf, 51));
    const event = try f.recorder.nextOutcome(&f.loop);
    try testing.expectEqual(@as(i64, 51), event.diid);
    try testing.expect(event.outcome == .confirmed);
    try testing.expectEqual(@as(usize, 1), f.recorder.submitted);
}

test "service configuration validation" {
    const base = H.config(.loopback_plaintext);
    var bad: [7]Service.Config = @splat(base);
    bad[0].bind_address = "0.0.0.0";
    bad[1].public_wss_base = "ws://station.test";
    bad[2].max_frame_bytes = 0;
    bad[3].max_connections = 0;
    bad[4].outbound_capacity = 0;
    bad[5].pending_capacity = 0;
    bad[6].handshake_timeout_s = std.math.nan(f64);
    for (bad) |cfg| try testing.expectError(error.InvalidArgument, Service.validate(cfg));
    try Service.validate(base);
}

test "service metrics" {
    var f: H.Fixture = undefined;
    try f.init(gpa, .{});
    defer f.deinit();
    {
        const client = try f.connect(H.data_path, "bad");
        defer client.close();
    }
    _ = try f.recorder.event(&f.loop);
    {
        const client = try f.connect(H.data_path, "test-router");
        defer client.close();
        try H.enableConfig(client, f.router_config.json);
        try client.closeNormally();
    }
    _ = try f.recorder.event(&f.loop);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try f.service.renderMetrics(&out.writer);
    try testing.expectEqualStrings(
        \\# TYPE lns_station_connections_rejected_total counter
        \\lns_station_connections_rejected_total{reason="unauthorized"} 1
        \\# TYPE lns_station_disconnects_total counter
        \\lns_station_disconnects_total{reason="closed"} 1
        \\lns_station_disconnects_total{reason="unauthorized"} 1
        \\# TYPE lns_station_malformed_messages_total counter
        \\lns_station_malformed_messages_total 0
        \\# TYPE lns_station_unsupported_messages_total counter
        \\lns_station_unsupported_messages_total 0
        \\# TYPE lns_station_uplinks_invalid_total counter
        \\lns_station_uplinks_invalid_total 0
        \\# TYPE lns_station_outbound_queue_drops_total counter
        \\lns_station_outbound_queue_drops_total 0
        \\# TYPE lns_station_timesync_drops_total counter
        \\lns_station_timesync_drops_total 0
        \\# TYPE lns_station_downlinks_sent_total counter
        \\lns_station_downlinks_sent_total 0
        \\# TYPE lns_station_confirmations_total counter
        \\lns_station_confirmations_total{result="confirmed"} 0
        \\lns_station_confirmations_total{result="unknown"} 0
        \\lns_station_confirmations_total{result="duplicate"} 0
        \\lns_station_confirmations_total{result="expired"} 0
        \\lns_station_confirmations_total{result="cross_gateway"} 0
        \\
    , out.written());
}
