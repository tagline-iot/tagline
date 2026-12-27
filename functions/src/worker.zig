//! Worker specs (ADR-0008): a long-lived source whose messages are fed to a
//! function in batches.
//!
//! A spec is JSON. `parse` validates it and `canonicalJson` writes the
//! normalized form the registry stores. Unknown fields are rejected.
//!
//! ```json
//! {"function": "ingest",
//!  "source": {"type": "mqtt", "url": "mqtt://broker:1883", "topics": ["sensors/+/telemetry"],
//!             "qos": 1, "client_id": "ingest-1", "keepalive_s": 30, "clean_session": false},
//!  "batch": {"max_messages": 100, "max_wait_ms": 500, "max_bytes": 262144},
//!  "max_pending_batches": 100, "description": "Shown to administrators"}
//! ```
//!
//! A cron worker runs its function on a schedule (see `cron.zig`, UTC). Its
//! batch defaults to one tick, so each run is delivered at once:
//!
//! ```json
//! {"function": "report", "source": {"type": "cron", "schedule": "*/15 * * * *"}}
//! ```

const std = @import("std");
const manifest = @import("manifest.zig");
const cron = @import("cron.zig");

pub const max_topics = 16;
pub const max_topic_bytes = 256;
pub const max_host_bytes = 253;
pub const max_client_id_bytes = 64;

pub const Error = error{
    InvalidSpec,
    InvalidFunction,
    InvalidSource,
    UnsupportedSource,
    InvalidBatch,
    OutOfMemory,
};

pub const Batch = struct {
    max_messages: u32 = 100,
    max_wait_ms: u32 = 500,
    /// Also the largest message accepted; a larger one is dropped.
    max_bytes: u32 = 256 * 1024,

    pub const limit_messages = 1_000;
    pub const limit_wait_ms = 60_000;
    pub const min_bytes = 1024;
    /// Below the runtime's event limit (1 MiB), leaving room for encoding.
    pub const limit_bytes = 512 * 1024;
};

pub const Mqtt = struct {
    host: []const u8,
    port: u16 = 1883,
    topics: []const []const u8,
    qos: u1 = 1,
    /// Null: the runner derives a stable ID from the tenant and worker.
    client_id: ?[]const u8 = null,
    keepalive_s: u16 = 30,
    /// False keeps the broker session (and QoS 1 messages queued for it)
    /// across reconnects.
    clean_session: bool = false,
};

pub const Cron = struct {
    /// Normalized expression.
    schedule: []const u8,
    parsed: cron.Schedule,
};

pub const Source = union(enum) {
    mqtt: Mqtt,
    cron: Cron,

    pub fn typeName(self: Source) []const u8 {
        return @tagName(self);
    }
};

/// A validated spec. Its slices live in the spec's arena.
pub const Spec = struct {
    arena: std.heap.ArenaAllocator,
    function: []const u8,
    source: Source,
    batch: Batch,
    max_pending_batches: u32,
    /// What the worker is for, shown to administrators.
    description: []const u8 = "",

    pub const default_max_pending_batches = 100;
    pub const limit_pending_batches = 10_000;

    pub fn deinit(self: *Spec) void {
        self.arena.deinit();
    }

    /// The normalized JSON form; the caller owns the result.
    pub fn canonicalJson(self: *const Spec, allocator: std.mem.Allocator) Error![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        writeCanonical(self, &out.writer) catch return error.OutOfMemory;
        return out.toOwnedSlice() catch error.OutOfMemory;
    }
};

fn writeCanonical(self: *const Spec, w: *std.Io.Writer) !void {
    try w.writeAll("{\"function\":");
    try std.json.Stringify.value(self.function, .{}, w);
    try w.writeAll(",\"source\":");
    switch (self.source) {
        .mqtt => |mqtt| {
            try w.writeAll("{\"type\":\"mqtt\",\"url\":");
            var url_buffer: [max_host_bytes + 32]u8 = undefined;
            const url = std.fmt.bufPrint(&url_buffer, "mqtt://{s}:{d}", .{ mqtt.host, mqtt.port }) catch unreachable;
            try std.json.Stringify.value(url, .{}, w);
            try w.writeAll(",\"topics\":");
            try std.json.Stringify.value(mqtt.topics, .{}, w);
            try w.print(",\"qos\":{d}", .{mqtt.qos});
            if (mqtt.client_id) |client_id| {
                try w.writeAll(",\"client_id\":");
                try std.json.Stringify.value(client_id, .{}, w);
            }
            try w.print(",\"keepalive_s\":{d},\"clean_session\":{}}}", .{ mqtt.keepalive_s, mqtt.clean_session });
        },
        .cron => |schedule| {
            try w.writeAll("{\"type\":\"cron\",\"schedule\":");
            try std.json.Stringify.value(schedule.schedule, .{}, w);
            try w.writeByte('}');
        },
    }
    try w.print(",\"batch\":{{\"max_messages\":{d},\"max_wait_ms\":{d},\"max_bytes\":{d}}},\"max_pending_batches\":{d}", .{
        self.batch.max_messages, self.batch.max_wait_ms, self.batch.max_bytes, self.max_pending_batches,
    });
    // Only when set, so specs stored before it keep their form.
    if (self.description.len != 0) {
        try w.writeAll(",\"description\":");
        try std.json.Stringify.value(self.description, .{}, w);
    }
    try w.writeByte('}');
}

