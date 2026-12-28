const std = @import("std");

const db_mod = @import("../../../lib/db.zig");
const Db = db_mod.Db;

pub const max_batch_size: usize = 100;
pub const max_lease_duration_ms: i64 = 86_400_000;
pub const max_retention_batch_size: usize = 1000;

pub const Event = struct {
    tenant_id: []u8,
    event_id: []u8,
    destination: []u8,
    event_type: []u8,
    aggregate_id: []u8,
    payload: []u8,
    attempts: i64,
    available_at_ms: i64,
    created_at_ms: i64,
    lease_token: []u8,
    lease_expires_at_ms: i64,

    pub fn deinit(self: *Event, allocator: std.mem.Allocator) void {
        allocator.free(self.event_id);
        allocator.free(self.tenant_id);
        allocator.free(self.destination);
        allocator.free(self.event_type);
        allocator.free(self.aggregate_id);
        allocator.free(self.payload);
        allocator.free(self.lease_token);
    }
};

pub const EnqueueInput = struct {
    tenant_id: []const u8,
    event_id: []const u8,
    destination: []const u8,
    event_type: []const u8,
    aggregate_id: []const u8,
    payload: []const u8,
    available_at_ms: i64,
    created_at_ms: i64,
};

pub fn enqueueInTransaction(db: *Db, event: EnqueueInput) !void {
    try insertEvent(db, event, "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES(?, ?, ?, ?, ?, ?, ?, ?);");
}

/// Enqueue unless an event with the same ID exists, delivered or not. For
/// producers that derive the ID from their input and may produce it again
/// after a crash.
pub fn enqueueIfAbsentInTransaction(db: *Db, event: EnqueueInput) !void {
    try insertEvent(db, event, "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES(?, ?, ?, ?, ?, ?, ?, ?) ON CONFLICT(tenant_id, event_id) DO NOTHING;");
}

fn insertEvent(db: *Db, event: EnqueueInput, sql: []const u8) !void {
    if (event.tenant_id.len == 0) return error.InvalidTenantId;
    const stmt = try db.prepare(sql);
    defer stmt.deinit();
    try stmt.bindText(1, event.tenant_id);
    try stmt.bindText(2, event.event_id);
    try stmt.bindText(3, event.destination);
    try stmt.bindText(4, event.event_type);
    try stmt.bindText(5, event.aggregate_id);
    try stmt.bindBlob(6, event.payload);
    try stmt.bindInt64(7, event.available_at_ms);
    try stmt.bindInt64(8, event.created_at_ms);
    try stmt.expectDone();
}

pub const Batch = struct {
    events: []Event,

    pub fn deinit(self: *Batch, allocator: std.mem.Allocator) void {
        for (self.events) |*event| event.deinit(allocator);
        allocator.free(self.events);
        self.* = undefined;
    }
};

