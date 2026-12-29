//! Function manifests: what a deployed function may do and how it runs.
//!
//! A manifest is JSON. `parse` validates it and `canonicalJson` writes the
//! normalized form that the registry stores, so a stored manifest always
//! parses again. Unknown fields are rejected, and the ADR's mqtt trigger is
//! refused as unsupported rather than silently ignored.
//!
//! ```json
//! {"handler": "handler", "description": "Shown to administrators",
//!  "limits": {"memory_mb": 16, "cpu_ms": 100, "timeout_ms": 5000, "concurrency": 4},
//!  "triggers": [{"type": "http", "event": "request", "auth": "none"},
//!               {"type": "schedule", "every_seconds": 60},
//!               {"type": "document", "collection": "devices", "ops": ["create", "update"]},
//!               {"type": "document", "collection": "settings", "id": "global"},
//!               {"type": "document", "collection": "devices", "id_prefix": "sensor-"},
//!               {"type": "stream", "channel": "metrics", "events": ["message", "connect"]}],
//!  "grants": {"kv": {"read": true, "write": true},
//!             "documents": {"devices": ["read", "write"], "alerts": ["write"]},
//!             "publish": ["alerts-webhook", "function:audit"],
//!             "secrets": ["jwt-key"],
//!             "workflows": ["orders"],
//!             "jwks": ["https://idp.example/.well-known/jwks.json"]}}
//! ```

const std = @import("std");
const kvstore = @import("kvstore");
const runtime = @import("runtime.zig");

pub const max_name_bytes = 64;
pub const max_description_bytes = 1024;
pub const max_destination_bytes = 128;
pub const max_publish_grants = 32;
pub const max_triggers = 16;
pub const max_collection_grants = 32;
pub const max_secret_grants = 32;
pub const max_workflow_grants = 32;
pub const max_key_set_grants = 8;
pub const max_key_set_url_bytes = 512;
pub const function_destination_prefix = "function:";
/// Events for `stream:<channel>` go to the stream hub (ADR-0009).
pub const stream_destination_prefix = "stream:";
/// Steps of workflow runs (ADR-0016). Reserved: only the server queues them.
pub const workflow_destination_prefix = "workflow:";
/// The nullify and cascade work a delete leaves (ADR-0015,
/// `kvstore.documents.link_actions_destination`). Reserved: an event there
/// changes documents with no grant check, so only the store queues them.
pub const links_destination_prefix = "links:";
pub const max_stream_event_bytes = 64 * 1024;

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
    http: HttpTrigger,
    schedule: struct { every_seconds: u32 },
    /// Invoke the function for each committed change to the collection.
    document: DocumentTrigger,
    /// Invoke the function for messages WebSocket clients send on a stream
    /// channel, and optionally when clients connect or disconnect (ADR-0009).
    stream: StreamTrigger,
};

/// How `/fn/<tenant>/<name>` reaches the function.
pub const HttpTrigger = struct {
    pub const Event = enum {
        /// The JSON request body is the event; only `POST /fn/<tenant>/<name>`.
        body,
        /// The event describes the whole request (method, sub-path, query,
        /// headers, cookies, raw body); any method and sub-path.
        request,
    };
    pub const Auth = enum {
        /// Callers need the admin credentials.
        admin,
        /// Anyone may call; the function checks credentials itself.
        none,
    };
    event: Event = .body,
    auth: Auth = .admin,
};

pub const StreamEventKind = enum { message, connect, disconnect };

pub const StreamTrigger = struct {
    /// A channel name, `<prefix>*` for every channel whose name starts with
    /// the prefix, or `*` for every channel.
    channel: []const u8,
    message: bool = true,
    connect: bool = false,
    disconnect: bool = false,

    pub fn matches(self: StreamTrigger, channel: []const u8, kind: StreamEventKind) bool {
        const covered = if (std.mem.endsWith(u8, self.channel, "*"))
            std.mem.startsWith(u8, channel, self.channel[0 .. self.channel.len - 1])
        else
            std.mem.eql(u8, self.channel, channel);
        if (!covered) return false;
        return switch (kind) {
            .message => self.message,
            .connect => self.connect,
            .disconnect => self.disconnect,
        };
    }
};

