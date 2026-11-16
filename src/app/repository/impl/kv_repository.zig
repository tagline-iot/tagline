const std = @import("std");
const db_mod = @import("../../../lib/db.zig");
const clock = @import("../../../lib/time.zig");

pub const max_key_bytes: usize = 512;
pub const max_payload_bytes: usize = 1024 * 1024;
pub const current_kv_format: i64 = 1;
pub const fixture_schema_version: i64 = 2;

pub const Envelope = struct { key: []const u8, kind: []const u8, kv_format: i64, schema_version: i64, revision: i64, tenant_id: ?[]const u8, payload: []const u8, updated_at_ms: i64 };
pub const Record = struct {
    envelope: Envelope,
    allocator: std.mem.Allocator,
    pub fn deinit(self: *Record) void {
        self.allocator.free(self.envelope.key);
        self.allocator.free(self.envelope.kind);
        if (self.envelope.tenant_id) |v| self.allocator.free(v);
        self.allocator.free(self.envelope.payload);
    }
};
pub const Write = struct { key: []const u8, kind: []const u8, tenant_id: ?[]const u8, schema_version: i64, payload: []const u8, updated_at_ms: ?i64 = null };
pub const FixtureValue = struct { id: []const u8, kind: []const u8, tenant_id: ?[]const u8, note: ?[]const u8 = null };
const FixtureValueV1 = struct { id: []const u8, kind: []const u8, note: ?[]const u8 = null };

pub const FixtureCodec = struct {
    pub const kind = "fixture";
    pub const schema_version = fixture_schema_version;
    pub const Value = FixtureValue;

    pub fn encode(a: std.mem.Allocator, value: Value) ![]u8 {
        return std.json.Stringify.valueAlloc(a, value, .{});
    }

    pub fn decode(a: std.mem.Allocator, payload: []const u8) !std.json.Parsed(Value) {
        return JsonCodec(Value, kind, schema_version).decode(a, payload);
    }

    /// v1 did not persist tenant_id in the payload. The migration supplies
    /// the already validated envelope tenant, then decodes the current shape.
    pub fn decodeVersion(a: std.mem.Allocator, version: i64, payload: []const u8, tenant: ?[]const u8) !std.json.Parsed(Value) {
        if (version == schema_version) return decode(a, payload);
        if (version != 1) return error.UnsupportedVersion;
        if (payload.len > max_payload_bytes) return error.PayloadTooLarge;
        var old = std.json.parseFromSlice(FixtureValueV1, a, payload, .{ .allocate = .alloc_always }) catch |err| return mapCodecError(err);
        defer old.deinit();
        const migrated_value = FixtureValue{ .id = old.value.id, .kind = old.value.kind, .tenant_id = tenant, .note = old.value.note };
        const migrated = try encode(a, migrated_value);
        defer a.free(migrated);
        return decode(a, migrated);
    }
};

pub fn TypedRecord(comptime Codec: type) type {
    return struct {
        value: Codec.Value,
        parsed: std.json.Parsed(Codec.Value),
        payload: []u8,
        allocator: std.mem.Allocator,
        pub fn deinit(self: *@This()) void {
            self.parsed.deinit();
            self.allocator.free(self.payload);
        }
    };
}

