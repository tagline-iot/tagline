const std = @import("std");

const config_mod = @import("app/config.zig");
const sqlite_mod = @import("lib/db/sqlite.zig");
const migrations_mod = @import("app/migrations.zig");
const zeromq_mod = @import("lib/zeromq.zig");
const actor_mod = @import("lib/actor/actor.zig");
const db_mod = @import("lib/db.zig");
const app_transaction = @import("app/repository/transaction.zig");
const functions_service_mod = @import("app/functions/service.zig");
const lns_rpc_client_mod = @import("app/lns_rpc_client.zig");

pub const Db = @import("lib/db.zig").Db;
pub const Config = config_mod.Config;
pub const AdminConfig = config_mod.AdminConfig;

pub const App = struct {
    allocator: std.mem.Allocator,
    database: *Db,
    kv_database: db_mod.KvStore,
    zeromq_context: zeromq_mod.Context,
    actor_system: actor_mod.System,
    /// The functions runtime, owned by the server composition while it runs.
    functions: ?*functions_service_mod.Service = null,
    /// Optional platform-side connection to the independent LNS RPC server.
    /// Owned by the server loop for the duration of `server.run`.
    lns_rpc: ?*lns_rpc_client_mod.Connection = null,

    pub fn init(allocator: std.mem.Allocator, path: []const u8) !App {
        var actor_system = try actor_mod.System.init(allocator);
        errdefer actor_system.deinit();
        var zeromq_context = try zeromq_mod.Context.init();
        errdefer zeromq_context.deinit();
        const database = try sqlite_mod.create(allocator, path);
        errdefer database.destroy();
        try configureDatabase(database);
        try migrations_mod.run(database);
        var kv_database = try db_mod.KvStore.openShared(allocator, database, &.{}, false);
        errdefer kv_database.close();
        return .{
            .allocator = allocator,
            .database = database,
            .kv_database = kv_database,
            .zeromq_context = zeromq_context,
            .actor_system = actor_system,
        };
    }

    fn configureDatabase(database: *Db) !void {
        try database.exec("PRAGMA journal_mode = WAL;");
        try database.exec("PRAGMA synchronous = FULL;");
        try database.exec("PRAGMA foreign_keys = ON;");
        // Keep lock waits bounded while allowing brief concurrent readers.
        try database.exec("PRAGMA busy_timeout = 5000;");
    }

    pub fn deinit(self: *App) void {
        self.actor_system.deinit();
        self.kv_database.close();
        self.database.destroy();
        self.zeromq_context.deinit();
    }

    pub fn db(self: *App) *Db {
        return self.database;
    }

    pub fn kv(self: *App) *db_mod.KvStore {
        return &self.kv_database;
    }

    pub fn zmq(self: *App) *zeromq_mod.Context {
        return &self.zeromq_context;
    }

    pub fn actors(self: *App) *actor_mod.System {
        return &self.actor_system;
    }
};

test "application owns a ZeroMQ context through its lifecycle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const database_path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "app.db" });
    defer std.testing.allocator.free(database_path);

    var app = try App.init(std.testing.allocator, database_path);

    try std.testing.expect(app.zmq().isAvailable());

    app.deinit();
    try std.testing.expect(!app.zmq().isAvailable());
}

test "application owns and shuts down the actor shell before its resources" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const database_path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "actor-app.db" });
    defer std.testing.allocator.free(database_path);

    const noop = struct {
        fn handle(_: ?*anyopaque, _: actor_mod.Message) !void {}
    }.handle;
    var app = try App.init(std.testing.allocator, database_path);
    _ = try app.actors().spawnForTenant("tenant-a", "runtime", noop, null, .{});
    app.deinit();
}

test "application configures SQLite durability and contention pragmas" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const database_path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "app.db" });
    defer std.testing.allocator.free(database_path);

    var app = try App.init(std.testing.allocator, database_path);
    defer app.deinit();

    const journal = try app.db().prepare("PRAGMA journal_mode;");
    defer journal.deinit();
    try journal.expectRow();
    try std.testing.expectEqualStrings("wal", journal.readText(0).?);
    const synchronous = try app.db().prepare("PRAGMA synchronous;");
    defer synchronous.deinit();
    try synchronous.expectRow();
    try std.testing.expectEqual(@as(i64, 2), synchronous.readInt64(0));
    const foreign_keys = try app.db().prepare("PRAGMA foreign_keys;");
    defer foreign_keys.deinit();
    try foreign_keys.expectRow();
    try std.testing.expectEqual(@as(i64, 1), foreign_keys.readInt64(0));
    const busy_timeout = try app.db().prepare("PRAGMA busy_timeout;");
    defer busy_timeout.deinit();
    try busy_timeout.expectRow();
    try std.testing.expectEqual(@as(i64, 5000), busy_timeout.readInt64(0));
}

