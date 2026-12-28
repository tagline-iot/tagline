const std = @import("std");
const db_mod = @import("../../lib/db.zig");
const kv_repository = @import("impl/kv_repository.zig");
const outbox_repository = @import("impl/outbox_repository.zig");

const Db = db_mod.Db;

pub const Transaction = struct {
    transaction: db_mod.KvTransaction,
    active: bool = true,

    pub fn begin(db: *db_mod.KvStore) !Transaction {
        return .{ .transaction = try db.beginTransaction() };
    }

    pub fn insert(self: *Transaction, write: kv_repository.Write) !void {
        try self.ensureActive();
        try kv_repository.Repository.insertInTransaction(&self.transaction, write);
    }

    pub fn update(self: *Transaction, write: kv_repository.Write, expected_revision: i64) !void {
        try self.ensureActive();
        try kv_repository.Repository.updateInTransaction(&self.transaction, write, expected_revision);
    }

    pub fn getTyped(self: *Transaction, allocator: std.mem.Allocator, comptime Codec: type, tenant: ?[]const u8, identity: []const u8) !?kv_repository.TypedRecord(Codec) {
        try self.ensureActive();
        return kv_repository.Repository.getTypedInTransaction(&self.transaction, allocator, Codec, tenant, identity);
    }

    pub fn delete(self: *Transaction, key: []const u8, tenant_id: ?[]const u8, expected_revision: i64) !void {
        try self.ensureActive();
        try kv_repository.Repository.deleteInTransaction(&self.transaction, key, tenant_id, expected_revision);
    }

    pub fn putIndex(self: *Transaction, tenant_id: []const u8, kind: []const u8, index_name: []const u8, index_value: []const u8, key: []const u8) !void {
        try self.ensureActive();
        try kv_repository.Repository.putIndexInTransaction(&self.transaction, tenant_id, kind, index_name, index_value, key);
    }

    pub fn replaceIndex(self: *Transaction, tenant_id: []const u8, kind: []const u8, index_name: []const u8, old_value: []const u8, new_value: []const u8, key: []const u8) !void {
        try self.ensureActive();
        try kv_repository.Repository.replaceIndexInTransaction(&self.transaction, tenant_id, kind, index_name, old_value, new_value, key);
    }

    pub fn enqueue(self: *Transaction, event: outbox_repository.EnqueueInput) !void {
        try self.ensureActive();
        try self.transaction.enqueue(.{
            .tenant_id = event.tenant_id,
            .event_id = event.event_id,
            .destination = event.destination,
            .event_type = event.event_type,
            .aggregate_id = event.aggregate_id,
            .payload = event.payload,
            .available_at_ms = event.available_at_ms,
            .created_at_ms = event.created_at_ms,
        });
    }

    pub fn commit(self: *Transaction) !void {
        try self.ensureActive();
        self.transaction.commit() catch |err| {
            self.active = false;
            return err;
        };
        self.active = false;
    }

    pub fn commitWithFault(self: *Transaction, hook: ?db_mod.FaultHook, context: ?*anyopaque) !void {
        try self.ensureActive();
        if (hook) |fault| fault(context, .commit) catch |err| {
            self.rollback();
            return err;
        };
        self.transaction.commit() catch |err| {
            self.active = false;
            return err;
        };
        self.active = false;
    }

    pub fn rollback(self: *Transaction) void {
        if (!self.active) return;
        self.transaction.rollback() catch {};
        self.active = false;
    }

    fn ensureActive(self: *Transaction) !void {
        if (!self.active) return error.TransactionNotActive;
    }
};

const dbstore = @import("../../lib/db/dbstore.zig");
const AlternateCodec = kv_repository.JsonCodec(AlternateValue, "alternate", 7);

const AlternateValue = struct {
    id: []const u8,
    kind: []const u8,
    tenant_id: ?[]const u8,
    note: ?[]const u8 = null,
};

const CommitFault = struct {
    calls: usize = 0,

    fn inject(context: ?*anyopaque, point: db_mod.KvFaultPoint) db_mod.KvError!void {
        if (point != .commit) return;
        const self: *@This() = @ptrCast(@alignCast(context.?));
        self.calls += 1;
        return error.FaultInjected;
    }
};

