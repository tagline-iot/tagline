//! The stream hub (ADR-0009): fans events published to `stream:<channel>`
//! out to dashboards connected over Server-Sent Events or WebSocket.
//!
//! Each tenant channel keeps the last `ring_capacity` events with sequence
//! numbers. A subscriber first receives the buffered events (or those after
//! its `Last-Event-ID`), then live ones. Event ids are `<epoch>-<seq>`, where
//! the epoch identifies this hub instance, so an id from before a restart is
//! recognised as stale and the client gets everything buffered plus a gap
//! notice instead of silently missing events.
//!
//! Threads: `publish` may be called from any thread (relays run on their
//! own); it stores the event and wakes the loop, which writes to
//! subscribers. Everything else runs on the event-loop thread. One mutex
//! guards all state; writes only copy bytes into libuv, so holding it while
//! fanning out is cheap.
//!
//! A subscriber that falls `max_queued_bytes` behind is disconnected rather
//! than buffered without bound; it reconnects with its last id and catches
//! up from the ring.

const std = @import("std");
const functions = @import("functions");

const logger_mod = @import("../../lib/logger.zig");
const time_mod = @import("../../lib/time.zig");
const uv_mod = @import("../../lib/uv.zig");
const context_mod = @import("../../lib/http/context.zig");
const stream_mod = @import("../../lib/http/stream.zig");
const token_mod = @import("token.zig");

const Stream = stream_mod.Stream;

pub const Config = struct {
    ring_capacity: u32 = 256,
    max_event_bytes: usize = 64 * 1024,
    max_channels_per_tenant: usize = 64,
    max_subscribers_per_tenant: usize = 256,
    heartbeat_ms: u64 = 15_000,
    max_queued_bytes: usize = 1024 * 1024,
    /// Largest frame a WebSocket client may send (pings, close frames).
    max_client_frame_bytes: usize = 4096,
    /// Channels with no subscribers and no events for this long are dropped.
    idle_channel_ms: i64 = 60 * 60_000,
    clock: *const fn () i64 = time_mod.milliTimestamp,
};

pub const Protocol = enum { sse, websocket };

pub const PublishError = error{ InvalidChannel, InvalidEventType, EventTooLarge, TooManyChannels, NotUtf8, OutOfMemory };
pub const SubscribeError = error{ InvalidChannel, TooManySubscribers, TooManyChannels, OutOfMemory };

/// Where a subscriber starts.
pub const Start = union(enum) {
    /// Everything buffered.
    buffered,
    /// The last `n` buffered events (0: only new ones).
    last: u32,
    /// After a `Last-Event-ID`.
    after: []const u8,
};

pub const ChannelInfo = struct {
    channel: []const u8,
    subscribers: usize,
    buffered: usize,
    last_event_id: ?[]const u8,
    last_event_at_ms: ?i64,
};

const Event = struct {
    seq: u64,
    event_type: []u8,
    data: []u8,
    /// Whether `data` is JSON, embedded as-is in WebSocket messages; other
    /// text is sent as a JSON string.
    json: bool,
    at_ms: i64,

    fn deinit(self: *Event, allocator: std.mem.Allocator) void {
        allocator.free(self.event_type);
        allocator.free(self.data);
    }
};

const Channel = struct {
    /// `tenant/channel`.
    key: []u8,
    tenant_len: usize,
    ring: []?Event,
    next_seq: u64 = 1,
    subscribers: std.ArrayList(*Subscriber) = .empty,
    last_active_ms: i64,
    dirty: bool = false,

    fn tenant(self: *const Channel) []const u8 {
        return self.key[0..self.tenant_len];
    }

    fn name(self: *const Channel) []const u8 {
        return self.key[self.tenant_len + 1 ..];
    }

    fn oldestSeq(self: *const Channel) u64 {
        return if (self.next_seq > self.ring.len) self.next_seq - self.ring.len else 1;
    }

    fn event(self: *Channel, seq: u64) *Event {
        return &self.ring[@intCast(seq % self.ring.len)].?;
    }

    fn deinit(self: *Channel, allocator: std.mem.Allocator) void {
        for (self.ring) |*slot| if (slot.*) |*item| item.deinit(allocator);
        allocator.free(self.ring);
        self.subscribers.deinit(allocator);
        allocator.free(self.key);
    }
};

