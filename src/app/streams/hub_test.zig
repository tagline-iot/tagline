//! Stream events from a function through the tenant outbox to a subscriber.

const std = @import("std");

const request_mod = @import("../../lib/http/request.zig");
const context_mod = @import("../../lib/http/context.zig");
const stream_mod = @import("../../lib/http/stream.zig");
const service_test = @import("../functions/service_test.zig");

const testing = std.testing;

const Capture = struct {
    stream: stream_mod.Stream,
    out: std.ArrayList(u8) = .empty,

    fn init(self: *Capture) void {
        self.* = .{ .stream = .{ .handler = null, .connection = self, .write_fn = write, .close_fn = close, .queued_fn = queued } };
    }

    fn write(raw: *anyopaque, bytes: []const u8) stream_mod.WriteError!void {
        const self: *Capture = @ptrCast(@alignCast(raw));
        try self.out.appendSlice(testing.allocator, bytes);
    }

    fn close(_: *anyopaque) void {}

    fn queued(_: *anyopaque) usize {
        return 0;
    }

    fn events(self: *Capture) usize {
        return std.mem.count(u8, self.out.items, "event: point\n");
    }

    fn hasThree(self: *Capture) bool {
        return self.events() == 3;
    }
};

test "events a function publishes to stream: reach subscribers" {
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();

    _ = try fixture.service.deploy("acme", "emit", "{\"grants\":{\"publish\":[\"stream:metrics\"]}}",
        \\import { publish } from "tagline:events";
        \\export function handler(event) {
        \\  for (let i = 0; i < event.n; i++) publish("stream:metrics", "point", { t: 1700000000000 + i, temp: 20 + i });
        \\}
    );

    var capture: Capture = undefined;
    capture.init();
    defer capture.out.deinit(testing.allocator);
    var ctx = context_mod.Context.init(testing.allocator, undefined, request_mod.Request.init(.GET, "/", "/", "", &.{}));
    defer ctx.deinit();
    try fixture.service.hub.subscribe(&ctx, "acme", "metrics", .sse, .buffered, false);
    const handler = ctx.stream_handler.?;
    capture.stream.handler = handler;
    handler.on_open(handler.context, &capture.stream);

    _ = try fixture.service.enqueue("acme", "emit", "api", "{\"n\":3}", null);
    try fixture.runUntil(&capture, Capture.hasThree);
    // Published in one millisecond, delivered in the order published.
    const first = std.mem.find(u8, capture.out.items, "\"temp\":20}").?;
    const second = std.mem.find(u8, capture.out.items, "\"temp\":21}").?;
    try testing.expect(first < second and second < std.mem.find(u8, capture.out.items, "\"temp\":22}").?);
    try testing.expect(std.mem.find(u8, capture.out.items, "event: point\ndata: {\"t\":1700000000002,\"temp\":22}\n\n") != null);

    // The connection closes; the hub forgets the subscriber.
    handler.on_close(handler.context, &capture.stream);
    const infos = try fixture.service.hub.listChannels(testing.allocator, "acme");
    defer @import("hub.zig").freeChannelInfos(testing.allocator, infos);
    try testing.expectEqual(@as(usize, 0), infos[0].subscribers);
    try testing.expectEqual(@as(usize, 3), infos[0].buffered);
}