test "typed KV transaction commits record and index atomically" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "transaction.db" });
    defer std.testing.allocator.free(path);
    var store = try db_mod.KvStore.open(std.testing.allocator, path, &.{});
    defer store.close();

    var transaction = try Transaction.begin(&store);
    try transaction.insert(.{ .key = "tenant/a/fixture/one", .kind = "fixture", .tenant_id = "a", .schema_version = 2, .payload = "{\"id\":\"one\",\"kind\":\"fixture\",\"tenant_id\":\"a\"}" });
    try transaction.putIndex("a", "fixture", "id", "one", "tenant/a/fixture/one");
    try transaction.commit();

    const key = (try kv_repository.Repository.init(&store).lookupIndex(std.testing.allocator, "a", "fixture", "id", "one")).?;
    defer std.testing.allocator.free(key);
    try std.testing.expectEqualStrings("tenant/a/fixture/one", key);
}

test "typed KV repository accepts codec-specific schema versions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "alternate-codec.db" });
    defer std.testing.allocator.free(path);
    var store = try db_mod.KvStore.open(std.testing.allocator, path, &.{});
    defer store.close();
    const repository = kv_repository.Repository.init(&store);

    try repository.insertTyped(std.testing.allocator, AlternateCodec, "tenant-a", "one", .{
        .id = "one",
        .kind = "alternate",
        .tenant_id = "tenant-a",
        .note = "first",
    });
    var first = (try repository.getTyped(std.testing.allocator, AlternateCodec, "tenant-a", "one")).?;
    defer first.deinit();
    try std.testing.expectEqualStrings("first", first.value.note.?);
    var first_envelope = (try repository.get(std.testing.allocator, "tenant/tenant-a/alternate/one", "tenant-a")).?;
    defer first_envelope.deinit();
    try std.testing.expectEqual(@as(i64, 7), first_envelope.envelope.schema_version);

    try repository.update(.{
        .key = "tenant/tenant-a/alternate/one",
        .kind = AlternateCodec.kind,
        .tenant_id = "tenant-a",
        .schema_version = AlternateCodec.schema_version,
        .payload = "{\"id\":\"one\",\"kind\":\"alternate\",\"tenant_id\":\"tenant-a\",\"note\":\"updated\"}",
    }, first_envelope.envelope.revision);
    var updated = (try repository.getTyped(std.testing.allocator, AlternateCodec, "tenant-a", "one")).?;
    defer updated.deinit();
    try std.testing.expectEqualStrings("updated", updated.value.note.?);
    var updated_envelope = (try repository.get(std.testing.allocator, "tenant/tenant-a/alternate/one", "tenant-a")).?;
    defer updated_envelope.deinit();
    try std.testing.expectEqual(@as(i64, 2), updated_envelope.envelope.revision);
}

test "application transaction becomes inactive after commit failure" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "transaction-commit-fault.db" });
    defer std.testing.allocator.free(path);
    var fault = CommitFault{};
    var store = try db_mod.KvStore.openWithFaultHook(std.testing.allocator, path, &.{}, CommitFault.inject, &fault);
    defer store.close();
    var transaction = try Transaction.begin(&store);
    try std.testing.expectError(error.FaultInjected, transaction.commit());
    try std.testing.expectError(error.TransactionNotActive, transaction.commit());
    try std.testing.expectError(error.TransactionNotActive, transaction.insert(.{
        .key = "tenant/a/fixture/one",
        .kind = "fixture",
        .tenant_id = "a",
        .schema_version = kv_repository.fixture_schema_version,
        .payload = "{}",
    }));
}

test "typed KV opening rejects the legacy application schema" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "legacy.db" });
    defer std.testing.allocator.free(path);

    var database = try dbstore.create(std.testing.allocator, path);
    try database.exec("CREATE TABLE kv_entries (key TEXT PRIMARY KEY, value BLOB NOT NULL);");
    database.destroy();

    try std.testing.expectError(error.LegacySchema, db_mod.KvStore.open(std.testing.allocator, path, &.{}));
}

