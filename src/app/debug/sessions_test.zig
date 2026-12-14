//! Debug sessions through their HTTP endpoints (ADR-0013 Sessions and
//! access): creating, connecting with the token, CDP both ways, and limits.

const std = @import("std");

const request_mod = @import("../../lib/http/request.zig");
const context_mod = @import("../../lib/http/context.zig");
const services_mod = @import("../../lib/http/services.zig");
const stream_mod = @import("../../lib/http/stream.zig");
const service_test = @import("../functions/service_test.zig");
const sessions_mod = @import("sessions.zig");
const handler = @import("../http/impl/debug_handler.zig");

const testing = std.testing;
const Status = @import("../../lib/http/response.zig").Status;
const Context = context_mod.Context;

/// A client's end of the socket: what the server wrote, and whether it
/// closed.
const Capture = struct {
    stream: stream_mod.Stream,
    out: std.ArrayList(u8) = .empty,

    fn init(self: *Capture) void {
        self.* = .{ .stream = .{ .handler = null, .connection = self, .write_fn = write, .close_fn = close, .queued_fn = queued } };
    }

    fn deinit(self: *Capture) void {
        self.out.deinit(testing.allocator);
    }

    fn write(raw: *anyopaque, bytes: []const u8) stream_mod.WriteError!void {
        const self: *Capture = @ptrCast(@alignCast(raw));
        try self.out.appendSlice(testing.allocator, bytes);
    }

    fn close(_: *anyopaque) void {}

    fn queued(_: *anyopaque) usize {
        return 0;
    }

    fn has(self: *const Capture, needle: []const u8) bool {
        return std.mem.find(u8, self.out.items, needle) != null;
    }

    /// The close frame the server sent, with its status code.
    fn closedWith(self: *const Capture, code: u16) bool {
        var frame: [4]u8 = .{ 0x88, 2, 0, 0 };
        std.mem.writeInt(u16, frame[2..4], code, .big);
        return self.stream.closed and std.mem.endsWith(u8, self.out.items, &frame);
    }

    /// Send a client text frame, masked with a zero key.
    fn send(self: *Capture, text: []const u8) void {
        var frame: std.ArrayList(u8) = .empty;
        defer frame.deinit(testing.allocator);
        frame.append(testing.allocator, 0x81) catch unreachable;
        if (text.len < 126) {
            frame.append(testing.allocator, 0x80 | @as(u8, @intCast(text.len))) catch unreachable;
        } else {
            frame.appendSlice(testing.allocator, &.{ 0x80 | 126, @intCast(text.len >> 8), @truncate(text.len) }) catch unreachable;
        }
        frame.appendSlice(testing.allocator, &.{ 0, 0, 0, 0 }) catch unreachable;
        frame.appendSlice(testing.allocator, text) catch unreachable;
        const h = self.stream.handler.?;
        h.on_data.?(h.context, &self.stream, frame.items);
    }
};

const upgrade_headers = [_]request_mod.Header{
    .{ .name = "Host", .value = "debug.test:8080" },
    .{ .name = "Upgrade", .value = "websocket" },
    .{ .name = "Connection", .value = "Upgrade" },
    .{ .name = "Sec-WebSocket-Key", .value = "dGhlIHNhbXBsZSBub25jZQ==" },
    .{ .name = "Sec-WebSocket-Version", .value = "13" },
};

fn services(fixture: *service_test.Fixture) services_mod.Services {
    var result: services_mod.Services = undefined;
    result.functions = fixture.service;
    return result;
}

const Session = struct {
    id: [32]u8,
    token: [64]u8,
};

/// POST /api/debug/:tenant; returns the status, and the session when created.
fn create(fixture: *service_test.Fixture, tenant: []const u8, body: []const u8, session: ?*Session) !Status {
    const headers = [_]request_mod.Header{.{ .name = "Host", .value = "debug.test:8080" }};
    var ctx = Context.init(testing.allocator, services(fixture), request_mod.Request.init(.POST, "/", "/", body, &headers));
    defer ctx.deinit();
    try ctx.setParams(&.{.{ .name = "tenant", .value = tenant }});
    try handler.create(&ctx);
    if (session) |out| {
        const Answer = struct { session: []const u8, websocketUrl: []const u8 };
        const answer = try std.json.parseFromSlice(Answer, testing.allocator, ctx.res.body, .{ .ignore_unknown_fields = true });
        defer answer.deinit();
        @memcpy(&out.id, answer.value.session);
        const token_at = std.mem.find(u8, answer.value.websocketUrl, "?token=").? + "?token=".len;
        @memcpy(&out.token, answer.value.websocketUrl[token_at..]);
    }
    return ctx.res.status;
}