const Subscriber = struct {
    hub: *Hub,
    channel: *Channel,
    protocol: Protocol,
    next_seq: u64,
    /// Events the client missed before it connected, reported once.
    missed: u64 = 0,
    stream: ?*Stream = null,
    reader: stream_mod.FrameReader,
};

pub const Hub = struct {
    allocator: std.mem.Allocator,
    config: Config,
    io_backend: std.Io.Threaded,
    mutex: std.Io.Mutex = .init,
    channels: std.StringHashMapUnmanaged(*Channel) = .empty,
    epoch: i64,
    epoch_text: [20]u8 = undefined,
    epoch_len: usize = 0,
    any_dirty: bool = false,
    async_handle: ?uv_mod.Async = null,
    timer: ?uv_mod.Timer = null,

    pub fn create(allocator: std.mem.Allocator, config: Config) !*Hub {
        if (config.ring_capacity == 0) return error.InvalidConfig;
        const self = try allocator.create(Hub);
        const epoch = config.clock();
        self.* = .{ .allocator = allocator, .config = config, .io_backend = std.Io.Threaded.init(allocator, .{}), .epoch = epoch };
        self.epoch_len = (std.fmt.bufPrint(&self.epoch_text, "{x}", .{@as(u64, @bitCast(epoch))}) catch unreachable).len;
        return self;
    }

    /// Start delivering and the heartbeat. Call on the event-loop thread.
    pub fn start(self: *Hub, loop: uv_mod.Loop) !void {
        // libuv handles outlive `destroy` until their close callbacks run, so
        // they come from the C allocator rather than `self.allocator`.
        const async_memory = try std.heap.c_allocator.create(uv_mod.c.uv_async_t);
        self.async_handle = uv_mod.Async.init(async_memory, loop, onAsync) catch |err| {
            std.heap.c_allocator.destroy(async_memory);
            return err;
        };
        self.async_handle.?.setData(self);
        const timer_memory = try std.heap.c_allocator.create(uv_mod.c.uv_timer_t);
        self.timer = uv_mod.Timer.init(timer_memory, loop) catch |err| {
            std.heap.c_allocator.destroy(timer_memory);
            return err;
        };
        self.timer.?.setData(self);
        try self.timer.?.start(onTimer, self.config.heartbeat_ms, self.config.heartbeat_ms);
    }

    /// Close every subscriber's stream and free everything. Publishers must
    /// have stopped. Call on the event-loop thread.
    pub fn destroy(self: *Hub) void {
        var channels = self.channels.valueIterator();
        while (channels.next()) |entry| {
            const channel = entry.*;
            for (channel.subscribers.items) |subscriber| {
                if (subscriber.stream) |stream| {
                    stream.detach();
                    stream.close();
                }
                subscriber.reader.deinit(self.allocator);
                self.allocator.destroy(subscriber);
            }
            channel.deinit(self.allocator);
            self.allocator.destroy(channel);
        }
        self.channels.deinit(self.allocator);
        if (self.timer) |timer| timer.closeWith(onTimerClosed);
        if (self.async_handle) |handle| handle.close(onAsyncClosed);
        self.io_backend.deinit();
        // The close callbacks free the handles; they no longer need `self`.
        self.allocator.destroy(self);
    }

    fn io(self: *Hub) std.Io {
        return self.io_backend.io();
    }

    fn lock(self: *Hub) void {
        self.mutex.lockUncancelable(self.io());
    }

    fn unlock(self: *Hub) void {
        self.mutex.unlock(self.io());
    }

    // --- publishing (any thread) --------------------------------------------------

    /// Store an event and wake the loop to deliver it. `data` must be UTF-8.
    pub fn publish(self: *Hub, tenant: []const u8, channel_name: []const u8, event_type: []const u8, data: []const u8) PublishError!void {
        if (!token_mod.validChannel(channel_name)) return error.InvalidChannel;
        if (!validEventType(event_type)) return error.InvalidEventType;
        if (data.len > self.config.max_event_bytes) return error.EventTooLarge;
        if (!std.unicode.utf8ValidateSlice(data)) return error.NotUtf8;
        const json = std.json.validate(self.allocator, data) catch false;
        const owned_type = try self.allocator.dupe(u8, event_type);
        errdefer self.allocator.free(owned_type);
        const owned_data = try self.allocator.dupe(u8, data);
        errdefer self.allocator.free(owned_data);

        self.lock();
        defer self.unlock();
        const channel = try self.channelFor(tenant, channel_name);
        const now = self.config.clock();
        const seq = channel.next_seq;
        const slot = &channel.ring[@intCast(seq % channel.ring.len)];
        if (slot.*) |*old| old.deinit(self.allocator);
        slot.* = .{ .seq = seq, .event_type = owned_type, .data = owned_data, .json = json, .at_ms = now };
        channel.next_seq += 1;
        channel.last_active_ms = now;
        if (channel.subscribers.items.len != 0) {
            channel.dirty = true;
            if (!self.any_dirty) {
                self.any_dirty = true;
                if (self.async_handle) |handle| handle.send() catch {};
            }
        }
    }

    /// The channel, created if needed. Caller holds the lock.
    fn channelFor(self: *Hub, tenant: []const u8, channel_name: []const u8) !*Channel {
        var key_buffer: [160]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buffer, "{s}/{s}", .{ tenant, channel_name }) catch return error.InvalidChannel;
        if (self.channels.get(key)) |existing| return existing;
        if (self.tenantChannels(tenant) >= self.config.max_channels_per_tenant) return error.TooManyChannels;
        const channel = try self.allocator.create(Channel);
        errdefer self.allocator.destroy(channel);
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        const ring = try self.allocator.alloc(?Event, self.config.ring_capacity);
        errdefer self.allocator.free(ring);
        @memset(ring, null);
        channel.* = .{ .key = owned_key, .tenant_len = tenant.len, .ring = ring, .last_active_ms = self.config.clock() };
        try self.channels.put(self.allocator, owned_key, channel);
        return channel;
    }

    fn tenantChannels(self: *Hub, tenant: []const u8) usize {
        var count: usize = 0;
        var channels = self.channels.valueIterator();
        while (channels.next()) |channel| {
            if (std.mem.eql(u8, channel.*.tenant(), tenant)) count += 1;
        }
        return count;
    }

    fn tenantSubscribers(self: *Hub, tenant: []const u8) usize {
        var count: usize = 0;
        var channels = self.channels.valueIterator();
        while (channels.next()) |channel| {
            if (std.mem.eql(u8, channel.*.tenant(), tenant)) count += channel.*.subscribers.items.len;
        }
        return count;
    }

    // --- subscribing (loop thread) ------------------------------------------------

    /// Turn the request into a subscription. The handler must have set the
    /// response status and headers for `protocol`; the stream opens when it
    /// returns.
    pub fn subscribe(self: *Hub, ctx: *context_mod.Context, tenant: []const u8, channel_name: []const u8, protocol: Protocol, from: Start) SubscribeError!void {
        if (!token_mod.validChannel(channel_name)) return error.InvalidChannel;
        self.lock();
        defer self.unlock();
        if (self.tenantSubscribers(tenant) >= self.config.max_subscribers_per_tenant) return error.TooManySubscribers;
        const channel = try self.channelFor(tenant, channel_name);
        const subscriber = try self.allocator.create(Subscriber);
        subscriber.* = .{
            .hub = self,
            .channel = channel,
            .protocol = protocol,
            .next_seq = channel.next_seq,
            .reader = stream_mod.FrameReader.init(self.config.max_client_frame_bytes),
        };
        const oldest = channel.oldestSeq();
        switch (from) {
            .buffered => subscriber.next_seq = oldest,
            .last => |count| subscriber.next_seq = @max(oldest, channel.next_seq -| count),
            .after => |id| {
                if (self.parseId(id)) |seq| {
                    if (seq + 1 < oldest) subscriber.missed = oldest - (seq + 1);
                    subscriber.next_seq = std.math.clamp(seq + 1, oldest, channel.next_seq);
                } else {
                    // An id from another hub instance: send what is left and
                    // say that earlier events may be missing.
                    subscriber.next_seq = oldest;
                    subscriber.missed = 1;
                }
            },
        }
        // Registered in on_open, so a stream that never opens is not reached.
        ctx.openStream(.{ .context = subscriber, .on_open = onOpen, .on_data = onData, .on_close = onClose });
    }

    /// `<epoch>-<seq>` of this hub to the sequence number, else null.
    fn parseId(self: *Hub, id: []const u8) ?u64 {
        const dash = std.mem.findScalar(u8, id, '-') orelse return null;
        if (!std.mem.eql(u8, id[0..dash], self.epoch_text[0..self.epoch_len])) return null;
        return std.fmt.parseInt(u64, id[dash + 1 ..], 10) catch null;
    }

    fn onOpen(raw: *anyopaque, stream: *Stream) void {
        const subscriber: *Subscriber = @ptrCast(@alignCast(raw));
        const self = subscriber.hub;
        self.lock();
        defer self.unlock();
        stream.max_queued_bytes = self.config.max_queued_bytes;
        subscriber.stream = stream;
        subscriber.channel.subscribers.append(self.allocator, subscriber) catch {
            subscriber.stream = null;
            stream.close();
            return;
        };
        if (subscriber.protocol == .sse) self.write(subscriber, "retry: 3000\n\n");
        self.deliver(subscriber);
    }

    fn onClose(raw: *anyopaque, stream: *Stream) void {
        _ = stream;
        const subscriber: *Subscriber = @ptrCast(@alignCast(raw));
        const self = subscriber.hub;
        self.lock();
        const subscribers = &subscriber.channel.subscribers;
        for (subscribers.items, 0..) |item, index| {
            if (item == subscriber) {
                _ = subscribers.swapRemove(index);
                break;
            }
        }
        subscriber.channel.last_active_ms = self.config.clock();
        self.unlock();
        subscriber.reader.deinit(self.allocator);
        self.allocator.destroy(subscriber);
    }

    /// WebSocket control frames. Client messages are not delivered anywhere
    /// yet (ADR-0009, phase 2); SSE clients send nothing.
    fn onData(raw: *anyopaque, stream: *Stream, bytes: []const u8) void {
        const subscriber: *Subscriber = @ptrCast(@alignCast(raw));
        if (subscriber.protocol != .websocket) return;
        const self = subscriber.hub;
        self.lock();
        defer self.unlock();
        subscriber.reader.feed(self.allocator, bytes) catch return self.closeWebSocket(subscriber, 1009);
        while (true) {
            const frame = (subscriber.reader.next() catch |err| return self.closeWebSocket(subscriber, if (err == error.MessageTooLarge) 1009 else 1002)) orelse return;
            switch (frame.opcode) {
                .ping => self.writeFrame(subscriber, .pong, frame.payload),
                .close => {
                    // Echo the status code, then close.
                    self.writeFrame(subscriber, .close, frame.payload[0..@min(frame.payload.len, 2)]);
                    stream.close();
                    return;
                },
                .pong, .text, .binary, .continuation => {},
                _ => return self.closeWebSocket(subscriber, 1002),
            }
        }
    }

    fn closeWebSocket(self: *Hub, subscriber: *Subscriber, code: u16) void {
        var payload: [2]u8 = undefined;
        std.mem.writeInt(u16, &payload, code, .big);
        self.writeFrame(subscriber, .close, &payload);
        if (subscriber.stream) |stream| stream.close();
    }

    // --- delivery (loop thread, lock held) ------------------------------------------

    fn write(self: *Hub, subscriber: *Subscriber, bytes: []const u8) void {
        _ = self;
        const stream = subscriber.stream orelse return;
        stream.write(bytes) catch |err| {
            if (err == error.Backpressure) logger_mod.warn("streams", "subscriber_dropped", "a slow subscriber fell too far behind and was disconnected", .{ .channel = subscriber.channel.key });
            stream.close();
        };
    }

    fn writeFrame(self: *Hub, subscriber: *Subscriber, opcode: stream_mod.Opcode, payload: []const u8) void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        stream_mod.appendFrame(&out, self.allocator, opcode, payload) catch return;
        self.write(subscriber, out.items);
    }

    /// Write every event the subscriber has not seen, as one write.
    fn deliver(self: *Hub, subscriber: *Subscriber) void {
        const stream = subscriber.stream orelse return;
        if (stream.closed) return;
        const channel = subscriber.channel;
        const oldest = channel.oldestSeq();
        if (subscriber.next_seq < oldest) {
            subscriber.missed += oldest - subscriber.next_seq;
            subscriber.next_seq = oldest;
        }
        if (subscriber.missed == 0 and subscriber.next_seq >= channel.next_seq) return;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        self.render(subscriber, &out) catch return stream.close();
        subscriber.missed = 0;
        subscriber.next_seq = channel.next_seq;
        self.write(subscriber, out.items);
    }

    fn render(self: *Hub, subscriber: *Subscriber, out: *std.ArrayList(u8)) !void {
        const allocator = self.allocator;
        const channel = subscriber.channel;
        var message: std.ArrayList(u8) = .empty;
        defer message.deinit(allocator);
        if (subscriber.missed != 0) {
            message.clearRetainingCapacity();
            try message.print(allocator, "{{\"missed\":{d}}}", .{subscriber.missed});
            try self.appendMessage(subscriber, out, null, "_gap", message.items, true);
        }
        var seq = subscriber.next_seq;
        while (seq < channel.next_seq) : (seq += 1) {
            const item = channel.event(seq);
            var id_buffer: [48]u8 = undefined;
            const id = try std.fmt.bufPrint(&id_buffer, "{s}-{d}", .{ self.epoch_text[0..self.epoch_len], item.seq });
            try self.appendMessage(subscriber, out, id, item.event_type, item.data, item.json);
        }
    }

    /// SSE: `id`, `event` (omitted for `message`), `data`. WebSocket: one text
    /// frame `{"id","type","data"}` per event.
    fn appendMessage(self: *Hub, subscriber: *Subscriber, out: *std.ArrayList(u8), id: ?[]const u8, event_type: []const u8, data: []const u8, json: bool) !void {
        const allocator = self.allocator;
        switch (subscriber.protocol) {
            .sse => try stream_mod.appendSseEvent(out, allocator, id, if (std.mem.eql(u8, event_type, "message")) null else event_type, data),
            .websocket => {
                var text: std.Io.Writer.Allocating = .init(allocator);
                defer text.deinit();
                const w = &text.writer;
                writeMessage(w, id, event_type, data, json) catch return error.OutOfMemory;
                try stream_mod.appendFrame(out, allocator, .text, text.written());
            },
        }
    }

    fn onAsync(handle: *uv_mod.Async) void {
        const self = handle.getData(Hub) orelse return;
        self.lock();
        defer self.unlock();
        self.any_dirty = false;
        var channels = self.channels.valueIterator();
        while (channels.next()) |entry| {
            const channel = entry.*;
            if (!channel.dirty) continue;
            channel.dirty = false;
            for (channel.subscribers.items) |subscriber| self.deliver(subscriber);
        }
    }

    /// Heartbeats keep proxies from timing out idle streams and reveal dead
    /// peers; idle channels are dropped.
    fn onTimer(timer: *uv_mod.Timer) void {
        const self = timer.getData(Hub) orelse return;
        self.lock();
        defer self.unlock();
        const now = self.config.clock();
        var idle: std.ArrayList([]const u8) = .empty;
        defer idle.deinit(self.allocator);
        var channels = self.channels.valueIterator();
        while (channels.next()) |entry| {
            const channel = entry.*;
            for (channel.subscribers.items) |subscriber| switch (subscriber.protocol) {
                .sse => self.write(subscriber, ": keepalive\n\n"),
                .websocket => self.writeFrame(subscriber, .ping, ""),
            };
            if (channel.subscribers.items.len == 0 and now - channel.last_active_ms >= self.config.idle_channel_ms) {
                idle.append(self.allocator, channel.key) catch {};
            }
        }
        for (idle.items) |key| {
            const channel = self.channels.fetchRemove(key).?.value;
            channel.deinit(self.allocator);
            self.allocator.destroy(channel);
        }
    }

    fn onAsyncClosed(raw: ?*uv_mod.c.uv_handle_t) callconv(.c) void {
        const handle: *uv_mod.c.uv_async_t = @ptrCast(@alignCast(raw.?));
        std.heap.c_allocator.destroy(handle);
    }

    fn onTimerClosed(raw: ?*uv_mod.c.uv_handle_t) callconv(.c) void {
        const handle: *uv_mod.c.uv_timer_t = @ptrCast(@alignCast(raw.?));
        std.heap.c_allocator.destroy(handle);
    }

    // --- inspection -------------------------------------------------------------------

    /// The tenant's channels; free with `freeChannelInfos`.
    pub fn listChannels(self: *Hub, allocator: std.mem.Allocator, tenant: []const u8) ![]ChannelInfo {
        self.lock();
        defer self.unlock();
        var out: std.ArrayList(ChannelInfo) = .empty;
        errdefer freeChannelInfos(allocator, out.items);
        var channels = self.channels.valueIterator();
        while (channels.next()) |entry| {
            const channel = entry.*;
            if (!std.mem.eql(u8, channel.tenant(), tenant)) continue;
            const has_events = channel.next_seq > 1;
            const name = try allocator.dupe(u8, channel.name());
            errdefer allocator.free(name);
            const last_id = if (has_events) try std.fmt.allocPrint(allocator, "{s}-{d}", .{ self.epoch_text[0..self.epoch_len], channel.next_seq - 1 }) else null;
            errdefer if (last_id) |value| allocator.free(value);
            try out.append(allocator, .{
                .channel = name,
                .subscribers = channel.subscribers.items.len,
                .buffered = @intCast(channel.next_seq - channel.oldestSeq()),
                .last_event_id = last_id,
                .last_event_at_ms = if (has_events) channel.event(channel.next_seq - 1).at_ms else null,
            });
        }
        std.mem.sort(ChannelInfo, out.items, {}, struct {
            fn lessThan(_: void, a: ChannelInfo, b: ChannelInfo) bool {
                return std.mem.lessThan(u8, a.channel, b.channel);
            }
        }.lessThan);
        return out.toOwnedSlice(allocator);
    }
};