test "attached KV store close preserves the owning SQLite connection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "attached-lifecycle.db" });
    defer std.testing.allocator.free(path);

    var database = try dbstore.create(std.testing.allocator, path);
    defer database.destroy();

    var store = try db_mod.KvStore.openWithConnection(std.testing.allocator, database.connection(), &.{}, false);
    store.close();

    const check = try database.prepare("SELECT COUNT(*) FROM kvstore_records;");
    defer check.deinit();
    try check.expectRow();
    try std.testing.expectEqual(@as(i64, 0), check.readInt64(0));
}

test "typed KV transaction commits record and outbox event together" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "record-outbox.db" });
    defer std.testing.allocator.free(path);
    var store = try db_mod.KvStore.open(std.testing.allocator, path, &.{});
    defer store.close();

    var transaction = try Transaction.begin(&store);
    try transaction.insert(.{ .key = "tenant/a/fixture/one", .kind = "fixture", .tenant_id = "a", .schema_version = 2, .payload = "{\"id\":\"one\",\"kind\":\"fixture\",\"tenant_id\":\"a\"}" });
    try transaction.enqueue(.{ .tenant_id = "a", .event_id = "fixture-one", .destination = "test", .event_type = "created", .aggregate_id = "one", .payload = "{}", .available_at_ms = 0, .created_at_ms = 0 });
    try transaction.commit();

    const event = try store.getOutboxEvent(std.testing.allocator, "fixture-one");
    try std.testing.expect(event != null);
    var owned = event.?;
    defer owned.deinit();
    try std.testing.expectEqual(@as(i64, 0), owned.available_at_ms);
    try std.testing.expectEqual(@as(i64, 0), owned.created_at_ms);
    var record = (try kv_repository.Repository.init(&store).get(std.testing.allocator, "tenant/a/fixture/one", "a")).?;
    defer record.deinit();
}

test "typed KV transaction rollback removes record and index" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "rollback.db" });
    defer std.testing.allocator.free(path);
    var store = try db_mod.KvStore.open(std.testing.allocator, path, &.{});
    defer store.close();
    var transaction = try Transaction.begin(&store);
    try transaction.insert(.{ .key = "tenant/a/fixture/one", .kind = "fixture", .tenant_id = "a", .schema_version = 2, .payload = "{}" });
    transaction.rollback();
    try std.testing.expect((try kv_repository.Repository.init(&store).get(std.testing.allocator, "tenant/a/fixture/one", "a")) == null);
}

test "transaction typed kv round trip preserves envelope and increments revisions with CAS" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "cas.db" });
    defer std.testing.allocator.free(path);

    var store = try db_mod.KvStore.open(std.testing.allocator, path, &.{});
    var repository = kv_repository.Repository.init(&store);
    try repository.insert(.{
        .key = "tenant/a/fixture/one",
        .kind = "fixture",
        .tenant_id = "a",
        .schema_version = kv_repository.fixture_schema_version,
        .payload = "{\"id\":\"one\",\"kind\":\"fixture\",\"tenant_id\":\"a\"}",
        .updated_at_ms = 42,
    });

    var first = (try repository.get(std.testing.allocator, "tenant/a/fixture/one", "a")).?;
    defer first.deinit();
    try std.testing.expectEqualStrings("tenant/a/fixture/one", first.envelope.key);
    try std.testing.expectEqualStrings("fixture", first.envelope.kind);
    try std.testing.expectEqual(@as(i64, 1), first.envelope.kv_format);
    try std.testing.expectEqual(kv_repository.fixture_schema_version, first.envelope.schema_version);
    try std.testing.expectEqual(@as(i64, 1), first.envelope.revision);
    try std.testing.expectEqual(@as(i64, 42), first.envelope.updated_at_ms);

    try repository.update(.{
        .key = "tenant/a/fixture/one",
        .kind = "fixture",
        .tenant_id = "a",
        .schema_version = kv_repository.fixture_schema_version,
        .payload = "{\"id\":\"one\",\"kind\":\"fixture\",\"tenant_id\":\"a\"}",
        .updated_at_ms = 43,
    }, 1);
    try std.testing.expectError(error.Conflict, repository.update(.{
        .key = "tenant/a/fixture/one",
        .kind = "fixture",
        .tenant_id = "a",
        .schema_version = kv_repository.fixture_schema_version,
        .payload = "{\"id\":\"one\",\"kind\":\"fixture\",\"tenant_id\":\"a\"}",
    }, 1));

    var updated = (try repository.get(std.testing.allocator, "tenant/a/fixture/one", "a")).?;
    defer updated.deinit();
    try std.testing.expectEqual(@as(i64, 2), updated.envelope.revision);
    try std.testing.expectEqual(@as(i64, 43), updated.envelope.updated_at_ms);
    store.close();

    var reopened = try db_mod.KvStore.open(std.testing.allocator, path, &.{});
    defer reopened.close();
    var persisted = (try kv_repository.Repository.init(&reopened).get(std.testing.allocator, "tenant/a/fixture/one", "a")).?;
    defer persisted.deinit();
    try std.testing.expectEqual(@as(i64, 2), persisted.envelope.revision);
}