pub const DocumentTrigger = struct {
    /// A collection name, or `*` for every collection.
    collection: []const u8,
    /// Only the document with this id. Not with `*` or `id_prefix`.
    id: ?[]const u8 = null,
    /// Only documents whose id starts with this. Not with `*` or `id`.
    id_prefix: ?[]const u8 = null,
    create: bool = true,
    update: bool = true,
    delete: bool = true,

    pub fn matches(self: DocumentTrigger, collection: []const u8, id: []const u8, op: kvstore.documents.ChangeOp) bool {
        if (!std.mem.eql(u8, self.collection, "*") and !std.mem.eql(u8, self.collection, collection)) return false;
        if (self.id) |wanted| if (!std.mem.eql(u8, wanted, id)) return false;
        if (self.id_prefix) |prefix| if (!std.mem.startsWith(u8, id, prefix)) return false;
        return switch (op) {
            .create => self.create,
            .update => self.update,
            .delete => self.delete,
        };
    }

    /// A copy whose strings `allocator` owns; release it with `free`.
    pub fn dupe(self: DocumentTrigger, allocator: std.mem.Allocator) error{OutOfMemory}!DocumentTrigger {
        var owned = self;
        owned.collection = try allocator.dupe(u8, self.collection);
        errdefer allocator.free(owned.collection);
        owned.id = if (self.id) |id| try allocator.dupe(u8, id) else null;
        errdefer if (owned.id) |id| allocator.free(id);
        owned.id_prefix = if (self.id_prefix) |prefix| try allocator.dupe(u8, prefix) else null;
        return owned;
    }

    pub fn free(self: DocumentTrigger, allocator: std.mem.Allocator) void {
        allocator.free(self.collection);
        if (self.id) |id| allocator.free(id);
        if (self.id_prefix) |prefix| allocator.free(prefix);
    }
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
    /// What the function is for, shown to administrators.
    description: []const u8 = "",
    limits: Limits,
    triggers: []const Trigger,
    kv_read: bool,
    kv_write: bool,
    publish: []const []const u8,
    documents: []const runtime.CollectionGrant,
    /// Tenant secrets `tagline:secrets` may read.
    secrets: []const []const u8 = &.{},
    /// JWKS URLs `jwt.verify` may fetch keys from.
    key_sets: []const []const u8 = &.{},
    /// Workflows `tagline:workflow` may start runs of (ADR-0016).
    workflows: []const []const u8 = &.{},
    /// Lines below this level are dropped in the runtime (ADR-0012).
    log_level: runtime.LogLevel = .info,
    /// Keep a redacted copy of each event with its invocation record, for
    /// `tagline-fn replay` (ADR-0012 Replay).
    capture_events: bool = false,

    pub fn deinit(self: *Manifest) void {
        self.arena.deinit();
    }

    pub fn hasHttpTrigger(self: *const Manifest) bool {
        return self.httpTrigger() != null;
    }

    pub fn httpTrigger(self: *const Manifest) ?HttpTrigger {
        for (self.triggers) |trigger| switch (trigger) {
            .http => |http| return http,
            else => {},
        };
        return null;
    }

    pub fn runtimeLimits(self: *const Manifest) runtime.Limits {
        return .{
            .memory_bytes = @as(usize, self.limits.memory_mb) * 1024 * 1024,
            .cpu_time_ns = @as(u64, self.limits.cpu_ms) * std.time.ns_per_ms,
            .timeout_ns = @as(u64, self.limits.timeout_ms) * std.time.ns_per_ms,
            .min_log_level = @backingInt(self.log_level),
        };
    }

    pub fn grants(self: *const Manifest) runtime.Grants {
        return .{
            .kv_read = self.kv_read,
            .kv_write = self.kv_write,
            .publish = self.publish,
            .documents = self.documents,
            .secrets = self.secrets,
            .key_sets = self.key_sets,
            .workflows = self.workflows,
        };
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
    // Only when set, so manifests deployed before it keep their form.
    if (self.description.len != 0) {
        try w.writeAll(",\"description\":");
        try std.json.Stringify.value(self.description, .{}, w);
    }
    if (self.log_level != .info) try w.print(",\"log_level\":\"{s}\"", .{@tagName(self.log_level)});
    if (self.capture_events) try w.writeAll(",\"debug\":{\"capture_events\":true}");
    try w.writeAll(",\"triggers\":[");
    for (self.triggers, 0..) |trigger, index| {
        if (index != 0) try w.writeByte(',');
        switch (trigger) {
            .http => |http| {
                try w.writeAll("{\"type\":\"http\"");
                if (http.event != .body) try w.print(",\"event\":\"{s}\"", .{@tagName(http.event)});
                if (http.auth != .admin) try w.print(",\"auth\":\"{s}\"", .{@tagName(http.auth)});
                try w.writeByte('}');
            },
            .schedule => |schedule| try w.print("{{\"type\":\"schedule\",\"every_seconds\":{d}}}", .{schedule.every_seconds}),
            .document => |document| {
                try w.writeAll("{\"type\":\"document\",\"collection\":");
                try std.json.Stringify.value(document.collection, .{}, w);
                if (document.id) |id| {
                    try w.writeAll(",\"id\":");
                    try std.json.Stringify.value(id, .{}, w);
                }
                if (document.id_prefix) |prefix| {
                    try w.writeAll(",\"id_prefix\":");
                    try std.json.Stringify.value(prefix, .{}, w);
                }
                try w.writeAll(",\"ops\":[");
                var first = true;
                inline for (.{ "create", "update", "delete" }) |name| {
                    if (@field(document, name)) {
                        if (!first) try w.writeByte(',');
                        first = false;
                        try w.writeAll("\"" ++ name ++ "\"");
                    }
                }
                try w.writeAll("]}");
            },
            .stream => |stream| {
                try w.writeAll("{\"type\":\"stream\",\"channel\":");
                try std.json.Stringify.value(stream.channel, .{}, w);
                try w.writeAll(",\"events\":[");
                var first = true;
                inline for (.{ "message", "connect", "disconnect" }) |name| {
                    if (@field(stream, name)) {
                        if (!first) try w.writeByte(',');
                        first = false;
                        try w.writeAll("\"" ++ name ++ "\"");
                    }
                }
                try w.writeAll("]}");
            },
        }
    }
    try w.print("],\"grants\":{{\"kv\":{{\"read\":{},\"write\":{}}},\"documents\":{{", .{ self.kv_read, self.kv_write });
    for (self.documents, 0..) |grant, index| {
        if (index != 0) try w.writeByte(',');
        try std.json.Stringify.value(grant.collection, .{}, w);
        try w.writeAll(if (grant.read and grant.write) ":[\"read\",\"write\"]" else if (grant.write) ":[\"write\"]" else ":[\"read\"]");
    }
    try w.writeAll("},\"publish\":");
    try std.json.Stringify.value(self.publish, .{}, w);
    if (self.secrets.len != 0) {
        try w.writeAll(",\"secrets\":");
        try std.json.Stringify.value(self.secrets, .{}, w);
    }
    if (self.key_sets.len != 0) {
        try w.writeAll(",\"jwks\":");
        try std.json.Stringify.value(self.key_sets, .{}, w);
    }
    if (self.workflows.len != 0) {
        try w.writeAll(",\"workflows\":");
        try std.json.Stringify.value(self.workflows, .{}, w);
    }
    try w.writeAll("}}");
}

const RawTrigger = struct {
    type: []const u8,
    every_seconds: ?u32 = null,
    collection: ?[]const u8 = null,
    id: ?[]const u8 = null,
    id_prefix: ?[]const u8 = null,
    ops: ?[]const []const u8 = null,
    channel: ?[]const u8 = null,
    events: ?[]const []const u8 = null,
    event: ?[]const u8 = null,
    auth: ?[]const u8 = null,
};

const RawKvGrant = struct {
    read: bool = false,
    write: bool = false,
};

const RawGrants = struct {
    kv: RawKvGrant = .{},
    /// Collection name (or `*`) to a list of `read` and `write`.
    documents: std.json.ArrayHashMap([]const []const u8) = .{},
    publish: []const []const u8 = &.{},
    secrets: []const []const u8 = &.{},
    jwks: []const []const u8 = &.{},
    workflows: []const []const u8 = &.{},
};

const RawDebug = struct {
    capture_events: bool = false,
};

const Raw = struct {
    handler: []const u8 = "handler",
    description: []const u8 = "",
    limits: Limits = .{},
    log_level: runtime.LogLevel = .info,
    debug: RawDebug = .{},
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
    if (raw.description.len > max_description_bytes) return error.InvalidManifest;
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
        const has_document_fields = raw_trigger.collection != null or raw_trigger.ops != null or
            raw_trigger.id != null or raw_trigger.id_prefix != null;
        const has_stream_fields = raw_trigger.channel != null or raw_trigger.events != null;
        if (std.mem.eql(u8, raw_trigger.type, "stream")) {
            if (raw_trigger.every_seconds != null or has_document_fields) return error.InvalidTrigger;
            trigger.* = .{ .stream = try parseStreamTrigger(raw_trigger) };
            continue;
        }
        if (has_stream_fields) return error.InvalidTrigger;
        const has_http_fields = raw_trigger.event != null or raw_trigger.auth != null;
        if (std.mem.eql(u8, raw_trigger.type, "http")) {
            if (raw_trigger.every_seconds != null or has_document_fields or http_seen) return error.InvalidTrigger;
            http_seen = true;
            var http = HttpTrigger{};
            if (raw_trigger.event) |value| http.event = std.meta.stringToEnum(HttpTrigger.Event, value) orelse return error.InvalidTrigger;
            if (raw_trigger.auth) |value| http.auth = std.meta.stringToEnum(HttpTrigger.Auth, value) orelse return error.InvalidTrigger;
            trigger.* = .{ .http = http };
            continue;
        }
        if (has_http_fields) return error.InvalidTrigger;
        if (std.mem.eql(u8, raw_trigger.type, "schedule")) {
            if (has_document_fields) return error.InvalidTrigger;
            const every = raw_trigger.every_seconds orelse return error.InvalidTrigger;
            if (every == 0 or every > 7 * 24 * 3600) return error.InvalidTrigger;
            trigger.* = .{ .schedule = .{ .every_seconds = every } };
        } else if (std.mem.eql(u8, raw_trigger.type, "document")) {
            if (raw_trigger.every_seconds != null) return error.InvalidTrigger;
            trigger.* = .{ .document = try parseDocumentTrigger(raw_trigger) };
        } else if (std.mem.eql(u8, raw_trigger.type, "mqtt")) {
            return error.UnsupportedTrigger;
        } else return error.InvalidTrigger;
    }

    const publish = raw.grants.publish;
    if (publish.len > max_publish_grants) return error.InvalidGrant;
    for (publish, 0..) |destination, index| {
        if (!validPublishGrant(destination)) return error.InvalidGrant;
        for (publish[0..index]) |earlier| if (std.mem.eql(u8, earlier, destination)) return error.InvalidGrant;
    }

    const document_grants = try parseDocumentGrants(a, raw.grants.documents);

    const secrets = raw.grants.secrets;
    if (secrets.len > max_secret_grants) return error.InvalidGrant;
    for (secrets, 0..) |name, index| {
        if (!runtime.validSecretName(name)) return error.InvalidGrant;
        for (secrets[0..index]) |earlier| if (std.mem.eql(u8, earlier, name)) return error.InvalidGrant;
    }
    const key_sets = raw.grants.jwks;
    if (key_sets.len > max_key_set_grants) return error.InvalidGrant;
    for (key_sets, 0..) |url, index| {
        if (!validKeySetUrl(url)) return error.InvalidGrant;
        for (key_sets[0..index]) |earlier| if (std.mem.eql(u8, earlier, url)) return error.InvalidGrant;
    }
    const workflows = raw.grants.workflows;
    if (workflows.len > max_workflow_grants) return error.InvalidGrant;
    for (workflows, 0..) |name, index| {
        if (!validName(name)) return error.InvalidGrant;
        for (workflows[0..index]) |earlier| if (std.mem.eql(u8, earlier, name)) return error.InvalidGrant;
    }

    return .{
        .arena = arena,
        .handler = raw.handler,
        .description = raw.description,
        .limits = limits,
        .triggers = triggers,
        .kv_read = raw.grants.kv.read or raw.grants.kv.write,
        .kv_write = raw.grants.kv.write,
        .publish = publish,
        .documents = document_grants,
        .secrets = secrets,
        .key_sets = key_sets,
        .workflows = workflows,
        .log_level = raw.log_level,
        .capture_events = raw.debug.capture_events,
    };
}

