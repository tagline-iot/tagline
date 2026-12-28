//! Invocation records in a tenant database (ADR-0012 Invocation records):
//! one row per finished function or worker invocation, kept for a bounded
//! number of rows and a bounded age.

const std = @import("std");

const db_mod = @import("../../../lib/db.zig");
const Db = db_mod.Db;

/// Created when a tenant database is opened. `seq` never repeats, even after
/// pruning, so it is a stable cursor for paging and following.
pub const schema =
    "CREATE TABLE IF NOT EXISTS invocations (" ++
    "seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL, function TEXT NOT NULL, " ++
    "version INTEGER NOT NULL, trigger TEXT NOT NULL, attempt INTEGER NOT NULL, " ++
    "started_at_ms INTEGER NOT NULL, queue_ms INTEGER NOT NULL, duration_ms INTEGER NOT NULL, " ++
    "status TEXT NOT NULL, error_name TEXT, error_message TEXT, error_stack TEXT, " ++
    "logs TEXT NOT NULL DEFAULT '', logs_dropped INTEGER NOT NULL DEFAULT 0, " ++
    "trace_id TEXT, parent_id TEXT, host_calls TEXT, event TEXT);" ++
    "CREATE INDEX IF NOT EXISTS invocations_by_id ON invocations(id);" ++
    "CREATE INDEX IF NOT EXISTS invocations_by_started ON invocations(started_at_ms);";

/// Create the table, adding columns a table from an earlier build lacks.
pub fn ensureSchema(db: *Db) !void {
    try db.exec(schema);
    if (!hasColumn(db, "trace_id")) try db.exec("ALTER TABLE invocations ADD COLUMN trace_id TEXT; ALTER TABLE invocations ADD COLUMN parent_id TEXT;");
    if (!hasColumn(db, "host_calls")) try db.exec("ALTER TABLE invocations ADD COLUMN host_calls TEXT;");
    if (!hasColumn(db, "event")) try db.exec("ALTER TABLE invocations ADD COLUMN event TEXT;");
    try db.exec("CREATE INDEX IF NOT EXISTS invocations_by_trace ON invocations(trace_id) WHERE trace_id IS NOT NULL;");
}

/// Log lines kept per record; later lines are counted in `logs_dropped`.
pub const max_log_bytes = 16 * 1024;
pub const default_page_size = 50;
pub const max_page_size = 200;

fn hasColumn(db: *Db, comptime column: []const u8) bool {
    db.lock();
    defer db.unlock();
    const stmt = db.prepare("SELECT " ++ column ++ " FROM invocations LIMIT 0;") catch return false;
    stmt.deinit();
    return true;
}

/// One record. Slices are borrowed when inserting and allocated with the
/// reader's allocator (an arena is the intended one) when read.
pub const Record = struct {
    seq: i64 = 0,
    id: []const u8,
    function: []const u8,
    version: i64,
    trigger: []const u8,
    attempt: i64,
    started_at_ms: i64,
    queue_ms: i64,
    duration_ms: i64,
    /// `ok` or a failure kind (`exception`, `timeout`, ...).
    status: []const u8,
    error_name: ?[]const u8 = null,
    error_message: ?[]const u8 = null,
    error_stack: ?[]const u8 = null,
    /// One JSON object per line: `{"atMs","level","message","attrs"?}`.
    /// Empty in list results.
    logs: []const u8 = "",
    logs_dropped: i64 = 0,
    trace_id: ?[]const u8 = null,
    /// The invocation that started this one.
    parent_id: ?[]const u8 = null,
    /// Host calls by kind, as a JSON object `{kind: {calls, ms}}`, or null
    /// when the invocation made none. Null in list results.
    host_calls: ?[]const u8 = null,
    /// The redacted event, when the function captures events (ADR-0012
    /// Replay). Null in list results and after `max_event_age_ms`.
    event: ?[]const u8 = null,
};

pub const Status = union(enum) {
    ok,
    failed,
    /// One failure kind.
    kind: []const u8,

    pub fn parse(text: []const u8) Status {
        if (std.mem.eql(u8, text, "ok")) return .ok;
        if (std.mem.eql(u8, text, "failed")) return .failed;
        return .{ .kind = text };
    }
};

pub const Filter = struct {
    function: ?[]const u8 = null,
    trigger: ?[]const u8 = null,
    trace_id: ?[]const u8 = null,
    status: ?Status = null,
    /// Records older than this `seq`, newest first (paging back).
    before: ?i64 = null,
    /// Records newer than this `seq`, oldest first (following).
    after: ?i64 = null,
    limit: usize = default_page_size,
};

pub const Retention = struct {
    max_rows: usize = 1000,
    max_age_ms: i64 = 7 * 24 * 60 * 60_000,
    /// Captured events are cleared sooner than their records.
    max_event_age_ms: i64 = 24 * 60 * 60_000,
};