test "transaction typed kv rejects malformed and unknown-format records instead of decoding them" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "invalid-records.db" });
    defer std.testing.allocator.free(path);

    var store = try db_mod.KvStore.open(std.testing.allocator, path, &.{});
    defer store.close();
    const repository = kv_repository.Repository.init(&store);

    try store.insertRecord(.{
        .key = "tenant/a/fixture/bad-json",
        .kind = "fixture",
        .kv_format = kv_repository.current_kv_format,
        .schema_version = kv_repository.fixture_schema_version,
        .tenant_id = "a",
        .payload = "{not-json}",
        .updated_at_ms = 1,
    });
    try std.testing.expectError(error.InvalidRecord, repository.getTyped(std.testing.allocator, kv_repository.FixtureCodec, "a", "bad-json"));

    try store.insertRecord(.{
        .key = "tenant/a/fixture/unknown-format",
        .kind = "fixture",
        .kv_format = kv_repository.current_kv_format + 1,
        .schema_version = kv_repository.fixture_schema_version,
        .tenant_id = "a",
        .payload = "{\"id\":\"unknown-format\",\"kind\":\"fixture\",\"tenant_id\":\"a\"}",
        .updated_at_ms = 1,
    });
    try std.testing.expectError(error.InvalidKvRow, repository.getTyped(std.testing.allocator, kv_repository.FixtureCodec, "a", "unknown-format"));
}

test "typed KV migrates the supported fixture v1 payload" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "versioned-record.db" });
    defer std.testing.allocator.free(path);

    var store = try db_mod.KvStore.open(std.testing.allocator, path, &.{});
    defer store.close();
    try store.insertRecord(.{
        .key = "tenant/a/fixture/legacy",
        .kind = "fixture",
        .kv_format = kv_repository.current_kv_format,
        .schema_version = 1,
        .tenant_id = "a",
        .payload = "{\"id\":\"legacy\",\"kind\":\"fixture\",\"note\":\"say \\\"hi\\\"\\\\\"}",
        .updated_at_ms = 1,
    });

    var record = (try kv_repository.Repository.init(&store).getTyped(std.testing.allocator, kv_repository.FixtureCodec, "a", "legacy")).?;
    defer record.deinit();
    try std.testing.expectEqualStrings("legacy", record.value.id);
    try std.testing.expectEqualStrings("say \"hi\"\\", record.value.note.?);
    try std.testing.expectEqualStrings("fixture", record.value.kind);
    try std.testing.expectEqualStrings("a", record.value.tenant_id.?);

    var rewritten = (try kv_repository.Repository.init(&store).get(std.testing.allocator, "tenant/a/fixture/legacy", "a")).?;
    defer rewritten.deinit();
    try std.testing.expectEqual(@as(i64, kv_repository.fixture_schema_version), rewritten.envelope.schema_version);
    try std.testing.expectEqual(@as(i64, 2), rewritten.envelope.revision);
    try std.testing.expectEqualStrings("{\"id\":\"legacy\",\"kind\":\"fixture\",\"tenant_id\":\"a\",\"note\":\"say \\\"hi\\\"\\\\\"}", rewritten.envelope.payload);
}