const RawSource = struct {
    type: []const u8,
    url: ?[]const u8 = null,
    topics: ?[]const []const u8 = null,
    qos: ?u8 = null,
    client_id: ?[]const u8 = null,
    keepalive_s: ?u16 = null,
    clean_session: ?bool = null,
    schedule: ?[]const u8 = null,

    fn hasMqttFields(self: RawSource) bool {
        return self.url != null or self.topics != null or self.qos != null or self.client_id != null or self.keepalive_s != null or self.clean_session != null;
    }
};

const Raw = struct {
    function: []const u8,
    source: RawSource,
    /// Defaults to `Batch{}` for streams and one message for cron.
    batch: ?Batch = null,
    max_pending_batches: u32 = Spec.default_max_pending_batches,
    description: []const u8 = "",
};

/// Validate a spec. Errors name the part that is wrong so an API can
/// report it.
pub fn parse(allocator: std.mem.Allocator, json: []const u8) Error!Spec {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const raw = std.json.parseFromSliceLeaky(Raw, a, json, .{ .ignore_unknown_fields = false, .allocate = .alloc_always }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidSpec,
    };
    if (!manifest.validName(raw.function)) return error.InvalidFunction;
    const is_cron = std.mem.eql(u8, raw.source.type, "cron");
    const batch = raw.batch orelse if (is_cron) Batch{ .max_messages = 1 } else Batch{};
    if (batch.max_messages == 0 or batch.max_messages > Batch.limit_messages) return error.InvalidBatch;
    if (batch.max_wait_ms > Batch.limit_wait_ms) return error.InvalidBatch;
    if (batch.max_bytes < Batch.min_bytes or batch.max_bytes > Batch.limit_bytes) return error.InvalidBatch;
    if (raw.max_pending_batches == 0 or raw.max_pending_batches > Spec.limit_pending_batches) return error.InvalidBatch;
    if (raw.description.len > manifest.max_description_bytes) return error.InvalidSpec;
    const source: Source = if (std.mem.eql(u8, raw.source.type, "mqtt"))
        .{ .mqtt = try parseMqtt(raw.source) }
    else if (is_cron)
        .{ .cron = try parseCron(a, raw.source) }
    else
        return error.UnsupportedSource;
    return .{
        .arena = arena,
        .function = raw.function,
        .source = source,
        .batch = batch,
        .max_pending_batches = raw.max_pending_batches,
        .description = raw.description,
    };
}

fn parseCron(a: std.mem.Allocator, raw: RawSource) Error!Cron {
    if (raw.hasMqttFields()) return error.InvalidSource;
    const expression = raw.schedule orelse return error.InvalidSource;
    var buffer: [cron.max_expression_bytes]u8 = undefined;
    const normalized = cron.normalize(&buffer, expression) catch return error.InvalidSource;
    return .{ .schedule = try a.dupe(u8, normalized), .parsed = cron.parse(normalized) catch unreachable };
}

fn parseMqtt(raw: RawSource) Error!Mqtt {
    if (raw.schedule != null) return error.InvalidSource;
    const url = raw.url orelse return error.InvalidSource;
    const endpoint = try parseUrl(url);
    const topics = raw.topics orelse return error.InvalidSource;
    if (topics.len == 0 or topics.len > max_topics) return error.InvalidSource;
    for (topics, 0..) |topic, index| {
        if (!validTopicFilter(topic)) return error.InvalidSource;
        for (topics[0..index]) |earlier| if (std.mem.eql(u8, earlier, topic)) return error.InvalidSource;
    }
    const qos = raw.qos orelse 1;
    if (qos > 1) return error.InvalidSource;
    if (raw.client_id) |client_id| if (!validClientId(client_id)) return error.InvalidSource;
    const keepalive_s = raw.keepalive_s orelse 30;
    if (keepalive_s < 5 or keepalive_s > 3600) return error.InvalidSource;
    return .{
        .host = endpoint.host,
        .port = endpoint.port,
        .topics = topics,
        .qos = @intCast(qos),
        .client_id = raw.client_id,
        .keepalive_s = keepalive_s,
        .clean_session = raw.clean_session orelse false,
    };
}