/// An https URL with a host, or an http URL on the loopback interface (for
/// development). No credentials, fragment, spaces or control characters.
pub fn validKeySetUrl(url: []const u8) bool {
    if (url.len == 0 or url.len > max_key_set_url_bytes) return false;
    for (url) |c| if (c <= ' ' or c >= 0x7f or c == '#' or c == '\\') return false;
    const rest = if (std.mem.startsWith(u8, url, "https://"))
        url["https://".len..]
    else if (std.mem.startsWith(u8, url, "http://"))
        url["http://".len..]
    else
        return false;
    const authority = rest[0 .. std.mem.findScalar(u8, rest, '/') orelse rest.len];
    if (authority.len == 0 or std.mem.findScalar(u8, authority, '@') != null) return false;
    if (std.mem.startsWith(u8, url, "http://")) {
        const host = if (std.mem.startsWith(u8, authority, "["))
            authority[0 .. (std.mem.findScalar(u8, authority, ']') orelse return false) + 1]
        else
            authority[0 .. std.mem.findScalar(u8, authority, ':') orelse authority.len];
        const loopback = [_][]const u8{ "localhost", "127.0.0.1", "[::1]" };
        for (loopback) |name| if (std.ascii.eqlIgnoreCase(host, name)) return true;
        return false;
    }
    return true;
}