pub const Repository = struct {
    store: *db_mod.KvStore,
    pub fn init(store: *db_mod.KvStore) Repository {
        return .{ .store = store };
    }
    fn input(write: Write) db_mod.KvRecordInput {
        return .{ .key = write.key, .kind = write.kind, .kv_format = current_kv_format, .schema_version = write.schema_version, .tenant_id = write.tenant_id, .payload = write.payload, .updated_at_ms = write.updated_at_ms orelse clock.milliTimestamp() };
    }
    pub fn insert(self: Repository, write: Write) !void {
        try validateWrite(write);
        self.store.insertRecord(input(write)) catch |e| return mapError(e);
    }
    pub fn get(self: Repository, allocator: std.mem.Allocator, key: []const u8, tenant: ?[]const u8) !?Record {
        try validateIdentity(key, tenant);
        const raw = self.store.getRecordBounded(allocator, key, tenant, max_payload_bytes) catch |e| return mapError(e);
        if (raw) |r| return .{ .envelope = .{ .key = r.key, .kind = r.kind, .kv_format = r.kv_format, .schema_version = r.schema_version, .revision = r.revision, .tenant_id = r.tenant_id, .payload = r.payload, .updated_at_ms = r.updated_at_ms }, .allocator = r.allocator };
        return null;
    }
    pub fn update(self: Repository, write: Write, revision: i64) !void {
        try validateWrite(write);
        if (revision < 1) return error.InvalidRevision;
        self.store.updateRecord(input(write), revision) catch |e| return mapError(e);
    }
    pub fn delete(self: Repository, key: []const u8, tenant: ?[]const u8, revision: i64) !void {
        try validateIdentity(key, tenant);
        if (revision < 1) return error.InvalidRevision;
        self.store.deleteRecord(key, tenant, revision) catch |e| return mapError(e);
    }
    pub fn insertTyped(self: Repository, allocator: std.mem.Allocator, comptime Codec: type, tenant: ?[]const u8, identity: []const u8, value: Codec.Value) !void {
        const key = try canonicalKey(allocator, tenant, Codec.kind, identity);
        defer allocator.free(key);
        const payload = try Codec.encode(allocator, value);
        defer allocator.free(payload);
        try validateCodecIdentity(Codec, value, tenant, identity);
        try self.insert(.{ .key = key, .kind = Codec.kind, .tenant_id = tenant, .schema_version = Codec.schema_version, .payload = payload });
    }
    pub fn getTyped(self: Repository, allocator: std.mem.Allocator, comptime Codec: type, tenant: ?[]const u8, identity: []const u8) !?TypedRecord(Codec) {
        var tx = try self.store.beginTransaction();
        var committed = false;
        defer if (!committed) tx.rollback() catch {};
        var result = try getTypedInTransaction(&tx, allocator, Codec, tenant, identity);
        errdefer if (result) |*record| record.deinit();
        try tx.commit();
        committed = true;
        return result;
    }
    pub fn getTypedInTransaction(tx: *db_mod.KvTransaction, allocator: std.mem.Allocator, comptime Codec: type, tenant: ?[]const u8, identity: []const u8) !?TypedRecord(Codec) {
        const key = try canonicalKey(allocator, tenant, Codec.kind, identity);
        defer allocator.free(key);
        var r = (try tx.getRecordBounded(allocator, key, tenant, max_payload_bytes)) orelse return null;
        defer r.deinit();
        const envelope = Envelope{ .key = r.key, .kind = r.kind, .kv_format = r.kv_format, .schema_version = r.schema_version, .revision = r.revision, .tenant_id = r.tenant_id, .payload = r.payload, .updated_at_ms = r.updated_at_ms };
        try validateEnvelope(Codec, envelope, key, tenant);
        var parsed = Codec.decodeVersion(allocator, envelope.schema_version, envelope.payload, tenant) catch |err| return mapCodecError(err);
        errdefer parsed.deinit();
        validateCodecIdentity(Codec, parsed.value, tenant, identity) catch return error.InvalidRecord;
        const payload = try Codec.encode(allocator, parsed.value);
        errdefer allocator.free(payload);
        if (envelope.schema_version != Codec.schema_version) {
            tx.updateRecord(.{
                .key = key,
                .kind = Codec.kind,
                .kv_format = current_kv_format,
                .schema_version = Codec.schema_version,
                .tenant_id = tenant,
                .payload = payload,
                .updated_at_ms = clock.milliTimestamp(),
            }, envelope.revision) catch |e| return mapError(e);
        }
        return .{ .value = parsed.value, .parsed = parsed, .payload = payload, .allocator = allocator };
    }
    pub fn putIndex(self: Repository, tenant: []const u8, kind: []const u8, name: []const u8, value: []const u8, key: []const u8) !void {
        try validateIndex(tenant, kind, name, value, key);
        self.store.putIndex(tenant, kind, name, value, key) catch |e| return mapError(e);
    }
    pub fn lookupIndex(self: Repository, allocator: std.mem.Allocator, tenant: []const u8, kind: []const u8, name: []const u8, value: []const u8) !?[]u8 {
        return self.store.lookupIndex(allocator, tenant, kind, name, value) catch |e| mapError(e);
    }
    pub fn insertInTransaction(tx: *db_mod.KvTransaction, write: Write) !void {
        try validateWrite(write);
        tx.insertRecord(input(write)) catch |e| return mapError(e);
    }
    pub fn updateInTransaction(tx: *db_mod.KvTransaction, write: Write, revision: i64) !void {
        try validateWrite(write);
        tx.updateRecord(input(write), revision) catch |e| return mapError(e);
    }
    pub fn deleteInTransaction(tx: *db_mod.KvTransaction, key: []const u8, tenant: ?[]const u8, revision: i64) !void {
        try validateIdentity(key, tenant);
        tx.deleteRecord(key, tenant, revision) catch |e| return mapError(e);
    }
    pub fn putIndexInTransaction(tx: *db_mod.KvTransaction, tenant: []const u8, kind: []const u8, name: []const u8, value: []const u8, key: []const u8) !void {
        try validateIndex(tenant, kind, name, value, key);
        tx.putIndex(tenant, kind, name, value, key) catch |e| return mapError(e);
    }
    pub fn replaceIndexInTransaction(tx: *db_mod.KvTransaction, tenant: []const u8, kind: []const u8, name: []const u8, old: []const u8, new: []const u8, key: []const u8) !void {
        try validateIndex(tenant, kind, name, old, key);
        try validateIndex(tenant, kind, name, new, key);
        tx.replaceIndex(tenant, kind, name, old, new, key) catch |e| return mapError(e);
    }
};