const Endpoint = struct { host: []const u8, port: u16 };

/// `mqtt://host[:port]`. `mqtts://` (TLS) is not supported yet.
fn parseUrl(url: []const u8) Error!Endpoint {
    if (std.mem.startsWith(u8, url, "mqtts://")) return error.UnsupportedSource;
    const prefix = "mqtt://";
    if (!std.mem.startsWith(u8, url, prefix)) return error.InvalidSource;
    var rest = url[prefix.len..];
    if (rest.len > 0 and rest[rest.len - 1] == '/') rest = rest[0 .. rest.len - 1];
    var host = rest;
    var port: u16 = 1883;
    if (std.mem.findScalarLast(u8, rest, ':')) |colon| {
        host = rest[0..colon];
        port = std.fmt.parseInt(u16, rest[colon + 1 ..], 10) catch return error.InvalidSource;
        if (port == 0) return error.InvalidSource;
    }
    if (!validHost(host)) return error.InvalidSource;
    return .{ .host = host, .port = port };
}

/// A DNS name or an IPv4 address: letters, digits, `-` and `.`.
fn validHost(host: []const u8) bool {
    if (host.len == 0 or host.len > max_host_bytes) return false;
    for (host) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '.') return false;
    return host[0] != '-' and host[0] != '.';
}

/// An MQTT topic filter: `+` and `#` occupy a whole level, `#` only the last.
pub fn validTopicFilter(topic: []const u8) bool {
    if (topic.len == 0 or topic.len > max_topic_bytes) return false;
    if (!std.unicode.utf8ValidateSlice(topic)) return false;
    var levels = std.mem.splitScalar(u8, topic, '/');
    while (levels.next()) |level| {
        for (level) |byte| if (byte == 0) return false;
        const wildcard = std.mem.findAny(u8, level, "+#") != null;
        if (!wildcard) continue;
        if (level.len != 1) return false;
        if (level[0] == '#' and levels.peek() != null) return false;
    }
    return true;
}

fn validClientId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_client_id_bytes) return false;
    for (id) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.' and byte != '/') return false;
    return true;
}

test "defaults fill in and canonical JSON round-trips" {
    var spec = try parse(std.testing.allocator,
        \\{"function":"ingest","source":{"type":"mqtt","url":"mqtt://broker.local","topics":["a/+/b","c/#"]}}
    );
    defer spec.deinit();
    try std.testing.expectEqualStrings("broker.local", spec.source.mqtt.host);
    try std.testing.expectEqual(@as(u16, 1883), spec.source.mqtt.port);
    try std.testing.expectEqual(@as(u1, 1), spec.source.mqtt.qos);
    try std.testing.expectEqual(@as(u32, 100), spec.batch.max_messages);
    const canonical = try spec.canonicalJson(std.testing.allocator);
    defer std.testing.allocator.free(canonical);
    try std.testing.expectEqualStrings(
        \\{"function":"ingest","source":{"type":"mqtt","url":"mqtt://broker.local:1883","topics":["a/+/b","c/#"],"qos":1,"keepalive_s":30,"clean_session":false},"batch":{"max_messages":100,"max_wait_ms":500,"max_bytes":262144},"max_pending_batches":100}
    , canonical);
    var again = try parse(std.testing.allocator, canonical);
    defer again.deinit();
    const second = try again.canonicalJson(std.testing.allocator);
    defer std.testing.allocator.free(second);
    try std.testing.expectEqualStrings(canonical, second);
}

test "a description survives canonical JSON" {
    const a = std.testing.allocator;
    var spec = try parse(a, "{\"function\":\"f\",\"description\":\"Nightly \\\"report\\\"\",\"source\":{\"type\":\"cron\",\"schedule\":\"@daily\"}}");
    defer spec.deinit();
    const canonical = try spec.canonicalJson(a);
    defer a.free(canonical);
    var again = try parse(a, canonical);
    defer again.deinit();
    try std.testing.expectEqualStrings("Nightly \"report\"", again.description);
    try std.testing.expectError(error.InvalidSpec, parse(a, "{\"function\":\"f\",\"description\":\"" ++ @as([1025]u8, @splat('x')) ++ "\",\"source\":{\"type\":\"cron\",\"schedule\":\"@daily\"}}"));
}