fn validCollection(name: []const u8) bool {
    return std.mem.eql(u8, name, "*") or kvstore.documents.validCollection(name, .{});
}

fn parseDocumentTrigger(raw: RawTrigger) Error!DocumentTrigger {
    const collection = raw.collection orelse return error.InvalidTrigger;
    if (!validCollection(collection)) return error.InvalidTrigger;
    var trigger = DocumentTrigger{ .collection = collection, .id = raw.id, .id_prefix = raw.id_prefix };
    if (trigger.id != null or trigger.id_prefix != null) {
        // An id belongs to one collection, and one filter is enough.
        if (std.mem.eql(u8, collection, "*") or (trigger.id != null and trigger.id_prefix != null)) return error.InvalidTrigger;
        // A prefix of a valid id is itself a valid id, except that it may
        // end inside a UTF-8 sequence; ids are compared as bytes anyway.
        if (trigger.id) |id| if (!kvstore.documents.validId(id, .{})) return error.InvalidTrigger;
        if (trigger.id_prefix) |prefix| if (prefix.len == 0 or prefix.len > (kvstore.documents.Limits{}).max_id_bytes or
            std.mem.findAny(u8, prefix, &.{ 0, '/' }) != null) return error.InvalidTrigger;
    }
    const ops = raw.ops orelse return trigger;
    if (ops.len == 0) return error.InvalidTrigger;
    trigger.create = false;
    trigger.update = false;
    trigger.delete = false;
    for (ops) |op| {
        const field = std.meta.stringToEnum(kvstore.documents.ChangeOp, op) orelse return error.InvalidTrigger;
        switch (field) {
            inline else => |tag| {
                if (@field(trigger, @tagName(tag))) return error.InvalidTrigger;
                @field(trigger, @tagName(tag)) = true;
            },
        }
    }
    return trigger;
}

fn parseStreamTrigger(raw: RawTrigger) Error!StreamTrigger {
    const channel = raw.channel orelse return error.InvalidTrigger;
    if (!std.mem.eql(u8, channel, "*") and !validStreamPattern(channel)) return error.InvalidTrigger;
    var trigger = StreamTrigger{ .channel = channel };
    const events = raw.events orelse return trigger;
    if (events.len == 0) return error.InvalidTrigger;
    trigger.message = false;
    for (events) |event| {
        const kind = std.meta.stringToEnum(StreamEventKind, event) orelse return error.InvalidTrigger;
        switch (kind) {
            inline else => |tag| {
                if (@field(trigger, @tagName(tag))) return error.InvalidTrigger;
                @field(trigger, @tagName(tag)) = true;
            },
        }
    }
    return trigger;
}