fn writeMessage(w: *std.Io.Writer, id: ?[]const u8, event_type: []const u8, data: []const u8, json: bool) std.Io.Writer.Error!void {
    try w.writeAll("{\"id\":");
    try std.json.Stringify.value(id, .{}, w);
    try w.writeAll(",\"type\":");
    try std.json.Stringify.value(event_type, .{}, w);
    try w.writeAll(",\"data\":");
    if (json) try w.writeAll(data) else try std.json.Stringify.value(data, .{}, w);
    try w.writeByte('}');
}

pub fn freeChannelInfos(allocator: std.mem.Allocator, infos: []ChannelInfo) void {
    for (infos) |info| {
        allocator.free(info.channel);
        if (info.last_event_id) |value| allocator.free(value);
    }
    allocator.free(infos);
}

/// Event types become SSE event names: 1-64 of `A-Z a-z 0-9 - _ .`, not
/// starting with `_` (reserved for the hub's own events, such as `_gap`).
pub const validEventType = functions.manifest.validStreamEventType;

/// A stream that records what is written to it.
const TestStream = struct {
    stream: Stream,
    out: std.ArrayList(u8) = .empty,
    close_requests: usize = 0,

    fn init(self: *TestStream) void {
        self.* = .{ .stream = .{ .handler = null, .connection = self, .write_fn = write, .close_fn = close, .queued_fn = queued } };
    }

    fn deinit(self: *TestStream) void {
        self.out.deinit(std.testing.allocator);
    }

    fn write(raw: *anyopaque, bytes: []const u8) stream_mod.WriteError!void {
        const self: *TestStream = @ptrCast(@alignCast(raw));
        try self.out.appendSlice(std.testing.allocator, bytes);
    }

    fn close(raw: *anyopaque) void {
        const self: *TestStream = @ptrCast(@alignCast(raw));
        self.close_requests += 1;
    }

    fn queued(_: *anyopaque) usize {
        return 0;
    }

    /// Subscribe through a request context, then open like the server does.
    fn open(self: *TestStream, hub: *Hub, protocol: Protocol, from: Start) !void {
        const request_mod = @import("../../lib/http/request.zig");
        var ctx = context_mod.Context.init(std.testing.allocator, undefined, request_mod.Request.init(.GET, "/", "/", "", &.{}));
        defer ctx.deinit();
        try hub.subscribe(&ctx, "acme", "metrics", protocol, from);
        const handler = ctx.stream_handler.?;
        self.stream.handler = handler;
        handler.on_open(handler.context, &self.stream);
    }

    /// What the server does once the connection has closed.
    fn finish(self: *TestStream) void {
        const handler = self.stream.handler orelse return;
        handler.on_close(handler.context, &self.stream);
    }
};