test "typed KV migration rollback leaves the prior version unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "versioned-rollback.db" });
    defer std.testing.allocator.free(path);

    var store = try db_mod.KvStore.open(std.testing.allocator, path, &.{});
    defer store.close();
    try store.insertRecord(.{
        .key = "tenant/a/fixture/rollback",
        .kind = "fixture",
        .kv_format = kv_repository.current_kv_format,
        .schema_version = 1,
        .tenant_id = "a",
        .payload = "{\"id\":\"rollback\",\"kind\":\"fixture\"}",
        .updated_at_ms = 1,
    });

    var transaction = try Transaction.begin(&store);
    var record = (try transaction.getTyped(std.testing.allocator, kv_repository.FixtureCodec, "a", "rollback")).?;
    record.deinit();
    transaction.rollback();

    var unchanged = (try kv_repository.Repository.init(&store).get(std.testing.allocator, "tenant/a/fixture/rollback", "a")).?;
    defer unchanged.deinit();
    try std.testing.expectEqual(@as(i64, 1), unchanged.envelope.schema_version);
    try std.testing.expectEqual(@as(i64, 1), unchanged.envelope.revision);
    try std.testing.expectEqualStrings("{\"id\":\"rollback\",\"kind\":\"fixture\"}", unchanged.envelope.payload);
}

test "typed KV migration commit failure rolls back and releases the typed result" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "versioned-commit-fault.db" });
    defer std.testing.allocator.free(path);

    var store = try db_mod.KvStore.open(std.testing.allocator, path, &.{});
    try store.insertRecord(.{
        .key = "tenant/a/fixture/commit-fault",
        .kind = "fixture",
        .kv_format = kv_repository.current_kv_format,
        .schema_version = 1,
        .tenant_id = "a",
        .payload = "{\"id\":\"commit-fault\",\"kind\":\"fixture\"}",
        .updated_at_ms = 1,
    });
    store.close();

    var fault = CommitFault{};
    var faulty = try db_mod.KvStore.openWithFaultHook(std.testing.allocator, path, &.{}, CommitFault.inject, &fault);
    try std.testing.expectError(error.FaultInjected, kv_repository.Repository.init(&faulty).getTyped(std.testing.allocator, kv_repository.FixtureCodec, "a", "commit-fault"));
    try std.testing.expectEqual(@as(usize, 1), fault.calls);
    faulty.close();

    var reopened = try db_mod.KvStore.open(std.testing.allocator, path, &.{});
    defer reopened.close();
    var unchanged = (try kv_repository.Repository.init(&reopened).get(std.testing.allocator, "tenant/a/fixture/commit-fault", "a")).?;
    defer unchanged.deinit();
    try std.testing.expectEqual(@as(i64, 1), unchanged.envelope.schema_version);
    try std.testing.expectEqual(@as(i64, 1), unchanged.envelope.revision);
}

test "typed KV rejects oversized persisted payload before copying it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "oversized-record.db" });
    defer std.testing.allocator.free(path);

    var store = try db_mod.KvStore.open(std.testing.allocator, path, &.{});
    defer store.close();
    const payload = try std.testing.allocator.alloc(u8, kv_repository.max_payload_bytes + 1);
    defer std.testing.allocator.free(payload);
    @memset(payload, 'x');
    try store.insertRecord(.{
        .key = "tenant/a/fixture/oversized",
        .kind = "fixture",
        .kv_format = kv_repository.current_kv_format,
        .schema_version = kv_repository.fixture_schema_version,
        .tenant_id = "a",
        .payload = payload,
        .updated_at_ms = 1,
    });
    try std.testing.expectError(error.PayloadTooLarge, kv_repository.Repository.init(&store).getTyped(std.testing.allocator, kv_repository.FixtureCodec, "a", "oversized"));
}

test "typed KV rejects envelope identity and revision mismatches" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "invalid-envelope.db" });
    defer std.testing.allocator.free(path);

    var store = try db_mod.KvStore.open(std.testing.allocator, path, &.{});
    defer store.close();
    const repository = kv_repository.Repository.init(&store);
    const payload = "{\"id\":\"mismatch\",\"kind\":\"fixture\",\"tenant_id\":\"a\"}";

    try store.insertRecord(.{
        .key = "tenant/a/fixture/mismatch",
        .kind = "other-kind",
        .kv_format = kv_repository.current_kv_format,
        .schema_version = kv_repository.fixture_schema_version,
        .tenant_id = "a",
        .payload = payload,
        .updated_at_ms = 1,
    });
    try std.testing.expectError(error.InvalidKvRow, repository.getTyped(std.testing.allocator, kv_repository.FixtureCodec, "a", "mismatch"));

    try std.testing.expectError(error.Constraint, store.exec("UPDATE kvstore_records SET kind = 'fixture', revision = 0 WHERE key = 'tenant/a/fixture/mismatch';"));
}