/// GET /debug/:tenant/:session as a WebSocket upgrade. On 101, `capture`
/// is the opened socket.
fn connect(fixture: *service_test.Fixture, tenant: []const u8, session: *const Session, token: []const u8, capture: ?*Capture) !Status {
    const target = try std.fmt.allocPrint(testing.allocator, "/debug/{s}/{s}?token={s}", .{ tenant, &session.id, token });
    defer testing.allocator.free(target);
    var ctx = Context.init(testing.allocator, services(fixture), request_mod.Request.init(.GET, target, target[0..std.mem.findScalar(u8, target, '?').?], "", &upgrade_headers));
    defer ctx.deinit();
    try ctx.setParams(&.{ .{ .name = "tenant", .value = tenant }, .{ .name = "session", .value = &session.id } });
    try handler.connect(&ctx);
    const status = ctx.res.status;
    if (status == .switching_protocols) {
        const stream_handler = ctx.stream_handler.?;
        const out = capture.?;
        out.stream.handler = stream_handler;
        stream_handler.on_open(stream_handler.context, &out.stream);
    }
    return status;
}

fn noSessions(fixture: *service_test.Fixture) bool {
    return fixture.service.debug_sessions.count(null) == 0;
}

const deploy_double = "export const handler = (event) => event.n * 2;";

test "creating a session returns its URLs; a second for the tenant, and past the server's limit, is refused" {
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{ .debug_sessions = .{ .max_sessions = 2 } });
    defer fixture.deinit();
    for ([_][]const u8{ "acme", "beta", "gamma" }) |tenant| _ = try fixture.service.deploy(tenant, "double", "{}", deploy_double);

    const headers = [_]request_mod.Header{.{ .name = "Host", .value = "debug.test:8080" }};
    var ctx = Context.init(testing.allocator, services(&fixture), request_mod.Request.init(.POST, "/", "/", "{\"function\":\"double\",\"event\":{\"n\":21}}", &headers));
    defer ctx.deinit();
    try ctx.setParams(&.{.{ .name = "tenant", .value = "acme" }});
    try handler.create(&ctx);
    try testing.expectEqual(.created, ctx.res.status);
    const Answer = struct { session: []const u8, websocketUrl: []const u8, devtoolsUrl: []const u8, expiresAtMs: i64 };
    const answer = try std.json.parseFromSlice(Answer, testing.allocator, ctx.res.body, .{ .ignore_unknown_fields = true });
    defer answer.deinit();
    try testing.expectEqual(@as(usize, 32), answer.value.session.len);
    const prefix = try std.fmt.allocPrint(testing.allocator, "ws://debug.test:8080/debug/acme/{s}?token=", .{answer.value.session});
    defer testing.allocator.free(prefix);
    try testing.expect(std.mem.startsWith(u8, answer.value.websocketUrl, prefix));
    try testing.expectEqual(prefix.len + 64, answer.value.websocketUrl.len);
    try testing.expect(std.mem.startsWith(u8, answer.value.devtoolsUrl, "devtools://devtools/bundled/js_app.html?v8only=true&ws=debug.test:8080/debug/acme/"));
    try testing.expect(std.mem.find(u8, answer.value.devtoolsUrl, "%3Ftoken%3D") != null);
    try testing.expect(answer.value.expiresAtMs > 0);

    try testing.expectEqual(.conflict, try create(&fixture, "acme", "{\"function\":\"double\"}", null));
    try testing.expectEqual(.created, try create(&fixture, "beta", "{\"function\":\"double\"}", null));
    try testing.expectEqual(.too_many_requests, try create(&fixture, "gamma", "{\"function\":\"double\"}", null));
    try testing.expectEqual(@as(usize, 2), fixture.service.debug_sessions.count(null));

    // Closing makes room; unknown targets and bodies are refused.
    var delete = Context.init(testing.allocator, services(&fixture), request_mod.Request.init(.DELETE, "/", "/", "", &.{}));
    defer delete.deinit();
    try delete.setParams(&.{ .{ .name = "tenant", .value = "acme" }, .{ .name = "session", .value = answer.value.session } });
    try handler.delete(&delete);
    try testing.expectEqual(.no_content, delete.res.status);
    try testing.expectEqual(@as(usize, 0), fixture.service.debug_sessions.count("acme"));
    var again = Context.init(testing.allocator, services(&fixture), request_mod.Request.init(.DELETE, "/", "/", "", &.{}));
    defer again.deinit();
    try again.setParams(&.{ .{ .name = "tenant", .value = "acme" }, .{ .name = "session", .value = answer.value.session } });
    try handler.delete(&again);
    try testing.expectEqual(.not_found, again.res.status);
    try testing.expectEqual(.not_found, try create(&fixture, "acme", "{\"function\":\"missing\"}", null));
    try testing.expectEqual(.not_found, try create(&fixture, "acme", "{\"worker\":\"missing\"}", null));
    try testing.expectEqual(.bad_request, try create(&fixture, "acme", "{}", null));
    try testing.expectEqual(.bad_request, try create(&fixture, "acme", "{\"function\":\"double\",\"sourceUrl\":\"a\\nb\"}", null));
    try testing.expectEqual(.bad_request, try create(&fixture, "acme", "{\"function\":\"double\",\"event\":1,\"invocationId\":\"x\"}", null));
    try testing.expectEqual(@as(usize, 1), fixture.service.debug_sessions.count(null));
}

