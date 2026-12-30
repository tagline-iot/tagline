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
//! A tenant keeps at most `max_channels_per_tenant` channels. A new one past
//! that takes the place of the channel nobody watches that has been quiet
//! longest. Should that channel come back, its numbers go on after every
//! number a dropped channel used, so an old id is recognised as well.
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
//!
//! Client messages: text messages a WebSocket client sends (allowed by its
//! token), and every subscriber's connect and disconnect, go to the `sink`,
//! which invokes the functions listening on the channel. Each subscriber has
//! a connection id; functions answer one subscriber by publishing to
//! `stream:<channel>@<connection id>`, which is delivered without an id and
//! not buffered. Problems are reported to the client as `_error` events
//! `{"code","message"}`.

const std = @import("std");
const os = @import("os");
const functions = @import("functions");

const logger_mod = @import("../../lib/logger.zig");
const time_mod = @import("../../lib/time.zig");
const uv_mod = @import("uv");
const context_mod = @import("../../lib/http/context.zig");
const stream_mod = @import("../../lib/http/stream.zig");
const token_mod = @import("token.zig");

const Stream = stream_mod.Stream;

pub const Config = struct {
    ring_capacity: u32 = 256,
    max_event_bytes: usize = 64 * 1024,
    /// A channel per user or device is common, and each user has a
    /// connection, so by default there is a channel for each of them.
    max_channels_per_tenant: usize = 256,
    max_subscribers_per_tenant: usize = 256,
    heartbeat_ms: u64 = 15_000,
    max_queued_bytes: usize = 1024 * 1024,
    /// Largest message (and frame) a WebSocket client may send.
    max_client_message_bytes: usize = 16 * 1024,
    /// Client messages per connection: a steady rate and a burst.
    messages_per_second: u32 = 10,
    message_burst: u32 = 20,
    /// Replies to single connections waiting for the loop, per channel.
    max_pending_direct: usize = 1024,
    /// Channels with no subscribers and no events for this long are dropped.
    idle_channel_ms: i64 = 60 * 60_000,
    clock: *const fn () i64 = time_mod.milliTimestamp,
};

pub const Protocol = enum { sse, websocket };

pub const PublishError = error{ InvalidChannel, InvalidEventType, EventTooLarge, TooManyChannels, NotUtf8, OutOfMemory };
pub const SubscribeError = error{ InvalidChannel, TooManySubscribers, TooManyChannels, OutOfMemory };

pub const ClientEventKind = functions.manifest.StreamEventKind;

/// Something a subscriber did, for the functions listening on its channel.
/// Borrowed for the duration of `Sink.deliver`.
pub const ClientEvent = struct {
    tenant: []const u8,
    channel: []const u8,
    connection_id: []const u8,
    kind: ClientEventKind,
    /// The message text, for `message`.
    message: ?[]const u8 = null,
    /// Whether `message` is JSON.
    json: bool = false,
    at_ms: i64,
};

pub const SinkResult = enum { accepted, no_listener, failed };

/// Receives client events on the loop thread.
pub const Sink = struct {
    context: *anyopaque,
    deliver: *const fn (context: *anyopaque, event: ClientEvent) SinkResult,
};

pub const connection_id_len = 16;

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

/// An event for one connection, waiting for the loop.
const Direct = struct {
    connection_id: [connection_id_len]u8,
    event: Event,
};