/// Collection grants, sorted by collection so the canonical form is stable.
fn parseDocumentGrants(a: std.mem.Allocator, raw: std.json.ArrayHashMap([]const []const u8)) Error![]const runtime.CollectionGrant {
    const entries = raw.map;
    if (entries.count() > max_collection_grants) return error.InvalidGrant;
    const grants = try a.alloc(runtime.CollectionGrant, entries.count());
    for (entries.keys(), entries.values(), grants) |collection, access, *grant| {
        if (!validCollection(collection) or access.len == 0) return error.InvalidGrant;
        grant.* = .{ .collection = collection };
        for (access) |right| {
            if (std.mem.eql(u8, right, "read")) {
                if (grant.read) return error.InvalidGrant;
                grant.read = true;
            } else if (std.mem.eql(u8, right, "write")) {
                if (grant.write) return error.InvalidGrant;
                grant.write = true;
            } else return error.InvalidGrant;
        }
    }
    std.mem.sort(runtime.CollectionGrant, grants, {}, struct {
        fn lessThan(_: void, left: runtime.CollectionGrant, right: runtime.CollectionGrant) bool {
            return std.mem.lessThan(u8, left.collection, right.collection);
        }
    }.lessThan);
    return grants;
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

/// Function tenant names also include the platform's reserved control tenant.
/// `_default` is not a valid LNS TenantId; it names only the isolated
/// functions namespace used by platform administration functions.
pub fn validTenantName(name: []const u8) bool {
    return std.mem.eql(u8, name, "_default") or validName(name);
}

/// An outbox destination a function may publish to. `function:<name>`
/// destinations invoke another function of the same tenant.
pub fn validDestination(destination: []const u8) bool {
    if (destination.len == 0 or destination.len > max_destination_bytes) return false;
    for (destination) |byte| if (byte <= ' ' or byte >= 0x7f) return false;
    if (std.mem.startsWith(u8, destination, workflow_destination_prefix)) return false;
    if (std.mem.startsWith(u8, destination, links_destination_prefix)) return false;
    if (functionTarget(destination)) |target| return validName(target);
    if (streamTarget(destination)) |target| {
        if (target.connection) |connection| if (!validConnectionId(connection)) return false;
        return validStreamChannel(target.channel);
    }
    return true;
}

/// A publish grant: a destination, or `stream:<prefix>*` for every channel
/// whose name starts with the prefix, such as one channel per user. The
/// prefix is never empty: no function may reach every channel of its tenant.
pub fn validPublishGrant(grant: []const u8) bool {
    const prefix = streamGrantPrefix(grant) orelse return validDestination(grant);
    return validStreamChannel(prefix);
}

/// A channel name, or `<prefix>*` with a prefix that is not empty.
pub fn validStreamPattern(pattern: []const u8) bool {
    return validStreamChannel(if (std.mem.endsWith(u8, pattern, "*")) pattern[0 .. pattern.len - 1] else pattern);
}

/// The channel prefix of a `stream:<prefix>*` grant, else null.
fn streamGrantPrefix(grant: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, grant, stream_destination_prefix) or grant[grant.len - 1] != '*') return null;
    return grant[stream_destination_prefix.len .. grant.len - 1];
}

/// Whether a publish grant covers a destination. A `stream:<channel>` grant
/// also covers replies to one of the channel's connections,
/// `stream:<channel>@<connection>`.
pub fn publishGrantCovers(grant: []const u8, destination: []const u8) bool {
    if (std.mem.eql(u8, grant, destination)) return true;
    const target = streamTarget(destination) orelse return false;
    if (streamGrantPrefix(grant)) |prefix| return std.mem.startsWith(u8, target.channel, prefix);
    return std.mem.eql(u8, grant, StreamTarget.channelDestination(destination));
}

pub const StreamTarget = struct {
    channel: []const u8,
    /// `stream:<channel>@<connection>` sends to one subscriber of the
    /// channel, such as the client whose message is being answered.
    connection: ?[]const u8 = null,

    /// The destination without the connection: the grant that covers it.
    pub fn channelDestination(destination: []const u8) []const u8 {
        const at = std.mem.findScalar(u8, destination, '@') orelse return destination;
        return destination[0..at];
    }
};

/// What a `stream:<channel>[@<connection>]` destination names, or null.
pub fn streamTarget(destination: []const u8) ?StreamTarget {
    if (!std.mem.startsWith(u8, destination, stream_destination_prefix)) return null;
    const rest = destination[stream_destination_prefix.len..];
    const at = std.mem.findScalar(u8, rest, '@') orelse return .{ .channel = rest };
    return .{ .channel = rest[0..at], .connection = rest[at + 1 ..] };
}

/// Connection ids, as the stream hub hands them to functions: 1-64
/// letters and digits.
pub fn validConnectionId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |byte| if (!std.ascii.isAlphanumeric(byte)) return false;
    return true;
}