test "the WebSocket needs the session's token, once; CDP passes both ways and the socket closes with the run" {
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "double", "{}", deploy_double);

    var session: Session = undefined;
    try testing.expectEqual(.created, try create(&fixture, "acme", "{\"function\":\"double\",\"event\":{\"n\":21},\"sourceUrl\":\"file:///work/double.js\"}", &session));
    var wrong = session.token;
    wrong[0] = if (wrong[0] == 'a') 'b' else 'a';
    try testing.expectEqual(.unauthorized, try connect(&fixture, "acme", &session, &wrong, null));
    try testing.expectEqual(.not_found, try connect(&fixture, "beta", &session, &session.token, null));

    var capture: Capture = undefined;
    capture.init();
    defer capture.deinit();
    try testing.expectEqual(.switching_protocols, try connect(&fixture, "acme", &session, &session.token, &capture));
    try testing.expectEqual(.conflict, try connect(&fixture, "acme", &session, &session.token, null));

    // The run waits for the client, then runs to its end.
    capture.send("{\"id\":0,\"method\":\"Debugger.enable\"}");
    capture.send("{\"id\":1,\"method\":\"Runtime.enable\"}");
    capture.send("{\"id\":2,\"method\":\"Runtime.runIfWaitingForDebugger\"}");
    try fixture.runUntil(&fixture, noSessions);
    try testing.expect(capture.has("{\"id\":1,\"result\":{}}"));
    try testing.expect(capture.has("{\"id\":2,\"result\":{}}"));
    try testing.expect(capture.has("\"Tagline.runFinished\""));
    // The client's own file names the script.
    try testing.expect(capture.has("\"url\":\"file:///work/double.js\""));
    try testing.expect(capture.has("\"status\":\"succeeded\",\"result\":42"));
    try testing.expect(capture.closedWith(1000));
}

var fake_now_ms: i64 = 1_000_000;

fn fakeClock() i64 {
    return fake_now_ms;
}

test "a session past its idle or total limit is closed and its run aborted" {
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{ .debug_sessions = .{ .idle_ms = 10_000, .total_ms = 25_000, .clock = fakeClock } });
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "double", "{}", deploy_double);
    const manager = fixture.service.debug_sessions;

    // Idle: the run waits for a client that says nothing.
    fake_now_ms = 1_000_000;
    var idle: Session = undefined;
    try testing.expectEqual(.created, try create(&fixture, "acme", "{\"function\":\"double\",\"event\":{\"n\":1}}", &idle));
    var first: Capture = undefined;
    first.init();
    defer first.deinit();
    try testing.expectEqual(.switching_protocols, try connect(&fixture, "acme", &idle, &idle.token, &first));
    fake_now_ms += 9_000;
    manager.check(fake_now_ms);
    try testing.expectEqual(@as(usize, 1), manager.count(null));
    fake_now_ms += 1_000;
    manager.check(fake_now_ms);
    try testing.expect(first.closedWith(1008));
    try fixture.runUntil(&fixture, noSessions);

    // Total: messages keep the session from idling, not from expiring.
    var busy: Session = undefined;
    try testing.expectEqual(.created, try create(&fixture, "acme", "{\"function\":\"double\",\"event\":{\"n\":1}}", &busy));
    var second: Capture = undefined;
    second.init();
    defer second.deinit();
    try testing.expectEqual(.switching_protocols, try connect(&fixture, "acme", &busy, &busy.token, &second));
    for (0..3) |_| {
        fake_now_ms += 8_000;
        second.send("{\"id\":1,\"method\":\"Runtime.enable\"}");
        manager.check(fake_now_ms);
        try testing.expect(!second.stream.closed);
    }
    fake_now_ms += 1_000;
    manager.check(fake_now_ms);
    try testing.expect(second.closedWith(1008));
    try fixture.runUntil(&fixture, noSessions);
    try testing.expect(!second.has("\"status\":\"succeeded\""));

    // A session nobody connects to ends too.
    var unused: Session = undefined;
    try testing.expectEqual(.created, try create(&fixture, "acme", "{\"function\":\"double\"}", &unused));
    fake_now_ms += 10_000;
    manager.check(fake_now_ms);
    try testing.expectEqual(@as(usize, 0), manager.count(null));
}

test "a client that leaves aborts the run" {
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "double", "{}", deploy_double);
    var session: Session = undefined;
    try testing.expectEqual(.created, try create(&fixture, "acme", "{\"function\":\"double\",\"event\":{\"n\":1}}", &session));
    var capture: Capture = undefined;
    capture.init();
    defer capture.deinit();
    try testing.expectEqual(.switching_protocols, try connect(&fixture, "acme", &session, &session.token, &capture));
    // A close frame from the client is echoed; the socket then closes.
    const close_frame = [_]u8{ 0x88, 0x82, 0, 0, 0, 0, 0x03, 0xe8 };
    const h = capture.stream.handler.?;
    h.on_data.?(h.context, &capture.stream, &close_frame);
    try testing.expect(capture.closedWith(1000));
    h.on_close(h.context, &capture.stream);
    try fixture.runUntil(&fixture, noSessions);
    try testing.expect(!capture.has("\"status\":\"succeeded\""));
}

comptime {
    _ = sessions_mod;
}
