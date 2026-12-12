//! Function manifests: what a deployed function may do and how it runs.
//!
//! A manifest is JSON. `parse` validates it and `canonicalJson` writes the
//! normalized form that the registry stores, so a stored manifest always
//! parses again. Unknown fields are rejected: the ADR's mqtt and document
//! triggers, and document grants, are not implemented yet and must not be
//! silently ignored.

const std = @import("std");
const runtime = @import("runtime.zig");

pub const max_name_bytes = 64;
pub const max_destination_bytes = 128;
pub const max_publish_grants = 32;
pub const max_triggers = 16;
pub const function_destination_prefix = "function:";

pub const Error = error{
    InvalidManifest,
    InvalidHandler,
    InvalidLimits,
    InvalidTrigger,
    UnsupportedTrigger,
    InvalidGrant,
    OutOfMemory,
};

pub const Trigger = union(enum) {
    http,
    schedule: struct { every_seconds: u32 },
};

pub const Limits = struct {
    memory_mb: u32 = 16,
    cpu_ms: u32 = 100,
    timeout_ms: u32 = 5_000,
    concurrency: u32 = 4,

    pub const max_memory_mb = 256;
    pub const max_cpu_ms = 60_000;
    pub const max_timeout_ms = 60_000;
    pub const max_concurrency = 64;
};

/// A validated manifest. Its slices live in the manifest's arena.
pub const Manifest = struct {
    arena: std.heap.ArenaAllocator,
    handler: []const u8,
    limits: Limits,
    triggers: []const Trigger,
    kv_read: bool,
    kv_write: bool,
    publish: []const []const u8,

    pub fn deinit(self: *Manifest) void {
        self.arena.deinit();
    }

    pub fn hasHttpTrigger(self: *const Manifest) bool {
        for (self.triggers) |trigger| if (trigger == .http) return true;
        return false;
    }

    pub fn runtimeLimits(self: *const Manifest) runtime.Limits {
        return .{
            .memory_bytes = @as(usize, self.limits.memory_mb) * 1024 * 1024,
            .cpu_time_ns = @as(u64, self.limits.cpu_ms) * std.time.ns_per_ms,
            .timeout_ns = @as(u64, self.limits.timeout_ms) * std.time.ns_per_ms,
        };
    }

    pub fn grants(self: *const Manifest) runtime.Grants {
        return .{ .kv_read = self.kv_read, .kv_write = self.kv_write, .publish = self.publish };
    }

    /// The normalized JSON form; the caller owns the result.
    pub fn canonicalJson(self: *const Manifest, allocator: std.mem.Allocator) Error![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const w = &out.writer;
        writeCanonical(self, w) catch return error.OutOfMemory;
        return out.toOwnedSlice() catch error.OutOfMemory;
    }
};

fn writeCanonical(self: *const Manifest, w: *std.Io.Writer) !void {
    try w.writeAll("{\"handler\":");
    try std.json.Stringify.value(self.handler, .{}, w);
    try w.print(",\"limits\":{{\"memory_mb\":{d},\"cpu_ms\":{d},\"timeout_ms\":{d},\"concurrency\":{d}}}", .{
        self.limits.memory_mb, self.limits.cpu_ms, self.limits.timeout_ms, self.limits.concurrency,
    });
    try w.writeAll(",\"triggers\":[");
    for (self.triggers, 0..) |trigger, index| {
        if (index != 0) try w.writeByte(',');
        switch (trigger) {
            .http => try w.writeAll("{\"type\":\"http\"}"),
            .schedule => |schedule| try w.print("{{\"type\":\"schedule\",\"every_seconds\":{d}}}", .{schedule.every_seconds}),
        }
    }
    try w.print("],\"grants\":{{\"kv\":{{\"read\":{},\"write\":{}}},\"publish\":", .{ self.kv_read, self.kv_write });
    try std.json.Stringify.value(self.publish, .{}, w);
    try w.writeAll("}}");
}

const RawTrigger = struct {
    type: []const u8,
    every_seconds: ?u32 = null,
};

const RawKvGrant = struct {
    read: bool = false,
    write: bool = false,
};

const RawGrants = struct {
    kv: RawKvGrant = .{},
    publish: []const []const u8 = &.{},
};

const Raw = struct {
    handler: []const u8 = "handler",
    limits: Limits = .{},
    /// Omitted means an HTTP trigger only.
    triggers: ?[]const RawTrigger = null,
    grants: RawGrants = .{},
};