test "application restart preserves outbox schema, fixture, migration, and pragmas" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const database_path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "app.db" });
    defer std.testing.allocator.free(database_path);

    var app = try App.init(std.testing.allocator, database_path);
    {
        const insert = try app.db().prepare("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', 'restart-event', 'mqtt', 'updated', 'aggregate-1', X'00FF10', 10, 10);");
        defer insert.deinit();
        try insert.expectDone();
    }
    app.deinit();

    app = try App.init(std.testing.allocator, database_path);
    defer app.deinit();

    const payload = try app.db().prepare("SELECT hex(payload) FROM outbox WHERE event_id = 'restart-event';");
    defer payload.deinit();
    try payload.expectRow();
    try std.testing.expectEqualStrings("00FF10", payload.readText(0).?);

    const migration = try app.db().prepare("SELECT COUNT(*) FROM schema_migrations WHERE version = 3 AND name = 'outbox';");
    defer migration.deinit();
    try migration.expectRow();
    try std.testing.expectEqual(@as(i64, 1), migration.readInt64(0));

    const schema = try app.db().prepare("SELECT COUNT(*) FROM sqlite_master WHERE (type = 'table' AND name = 'outbox') OR (type = 'index' AND name IN ('outbox_ready_by_available', 'outbox_expired_leases_by_expiry'));");
    defer schema.deinit();
    try schema.expectRow();
    try std.testing.expectEqual(@as(i64, 3), schema.readInt64(0));

    const journal = try app.db().prepare("PRAGMA journal_mode;");
    defer journal.deinit();
    try journal.expectRow();
    try std.testing.expectEqualStrings("wal", journal.readText(0).?);
    const synchronous = try app.db().prepare("PRAGMA synchronous;");
    defer synchronous.deinit();
    try synchronous.expectRow();
    try std.testing.expectEqual(@as(i64, 2), synchronous.readInt64(0));
    const foreign_keys = try app.db().prepare("PRAGMA foreign_keys;");
    defer foreign_keys.deinit();
    try foreign_keys.expectRow();
    try std.testing.expectEqual(@as(i64, 1), foreign_keys.readInt64(0));
    const busy_timeout = try app.db().prepare("PRAGMA busy_timeout;");
    defer busy_timeout.deinit();
    try busy_timeout.expectRow();
    try std.testing.expectEqual(@as(i64, 5000), busy_timeout.readInt64(0));
}

test "application typed state and outbox share one connection across reopen" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const database_path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "shared-storage.db" });
    defer std.testing.allocator.free(database_path);

    var app = try App.init(std.testing.allocator, database_path);
    try std.testing.expectEqual(app.db().rawHandle(), try app.kv().rawHandle());
    var transaction = try app_transaction.Transaction.begin(app.kv());
    try transaction.insert(.{
        .key = "tenant/tenant-a/fixture/device-a",
        .kind = "fixture",
        .tenant_id = "tenant-a",
        .schema_version = 2,
        .payload = "{\"id\":\"device-a\",\"kind\":\"fixture\",\"tenant_id\":\"tenant-a\"}",
    });
    try transaction.enqueue(.{
        .tenant_id = "tenant-a",
        .event_id = "shared-storage-event",
        .destination = "test",
        .event_type = "fixture.created",
        .aggregate_id = "device-a",
        .payload = "{\"id\":\"device-a\"}",
        .available_at_ms = 0,
        .created_at_ms = 0,
    });
    try transaction.commit();
    app.deinit();

    app = try App.init(std.testing.allocator, database_path);
    defer app.deinit();
    const record = try app.kv().getRecordBounded(std.testing.allocator, "tenant/tenant-a/fixture/device-a", "tenant-a", 1024);
    try std.testing.expect(record != null);
    var owned_record = record.?;
    defer owned_record.deinit();
    const event = try app.kv().getOutboxEvent(std.testing.allocator, "shared-storage-event");
    try std.testing.expect(event != null);
    var owned_event = event.?;
    defer owned_event.deinit();
}

test "attached KV transaction serializes Db access on the shared connection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const database_path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "serialized-storage.db" });
    defer std.testing.allocator.free(database_path);

    var app = try App.init(std.testing.allocator, database_path);
    var transaction = try app_transaction.Transaction.begin(app.kv());
    try transaction.insert(.{
        .key = "tenant/tenant-a/fixture/device-b",
        .kind = "fixture",
        .tenant_id = "tenant-a",
        .schema_version = 2,
        .payload = "{\"id\":\"device-b\"}",
    });

    const Worker = struct {
        db: *Db,
        started: *std.atomic.Value(bool),
        completed: *std.atomic.Value(bool),

        fn run(self: *@This()) void {
            self.started.store(true, .release);
            self.db.exec("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', 'serialized-event', 'test', 'fixture.created', 'device-b', X'01', 0, 0);") catch {};
            self.completed.store(true, .release);
        }
    };

    var started = std.atomic.Value(bool).init(false);
    var completed = std.atomic.Value(bool).init(false);
    var worker = Worker{ .db = app.db(), .started = &started, .completed = &completed };
    var thread = try std.Thread.spawn(.{}, Worker.run, .{&worker});
    while (!started.load(.acquire)) std.Thread.yield() catch {};
    for (0..100) |_| std.Thread.yield() catch {};
    try std.testing.expect(!completed.load(.acquire));

    try transaction.enqueue(.{
        .tenant_id = "tenant-a",
        .event_id = "typed-event",
        .destination = "test",
        .event_type = "fixture.created",
        .aggregate_id = "device-b",
        .payload = "{\"id\":\"device-b\"}",
        .available_at_ms = 0,
        .created_at_ms = 0,
    });
    try transaction.commit();
    thread.join();
    try std.testing.expect(completed.load(.acquire));
    app.deinit();

    app = try App.init(std.testing.allocator, database_path);
    defer app.deinit();
    const typed = try app.kv().getRecord(std.testing.allocator, "tenant/tenant-a/fixture/device-b", "tenant-a");
    try std.testing.expect(typed != null);
    var owned_typed = typed.?;
    defer owned_typed.deinit();
    const typed_event = try app.kv().getOutboxEvent(std.testing.allocator, "typed-event");
    try std.testing.expect(typed_event != null);
    var owned_typed_event = typed_event.?;
    defer owned_typed_event.deinit();
    const db_event = try app.kv().getOutboxEvent(std.testing.allocator, "serialized-event");
    try std.testing.expect(db_event != null);
    var owned_db_event = db_event.?;
    defer owned_db_event.deinit();
}