test "WebSocket messages invoke stream-triggered functions, which can answer the sender" {
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();

    _ = try fixture.service.deploy("acme", "chat", "{\"triggers\":[{\"type\":\"stream\",\"channel\":\"chat\",\"events\":[\"message\",\"connect\"]}],\"grants\":{\"publish\":[\"stream:chat\"]}}",
        \\import { publish } from "tagline:events";
        \\export function handler(event, context) {
        \\  if (event.kind === "connect") return publish(`stream:chat@${event.connectionId}`, "welcome", { trigger: context.trigger });
        \\  publish(`stream:chat@${event.connectionId}`, "reply", { echo: event.message });
        \\  publish("stream:chat", "said", event.message);
        \\}
    );

    var sender: Capture = undefined;
    sender.init();
    defer sender.out.deinit(testing.allocator);
    var watcher: Capture = undefined;
    watcher.init();
    defer watcher.out.deinit(testing.allocator);
    var contexts: [2]context_mod.Context = undefined;
    for (&contexts, [_]*Capture{ &sender, &watcher }, [_]bool{ true, false }) |*ctx, capture, can_send| {
        ctx.* = context_mod.Context.init(testing.allocator, undefined, request_mod.Request.init(.GET, "/", "/", "", &.{}));
        try fixture.service.hub.subscribe(ctx, "acme", "chat", if (can_send) .websocket else .sse, .{ .last = 0 }, can_send);
        const handler = ctx.stream_handler.?;
        capture.stream.handler = handler;
        handler.on_open(handler.context, &capture.stream);
    }
    defer for (&contexts) |*ctx| ctx.deinit();

    // Each connection is welcomed on its own.
    const Welcomed = struct {
        fn done(captures: *const [2]*Capture) bool {
            return std.mem.find(u8, captures[0].out.items, "\"type\":\"welcome\",\"data\":{\"trigger\":\"stream\"}") != null and
                std.mem.find(u8, captures[1].out.items, "event: welcome\ndata: {\"trigger\":\"stream\"}") != null;
        }
    };
    const both = [2]*Capture{ &sender, &watcher };
    try fixture.runUntil(&both, Welcomed.done);

    // A masked text frame {"q":1} from the WebSocket client.
    const payload = "{\"q\":1}";
    var frame: [6 + payload.len]u8 = undefined;
    frame[0] = 0x81;
    frame[1] = 0x80 | payload.len;
    frame[2..6].* = .{ 9, 8, 7, 6 };
    for (payload, 0..) |byte, index| frame[6 + index] = byte ^ frame[2 + index % 4];
    const handler = sender.stream.handler.?;
    handler.on_data.?(handler.context, &sender.stream, &frame);

    const Answered = struct {
        fn done(captures: *const [2]*Capture) bool {
            return std.mem.find(u8, captures[0].out.items, "\"type\":\"reply\",\"data\":{\"echo\":{\"q\":1}}") != null and
                std.mem.find(u8, captures[1].out.items, "event: said\ndata: {\"q\":1}") != null;
        }
    };
    try fixture.runUntil(&both, Answered.done);
    // The reply went to the sender only.
    try testing.expect(std.mem.find(u8, watcher.out.items, "reply") == null);

    for (both) |capture| {
        const h = capture.stream.handler.?;
        h.on_close(h.context, &capture.stream);
    }
}

test "HTML fragments published as text reach SSE as raw lines and WebSocket as a string" {
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();

    _ = try fixture.service.deploy("acme", "board", "{\"grants\":{\"publish\":[\"stream:board\"]}}",
        \\import { publish } from "tagline:events";
        \\import { html } from "tagline:html";
        \\export function handler() {
        \\  publish("stream:board", "card", String(html`<li id="card-1">${"Milk & eggs"}</li>
        \\<li id="card-2" hx-swap-oob="true">two</li>`));
        \\}
    );

    var sse: Capture = undefined;
    sse.init();
    defer sse.out.deinit(testing.allocator);
    var ws: Capture = undefined;
    ws.init();
    defer ws.out.deinit(testing.allocator);
    var contexts: [2]context_mod.Context = undefined;
    for (&contexts, [_]*Capture{ &sse, &ws }, [_]bool{ false, true }) |*ctx, capture, websocket| {
        ctx.* = context_mod.Context.init(testing.allocator, undefined, request_mod.Request.init(.GET, "/", "/", "", &.{}));
        try fixture.service.hub.subscribe(ctx, "acme", "board", if (websocket) .websocket else .sse, .{ .last = 0 }, false);
        const handler = ctx.stream_handler.?;
        capture.stream.handler = handler;
        handler.on_open(handler.context, &capture.stream);
    }
    defer for (&contexts) |*ctx| ctx.deinit();

    _ = try fixture.service.enqueue("acme", "board", "api", "{}", null);
    const Delivered = struct {
        fn done(captures: *const [2]*Capture) bool {
            return std.mem.find(u8, captures[0].out.items, "event: card\n") != null and
                std.mem.find(u8, captures[1].out.items, "\"type\":\"card\"") != null;
        }
    };
    const both = [2]*Capture{ &sse, &ws };
    try fixture.runUntil(&both, Delivered.done);

    // htmx's sse extension joins the data lines with "\n": the fragment as published.
    try testing.expect(std.mem.find(u8, sse.out.items, "event: card\ndata: <li id=\"card-1\">Milk &amp; eggs</li>\ndata: <li id=\"card-2\" hx-swap-oob=\"true\">two</li>\n\n") != null);
    // tagline-ws hands the ws extension the `data` string.
    try testing.expect(std.mem.find(u8, ws.out.items, "\"type\":\"card\",\"data\":\"<li id=\\\"card-1\\\">Milk &amp; eggs</li>\\n<li id=\\\"card-2\\\" hx-swap-oob=\\\"true\\\">two</li>\"}") != null);

    for (both) |capture| {
        const h = capture.stream.handler.?;
        h.on_close(h.context, &capture.stream);
    }
}