/// Validate a manifest. Errors name the part that is wrong so a deploy API
/// can report it.
pub fn parse(allocator: std.mem.Allocator, json: []const u8) Error!Manifest {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const raw = std.json.parseFromSliceLeaky(Raw, a, json, .{ .ignore_unknown_fields = false, .allocate = .alloc_always }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidManifest,
    };

    if (!validIdentifier(raw.handler)) return error.InvalidHandler;
    const limits = raw.limits;
    if (limits.memory_mb == 0 or limits.memory_mb > Limits.max_memory_mb) return error.InvalidLimits;
    if (limits.cpu_ms == 0 or limits.cpu_ms > Limits.max_cpu_ms) return error.InvalidLimits;
    if (limits.timeout_ms == 0 or limits.timeout_ms > Limits.max_timeout_ms) return error.InvalidLimits;
    if (limits.concurrency == 0 or limits.concurrency > Limits.max_concurrency) return error.InvalidLimits;

    const raw_triggers = raw.triggers orelse &[_]RawTrigger{.{ .type = "http" }};
    if (raw_triggers.len > max_triggers) return error.InvalidTrigger;
    const triggers = try a.alloc(Trigger, raw_triggers.len);
    var http_seen = false;
    for (raw_triggers, triggers) |raw_trigger, *trigger| {
        if (std.mem.eql(u8, raw_trigger.type, "http")) {
            if (raw_trigger.every_seconds != null or http_seen) return error.InvalidTrigger;
            http_seen = true;
            trigger.* = .http;
        } else if (std.mem.eql(u8, raw_trigger.type, "schedule")) {
            const every = raw_trigger.every_seconds orelse return error.InvalidTrigger;
            if (every == 0 or every > 7 * 24 * 3600) return error.InvalidTrigger;
            trigger.* = .{ .schedule = .{ .every_seconds = every } };
        } else if (std.mem.eql(u8, raw_trigger.type, "mqtt") or std.mem.eql(u8, raw_trigger.type, "document")) {
            return error.UnsupportedTrigger;
        } else return error.InvalidTrigger;
    }

    const publish = raw.grants.publish;
    if (publish.len > max_publish_grants) return error.InvalidGrant;
    for (publish, 0..) |destination, index| {
        if (!validDestination(destination)) return error.InvalidGrant;
        for (publish[0..index]) |earlier| if (std.mem.eql(u8, earlier, destination)) return error.InvalidGrant;
    }

    return .{
        .arena = arena,
        .handler = raw.handler,
        .limits = limits,
        .triggers = triggers,
        .kv_read = raw.grants.kv.read or raw.grants.kv.write,
        .kv_write = raw.grants.kv.write,
        .publish = publish,
    };
}

/// Function and tenant names: lowercase ASCII letters, digits, `-` and `_`,
/// starting with a letter or digit, at most 64 bytes. They appear in URLs,
/// outbox destinations, and tenant database file names.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    if (!std.ascii.isLower(name[0]) and !std.ascii.isDigit(name[0])) return false;
    for (name) |byte| {
        if (!std.ascii.isLower(byte) and !std.ascii.isDigit(byte) and byte != '-' and byte != '_') return false;
    }
    return true;
}

/// An outbox destination a function may publish to. `function:<name>`
/// destinations invoke another function of the same tenant.
pub fn validDestination(destination: []const u8) bool {
    if (destination.len == 0 or destination.len > max_destination_bytes) return false;
    for (destination) |byte| if (byte <= ' ' or byte >= 0x7f) return false;
    if (functionTarget(destination)) |target| return validName(target);
    return true;
}

/// The function a `function:<name>` destination names, or null.
pub fn functionTarget(destination: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, destination, function_destination_prefix)) return null;
    return destination[function_destination_prefix.len..];
}

fn validIdentifier(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name, 0..) |byte, index| {
        const ok = std.ascii.isAlphabetic(byte) or byte == '_' or byte == '$' or (index != 0 and std.ascii.isDigit(byte));
        if (!ok) return false;
    }
    return true;
}

test "defaults give an HTTP-only function with no grants" {
    var manifest = try parse(std.testing.allocator, "{}");
    defer manifest.deinit();
    try std.testing.expectEqualStrings("handler", manifest.handler);
    try std.testing.expect(manifest.hasHttpTrigger());
    try std.testing.expect(!manifest.kv_read and !manifest.kv_write);
    try std.testing.expectEqual(@as(u64, 5_000 * std.time.ns_per_ms), manifest.runtimeLimits().timeout_ns);
}

test "canonical JSON round-trips" {
    const source =
        \\{"handler":"run","limits":{"memory_mb":8,"cpu_ms":50,"timeout_ms":2000,"concurrency":2},
        \\ "triggers":[{"type":"schedule","every_seconds":60}],
        \\ "grants":{"kv":{"write":true},"publish":["alerts","function:audit"]}}
    ;
    var manifest = try parse(std.testing.allocator, source);
    defer manifest.deinit();
    try std.testing.expect(manifest.kv_read);
    try std.testing.expect(!manifest.hasHttpTrigger());
    const canonical = try manifest.canonicalJson(std.testing.allocator);
    defer std.testing.allocator.free(canonical);
    var again = try parse(std.testing.allocator, canonical);
    defer again.deinit();
    const second = try again.canonicalJson(std.testing.allocator);
    defer std.testing.allocator.free(second);
    try std.testing.expectEqualStrings(canonical, second);
    try std.testing.expectEqual(@as(u32, 60), again.triggers[0].schedule.every_seconds);
    try std.testing.expectEqualStrings("function:audit", again.publish[1]);
}

test "invalid manifests are rejected with the failing part" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidManifest, parse(a, "{\"unknown\":1}"));
    try std.testing.expectError(error.InvalidManifest, parse(a, "not json"));
    try std.testing.expectError(error.InvalidHandler, parse(a, "{\"handler\":\"1bad\"}"));
    try std.testing.expectError(error.InvalidLimits, parse(a, "{\"limits\":{\"timeout_ms\":0}}"));
    try std.testing.expectError(error.InvalidLimits, parse(a, "{\"limits\":{\"memory_mb\":1024}}"));
    try std.testing.expectError(error.UnsupportedTrigger, parse(a, "{\"triggers\":[{\"type\":\"mqtt\"}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"schedule\"}]}"));
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"publish\":[\"a b\"]}}"));
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"publish\":[\"x\",\"x\"]}}"));
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"publish\":[\"function:Bad\"]}}"));
}

test "names are restricted to URL- and file-safe characters" {
    try std.testing.expect(validName("hello-world_2"));
    try std.testing.expect(!validName(""));
    try std.testing.expect(!validName("Hello"));
    try std.testing.expect(!validName("../x"));
    try std.testing.expect(!validName("-x"));
}