pub const Repository = struct {
    db: *Db,

    pub fn init(db: *Db) Repository {
        return .{ .db = db };
    }

    pub fn recoverExpired(self: Repository, tenant_id: []const u8, now_ms: i64) !usize {
        try validateTenant(tenant_id);
        try validateTimestamp(now_ms);
        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        const tx = transaction.db();
        const stmt = try tx.prepare(
            "UPDATE outbox SET state = 'pending', lease_expires_at_ms = NULL, lease_token = NULL, delivered_at_ms = NULL " ++
                "WHERE tenant_id = ? AND state = 'processing' AND lease_expires_at_ms IS NOT NULL AND lease_expires_at_ms <= ?;",
        );
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindInt64(2, now_ms);
        try stmt.expectDone();
        const count: usize = @intCast(tx.changes());
        try transaction.commit();
        return count;
    }

    pub fn claimReady(
        self: Repository,
        allocator: std.mem.Allocator,
        tenant_id: []const u8,
        now_ms: i64,
        limit: usize,
        lease_duration_ms: i64,
    ) !Batch {
        return self.claimReadyBounded(allocator, tenant_id, now_ms, limit, lease_duration_ms, null);
    }

    /// Claim ready rows while atomically enforcing an active-queue limit.
    /// The depth check and lease updates share this transaction, so concurrent
    /// relay workers cannot admit a batch based on a stale pre-check.
    pub fn claimReadyBounded(
        self: Repository,
        allocator: std.mem.Allocator,
        tenant_id: []const u8,
        now_ms: i64,
        limit: usize,
        lease_duration_ms: i64,
        queue_limit: ?usize,
    ) !Batch {
        try validateTenant(tenant_id);
        try validateTimestamp(now_ms);
        try validateLimit(limit);
        try validateLeaseDuration(lease_duration_ms);
        if (queue_limit) |value| if (value == 0) return error.InvalidQueueDepth;
        if (now_ms > std.math.maxInt(i64) - lease_duration_ms) return error.TimestampOverflow;

        var io_backend = std.Io.Threaded.init(std.heap.page_allocator, .{});
        defer io_backend.deinit();

        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        const tx = transaction.db();
        try recoverExpiredInTransaction(tx, tenant_id, now_ms);
        var claim_limit = limit;
        if (queue_limit) |value| {
            const queue_limit_i64 = std.math.cast(i64, value) orelse return error.InvalidQueueDepth;
            const depth = try tx.prepare("SELECT COUNT(*) FROM outbox WHERE tenant_id = ? AND state IN ('pending', 'processing');");
            defer depth.deinit();
            try depth.bindText(1, tenant_id);
            try depth.expectRow();
            const active_depth = depth.readInt64(0);
            if (active_depth >= queue_limit_i64) return error.QueueLimitReached;
            claim_limit = @min(limit, @as(usize, @intCast(queue_limit_i64 - active_depth)));
        }

        const select = try tx.prepare(
            "SELECT tenant_id, event_id, destination, event_type, aggregate_id, payload, attempts, available_at_ms, created_at_ms " ++
                "FROM outbox WHERE tenant_id = ? AND state = 'pending' AND available_at_ms <= ? " ++
                "ORDER BY available_at_ms, created_at_ms, event_id LIMIT ?;",
        );
        defer select.deinit();
        try select.bindText(1, tenant_id);
        try select.bindInt64(2, now_ms);
        try select.bindInt64(3, @as(i64, @intCast(claim_limit)));

        var events = std.ArrayList(Event).empty;
        errdefer {
            for (events.items) |*event| event.deinit(allocator);
            events.deinit(allocator);
        }
        while (true) {
            switch (select.step()) {
                .done => break,
                .other => return error.SqliteStepFailed,
                .row => {},
            }
            if (select.readInt64(6) == std.math.maxInt(i64)) return error.AttemptsOverflow;
            const token = try newToken(allocator, io_backend.io());
            var event = Event{
                .tenant_id = &.{},
                .event_id = &.{},
                .destination = &.{},
                .event_type = &.{},
                .aggregate_id = &.{},
                .payload = &.{},
                .attempts = select.readInt64(6),
                .available_at_ms = select.readInt64(7),
                .created_at_ms = select.readInt64(8),
                .lease_token = token,
                .lease_expires_at_ms = now_ms + lease_duration_ms,
            };
            errdefer event.deinit(allocator);
            event.tenant_id = try allocator.dupe(u8, select.readText(0) orelse return error.InvalidOutboxRow);
            event.event_id = try allocator.dupe(u8, select.readText(1) orelse return error.InvalidOutboxRow);
            event.destination = try allocator.dupe(u8, select.readText(2) orelse return error.InvalidOutboxRow);
            event.event_type = try allocator.dupe(u8, select.readText(3) orelse return error.InvalidOutboxRow);
            event.aggregate_id = try allocator.dupe(u8, select.readText(4) orelse return error.InvalidOutboxRow);
            event.payload = try allocator.dupe(u8, select.readBlob(5) orelse return error.InvalidOutboxRow);
            try claimOne(tx, event.tenant_id, event.event_id, event.lease_token, event.lease_expires_at_ms);
            try events.append(allocator, event);
        }

        const owned_events = try events.toOwnedSlice(allocator);
        errdefer {
            for (owned_events) |*event| event.deinit(allocator);
            allocator.free(owned_events);
        }
        try transaction.commit();
        return .{ .events = owned_events };
    }

    pub fn acknowledgeDelivered(self: Repository, tenant_id: []const u8, event_id: []const u8, lease_token: []const u8, delivered_at_ms: i64) !bool {
        try validateTenant(tenant_id);
        try validateTimestamp(delivered_at_ms);
        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        const tx = transaction.db();
        const stmt = try tx.prepare(
            "UPDATE outbox SET state = 'delivered', delivered_at_ms = ?, lease_expires_at_ms = NULL, lease_token = NULL " ++
                "WHERE tenant_id = ? AND event_id = ? AND state = 'processing' AND lease_token = ?;",
        );
        defer stmt.deinit();
        try stmt.bindInt64(1, delivered_at_ms);
        try stmt.bindText(2, tenant_id);
        try stmt.bindText(3, event_id);
        try stmt.bindText(4, lease_token);
        try stmt.expectDone();
        const matched = tx.changes() == 1;
        try transaction.commit();
        return matched;
    }

    /// Move the currently leased event back to the ready queue. The lease
    /// token is part of the predicate so an expired worker cannot overwrite a
    /// newer claim's result.
    pub fn scheduleRetry(
        self: Repository,
        tenant_id: []const u8,
        event_id: []const u8,
        lease_token: []const u8,
        available_at_ms: i64,
        last_error: []const u8,
    ) !bool {
        try validateTenant(tenant_id);
        try validateTimestamp(available_at_ms);
        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        const tx = transaction.db();
        const stmt = try tx.prepare(
            "UPDATE outbox SET state = 'pending', available_at_ms = ?, lease_expires_at_ms = NULL, lease_token = NULL, delivered_at_ms = NULL, last_error = ? " ++
                "WHERE tenant_id = ? AND event_id = ? AND state = 'processing' AND lease_token = ?;",
        );
        defer stmt.deinit();
        try stmt.bindInt64(1, available_at_ms);
        try stmt.bindText(2, last_error);
        try stmt.bindText(3, tenant_id);
        try stmt.bindText(4, event_id);
        try stmt.bindText(5, lease_token);
        try stmt.expectDone();
        const matched = tx.changes() == 1;
        try transaction.commit();
        return matched;
    }

    /// Permanently stop delivery for the currently leased event.
    pub fn deadLetter(self: Repository, tenant_id: []const u8, event_id: []const u8, lease_token: []const u8, last_error: []const u8) !bool {
        try validateTenant(tenant_id);
        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        const tx = transaction.db();
        const stmt = try tx.prepare(
            "UPDATE outbox SET state = 'dead', lease_expires_at_ms = NULL, lease_token = NULL, delivered_at_ms = NULL, last_error = ? " ++
                "WHERE tenant_id = ? AND event_id = ? AND state = 'processing' AND lease_token = ?;",
        );
        defer stmt.deinit();
        try stmt.bindText(1, last_error);
        try stmt.bindText(2, tenant_id);
        try stmt.bindText(3, event_id);
        try stmt.bindText(4, lease_token);
        try stmt.expectDone();
        const matched = tx.changes() == 1;
        try transaction.commit();
        return matched;
    }

    /// Delete at most `limit` delivered rows strictly older than `cutoff_ms`.
    /// The strict boundary makes repeated cleanup calls safe and predictable.
    pub fn retainDelivered(self: Repository, tenant_id: []const u8, cutoff_ms: i64, limit: usize) !usize {
        try validateTenant(tenant_id);
        try validateTimestamp(cutoff_ms);
        if (limit == 0 or limit > max_retention_batch_size) return error.InvalidRetentionLimit;
        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        const tx = transaction.db();
        const stmt = try tx.prepare(
            "DELETE FROM outbox WHERE tenant_id = ? AND state = 'delivered' AND delivered_at_ms < ? " ++
                "AND rowid IN (SELECT rowid FROM outbox WHERE tenant_id = ? AND state = 'delivered' AND delivered_at_ms < ? ORDER BY delivered_at_ms, event_id LIMIT ?);",
        );
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindInt64(2, cutoff_ms);
        try stmt.bindText(3, tenant_id);
        try stmt.bindInt64(4, cutoff_ms);
        try stmt.bindInt64(5, @as(i64, @intCast(limit)));
        try stmt.expectDone();
        const count: usize = @intCast(tx.changes());
        try transaction.commit();
        return count;
    }

    /// Replay at most `limit` dead rows. Replayed rows retain their event id
    /// and payload, but lose stale delivery diagnostics and become claimable.
    pub fn replayDead(self: Repository, tenant_id: []const u8, now_ms: i64, limit: usize) !usize {
        try validateTenant(tenant_id);
        try validateTimestamp(now_ms);
        if (limit == 0 or limit > max_batch_size) return error.InvalidReplayLimit;
        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        const tx = transaction.db();
        const stmt = try tx.prepare(
            "UPDATE outbox SET state = 'pending', attempts = 0, available_at_ms = ?, lease_expires_at_ms = NULL, lease_token = NULL, delivered_at_ms = NULL, last_error = NULL " ++
                "WHERE tenant_id = ? AND rowid IN (SELECT rowid FROM outbox WHERE tenant_id = ? AND state = 'dead' ORDER BY created_at_ms, event_id LIMIT ?);",
        );
        defer stmt.deinit();
        try stmt.bindInt64(1, now_ms);
        try stmt.bindText(2, tenant_id);
        try stmt.bindText(3, tenant_id);
        try stmt.bindInt64(4, @as(i64, @intCast(limit)));
        try stmt.expectDone();
        const count: usize = @intCast(tx.changes());
        try transaction.commit();
        return count;
    }

    /// A dead event, for an operator to inspect before replaying it.
    pub const DeadEvent = struct {
        event_id: []u8,
        aggregate_id: []u8,
        payload: []u8,
        attempts: i64,
        created_at_ms: i64,
        last_error: ?[]u8,

        pub fn deinit(self: *DeadEvent, allocator: std.mem.Allocator) void {
            allocator.free(self.event_id);
            allocator.free(self.aggregate_id);
            allocator.free(self.payload);
            if (self.last_error) |text| allocator.free(text);
        }
    };

    /// The oldest dead events of one destination, at most `limit`. Free
    /// each and the slice.
    pub fn listDeadFor(self: Repository, allocator: std.mem.Allocator, tenant_id: []const u8, destination: []const u8, limit: usize) ![]DeadEvent {
        try validateTenant(tenant_id);
        if (limit == 0 or limit > max_batch_size) return error.InvalidBatchLimit;
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("SELECT event_id, aggregate_id, payload, attempts, created_at_ms, last_error FROM outbox " ++
            "WHERE tenant_id = ? AND destination = ? AND state = 'dead' ORDER BY created_at_ms, event_id LIMIT ?;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, destination);
        try stmt.bindInt64(3, @as(i64, @intCast(limit)));
        var events: std.ArrayList(DeadEvent) = .empty;
        errdefer {
            for (events.items) |*event| event.deinit(allocator);
            events.deinit(allocator);
        }
        while (try stmt.next()) {
            const event_id = try allocator.dupe(u8, stmt.readText(0) orelse "");
            errdefer allocator.free(event_id);
            const aggregate_id = try allocator.dupe(u8, stmt.readText(1) orelse "");
            errdefer allocator.free(aggregate_id);
            const payload = try allocator.dupe(u8, stmt.readBlob(2) orelse "");
            errdefer allocator.free(payload);
            const last_error = if (stmt.readText(5)) |text| try allocator.dupe(u8, text) else null;
            errdefer if (last_error) |text| allocator.free(text);
            try events.append(allocator, .{
                .event_id = event_id,
                .aggregate_id = aggregate_id,
                .payload = payload,
                .attempts = stmt.readInt64(3),
                .created_at_ms = stmt.readInt64(4),
                .last_error = last_error,
            });
        }
        return events.toOwnedSlice(allocator);
    }

    /// As `replayDead`, for one destination only, and when `event_ids` is
    /// not null only those events. Ids that are not dead events of the
    /// destination are ignored.
    pub fn replayDeadFor(self: Repository, tenant_id: []const u8, destination: []const u8, event_ids: ?[]const []const u8, now_ms: i64, limit: usize) !usize {
        try validateTenant(tenant_id);
        try validateTimestamp(now_ms);
        if (limit == 0 or limit > max_batch_size) return error.InvalidReplayLimit;
        if (event_ids) |ids| if (ids.len > limit) return error.InvalidReplayLimit;
        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        const tx = transaction.db();
        const replay = "UPDATE outbox SET state = 'pending', attempts = 0, available_at_ms = ?, lease_expires_at_ms = NULL, lease_token = NULL, delivered_at_ms = NULL, last_error = NULL ";
        var count: usize = 0;
        if (event_ids) |ids| {
            const stmt = try tx.prepare(replay ++ "WHERE tenant_id = ? AND event_id = ? AND destination = ? AND state = 'dead';");
            defer stmt.deinit();
            for (ids) |id| {
                try stmt.reset();
                try stmt.bindInt64(1, now_ms);
                try stmt.bindText(2, tenant_id);
                try stmt.bindText(3, id);
                try stmt.bindText(4, destination);
                try stmt.expectDone();
                count += @intCast(tx.changes());
            }
        } else {
            const stmt = try tx.prepare(replay ++ "WHERE tenant_id = ? AND rowid IN (SELECT rowid FROM outbox WHERE tenant_id = ? AND destination = ? AND state = 'dead' ORDER BY created_at_ms, event_id LIMIT ?);");
            defer stmt.deinit();
            try stmt.bindInt64(1, now_ms);
            try stmt.bindText(2, tenant_id);
            try stmt.bindText(3, tenant_id);
            try stmt.bindText(4, destination);
            try stmt.bindInt64(5, @as(i64, @intCast(limit)));
            try stmt.expectDone();
            count = @intCast(tx.changes());
        }
        try transaction.commit();
        return count;
    }

    /// Count rows that still consume relay capacity. This is intentionally a
    /// single SQLite statement so the relay never bases backpressure on a
    /// partially observed set of rows.
    pub fn queueDepth(self: Repository, tenant_id: []const u8) !usize {
        try validateTenant(tenant_id);
        self.db.lock();
        defer self.db.unlock();

        const stmt = try self.db.prepare("SELECT COUNT(*) FROM outbox WHERE tenant_id = ? AND state IN ('pending', 'processing');");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.expectRow();
        return @intCast(stmt.readInt64(0));
    }

    /// `queueDepth` restricted to one producer: events of `event_type` for
    /// `aggregate_id`. Workers (ADR-0008) use it for backpressure.
    pub fn queueDepthFor(self: Repository, tenant_id: []const u8, event_type: []const u8, aggregate_id: []const u8) !usize {
        try validateTenant(tenant_id);
        self.db.lock();
        defer self.db.unlock();

        const stmt = try self.db.prepare("SELECT COUNT(*) FROM outbox WHERE tenant_id = ? AND event_type = ? AND aggregate_id = ? AND state IN ('pending', 'processing');");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindText(2, event_type);
        try stmt.bindText(3, aggregate_id);
        try stmt.expectRow();
        return @intCast(stmt.readInt64(0));
    }
};

fn validateTimestamp(value: i64) !void {
    if (value < 0) return error.InvalidTimestamp;
}

fn validateTenant(tenant_id: []const u8) !void {
    if (tenant_id.len == 0) return error.InvalidTenantId;
}

fn validateLimit(limit: usize) !void {
    if (limit == 0 or limit > max_batch_size) return error.InvalidBatchLimit;
}

fn validateLeaseDuration(value: i64) !void {
    if (value <= 0 or value > max_lease_duration_ms) return error.InvalidLeaseDuration;
}

fn recoverExpiredInTransaction(tx: *Db, tenant_id: []const u8, now_ms: i64) !void {
    const stmt = try tx.prepare(
        "UPDATE outbox SET state = 'pending', lease_expires_at_ms = NULL, lease_token = NULL, delivered_at_ms = NULL " ++
            "WHERE tenant_id = ? AND state = 'processing' AND lease_expires_at_ms IS NOT NULL AND lease_expires_at_ms <= ?;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, tenant_id);
    try stmt.bindInt64(2, now_ms);
    try stmt.expectDone();
}

fn claimOne(tx: *Db, tenant_id: []const u8, event_id: []const u8, token: []const u8, expiry: i64) !void {
    const stmt = try tx.prepare(
        "UPDATE outbox SET state = 'processing', attempts = attempts + 1, lease_expires_at_ms = ?, lease_token = ? " ++
            "WHERE tenant_id = ? AND event_id = ? AND state = 'pending';",
    );
    defer stmt.deinit();
    try stmt.bindInt64(1, expiry);
    try stmt.bindText(2, token);
    try stmt.bindText(3, tenant_id);
    try stmt.bindText(4, event_id);
    try stmt.expectDone();
    if (tx.changes() != 1) return error.OutboxClaimLost;
}

fn newToken(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var random_bytes: [16]u8 = undefined;
    io.random(&random_bytes);
    const token = std.fmt.bytesToHex(random_bytes, .lower);
    return allocator.dupe(u8, &token);
}

test "outbox claim is bounded, ordered, copied, and fenced" {
    const dbstore = @import("../../../lib/db/dbstore.zig");
    const migrations = @import("../../migrations.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "outbox.db" });
    defer std.testing.allocator.free(path);

    const db = try dbstore.create(std.testing.allocator, path);
    defer db.destroy();
    try migrations.run(db);
    try db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES " ++
            "('tenant-a', 'late', 'mqtt', 'update', 'a', X'09', 20, 20)," ++
            "('tenant-a', 'first', 'mqtt', 'update', 'a', X'010200', 10, 20)," ++
            "('tenant-a', 'second', 'http', 'delete', 'b', X'ff00', 10, 30)," ++
            "('tenant-a', 'future', 'http', 'update', 'c', X'aa', 100, 40);",
    );

    const repository = Repository.init(db);
    var batch = try repository.claimReady(std.testing.allocator, "tenant-a", 20, 2, 50);
    defer batch.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), batch.events.len);
    try std.testing.expectEqualStrings("first", batch.events[0].event_id);
    try std.testing.expectEqualStrings("second", batch.events[1].event_id);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x01, 0x02, 0x00 }, batch.events[0].payload);
    try std.testing.expectEqual(@as(i64, 70), batch.events[0].lease_expires_at_ms);
    try std.testing.expect(batch.events[0].lease_token.len > 0);
    try std.testing.expect(!std.mem.eql(u8, batch.events[0].lease_token, batch.events[1].lease_token));

    const second_db = try dbstore.create(std.testing.allocator, path);
    defer second_db.destroy();
    var second_batch = try Repository.init(second_db).claimReady(std.testing.allocator, "tenant-a", 20, 2, 50);
    defer second_batch.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), second_batch.events.len);
    try std.testing.expectEqualStrings("late", second_batch.events[0].event_id);

    batch.events[0].payload[0] = 0xff;
    try std.testing.expectEqual(@as(u8, 0xff), batch.events[0].payload[0]);
    try std.testing.expectEqualStrings("second", batch.events[1].event_id);

    try std.testing.expect(!try repository.acknowledgeDelivered("tenant-a", batch.events[0].event_id, "wrong-token", 30));
    try std.testing.expect(try repository.acknowledgeDelivered("tenant-a", batch.events[0].event_id, batch.events[0].lease_token, 30));
    batch.events[0].event_id[0] = 'X';
    try std.testing.expect(!try repository.acknowledgeDelivered("tenant-a", batch.events[0].event_id, batch.events[0].lease_token, 31));
    try std.testing.expectEqual(@as(usize, 0), try repository.recoverExpired("tenant-a", 69));
    try std.testing.expectEqual(@as(usize, 2), try repository.recoverExpired("tenant-a", 70));
    try std.testing.expect(!try repository.acknowledgeDelivered("tenant-a", batch.events[1].event_id, batch.events[1].lease_token, 71));
}