test "transaction typed kv indexes are tenant isolated and reject duplicate identities" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "indexes.db" });
    defer std.testing.allocator.free(path);

    var store = try db_mod.KvStore.open(std.testing.allocator, path, &.{});
    defer store.close();
    const repository = kv_repository.Repository.init(&store);
    const payload_a = "{\"id\":\"same\",\"kind\":\"fixture\",\"tenant_id\":\"a\"}";
    const payload_b = "{\"id\":\"same\",\"kind\":\"fixture\",\"tenant_id\":\"b\"}";
    try repository.insert(.{ .key = "tenant/a/fixture/same", .kind = "fixture", .tenant_id = "a", .schema_version = kv_repository.fixture_schema_version, .payload = payload_a });
    try repository.insert(.{ .key = "tenant/b/fixture/same", .kind = "fixture", .tenant_id = "b", .schema_version = kv_repository.fixture_schema_version, .payload = payload_b });
    try repository.putIndex("a", "fixture", "id", "same", "tenant/a/fixture/same");
    try repository.putIndex("b", "fixture", "id", "same", "tenant/b/fixture/same");
    try std.testing.expectError(error.DuplicateIndex, repository.putIndex("a", "fixture", "id", "same", "tenant/a/fixture/same"));

    const a_key = (try repository.lookupIndex(std.testing.allocator, "a", "fixture", "id", "same")).?;
    defer std.testing.allocator.free(a_key);
    const b_key = (try repository.lookupIndex(std.testing.allocator, "b", "fixture", "id", "same")).?;
    defer std.testing.allocator.free(b_key);
    try std.testing.expectEqualStrings("tenant/a/fixture/same", a_key);
    try std.testing.expectEqualStrings("tenant/b/fixture/same", b_key);
    try std.testing.expect((try repository.lookupIndex(std.testing.allocator, "c", "fixture", "id", "same")) == null);
}

test "typed KV indexes fail closed when stale and replace atomically on conflict" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "index-atomicity.db" });
    defer std.testing.allocator.free(path);

    var store = try db_mod.KvStore.open(std.testing.allocator, path, &.{});
    defer store.close();
    const repository = kv_repository.Repository.init(&store);
    const payload_one = "{\"id\":\"one\",\"kind\":\"fixture\",\"tenant_id\":\"a\"}";
    const payload_two = "{\"id\":\"two\",\"kind\":\"fixture\",\"tenant_id\":\"a\"}";
    try repository.insert(.{ .key = "tenant/a/fixture/one", .kind = "fixture", .tenant_id = "a", .schema_version = kv_repository.fixture_schema_version, .payload = payload_one });
    try repository.insert(.{ .key = "tenant/a/fixture/two", .kind = "fixture", .tenant_id = "a", .schema_version = kv_repository.fixture_schema_version, .payload = payload_two });
    try repository.putIndex("a", "fixture", "id", "one", "tenant/a/fixture/one");
    try repository.putIndex("a", "fixture", "id", "two", "tenant/a/fixture/two");

    var transaction = try Transaction.begin(&store);
    try std.testing.expectError(error.DuplicateIndex, transaction.replaceIndex("a", "fixture", "id", "one", "two", "tenant/a/fixture/one"));
    transaction.rollback();
    const old_key = (try repository.lookupIndex(std.testing.allocator, "a", "fixture", "id", "one")).?;
    defer std.testing.allocator.free(old_key);
    try std.testing.expectEqualStrings("tenant/a/fixture/one", old_key);

    try store.exec("UPDATE kvstore_records SET kind = 'other' WHERE key = 'tenant/a/fixture/one';");
    try std.testing.expectError(error.StaleIndex, repository.lookupIndex(std.testing.allocator, "a", "fixture", "id", "one"));
}