const Channel = struct {
    /// `tenant/channel`.
    key: []u8,
    tenant_len: usize,
    ring: []?Event,
    /// The number of its first event.
    first_seq: u64,
    next_seq: u64,
    subscribers: std.ArrayList(*Subscriber) = .empty,
    /// Subscriptions whose stream has not opened yet.
    opening: usize = 0,
    direct: std.ArrayList(Direct) = .empty,
    last_active_ms: i64,
    dirty: bool = false,

    fn tenant(self: *const Channel) []const u8 {
        return self.key[0..self.tenant_len];
    }

    fn name(self: *const Channel) []const u8 {
        return self.key[self.tenant_len + 1 ..];
    }

    fn oldestSeq(self: *const Channel) u64 {
        return @max(self.first_seq, self.next_seq -| self.ring.len);
    }

    fn event(self: *Channel, seq: u64) *Event {
        return &self.ring[@intCast(seq % self.ring.len)].?;
    }

    /// A subscriber is connected, or about to be: `subscribe` ran, but the
    /// stream has not opened.
    fn watched(self: *const Channel) bool {
        return self.subscribers.items.len != 0 or self.opening != 0;
    }

    fn deinit(self: *Channel, allocator: std.mem.Allocator) void {
        for (self.ring) |*slot| if (slot.*) |*item| item.deinit(allocator);
        allocator.free(self.ring);
        self.subscribers.deinit(allocator);
        for (self.direct.items) |*item| item.event.deinit(allocator);
        self.direct.deinit(allocator);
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
    /// Counted in `Channel.opening`.
    opening: bool = true,
    reader: stream_mod.FrameReader,
    connection_id: [connection_id_len]u8,
    /// The client may send messages.
    can_send: bool,
    /// Rate limit: messages available now, refilled over time.
    allowance: f64,
    refilled_at_ms: i64,
    /// A fragmented message being reassembled.
    fragments: std.ArrayList(u8) = .empty,
    fragment_opcode: ?stream_mod.Opcode = null,

    fn deinit(self: *Subscriber, allocator: std.mem.Allocator) void {
        self.reader.deinit(allocator);
        self.fragments.deinit(allocator);
        allocator.destroy(self);
    }

    /// The stream opened, or never will. Caller holds the lock.
    fn opened(self: *Subscriber) void {
        if (self.opening) self.channel.opening -= 1;
        self.opening = false;
    }

    /// Take one message from the rate allowance, if there is one.
    fn takeAllowance(self: *Subscriber, config: Config, now_ms: i64) bool {
        const elapsed: f64 = @floatFromInt(@max(0, now_ms - self.refilled_at_ms));
        const burst: f64 = @floatFromInt(config.message_burst);
        self.allowance = @min(burst, self.allowance + elapsed * @as(f64, @floatFromInt(config.messages_per_second)) / 1000.0);
        self.refilled_at_ms = now_ms;
        if (self.allowance < 1) return false;
        self.allowance -= 1;
        return true;
    }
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
    /// Where a new channel's numbers start: after those of every channel
    /// that was dropped.
    first_seq: u64 = 1,
    async_handle: ?uv_mod.Async = null,
    timer: ?uv_mod.Timer = null,
    /// Where client messages and connects go; null drops them.
    sink: ?Sink = null,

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
        self.async_handle = try uv_mod.Async.create(std.heap.c_allocator, loop, onAsync);
        self.async_handle.?.setData(self);
        self.timer = try uv_mod.Timer.create(std.heap.c_allocator, loop);
        self.timer.?.setData(self);
        self.timer.?.start(onTimer, self.config.heartbeat_ms, self.config.heartbeat_ms);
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
                subscriber.deinit(self.allocator);
            }
            channel.deinit(self.allocator);
            self.allocator.destroy(channel);
        }
        self.channels.deinit(self.allocator);
        if (self.timer) |timer| timer.destroy();
        if (self.async_handle) |handle| handle.destroy();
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
                if (self.async_handle) |handle| handle.send();
            }
        }
    }

    /// Queue an event for one connection of a channel; dropped if that
    /// connection is gone by the time the loop delivers it.
    pub fn publishTo(self: *Hub, tenant: []const u8, channel_name: []const u8, connection_id: []const u8, event_type: []const u8, data: []const u8) PublishError!void {
        if (!token_mod.validChannel(channel_name)) return error.InvalidChannel;
        if (!validEventType(event_type)) return error.InvalidEventType;
        if (data.len > self.config.max_event_bytes) return error.EventTooLarge;
        if (!std.unicode.utf8ValidateSlice(data)) return error.NotUtf8;
        // Not an id this hub hands out: nobody to deliver to.
        if (connection_id.len != connection_id_len) return;
        const json = std.json.validate(self.allocator, data) catch false;

        self.lock();
        defer self.unlock();
        var key_buffer: [160]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buffer, "{s}/{s}", .{ tenant, channel_name }) catch return error.InvalidChannel;
        const channel = self.channels.get(key) orelse return;
        if (channel.direct.items.len >= self.config.max_pending_direct) return;
        const owned_type = try self.allocator.dupe(u8, event_type);
        errdefer self.allocator.free(owned_type);
        const owned_data = try self.allocator.dupe(u8, data);
        errdefer self.allocator.free(owned_data);
        try channel.direct.append(self.allocator, .{
            .connection_id = connection_id[0..connection_id_len].*,
            .event = .{ .seq = 0, .event_type = owned_type, .data = owned_data, .json = json, .at_ms = self.config.clock() },
        });
        channel.dirty = true;
        if (!self.any_dirty) {
            self.any_dirty = true;
            if (self.async_handle) |handle| handle.send();
        }
    }

    /// The channel, created if needed. Caller holds the lock.
    fn channelFor(self: *Hub, tenant: []const u8, channel_name: []const u8) !*Channel {
        var key_buffer: [160]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buffer, "{s}/{s}", .{ tenant, channel_name }) catch return error.InvalidChannel;
        if (self.channels.get(key)) |existing| return existing;
        if (self.tenantChannels(tenant) >= self.config.max_channels_per_tenant and !self.dropQuietest(tenant)) return error.TooManyChannels;
        const channel = try self.allocator.create(Channel);
        errdefer self.allocator.destroy(channel);
        const owned_key = try self.allocator.dupe(u8, key);
        errdefer self.allocator.free(owned_key);
        const ring = try self.allocator.alloc(?Event, self.config.ring_capacity);
        errdefer self.allocator.free(ring);
        @memset(ring, null);
        channel.* = .{ .key = owned_key, .tenant_len = tenant.len, .ring = ring, .first_seq = self.first_seq, .next_seq = self.first_seq, .last_active_ms = self.config.clock() };
        try self.channels.put(self.allocator, owned_key, channel);
        return channel;
    }

    /// Drop the channel of the tenant that nobody watches and that has been
    /// quiet longest; false when each has a subscriber. Caller holds the lock.
    fn dropQuietest(self: *Hub, tenant: []const u8) bool {
        var quietest: ?*Channel = null;
        var channels = self.channels.valueIterator();
        while (channels.next()) |entry| {
            const channel = entry.*;
            if (channel.watched() or !std.mem.eql(u8, channel.tenant(), tenant)) continue;
            if (quietest == null or channel.last_active_ms < quietest.?.last_active_ms) quietest = channel;
        }
        self.drop(quietest orelse return false);
        return true;
    }

    /// Caller holds the lock; the channel is not watched.
    fn drop(self: *Hub, channel: *Channel) void {
        self.first_seq = @max(self.first_seq, channel.next_seq);
        _ = self.channels.remove(channel.key);
        channel.deinit(self.allocator);
        self.allocator.destroy(channel);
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
    /// `can_send` lets a WebSocket client send messages to functions.
    pub fn subscribe(self: *Hub, ctx: *context_mod.Context, tenant: []const u8, channel_name: []const u8, protocol: Protocol, from: Start, can_send: bool) SubscribeError!void {
        if (!token_mod.validChannel(channel_name)) return error.InvalidChannel;
        self.lock();
        defer self.unlock();
        if (self.tenantSubscribers(tenant) >= self.config.max_subscribers_per_tenant) return error.TooManySubscribers;
        const channel = try self.channelFor(tenant, channel_name);
        const subscriber = try self.allocator.create(Subscriber);
        var random: [connection_id_len / 2]u8 = undefined;
        os.randomBytes(&random);
        subscriber.* = .{
            .hub = self,
            .channel = channel,
            .protocol = protocol,
            .next_seq = channel.next_seq,
            .reader = stream_mod.FrameReader.init(self.config.max_client_message_bytes),
            .connection_id = std.fmt.bytesToHex(random, .lower),
            .can_send = can_send and protocol == .websocket,
            .allowance = @floatFromInt(self.config.message_burst),
            .refilled_at_ms = self.config.clock(),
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
        // Registered in on_open, so a stream that never opens is not reached;
        // until then the channel must not be dropped by a publisher.
        channel.opening += 1;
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
        {
            self.lock();
            defer self.unlock();
            stream.max_queued_bytes = self.config.max_queued_bytes;
            subscriber.opened();
            subscriber.stream = stream;
            subscriber.channel.subscribers.append(self.allocator, subscriber) catch {
                subscriber.stream = null;
                stream.close();
                return;
            };
            if (subscriber.protocol == .sse) self.write(subscriber, "retry: 3000\n\n");
            self.deliver(subscriber);
        }
        _ = self.dispatch(subscriber, .connect, null, false);
    }

    /// Hand a client event to the sink, without the lock: the sink writes
    /// to the tenant database. Loop thread.
    fn dispatch(self: *Hub, subscriber: *Subscriber, kind: ClientEventKind, message: ?[]const u8, json: bool) SinkResult {
        const sink = self.sink orelse return .no_listener;
        const channel = subscriber.channel;
        return sink.deliver(sink.context, .{
            .tenant = channel.tenant(),
            .channel = channel.name(),
            .connection_id = &subscriber.connection_id,
            .kind = kind,
            .message = message,
            .json = json,
            .at_ms = self.config.clock(),
        });
    }

    fn onClose(raw: *anyopaque, stream: *Stream) void {
        _ = stream;
        const subscriber: *Subscriber = @ptrCast(@alignCast(raw));
        const self = subscriber.hub;
        const channel = subscriber.channel;
        {
            self.lock();
            defer self.unlock();
            subscriber.opened();
            for (channel.subscribers.items, 0..) |item, index| {
                if (item == subscriber) {
                    _ = channel.subscribers.swapRemove(index);
                    break;
                }
            }
            channel.last_active_ms = self.config.clock();
            // Keeps the channel while the sink is told.
            channel.opening += 1;
        }
        // A stream that never opened never connected. The sink is told after
        // the subscriber is gone, so whoever hears of it no longer counts it.
        if (subscriber.stream != null) _ = self.dispatch(subscriber, .disconnect, null, false);
        {
            self.lock();
            defer self.unlock();
            channel.opening -= 1;
        }
        subscriber.deinit(self.allocator);
    }

    /// WebSocket frames from the client: control frames are answered here;
    /// complete text messages go to the sink. SSE clients send nothing.
    fn onData(raw: *anyopaque, stream: *Stream, bytes: []const u8) void {
        const subscriber: *Subscriber = @ptrCast(@alignCast(raw));
        if (subscriber.protocol != .websocket) return;
        const self = subscriber.hub;
        var messages: std.ArrayList([]u8) = .empty;
        defer {
            for (messages.items) |message| self.allocator.free(message);
            messages.deinit(self.allocator);
        }
        {
            self.lock();
            defer self.unlock();
            self.readFrames(subscriber, stream, bytes, &messages);
        }
        for (messages.items) |message| {
            const json = std.json.validate(self.allocator, message) catch false;
            const result = self.dispatch(subscriber, .message, message, json);
            if (result == .accepted) continue;
            self.lock();
            defer self.unlock();
            switch (result) {
                .accepted => unreachable,
                .no_listener => self.sendError(subscriber, "no-listener", "no function handles messages on this channel"),
                .failed => self.sendError(subscriber, "unavailable", "the message could not be queued; retry later"),
            }
        }
    }

    /// Decode frames, answer control frames, and collect complete messages
    /// the client may send. Lock held.
    fn readFrames(self: *Hub, subscriber: *Subscriber, stream: *Stream, bytes: []const u8, messages: *std.ArrayList([]u8)) void {
        subscriber.reader.feed(self.allocator, bytes) catch return self.closeWebSocket(subscriber, 1009);
        while (!stream.closed) {
            const frame = (subscriber.reader.next() catch |err| return self.closeWebSocket(subscriber, if (err == error.MessageTooLarge) 1009 else 1002)) orelse return;
            switch (frame.opcode) {
                .ping => self.writeFrame(subscriber, .pong, frame.payload),
                .pong => {},
                .close => {
                    // Echo the status code, then close.
                    self.writeFrame(subscriber, .close, frame.payload[0..@min(frame.payload.len, 2)]);
                    stream.close();
                    return;
                },
                .text, .binary, .continuation => {
                    // Reassemble fragments; a new data frame may not start
                    // inside a fragmented message, nor a continuation outside one.
                    const opcode = if (frame.opcode == .continuation) subscriber.fragment_opcode orelse return self.closeWebSocket(subscriber, 1002) else blk: {
                        if (subscriber.fragment_opcode != null) return self.closeWebSocket(subscriber, 1002);
                        break :blk frame.opcode;
                    };
                    if (subscriber.fragments.items.len + frame.payload.len > self.config.max_client_message_bytes) return self.closeWebSocket(subscriber, 1009);
                    subscriber.fragments.appendSlice(self.allocator, frame.payload) catch return self.closeWebSocket(subscriber, 1011);
                    if (!frame.fin) {
                        subscriber.fragment_opcode = opcode;
                        continue;
                    }
                    subscriber.fragment_opcode = null;
                    defer subscriber.fragments.clearRetainingCapacity();
                    if (opcode == .binary) {
                        self.sendError(subscriber, "unsupported", "send text messages (JSON or UTF-8)");
                        continue;
                    }
                    if (!std.unicode.utf8ValidateSlice(subscriber.fragments.items)) return self.closeWebSocket(subscriber, 1007);
                    if (!subscriber.can_send) {
                        self.sendError(subscriber, "send-denied", "this connection may not send messages; use a token issued with send");
                        continue;
                    }
                    if (!subscriber.takeAllowance(self.config, self.config.clock())) {
                        self.sendError(subscriber, "rate-limited", "too many messages; slow down");
                        continue;
                    }
                    const message = self.allocator.dupe(u8, subscriber.fragments.items) catch return self.closeWebSocket(subscriber, 1011);
                    messages.append(self.allocator, message) catch {
                        self.allocator.free(message);
                        return self.closeWebSocket(subscriber, 1011);
                    };
                },
                _ => return self.closeWebSocket(subscriber, 1002),
            }
        }
    }

    /// An `_error` event for this subscriber only. Lock held.
    fn sendError(self: *Hub, subscriber: *Subscriber, code: []const u8, message: []const u8) void {
        var body: std.Io.Writer.Allocating = .init(self.allocator);
        defer body.deinit();
        std.json.Stringify.value(.{ .code = code, .message = message }, .{}, &body.writer) catch return;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        self.appendMessage(subscriber, &out, null, "_error", body.written(), true) catch return;
        self.write(subscriber, out.items);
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

    /// Events for single connections; those whose connection has gone are
    /// dropped. Lock held.
    fn deliverDirect(self: *Hub, channel: *Channel) void {
        defer {
            for (channel.direct.items) |*item| item.event.deinit(self.allocator);
            channel.direct.clearRetainingCapacity();
        }
        for (channel.direct.items) |*item| {
            for (channel.subscribers.items) |subscriber| {
                if (!std.mem.eql(u8, &subscriber.connection_id, &item.connection_id)) continue;
                var out: std.ArrayList(u8) = .empty;
                defer out.deinit(self.allocator);
                self.appendMessage(subscriber, &out, null, item.event.event_type, item.event.data, item.event.json) catch break;
                self.write(subscriber, out.items);
                break;
            }
        }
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
            self.deliverDirect(channel);
        }
    }

    /// Heartbeats keep proxies from timing out idle streams and reveal dead
    /// peers; idle channels are dropped.
    fn onTimer(timer: *uv_mod.Timer) void {
        const self = timer.getData(Hub) orelse return;
        self.lock();
        defer self.unlock();
        const now = self.config.clock();
        var idle: std.ArrayList(*Channel) = .empty;
        defer idle.deinit(self.allocator);
        var channels = self.channels.valueIterator();
        while (channels.next()) |entry| {
            const channel = entry.*;
            for (channel.subscribers.items) |subscriber| switch (subscriber.protocol) {
                .sse => self.write(subscriber, ": keepalive\n\n"),
                .websocket => self.writeFrame(subscriber, .ping, ""),
            };
            if (!channel.watched() and now - channel.last_active_ms >= self.config.idle_channel_ms) {
                // Out of memory, the channel stays until a later heartbeat.
                idle.append(self.allocator, channel) catch |err| switch (err) {
                    error.OutOfMemory => {},
                };
            }
        }
        for (idle.items) |channel| self.drop(channel);
    }

    // --- inspection -------------------------------------------------------------------

    /// The number of open streams of each of the tenant's channels that has
    /// any and that `pattern` covers (a name, or `<prefix>*`), as a JSON
    /// object. Any thread; the caller owns the text.
    pub fn subscribersJson(self: *Hub, allocator: std.mem.Allocator, tenant: []const u8, pattern: []const u8) error{OutOfMemory}![]u8 {
        const prefix = std.mem.endsWith(u8, pattern, "*");
        const text = if (prefix) pattern[0 .. pattern.len - 1] else pattern;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.append(allocator, '{');
        self.lock();
        defer self.unlock();
        var channels = self.channels.valueIterator();
        while (channels.next()) |entry| {
            const channel = entry.*;
            const count = channel.subscribers.items.len;
            if (count == 0 or !std.mem.eql(u8, channel.tenant(), tenant)) continue;
            const name = channel.name();
            if (!(if (prefix) std.mem.startsWith(u8, name, text) else std.mem.eql(u8, name, text))) continue;
            // Channel names need no escaping.
            try out.print(allocator, "{s}\"{s}\":{d}", .{ if (out.items.len > 1) "," else "", name, count });
        }
        try out.append(allocator, '}');
        return out.toOwnedSlice(allocator);
    }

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
            const has_events = channel.next_seq > channel.first_seq;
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
        return self.openWith(hub, protocol, from, true);
    }

    fn openWith(self: *TestStream, hub: *Hub, protocol: Protocol, from: Start, can_send: bool) !void {
        return self.openAs(hub, "metrics", protocol, from, can_send);
    }

    fn openChannel(self: *TestStream, hub: *Hub, channel: []const u8, protocol: Protocol, from: Start) !void {
        return self.openAs(hub, channel, protocol, from, true);
    }

    fn openAs(self: *TestStream, hub: *Hub, channel: []const u8, protocol: Protocol, from: Start, can_send: bool) !void {
        var ctx = context_mod.Context.init(std.testing.allocator, undefined, request_mod.Request.init(.GET, "/", "/", "", &.{}));
        defer ctx.deinit();
        try hub.subscribe(&ctx, "acme", channel, protocol, from, can_send);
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
    try hub.publish("other", "b", "point", "1");
}

var test_clock_ms: std.atomic.Value(i64) = .init(0x1234);

fn steppingClock() i64 {
    return test_clock_ms.fetchAdd(1, .monotonic);
}

test "a new channel takes the place of the quietest one nobody watches" {
    test_clock_ms.store(0x1234, .monotonic);
    const hub = try Hub.create(std.testing.allocator, .{ .max_channels_per_tenant = 2, .clock = steppingClock });
    defer hub.destroy();
    var watching: TestStream = undefined;
    watching.init();
    defer watching.deinit();
    try watching.open(hub, .sse, .buffered);
    for (0..5) |_| try hub.publish("acme", "player-1", "x", "1");
    try hub.publish("other", "player-1", "x", "1");
    try hub.publish("acme", "player-2", "x", "1");
    try std.testing.expect(hub.channels.get("acme/player-1") == null);
    try std.testing.expect(hub.channels.get("acme/metrics") != null);
    try std.testing.expect(hub.channels.get("other/player-1") != null);

    // Back again, its numbers go on: an id from before is not mistaken for
    // one of the new events, which start over.
    try hub.publish("acme", "player-1", "x", "1");
    const back = hub.channels.get("acme/player-1").?;
    try std.testing.expect(back.first_seq >= 6);
    try std.testing.expectEqual(back.first_seq, back.oldestSeq());
    const infos = try hub.listChannels(std.testing.allocator, "acme");
    defer freeChannelInfos(std.testing.allocator, infos);
    try std.testing.expectEqual(@as(usize, 1), infos[1].buffered);

    // When every channel is watched, there is no room.
    watching.finish();
    var first: TestStream = undefined;
    first.init();
    defer first.deinit();
    try first.openChannel(hub, "a", .sse, .buffered);
    var second: TestStream = undefined;
    second.init();
    defer second.deinit();
    try second.openChannel(hub, "b", .sse, .buffered);
    try std.testing.expectError(error.TooManyChannels, hub.publish("acme", "c", "x", "1"));
}

test "a page that reconnects to a channel that was dropped learns that it missed events" {
    test_clock_ms.store(0x1234, .monotonic);
    const hub = try Hub.create(std.testing.allocator, .{ .max_channels_per_tenant = 1, .clock = steppingClock });
    defer hub.destroy();
    for (0..3) |_| try hub.publish("acme", "metrics", "x", "1");
    // Seen up to 2; then another channel pushes this one out, and it comes
    // back with one new event.
    try hub.publish("acme", "elsewhere", "x", "1");
    try hub.publish("acme", "metrics", "x", "2");
    const epoch = hub.epoch_text[0..hub.epoch_len];
    var id: [32]u8 = undefined;
    var page: TestStream = undefined;
    page.init();
    defer page.deinit();
    try page.open(hub, .sse, .{ .after = try std.fmt.bufPrint(&id, "{s}-2", .{epoch}) });
    try std.testing.expect(std.mem.indexOf(u8, page.out.items, "event: _gap") != null);
    try std.testing.expect(std.mem.endsWith(u8, page.out.items, "event: x\ndata: 2\n\n"));
}

/// Records client events and answers with a fixed result.
const TestSink = struct {
    result: SinkResult = .accepted,
    events: std.ArrayList([]u8) = .empty,

    fn sink(self: *TestSink) Sink {
        return .{ .context = self, .deliver = deliver };
    }

    fn deliver(raw: *anyopaque, event: ClientEvent) SinkResult {
        const self: *TestSink = @ptrCast(@alignCast(raw));
        const line = std.fmt.allocPrint(std.testing.allocator, "{s}/{s} {s} {s} json={}", .{ event.tenant, event.channel, @tagName(event.kind), event.message orelse "-", event.json }) catch unreachable;
        self.events.append(std.testing.allocator, line) catch unreachable;
        return self.result;
    }

    fn deinit(self: *TestSink) void {
        for (self.events.items) |line| std.testing.allocator.free(line);
        self.events.deinit(std.testing.allocator);
    }
};

/// A masked client frame.
fn clientFrame(buffer: []u8, first_byte: u8, payload: []const u8) []const u8 {
    buffer[0] = first_byte;
    buffer[1] = 0x80 | @as(u8, @intCast(payload.len));
    @memcpy(buffer[2..6], &[_]u8{ 1, 2, 3, 4 });
    for (payload, 0..) |byte, index| buffer[6 + index] = byte ^ @as(u8, @intCast(index % 4 + 1));
    return buffer[0 .. 6 + payload.len];
}

/// The text of each server frame in `bytes`.
fn serverTexts(allocator: std.mem.Allocator, bytes: []const u8) ![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var rest = bytes;
    while (rest.len >= 2) {
        const len = rest[1];
        try out.append(allocator, rest[2 .. 2 + len]);
        rest = rest[2 + len ..];
    }
    return out.toOwnedSlice(allocator);
}

/// What `subscribersJson` said when each client event arrived.
const Counting = struct {
    hub: *Hub,
    seen: std.ArrayList(u8) = .empty,

    fn deliver(raw: *anyopaque, event: ClientEvent) SinkResult {
        const self: *Counting = @ptrCast(@alignCast(raw));
        const json = self.hub.subscribersJson(std.testing.allocator, event.tenant, "player-*") catch unreachable;
        defer std.testing.allocator.free(json);
        self.seen.print(std.testing.allocator, "{s} {s}\n", .{ @tagName(event.kind), json }) catch unreachable;
        return .accepted;
    }
};

test "subscribers are counted per channel, and are gone when their disconnect is told" {
    const hub = try Hub.create(std.testing.allocator, .{ .clock = fixedClock });
    defer hub.destroy();
    var counting: Counting = .{ .hub = hub };
    defer counting.seen.deinit(std.testing.allocator);
    hub.sink = .{ .context = &counting, .deliver = Counting.deliver };

    var streams: [3]TestStream = undefined;
    for (&streams) |*stream| stream.init();
    defer for (&streams) |*stream| stream.deinit();
    try streams[0].openChannel(hub, "player-ann", .sse, .buffered);
    try streams[1].openChannel(hub, "player-ann", .sse, .buffered);
    try streams[2].openChannel(hub, "world", .sse, .buffered);
    // A channel with events and nobody watching is not listed.
    try hub.publish("acme", "player-ben", "point", "1");
    streams[0].finish();
    streams[1].finish();
    try std.testing.expectEqualStrings(
        \\connect {"player-ann":1}
        \\connect {"player-ann":2}
        \\connect {"player-ann":2}
        \\disconnect {"player-ann":1}
        \\disconnect {}
        \\
    , counting.seen.items);
    for ([_][3][]const u8{
        .{ "acme", "world", "{\"world\":1}" },
        .{ "acme", "wor*", "{\"world\":1}" },
        .{ "acme", "wor", "{}" },
        .{ "globex", "world", "{}" },
    }) |case| {
        const json = try hub.subscribersJson(std.testing.allocator, case[0], case[1]);
        defer std.testing.allocator.free(json);
        try std.testing.expectEqualStrings(case[2], json);
    }
    streams[2].finish();
}

test "client messages reach the sink within limits, and replies reach one connection" {
    const hub = try Hub.create(std.testing.allocator, .{ .message_burst = 3, .messages_per_second = 0, .clock = fixedClock });
    defer hub.destroy();
    var sink: TestSink = .{};
    defer sink.deinit();
    hub.sink = sink.sink();

    var client: TestStream = undefined;
    client.init();
    defer client.deinit();
    try client.open(hub, .websocket, .buffered);
    var other: TestStream = undefined;
    other.init();
    defer other.deinit();
    try other.openWith(hub, .websocket, .buffered, false);
    try std.testing.expectEqual(@as(usize, 2), sink.events.items.len);
    try std.testing.expectEqualStrings("acme/metrics connect - json=false", sink.events.items[0]);

    hub.lock();
    const subscriber = hub.channels.get("acme/metrics").?.subscribers.items[0];
    const denied = hub.channels.get("acme/metrics").?.subscribers.items[1];
    hub.unlock();
    var buffer: [64]u8 = undefined;

    // A JSON message, then one in two fragments with a ping between them.
    Hub.onData(subscriber, &client.stream, clientFrame(&buffer, 0x81, "{\"range\":\"1h\"}"));
    var fragmented: std.ArrayList(u8) = .empty;
    defer fragmented.deinit(std.testing.allocator);
    try fragmented.appendSlice(std.testing.allocator, clientFrame(&buffer, 0x01, "hel"));
    try fragmented.appendSlice(std.testing.allocator, clientFrame(&buffer, 0x89, ""));
    try fragmented.appendSlice(std.testing.allocator, clientFrame(&buffer, 0x80, "lo"));
    Hub.onData(subscriber, &client.stream, fragmented.items);
    try std.testing.expectEqualStrings("acme/metrics message {\"range\":\"1h\"} json=true", sink.events.items[2]);
    try std.testing.expectEqualStrings("acme/metrics message hello json=false", sink.events.items[3]);
    try std.testing.expectEqualSlices(u8, &.{ 0x8a, 0 }, client.out.items); // the pong

    // Binary is refused, the third message spends the burst, the fourth is limited.
    client.out.clearRetainingCapacity();
    Hub.onData(subscriber, &client.stream, clientFrame(&buffer, 0x82, "x"));
    sink.result = .no_listener;
    Hub.onData(subscriber, &client.stream, clientFrame(&buffer, 0x81, "3"));
    Hub.onData(subscriber, &client.stream, clientFrame(&buffer, 0x81, "4"));
    const texts = try serverTexts(std.testing.allocator, client.out.items);
    defer std.testing.allocator.free(texts);
    try std.testing.expectEqual(@as(usize, 3), texts.len);
    try std.testing.expect(std.mem.find(u8, texts[0], "\"code\":\"unsupported\"") != null);
    try std.testing.expect(std.mem.find(u8, texts[1], "\"code\":\"no-listener\"") != null);
    try std.testing.expect(std.mem.find(u8, texts[2], "\"code\":\"rate-limited\"") != null);
    try std.testing.expectEqual(@as(usize, 5), sink.events.items.len);

    // A connection without send permission.
    Hub.onData(denied, &other.stream, clientFrame(&buffer, 0x81, "hi"));
    try std.testing.expect(std.mem.find(u8, other.out.items, "\"code\":\"send-denied\"") != null);
    try std.testing.expectEqual(@as(usize, 5), sink.events.items.len);

    // A reply to the first connection only; an unknown id is dropped.
    client.out.clearRetainingCapacity();
    other.out.clearRetainingCapacity();
    try hub.publishTo("acme", "metrics", &subscriber.connection_id, "range", "{\"ok\":true}");
    try hub.publishTo("acme", "metrics", "0000000000000000", "range", "{}");
    try hub.publishTo("acme", "absent", &subscriber.connection_id, "range", "{}");
    hub.lock();
    hub.deliverDirect(hub.channels.get("acme/metrics").?);
    hub.unlock();
    try std.testing.expectEqualStrings("{\"id\":null,\"type\":\"range\",\"data\":{\"ok\":true}}", client.out.items[2..]);
    try std.testing.expectEqual(@as(usize, 0), other.out.items.len);

    // Disconnects are reported too.
    client.finish();
    try std.testing.expectEqualStrings("acme/metrics disconnect - json=false", sink.events.items[5]);
}

// Stream events from a function through the tenant outbox to a subscriber.
const request_mod = @import("../../lib/http/request.zig");
const fn_support = @import("../functions/test/support.zig");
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
    var fixture: fn_support.Fixture = undefined;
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
    var fixture: fn_support.Fixture = undefined;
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
    var fixture: fn_support.Fixture = undefined;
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