const summary_columns = "seq, id, function, version, trigger, attempt, started_at_ms, queue_ms, duration_ms, status, error_name, error_message, trace_id, parent_id";
const full_columns = summary_columns ++ ", error_stack, logs, logs_dropped, host_calls, event";

pub const Repository = struct {
    db: *Db,

    pub fn init(db: *Db) Repository {
        return .{ .db = db };
    }

    /// Insert records in one transaction, then apply the retention.
    pub fn insertAll(self: Repository, records: []const Record, retention: Retention, now_ms: i64) !void {
        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        const tx = transaction.db();
        const stmt = try tx.prepare(
            "INSERT INTO invocations(id, function, version, trigger, attempt, started_at_ms, queue_ms, duration_ms, status, error_name, error_message, error_stack, logs, logs_dropped, trace_id, parent_id, host_calls, event) " ++
                "VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18);",
        );
        defer stmt.deinit();
        for (records) |record| {
            try stmt.reset();
            try stmt.bindText(1, record.id);
            try stmt.bindText(2, record.function);
            try stmt.bindInt64(3, record.version);
            try stmt.bindText(4, record.trigger);
            try stmt.bindInt64(5, record.attempt);
            try stmt.bindInt64(6, record.started_at_ms);
            try stmt.bindInt64(7, record.queue_ms);
            try stmt.bindInt64(8, record.duration_ms);
            try stmt.bindText(9, record.status);
            try stmt.bindOptionalText(10, record.error_name);
            try stmt.bindOptionalText(11, record.error_message);
            try stmt.bindOptionalText(12, record.error_stack);
            try stmt.bindText(13, record.logs);
            try stmt.bindInt64(14, record.logs_dropped);
            try stmt.bindOptionalText(15, record.trace_id);
            try stmt.bindOptionalText(16, record.parent_id);
            try stmt.bindOptionalText(17, record.host_calls);
            try stmt.bindOptionalText(18, record.event);
            try stmt.expectDone();
        }
        _ = try pruneLocked(tx, retention, now_ms);
        try transaction.commit();
    }

    /// Delete records beyond the newest `max_rows` and older than
    /// `max_age_ms`. Returns how many were deleted.
    pub fn prune(self: Repository, retention: Retention, now_ms: i64) !usize {
        self.db.lock();
        defer self.db.unlock();
        return pruneLocked(self.db, retention, now_ms);
    }

    /// Records matching the filter: newest first, or oldest first with
    /// `after`. Without logs and stack.
    pub fn list(self: Repository, allocator: std.mem.Allocator, filter: Filter) ![]Record {
        var sql: std.Io.Writer.Allocating = .init(allocator);
        defer sql.deinit();
        const w = &sql.writer;
        try w.writeAll("SELECT " ++ summary_columns ++ " FROM invocations WHERE 1 = 1");
        if (filter.function != null) try w.writeAll(" AND function = ?1");
        if (filter.trigger != null) try w.writeAll(" AND trigger = ?2");
        if (filter.trace_id != null) try w.writeAll(" AND trace_id = ?7");
        if (filter.status) |status| switch (status) {
            .ok => try w.writeAll(" AND status = 'ok'"),
            .failed => try w.writeAll(" AND status <> 'ok'"),
            .kind => try w.writeAll(" AND status = ?3"),
        };
        if (filter.before != null) try w.writeAll(" AND seq < ?4");
        if (filter.after != null) try w.writeAll(" AND seq > ?5");
        try w.writeAll(if (filter.after != null) " ORDER BY seq ASC" else " ORDER BY seq DESC");
        try w.writeAll(" LIMIT ?6;");

        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare(sql.written());
        defer stmt.deinit();
        if (filter.function) |value| try stmt.bindText(1, value);
        if (filter.trigger) |value| try stmt.bindText(2, value);
        if (filter.trace_id) |value| try stmt.bindText(7, value);
        if (filter.status) |status| if (status == .kind) try stmt.bindText(3, status.kind);
        if (filter.before) |value| try stmt.bindInt64(4, value);
        if (filter.after) |value| try stmt.bindInt64(5, value);
        try stmt.bindInt64(6, @as(i64, @intCast(@min(@max(filter.limit, 1), max_page_size))));

        var records: std.ArrayList(Record) = .empty;
        errdefer records.deinit(allocator);
        while (try stmt.next()) try records.append(allocator, try readRecord(allocator, stmt, false));
        return records.toOwnedSlice(allocator);
    }

    /// The latest attempt of an invocation, with its logs.
    pub fn get(self: Repository, allocator: std.mem.Allocator, id: []const u8) !?Record {
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("SELECT " ++ full_columns ++ " FROM invocations WHERE id = ? ORDER BY attempt DESC, seq DESC LIMIT 1;");
        defer stmt.deinit();
        try stmt.bindText(1, id);
        if (!try stmt.next()) return null;
        return try readRecord(allocator, stmt, true);
    }
};