/// Stream channels: 1-64 of `a-z 0-9 - _ .`, starting with a letter or digit.
pub fn validStreamChannel(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (!std.ascii.isLower(name[0]) and !std.ascii.isDigit(name[0])) return false;
    for (name) |byte| {
        const ok = std.ascii.isLower(byte) or std.ascii.isDigit(byte) or byte == '-' or byte == '_' or byte == '.';
        if (!ok) return false;
    }
    return true;
}

/// Stream event types become SSE event names: 1-64 of `A-Z a-z 0-9 - _ .`,
/// not starting with `_` (reserved for the hub's own events).
pub fn validStreamEventType(event_type: []const u8) bool {
    if (event_type.len == 0 or event_type.len > 64 or event_type[0] == '_') return false;
    for (event_type) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return false;
    }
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

test "http triggers choose the event format and who may call" {
    const a = std.testing.allocator;
    var plain = try parse(a, "{\"triggers\":[{\"type\":\"http\"}]}");
    defer plain.deinit();
    try std.testing.expectEqual(HttpTrigger{}, plain.httpTrigger().?);
    const plain_json = try plain.canonicalJson(a);
    defer a.free(plain_json);
    try std.testing.expect(std.mem.indexOf(u8, plain_json, "[{\"type\":\"http\"}]") != null);

    var public = try parse(a, "{\"triggers\":[{\"type\":\"http\",\"event\":\"request\",\"auth\":\"none\"}]}");
    defer public.deinit();
    try std.testing.expectEqual(HttpTrigger{ .event = .request, .auth = .none }, public.httpTrigger().?);
    const public_json = try public.canonicalJson(a);
    defer a.free(public_json);
    try std.testing.expect(std.mem.indexOf(u8, public_json, "{\"type\":\"http\",\"event\":\"request\",\"auth\":\"none\"}") != null);

    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"http\",\"event\":\"raw\"}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"http\",\"auth\":\"basic\"}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"schedule\",\"every_seconds\":5,\"auth\":\"none\"}]}"));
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
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"document\"}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"document\",\"collection\":\"a'b\"}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"document\",\"collection\":\"c\",\"ops\":[\"create\",\"create\"]}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"document\",\"collection\":\"c\",\"ops\":[\"upsert\"]}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"http\",\"collection\":\"c\"}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"http\",\"id\":\"x\"}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"document\",\"collection\":\"*\",\"id\":\"x\"}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"document\",\"collection\":\"c\",\"id\":\"x\",\"id_prefix\":\"y\"}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"document\",\"collection\":\"c\",\"id\":\"a/b\"}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"document\",\"collection\":\"c\",\"id\":\"\"}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"document\",\"collection\":\"c\",\"id_prefix\":\"\"}]}"));
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"documents\":{\"c\":[\"admin\"]}}}"));
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"documents\":{\"c\":[]}}}"));
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"documents\":{\"bad name\":[\"read\"]}}}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"schedule\"}]}"));
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"publish\":[\"a b\"]}}"));
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"publish\":[\"x\",\"x\"]}}"));
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"publish\":[\"function:Bad\"]}}"));
    // Workflow steps are queued by the server only.
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"publish\":[\"workflow:orders\"]}}"));
    // So are the link actions a delete queues.
    try std.testing.expect(std.mem.startsWith(u8, kvstore.documents.link_actions_destination, links_destination_prefix));
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"publish\":[\"links:on-delete\"]}}"));
    try std.testing.expect(!validDestination(kvstore.documents.link_actions_destination));
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"secrets\":[\"-x\"]}}"));
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"secrets\":[\"k\",\"k\"]}}"));
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"jwks\":[\"http://idp.example/jwks\"]}}"));
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"jwks\":[\"https://user@idp.example/jwks\"]}}"));
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"jwks\":[\"ftp://idp.example/jwks\"]}}"));
}

test "document triggers and collection grants round-trip canonically" {
    const source =
        \\{"triggers":[{"type":"document","collection":"devices","ops":["update","create"]},{"type":"document","collection":"*"}],
        \\ "grants":{"documents":{"zones":["read"],"devices":["write","read"],"*":["read"]}}}
    ;
    var manifest = try parse(std.testing.allocator, source);
    defer manifest.deinit();
    const devices = manifest.triggers[0].document;
    try std.testing.expect(devices.matches("devices", "d1", .create) and devices.matches("devices", "d1", .update));
    try std.testing.expect(!devices.matches("devices", "d1", .delete) and !devices.matches("zones", "d1", .create));
    try std.testing.expect(manifest.triggers[1].document.matches("anything", "d1", .delete));
    const grants = manifest.grants();
    try std.testing.expect(grants.allowsDocuments("devices", true) and grants.allowsDocuments("zones", false));
    try std.testing.expect(!grants.allowsDocuments("zones", true) and grants.allowsDocuments("other", false));
    const canonical = try manifest.canonicalJson(std.testing.allocator);
    defer std.testing.allocator.free(canonical);
    try std.testing.expect(std.mem.find(u8, canonical, "\"ops\":[\"create\",\"update\"]") != null);
    try std.testing.expect(std.mem.find(u8, canonical, "\"documents\":{\"*\":[\"read\"],\"devices\":[\"read\",\"write\"],\"zones\":[\"read\"]}") != null);
    var again = try parse(std.testing.allocator, canonical);
    defer again.deinit();
    const second = try again.canonicalJson(std.testing.allocator);
    defer std.testing.allocator.free(second);
    try std.testing.expectEqualStrings(canonical, second);
}