fn fixedClock() i64 {
    return 0x1234;
}

test "subscribers get buffered events, resume after an id, and learn about gaps" {
    const hub = try Hub.create(std.testing.allocator, .{ .ring_capacity = 3, .clock = fixedClock });
    defer hub.destroy();
    for (1..6) |index| {
        var data: [16]u8 = undefined;
        try hub.publish("acme", "metrics", "point", try std.fmt.bufPrint(&data, "{{\"v\":{d}}}", .{index}));
    }
    try hub.publish("acme", "metrics", "message", "plain\ntext");

    // Everything buffered: the last three of six.
    var all: TestStream = undefined;
    all.init();
    defer all.deinit();
    try all.open(hub, .sse, .buffered);
    try std.testing.expectEqualStrings(
        "retry: 3000\n\n" ++
            "id: 1234-4\nevent: point\ndata: {\"v\":4}\n\n" ++
            "id: 1234-5\nevent: point\ndata: {\"v\":5}\n\n" ++
            "id: 1234-6\ndata: plain\ndata: text\n\n",
        all.out.items,
    );
    all.finish();

    // Resuming after event 1, of which 2 and 3 have left the ring.
    var behind: TestStream = undefined;
    behind.init();
    defer behind.deinit();
    try behind.open(hub, .sse, .{ .after = "1234-1" });
    try std.testing.expect(std.mem.startsWith(u8, behind.out.items, "retry: 3000\n\nevent: _gap\ndata: {\"missed\":2}\n\nid: 1234-4\n"));
    behind.finish();

    // An id from another hub instance: everything buffered, with a gap notice.
    var stale: TestStream = undefined;
    stale.init();
    defer stale.deinit();
    try stale.open(hub, .websocket, .{ .after = "99-1" });
    var reader_out = stale.out.items;
    // First frame: {"id":null,"type":"_gap","data":{"missed":1}}
    try std.testing.expectEqual(@as(u8, 0x81), reader_out[0]);
    const first_len = reader_out[1];
    try std.testing.expectEqualStrings("{\"id\":null,\"type\":\"_gap\",\"data\":{\"missed\":1}}", reader_out[2 .. 2 + first_len]);
    reader_out = reader_out[2 + first_len ..];
    try std.testing.expectEqualStrings("{\"id\":\"1234-4\",\"type\":\"point\",\"data\":{\"v\":4}}", reader_out[2 .. 2 + reader_out[1]]);

    // Only new events, then a live one written once the loop delivers.
    var live: TestStream = undefined;
    live.init();
    defer live.deinit();
    try live.open(hub, .websocket, .{ .last = 0 });
    try std.testing.expectEqual(@as(usize, 0), live.out.items.len);

    // A ping is answered and a close frame echoed (masked client frames).
    hub.lock();
    const subscriber = hub.channels.get("acme/metrics").?.subscribers.items[1];
    hub.unlock();
    try std.testing.expect(subscriber.stream == &live.stream);
    Hub.onData(subscriber, &live.stream, &.{ 0x89, 0x81, 0, 0, 0, 0, 'x' });
    try std.testing.expectEqualSlices(u8, &.{ 0x8a, 1, 'x' }, live.out.items);
    Hub.onData(subscriber, &live.stream, &.{ 0x88, 0x82, 0, 0, 0, 0, 0x03, 0xe8 });
    try std.testing.expectEqualSlices(u8, &.{ 0x88, 2, 0x03, 0xe8 }, live.out.items[3..]);
    try std.testing.expect(live.stream.closed);
    live.finish();

    const infos = try hub.listChannels(std.testing.allocator, "acme");
    defer freeChannelInfos(std.testing.allocator, infos);
    try std.testing.expectEqual(@as(usize, 1), infos.len);
    try std.testing.expectEqual(@as(usize, 1), infos[0].subscribers);
    try std.testing.expectEqual(@as(usize, 3), infos[0].buffered);
    try std.testing.expectEqualStrings("1234-6", infos[0].last_event_id.?);
    // `stale` is still subscribed; destroy detaches and closes it.
}

test "publishing checks channels, types, sizes and per-tenant limits" {
    const hub = try Hub.create(std.testing.allocator, .{ .max_channels_per_tenant = 1, .max_event_bytes = 8 });
    defer hub.destroy();
    try std.testing.expectError(error.InvalidChannel, hub.publish("acme", "Bad", "point", "1"));
    try std.testing.expectError(error.InvalidEventType, hub.publish("acme", "a", "_gap", "1"));
    try std.testing.expectError(error.InvalidEventType, hub.publish("acme", "a", "bad type", "1"));
    try std.testing.expectError(error.EventTooLarge, hub.publish("acme", "a", "point", "123456789"));
    try std.testing.expectError(error.NotUtf8, hub.publish("acme", "a", "point", "\xff"));
    try hub.publish("acme", "a", "point", "1");
    try std.testing.expectError(error.TooManyChannels, hub.publish("acme", "b", "point", "1"));
    try hub.publish("other", "b", "point", "1");
}