fn pruneLocked(db: *Db, retention: Retention, now_ms: i64) !usize {
    var deleted: usize = 0;
    {
        const stmt = try db.prepare("DELETE FROM invocations WHERE seq <= (SELECT seq FROM invocations ORDER BY seq DESC LIMIT 1 OFFSET ?);");
        defer stmt.deinit();
        try stmt.bindInt64(1, @as(i64, @intCast(retention.max_rows)));
        try stmt.expectDone();
        deleted += @intCast(db.changes());
    }
    {
        const stmt = try db.prepare("DELETE FROM invocations WHERE started_at_ms < ?;");
        defer stmt.deinit();
        try stmt.bindInt64(1, now_ms - retention.max_age_ms);
        try stmt.expectDone();
        deleted += @intCast(db.changes());
    }
    {
        // The rows stay; only their captured events go.
        const stmt = try db.prepare("UPDATE invocations SET event = NULL WHERE event IS NOT NULL AND started_at_ms < ?;");
        defer stmt.deinit();
        try stmt.bindInt64(1, now_ms - retention.max_event_age_ms);
        try stmt.expectDone();
    }
    return deleted;
}

fn readRecord(allocator: std.mem.Allocator, stmt: db_mod.Statement, full: bool) !Record {
    var record = Record{
        .seq = stmt.readInt64(0),
        .id = try allocator.dupe(u8, stmt.readText(1) orelse ""),
        .function = try allocator.dupe(u8, stmt.readText(2) orelse ""),
        .version = stmt.readInt64(3),
        .trigger = try allocator.dupe(u8, stmt.readText(4) orelse ""),
        .attempt = stmt.readInt64(5),
        .started_at_ms = stmt.readInt64(6),
        .queue_ms = stmt.readInt64(7),
        .duration_ms = stmt.readInt64(8),
        .status = try allocator.dupe(u8, stmt.readText(9) orelse ""),
        .error_name = try optionalText(allocator, stmt, 10),
        .error_message = try optionalText(allocator, stmt, 11),
        .trace_id = try optionalText(allocator, stmt, 12),
        .parent_id = try optionalText(allocator, stmt, 13),
    };
    if (full) {
        record.error_stack = try optionalText(allocator, stmt, 14);
        record.logs = try allocator.dupe(u8, stmt.readText(15) orelse "");
        record.logs_dropped = stmt.readInt64(16);
        record.host_calls = try optionalText(allocator, stmt, 17);
        record.event = try optionalText(allocator, stmt, 18);
    }
    return record;
}

fn optionalText(allocator: std.mem.Allocator, stmt: db_mod.Statement, column: usize) !?[]const u8 {
    if (stmt.isNull(column)) return null;
    return try allocator.dupe(u8, stmt.readText(column) orelse "");
}

const testing = std.testing;
const dbstore = @import("../../../lib/db/dbstore.zig");

fn openTestDb(tmp: *testing.TmpDir) !*Db {
    const directory = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const path = try std.fs.path.join(testing.allocator, &.{ directory, "tenant.db" });
    defer testing.allocator.free(path);
    const db = try dbstore.create(testing.allocator, path);
    errdefer db.destroy();
    try ensureSchema(db);
    return db;
}

fn sample(id: []const u8, function: []const u8, status: []const u8, started_at_ms: i64) Record {
    return .{ .id = id, .function = function, .version = 1, .trigger = "http", .attempt = 1, .started_at_ms = started_at_ms, .queue_ms = 0, .duration_ms = 3, .status = status };
}

