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
    try fixture.service.hub.subscribe(&ctx, "acme", "metrics", .sse, .buffered);
    const handler = ctx.stream_handler.?;
    capture.stream.handler = handler;
    handler.on_open(handler.context, &capture.stream);

    _ = try fixture.service.enqueue("acme", "emit", "api", "{\"n\":3}");
    try fixture.runUntil(&capture, Capture.hasThree);
    try testing.expect(std.mem.find(u8, capture.out.items, "event: point\ndata: {\"t\":1700000000002,\"temp\":22}\n\n") != null);

    // The connection closes; the hub forgets the subscriber.
    handler.on_close(handler.context, &capture.stream);
    const infos = try fixture.service.hub.listChannels(testing.allocator, "acme");
    defer @import("hub.zig").freeChannelInfos(testing.allocator, infos);
    try testing.expectEqual(@as(usize, 0), infos[0].subscribers);
    try testing.expectEqual(@as(usize, 3), infos[0].buffered);
}