test "names are restricted to URL- and file-safe characters" {
    try std.testing.expect(validName("hello-world_2"));
    try std.testing.expect(!validName(""));
    try std.testing.expect(!validName("Hello"));
    try std.testing.expect(!validName("../x"));
    try std.testing.expect(!validName("-x"));
}

test "document triggers can name one document or an id prefix" {
    const source =
        \\{"triggers":[{"type":"document","collection":"settings","id":"global","ops":["update"]},
        \\ {"type":"document","collection":"devices","id_prefix":"sensor-"}]}
    ;
    var manifest = try parse(std.testing.allocator, source);
    defer manifest.deinit();
    const settings = manifest.triggers[0].document;
    try std.testing.expect(settings.matches("settings", "global", .update));
    try std.testing.expect(!settings.matches("settings", "global2", .update) and !settings.matches("settings", "globa", .update));
    try std.testing.expect(!settings.matches("settings", "global", .delete) and !settings.matches("other", "global", .update));
    const sensors = manifest.triggers[1].document;
    try std.testing.expect(sensors.matches("devices", "sensor-1", .delete) and sensors.matches("devices", "sensor-", .create));
    try std.testing.expect(!sensors.matches("devices", "gateway-1", .create) and !sensors.matches("devices", "sensor", .create));

    const canonical = try manifest.canonicalJson(std.testing.allocator);
    defer std.testing.allocator.free(canonical);
    try std.testing.expect(std.mem.find(u8, canonical, "{\"type\":\"document\",\"collection\":\"settings\",\"id\":\"global\",\"ops\":[\"update\"]}") != null);
    try std.testing.expect(std.mem.find(u8, canonical, "{\"type\":\"document\",\"collection\":\"devices\",\"id_prefix\":\"sensor-\",\"ops\":[\"create\",\"update\",\"delete\"]}") != null);
    var again = try parse(std.testing.allocator, canonical);
    defer again.deinit();
    const second = try again.canonicalJson(std.testing.allocator);
    defer std.testing.allocator.free(second);
    try std.testing.expectEqualStrings(canonical, second);

    const owned = try settings.dupe(std.testing.allocator);
    defer owned.free(std.testing.allocator);
    try std.testing.expectEqualStrings("global", owned.id.?);
}

test "stream triggers and per-connection destinations" {
    const source =
        \\{"triggers":[{"type":"stream","channel":"chat"},{"type":"stream","channel":"*","events":["disconnect","connect"]}],
        \\ "grants":{"publish":["stream:chat"]}}
    ;
    var manifest = try parse(std.testing.allocator, source);
    defer manifest.deinit();
    const chat = manifest.triggers[0].stream;
    try std.testing.expect(chat.matches("chat", .message) and !chat.matches("chat", .connect) and !chat.matches("other", .message));
    const presence = manifest.triggers[1].stream;
    try std.testing.expect(presence.matches("any", .connect) and presence.matches("any", .disconnect) and !presence.matches("any", .message));
    const canonical = try manifest.canonicalJson(std.testing.allocator);
    defer std.testing.allocator.free(canonical);
    try std.testing.expect(std.mem.find(u8, canonical, "{\"type\":\"stream\",\"channel\":\"chat\",\"events\":[\"message\"]},{\"type\":\"stream\",\"channel\":\"*\",\"events\":[\"connect\",\"disconnect\"]}") != null);
    var again = try parse(std.testing.allocator, canonical);
    defer again.deinit();

    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"stream\"}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"stream\",\"channel\":\"Bad\"}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"stream\",\"channel\":\"c\",\"events\":[]}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"stream\",\"channel\":\"c\",\"events\":[\"close\"]}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"stream\",\"channel\":\"c\",\"collection\":\"x\"}]}"));
    try std.testing.expectError(error.InvalidTrigger, parse(a, "{\"triggers\":[{\"type\":\"http\",\"channel\":\"c\"}]}"));

    const direct = streamTarget("stream:chat@a1b2").?;
    try std.testing.expectEqualStrings("chat", direct.channel);
    try std.testing.expectEqualStrings("a1b2", direct.connection.?);
    try std.testing.expect(streamTarget("stream:chat").?.connection == null);
    try std.testing.expectEqualStrings("stream:chat", StreamTarget.channelDestination("stream:chat@a1b2"));
    try std.testing.expect(validDestination("stream:chat@a1b2") and !validDestination("stream:chat@") and !validDestination("stream:chat@a-b"));
}

test "a stream trigger for a channel prefix" {
    var manifest = try parse(std.testing.allocator,
        \\{"triggers":[{"type":"stream","channel":"player-*","events":["connect"]}]}
    );
    defer manifest.deinit();
    const trigger = manifest.triggers[0].stream;
    try std.testing.expect(trigger.matches("player-ann", .connect));
    try std.testing.expect(!trigger.matches("player-ann", .disconnect));
    try std.testing.expect(!trigger.matches("world", .connect));
    try std.testing.expect(!trigger.matches("player", .connect));
    for ([_][]const u8{ "Player-*", "a*b", "a**", "-*" }) |pattern| try std.testing.expect(!validStreamPattern(pattern));
}