test "invocation records filter, page, follow and prune" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const db = try openTestDb(&tmp);
    defer db.destroy();
    const repo = Repository.init(db);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var failed = sample("i-2", "pay", "exception", 1_000);
    failed.error_name = "TypeError";
    failed.error_message = "x is undefined";
    failed.error_stack = "    at handler (pay.js:1:2)";
    failed.logs = "{\"atMs\":1,\"level\":\"info\",\"message\":\"start\"}";
    failed.logs_dropped = 2;
    failed.host_calls = "{\"kv\":{\"calls\":2,\"ms\":0.125}}";
    try repo.insertAll(&.{ sample("i-1", "pay", "ok", 1_000), failed, sample("i-3", "ship", "timeout", 1_000) }, .{}, 1_000);

    const newest = try repo.list(a, .{});
    try testing.expectEqual(@as(usize, 3), newest.len);
    try testing.expectEqualStrings("i-3", newest[0].id);
    try testing.expectEqualStrings("", newest[1].logs);

    const failures = try repo.list(a, .{ .status = .failed });
    try testing.expectEqual(@as(usize, 2), failures.len);
    const pay_failures = try repo.list(a, .{ .status = .failed, .function = "pay" });
    try testing.expectEqual(@as(usize, 1), pay_failures.len);
    try testing.expectEqualStrings("TypeError", pay_failures[0].error_name.?);
    try testing.expectEqual(@as(usize, 1), (try repo.list(a, .{ .status = Status.parse("timeout") })).len);
    try testing.expectEqual(@as(usize, 0), (try repo.list(a, .{ .trigger = "schedule" })).len);

    const page = try repo.list(a, .{ .limit = 1 });
    const older = try repo.list(a, .{ .before = page[0].seq, .limit = 1 });
    try testing.expectEqualStrings("i-2", older[0].id);
    const newer = try repo.list(a, .{ .after = newest[2].seq });
    try testing.expectEqualStrings("i-2", newer[0].id);
    try testing.expectEqualStrings("i-3", newer[1].id);

    const record = (try repo.get(a, "i-2")).?;
    try testing.expectEqualStrings("    at handler (pay.js:1:2)", record.error_stack.?);
    try testing.expectEqual(@as(i64, 2), record.logs_dropped);
    try testing.expectEqualStrings("{\"kv\":{\"calls\":2,\"ms\":0.125}}", record.host_calls.?);
    try testing.expect(newest[1].host_calls == null);
    try testing.expect(std.mem.indexOf(u8, record.logs, "start") != null);
    try testing.expect((try repo.get(a, "missing")) == null);

    // A retry of i-2 is the record `get` returns.
    var retry = sample("i-2", "pay", "ok", 2_000);
    retry.attempt = 2;
    try repo.insertAll(&.{retry}, .{}, 2_000);
    try testing.expectEqualStrings("ok", (try repo.get(a, "i-2")).?.status);

    // Count: keep the newest two. Age: drop what started before 1500.
    try testing.expectEqual(@as(usize, 2), try repo.prune(.{ .max_rows = 2 }, 2_000));
    try testing.expectEqual(@as(usize, 1), try repo.prune(.{ .max_age_ms = 500 }, 2_000));
    const left = try repo.list(a, .{});
    try testing.expectEqual(@as(usize, 1), left.len);
    try testing.expectEqual(@as(i64, 2), left[0].attempt);
}

test "a table from an earlier build gains the new columns" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const path = try std.fs.path.join(testing.allocator, &.{ directory, "tenant.db" });
    defer testing.allocator.free(path);
    const db = try dbstore.create(testing.allocator, path);
    defer db.destroy();
    // The table as the first invocation-records build created it.
    try db.exec("CREATE TABLE invocations (seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT NOT NULL, function TEXT NOT NULL, " ++
        "version INTEGER NOT NULL, trigger TEXT NOT NULL, attempt INTEGER NOT NULL, started_at_ms INTEGER NOT NULL, " ++
        "queue_ms INTEGER NOT NULL, duration_ms INTEGER NOT NULL, status TEXT NOT NULL, error_name TEXT, error_message TEXT, " ++
        "error_stack TEXT, logs TEXT NOT NULL DEFAULT '', logs_dropped INTEGER NOT NULL DEFAULT 0);");
    try ensureSchema(db);
    try ensureSchema(db);
    try testing.expect(hasColumn(db, "event"));

    var record = sample("i-1", "pay", "ok", 1_000);
    record.trace_id = "4bf92f3577b34da6a3ce929d0e0e4736";
    record.host_calls = "{}";
    const repo = Repository.init(db);
    try repo.insertAll(&.{record}, .{}, 1_000);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const read = (try repo.get(arena.allocator(), "i-1")).?;
    try testing.expectEqualStrings("4bf92f3577b34da6a3ce929d0e0e4736", read.trace_id.?);
    try testing.expectEqualStrings("{}", read.host_calls.?);
}

test "captured events are cleared before their records" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const db = try openTestDb(&tmp);
    defer db.destroy();
    const repo = Repository.init(db);
    var old = sample("i-old", "pay", "ok", 1_000);
    old.event = "{\"n\":1}";
    var recent = sample("i-new", "pay", "ok", 5_000);
    recent.event = "{\"n\":2}";
    const retention = Retention{ .max_event_age_ms = 3_000 };
    try repo.insertAll(&.{ old, recent }, retention, 5_000);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const kept = (try repo.get(a, "i-old")).?;
    try testing.expect(kept.event == null);
    try testing.expectEqualStrings("{\"n\":2}", (try repo.get(a, "i-new")).?.event.?);
    try testing.expect((try repo.list(a, .{}))[0].event == null);
}