pub fn JsonCodec(comptime T: type, comptime kind_name: []const u8, comptime schema: i64) type {
    return struct {
        pub const kind = kind_name;
        pub const schema_version = schema;
        pub const Value = T;
        pub fn encode(a: std.mem.Allocator, v: T) ![]u8 {
            return std.json.Stringify.valueAlloc(a, v, .{});
        }
        pub fn decode(a: std.mem.Allocator, b: []const u8) !std.json.Parsed(T) {
            if (b.len > max_payload_bytes) return error.PayloadTooLarge;
            return std.json.parseFromSlice(T, a, b, .{ .allocate = .alloc_always }) catch |err| mapCodecError(err);
        }
        pub fn decodeVersion(a: std.mem.Allocator, version: i64, b: []const u8, _: ?[]const u8) !std.json.Parsed(T) {
            if (version != schema) return error.UnsupportedVersion;
            return decode(a, b);
        }
    };
}

fn mapCodecError(err: anyerror) anyerror {
    return switch (err) {
        error.PayloadTooLarge => error.PayloadTooLarge,
        error.UnsupportedVersion => error.UnsupportedVersion,
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidRecord,
    };
}

pub fn canonicalKey(a: std.mem.Allocator, tenant: ?[]const u8, kind: []const u8, identity: []const u8) ![]u8 {
    try validateComponent(kind);
    try validateComponent(identity);
    if (tenant) |t| {
        try validateComponent(t);
        return std.fmt.allocPrint(a, "tenant/{s}/{s}/{s}", .{ t, kind, identity });
    }
    return std.fmt.allocPrint(a, "global/{s}/{s}", .{ kind, identity });
}
fn validateWrite(w: Write) !void {
    try validateIdentity(w.key, w.tenant_id);
    try validateComponent(w.kind);
    if (!std.mem.eql(u8, keyKind(w.key) catch return error.InvalidIdentifier, w.kind)) return error.InvalidIdentifier;
    if (w.schema_version < 1) return error.UnsupportedVersion;
    if (w.payload.len == 0) return error.InvalidPayload;
    if (w.payload.len > max_payload_bytes) return error.PayloadTooLarge;
    var p = std.json.parseFromSlice(std.json.Value, std.heap.page_allocator, w.payload, .{}) catch return error.InvalidPayload;
    p.deinit();
}
fn validateIndex(t: []const u8, k: []const u8, n: []const u8, v: []const u8, key: []const u8) !void {
    try validateComponent(t);
    try validateComponent(k);
    try validateComponent(n);
    try validateComponent(v);
    try validateIdentity(key, t);
    if (!std.mem.eql(u8, keyKind(key) catch return error.InvalidIdentifier, k)) return error.InvalidIdentifier;
}
fn validateIdentity(key: []const u8, tenant: ?[]const u8) !void {
    if (key.len == 0 or key.len > max_key_bytes or std.mem.indexOfScalar(u8, key, 0) != null) return error.InvalidKey;
    var p = std.mem.splitScalar(u8, key, '/');
    const prefix = p.next() orelse return error.InvalidIdentifier;
    const first = p.next() orelse return error.InvalidIdentifier;
    const kind = if (std.mem.eql(u8, prefix, "tenant")) p.next() orelse return error.InvalidIdentifier else first;
    const id = p.next() orelse return error.InvalidIdentifier;
    if (p.next() != null) return error.InvalidIdentifier;
    if (tenant == null and !std.mem.eql(u8, prefix, "global")) return error.InvalidIdentifier;
    if (tenant != null and (!std.mem.eql(u8, prefix, "tenant") or !std.mem.eql(u8, first, tenant.?))) return error.InvalidIdentifier;
    if (std.mem.eql(u8, prefix, "tenant")) try validateComponent(first);
    try validateComponent(kind);
    try validateComponent(id);
}
fn validateComponent(v: []const u8) !void {
    if (v.len == 0 or v.len > 128) return error.InvalidIdentifier;
    for (v) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '~' => {},
        else => return error.InvalidIdentifier,
    };
}
fn keyKind(key: []const u8) ![]const u8 {
    var p = std.mem.splitScalar(u8, key, '/');
    const prefix = p.next() orelse return error.InvalidIdentifier;
    if (std.mem.eql(u8, prefix, "tenant")) _ = p.next() orelse return error.InvalidIdentifier;
    return p.next() orelse error.InvalidIdentifier;
}
fn validateCodecIdentity(comptime C: type, v: C.Value, tenant: ?[]const u8, id: []const u8) !void {
    if (!std.mem.eql(u8, v.id, id) or !std.mem.eql(u8, v.kind, C.kind)) return error.InvalidPayloadIdentity;
    if (v.tenant_id) |t| {
        if (tenant == null or !std.mem.eql(u8, t, tenant.?)) return error.InvalidPayloadIdentity;
    } else if (tenant != null) return error.InvalidPayloadIdentity;
}
fn validateEnvelope(comptime C: type, envelope: Envelope, key: []const u8, tenant: ?[]const u8) !void {
    if (!std.mem.eql(u8, envelope.key, key) or
        !std.mem.eql(u8, envelope.kind, C.kind) or
        envelope.revision < 1 or
        envelope.kv_format != current_kv_format)
    {
        return error.InvalidKvRow;
    }
    if (envelope.tenant_id) |stored_tenant| {
        if (tenant == null or !std.mem.eql(u8, stored_tenant, tenant.?)) return error.InvalidKvRow;
    } else if (tenant != null) {
        return error.InvalidKvRow;
    }
}
fn mapError(e: db_mod.KvError) anyerror {
    return switch (e) {
        error.InvalidTenantId => error.InvalidTenantId,
        error.PayloadTooLarge => error.PayloadTooLarge,
        error.DuplicateKey => error.DuplicateKey,
        error.Conflict => error.Conflict,
        error.NotFound => error.NotFound,
        error.DuplicateIndex => error.DuplicateIndex,
        error.StaleIndex => error.StaleIndex,
        error.Busy => error.Busy,
        error.Constraint => error.Constraint,
        error.Corrupt => error.Corrupt,
        error.InvalidPath => error.InvalidPath,
        error.Sqlite => error.Sqlite,
        error.MigrationFailed => error.MigrationFailed,
        error.InvalidMigration => error.InvalidMigration,
        error.CounterOverflow => error.CounterOverflow,
        error.InvalidCounter => error.InvalidCounter,
        error.CasMismatch => error.CasMismatch,
        error.InvalidLimit => error.InvalidLimit,
        error.InvalidCursor => error.InvalidCursor,
        error.FaultInjected => error.FaultInjected,
        error.WorkerFailure => error.WorkerFailure,
        error.TransactionActive => error.TransactionActive,
        error.TransactionClosed => error.TransactionClosed,
        error.InvalidRecord => error.InvalidRecord,
        error.LegacySchema => error.LegacySchema,
    };
}