test "publish grants: a stream channel prefix covers its channels and their connections" {
    var manifest = try parse(std.testing.allocator,
        \\{"grants": {"publish": ["stream:player-*", "stream:world"]}}
    );
    defer manifest.deinit();
    const canonical = try manifest.canonicalJson(std.testing.allocator);
    defer std.testing.allocator.free(canonical);
    try std.testing.expect(std.mem.find(u8, canonical, "\"publish\":[\"stream:player-*\",\"stream:world\"]") != null);
    const grants = manifest.grants();
    for ([_][]const u8{ "stream:player-7", "stream:player-7@a1b2", "stream:world", "stream:world@a1b2" }) |allowed| {
        try std.testing.expect(grants.allowsPublish(allowed));
    }
    for ([_][]const u8{ "stream:player", "stream:other", "stream:world2", "function:player-7", "player-7" }) |denied| {
        try std.testing.expect(!grants.allowsPublish(denied));
    }

    // A pattern is a grant, never a destination; only channels have one, and
    // no pattern covers every channel.
    try std.testing.expect(!validDestination("stream:player-*"));
    const refused = [_][]const u8{ "stream:*", "stream:", "stream:-*", "stream:a*b*", "stream:a@*", "function:job-*" };
    for (refused) |grant| try std.testing.expect(!validPublishGrant(grant));
}

test "workflow grants are names, without repeats, and round-trip" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var manifest = try parse(std.testing.allocator, "{\"grants\":{\"workflows\":[\"orders\",\"refunds\"]}}");
    defer manifest.deinit();
    try std.testing.expectEqual(@as(usize, 2), manifest.grants().workflows.len);
    const canonical = try manifest.canonicalJson(a);
    try std.testing.expect(std.mem.endsWith(u8, canonical, "\"workflows\":[\"orders\",\"refunds\"]}}"));
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"workflows\":[\"Bad Name\"]}}"));
    try std.testing.expectError(error.InvalidGrant, parse(a, "{\"grants\":{\"workflows\":[\"o\",\"o\"]}}"));
}

test "secrets and jwks grants round-trip" {
    const a = std.testing.allocator;
    var manifest = try parse(a,
        \\{"grants":{"secrets":["jwt-key","stripe.api_key"],
        \\ "jwks":["https://idp.example/.well-known/jwks.json","http://127.0.0.1:8000/jwks.json","http://localhost/jwks"]}}
    );
    defer manifest.deinit();
    const granted = manifest.grants();
    try std.testing.expect(granted.allowsSecret("stripe.api_key"));
    try std.testing.expect(!granted.allowsSecret("other"));
    try std.testing.expect(granted.allowsKeySet("http://127.0.0.1:8000/jwks.json"));
    const canonical = try manifest.canonicalJson(a);
    defer a.free(canonical);
    try std.testing.expect(std.mem.find(u8, canonical, "\"secrets\":[\"jwt-key\",\"stripe.api_key\"],\"jwks\":[") != null);
    var again = try parse(a, canonical);
    defer again.deinit();
    try std.testing.expectEqual(@as(usize, 3), again.key_sets.len);
}

test "log_level sets the runtime's minimum level and appears in the canonical form only when set" {
    const a = std.testing.allocator;
    var quiet = try parse(a, "{\"log_level\":\"warn\"}");
    defer quiet.deinit();
    try std.testing.expectEqual(@as(u8, 2), quiet.runtimeLimits().min_log_level);
    const canonical = try quiet.canonicalJson(a);
    defer a.free(canonical);
    try std.testing.expect(std.mem.find(u8, canonical, "\"log_level\":\"warn\"") != null);
    var reparsed = try parse(a, canonical);
    defer reparsed.deinit();
    try std.testing.expectEqual(runtime.LogLevel.warn, reparsed.log_level);

    var default = try parse(a, "{}");
    defer default.deinit();
    try std.testing.expectEqual(@as(u8, 1), default.runtimeLimits().min_log_level);
    const plain = try default.canonicalJson(a);
    defer a.free(plain);
    try std.testing.expect(std.mem.find(u8, plain, "log_level") == null);
    try std.testing.expectError(error.InvalidManifest, parse(a, "{\"log_level\":\"loud\"}"));
}

test "debug.capture_events is off by default and kept in the canonical form when set" {
    const a = std.testing.allocator;
    var plain = try parse(a, "{}");
    defer plain.deinit();
    try std.testing.expect(!plain.capture_events);
    const plain_json = try plain.canonicalJson(a);
    defer a.free(plain_json);
    try std.testing.expect(std.mem.find(u8, plain_json, "debug") == null);

    var capturing = try parse(a, "{\"debug\":{\"capture_events\":true}}");
    defer capturing.deinit();
    try std.testing.expect(capturing.capture_events);
    const canonical = try capturing.canonicalJson(a);
    defer a.free(canonical);
    var reparsed = try parse(a, canonical);
    defer reparsed.deinit();
    try std.testing.expect(reparsed.capture_events);
    try std.testing.expectError(error.InvalidManifest, parse(a, "{\"debug\":{\"capture\":true}}"));
}