test "invalid specs are rejected with the failing part" {
    const a = std.testing.allocator;
    const mqtt = "\"source\":{\"type\":\"mqtt\",\"url\":\"mqtt://h:1883\",\"topics\":[\"t\"]}";
    try std.testing.expectError(error.InvalidSpec, parse(a, "{}"));
    try std.testing.expectError(error.InvalidSpec, parse(a, "{\"function\":\"f\"," ++ mqtt ++ ",\"extra\":1}"));
    try std.testing.expectError(error.InvalidFunction, parse(a, "{\"function\":\"Bad\"," ++ mqtt ++ "}"));
    try std.testing.expectError(error.UnsupportedSource, parse(a, "{\"function\":\"f\",\"source\":{\"type\":\"kafka\"}}"));
    try std.testing.expectError(error.UnsupportedSource, parse(a, "{\"function\":\"f\",\"source\":{\"type\":\"mqtt\",\"url\":\"mqtts://h\",\"topics\":[\"t\"]}}"));
    try std.testing.expectError(error.InvalidSource, parse(a, "{\"function\":\"f\",\"source\":{\"type\":\"mqtt\",\"url\":\"http://h\",\"topics\":[\"t\"]}}"));
    try std.testing.expectError(error.InvalidSource, parse(a, "{\"function\":\"f\",\"source\":{\"type\":\"mqtt\",\"url\":\"mqtt://h:0\",\"topics\":[\"t\"]}}"));
    try std.testing.expectError(error.InvalidSource, parse(a, "{\"function\":\"f\",\"source\":{\"type\":\"mqtt\",\"url\":\"mqtt://h\",\"topics\":[]}}"));
    try std.testing.expectError(error.InvalidSource, parse(a, "{\"function\":\"f\",\"source\":{\"type\":\"mqtt\",\"url\":\"mqtt://h\",\"topics\":[\"a/#/b\"]}}"));
    try std.testing.expectError(error.InvalidSource, parse(a, "{\"function\":\"f\",\"source\":{\"type\":\"mqtt\",\"url\":\"mqtt://h\",\"topics\":[\"a+\"]}}"));
    try std.testing.expectError(error.InvalidSource, parse(a, "{\"function\":\"f\",\"source\":{\"type\":\"mqtt\",\"url\":\"mqtt://h\",\"topics\":[\"t\"],\"qos\":2}}"));
    try std.testing.expectError(error.InvalidBatch, parse(a, "{\"function\":\"f\"," ++ mqtt ++ ",\"batch\":{\"max_messages\":0}}"));
    try std.testing.expectError(error.InvalidBatch, parse(a, "{\"function\":\"f\"," ++ mqtt ++ ",\"batch\":{\"max_bytes\":10}}"));
    try std.testing.expectError(error.InvalidBatch, parse(a, "{\"function\":\"f\"," ++ mqtt ++ ",\"max_pending_batches\":0}"));
}

test "cron specs normalize their schedule and default to one tick per batch" {
    var spec = try parse(std.testing.allocator, "{\"function\":\"report\",\"source\":{\"type\":\"cron\",\"schedule\":\" */15  * * * MON \"}}");
    defer spec.deinit();
    try std.testing.expectEqualStrings("*/15 * * * mon", spec.source.cron.schedule);
    try std.testing.expectEqual(@as(u32, 1), spec.batch.max_messages);
    const canonical = try spec.canonicalJson(std.testing.allocator);
    defer std.testing.allocator.free(canonical);
    try std.testing.expectEqualStrings(
        \\{"function":"report","source":{"type":"cron","schedule":"*/15 * * * mon"},"batch":{"max_messages":1,"max_wait_ms":500,"max_bytes":262144},"max_pending_batches":100}
    , canonical);
    var again = try parse(std.testing.allocator, canonical);
    defer again.deinit();
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidSource, parse(a, "{\"function\":\"f\",\"source\":{\"type\":\"cron\"}}"));
    try std.testing.expectError(error.InvalidSource, parse(a, "{\"function\":\"f\",\"source\":{\"type\":\"cron\",\"schedule\":\"0 0 30 2 *\"}}"));
    try std.testing.expectError(error.InvalidSource, parse(a, "{\"function\":\"f\",\"source\":{\"type\":\"cron\",\"schedule\":\"@hourly\",\"url\":\"mqtt://h\"}}"));
    try std.testing.expectError(error.InvalidSource, parse(a, "{\"function\":\"f\",\"source\":{\"type\":\"mqtt\",\"url\":\"mqtt://h\",\"topics\":[\"t\"],\"schedule\":\"@hourly\"}}"));
}

test "topic filters follow MQTT wildcard rules" {
    try std.testing.expect(validTopicFilter("#"));
    try std.testing.expect(validTopicFilter("a/+/c"));
    try std.testing.expect(validTopicFilter("+/+"));
    try std.testing.expect(validTopicFilter("a/#"));
    try std.testing.expect(!validTopicFilter("a/#/c"));
    try std.testing.expect(!validTopicFilter("a/b#"));
    try std.testing.expect(!validTopicFilter(""));
}