test "outbox recovery is inclusive and reclaimed claims get a new token" {
    const dbstore = @import("../../../lib/db/dbstore.zig");
    const migrations = @import("../../migrations.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "outbox.db" });
    defer std.testing.allocator.free(path);
    const db = try dbstore.create(std.testing.allocator, path);
    defer db.destroy();
    try migrations.run(db);
    try db.exec("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', 'event', 'mqtt', 'update', 'a', X'01', 0, 0);");
    const repository = Repository.init(db);
    var first = try repository.claimReady(std.testing.allocator, "tenant-a", 10, 1, 10);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), try repository.recoverExpired("tenant-a", 20));
    try std.testing.expect(!try repository.acknowledgeDelivered("tenant-a", first.events[0].event_id, first.events[0].lease_token, 21));
    var second = try repository.claimReady(std.testing.allocator, "tenant-a", 20, 1, 10);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), second.events.len);
    try std.testing.expect(!std.mem.eql(u8, first.events[0].lease_token, second.events[0].lease_token));
    try std.testing.expect(try repository.acknowledgeDelivered("tenant-a", second.events[0].event_id, second.events[0].lease_token, 21));
    try std.testing.expectEqual(@as(usize, 0), try repository.recoverExpired("tenant-a", 100));
}

test "outbox claim validates bounds before starting a transaction" {
    const dbstore = @import("../../../lib/db/dbstore.zig");
    const migrations = @import("../../migrations.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "outbox.db" });
    defer std.testing.allocator.free(path);
    const db = try dbstore.create(std.testing.allocator, path);
    defer db.destroy();
    try migrations.run(db);
    const repository = Repository.init(db);
    try std.testing.expectError(error.InvalidBatchLimit, repository.claimReady(std.testing.allocator, "tenant-a", 0, 0, 1));
    try std.testing.expectError(error.InvalidBatchLimit, repository.claimReady(std.testing.allocator, "tenant-a", 0, max_batch_size + 1, 1));
    try std.testing.expectError(error.InvalidLeaseDuration, repository.claimReady(std.testing.allocator, "tenant-a", 0, 1, 0));
    try std.testing.expectError(error.InvalidTimestamp, repository.claimReady(std.testing.allocator, "tenant-a", -1, 1, 1));
    try std.testing.expectError(error.InvalidTimestamp, repository.recoverExpired("tenant-a", -1));
    try std.testing.expectError(error.InvalidTimestamp, repository.acknowledgeDelivered("tenant-a", "unknown", "token", -1));
}
