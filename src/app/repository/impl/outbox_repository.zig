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
    /// The lane the events are from; null when there are none.
    lane: ?[]u8 = null,

    pub fn deinit(self: *Batch, allocator: std.mem.Allocator) void {
        for (self.events) |*event| event.deinit(allocator);
        allocator.free(self.events);
        if (self.lane) |lane| allocator.free(lane);
        self.* = undefined;
    }
};

/// Delivered rows stay for a day and are most of the table. What the relay
/// does for every event, and the cleanup, must not read them all: besides the
/// indexes of ready rows and of leases, each state has one of its own.
pub const state_indexes =
    "CREATE INDEX IF NOT EXISTS outbox_processing ON outbox(tenant_id) WHERE state = 'processing';" ++
    "CREATE INDEX IF NOT EXISTS outbox_delivered_by_time ON outbox(tenant_id, delivered_at_ms, event_id) WHERE state = 'delivered';" ++
    "CREATE INDEX IF NOT EXISTS outbox_dead_by_created ON outbox(tenant_id, created_at_ms, event_id) WHERE state = 'dead';";

// Each state has an index of its own rows only, which SQLite uses when a
// query names that one state: `state IN (...)` would read the whole table.
const processing_sql = "SELECT COUNT(*) FROM outbox WHERE tenant_id = ? AND state = 'processing';";
const depth_sql = "SELECT (SELECT COUNT(*) FROM outbox WHERE tenant_id = ?1 AND state = 'pending') + " ++
    "(SELECT COUNT(*) FROM outbox WHERE tenant_id = ?1 AND state = 'processing');";
const depth_for_sql = "SELECT (SELECT COUNT(*) FROM outbox WHERE tenant_id = ?1 AND event_type = ?2 AND aggregate_id = ?3 AND state = 'pending') + " ++
    "(SELECT COUNT(*) FROM outbox WHERE tenant_id = ?1 AND event_type = ?2 AND aggregate_id = ?3 AND state = 'processing');";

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

    /// Claim ready rows with at most `queue_limit` rows claimed at a time.
    /// The check and the lease updates share this transaction, so concurrent
    /// relay workers cannot admit a batch based on a stale pre-check. Rows
    /// that wait, for their time or for a relay, do not count: a limit on
    /// them would stop the relay that has to work them off.
    pub fn claimReadyBounded(
        self: Repository,
        allocator: std.mem.Allocator,
        tenant_id: []const u8,
        now_ms: i64,
        limit: usize,
        lease_duration_ms: i64,
        queue_limit: ?usize,
    ) !Batch {
        return self.claim(allocator, tenant_id, now_ms, limit, lease_duration_ms, queue_limit, .{});
    }

    /// Which rows may be delivered at the same time: rows of one lane are
    /// delivered in order, one after the other.
    pub const Lanes = struct {
        /// An SQL expression over a row's columns that names its lane.
        lane_sql: []const u8 = "''",
        /// Lanes being delivered now; their rows are not claimed.
        busy: []const []const u8 = &.{},
        /// Whether the rows of a lane are claimed several at a time. Rows
        /// that take long are better claimed one by one, so that the last
        /// one's lease does not expire while it waits for the others.
        batches: *const fn (lane: []const u8) bool = allBatches,

        pub const max_busy = 16;

        fn allBatches(_: []const u8) bool {
            return true;
        }
    };

    /// Like `claimReadyBounded`, from the lane of the first ready row whose
    /// lane is not busy.
    pub fn claim(
        self: Repository,
        allocator: std.mem.Allocator,
        tenant_id: []const u8,
        now_ms: i64,
        limit: usize,
        lease_duration_ms: i64,
        queue_limit: ?usize,
        lanes: Lanes,
    ) !Batch {
        if (lanes.busy.len > Lanes.max_busy) return error.InvalidLanes;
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
            const depth = try tx.prepare(processing_sql);
            defer depth.deinit();
            try depth.bindText(1, tenant_id);
            try depth.expectRow();
            const active_depth = depth.readInt64(0);
            if (active_depth >= queue_limit_i64) return error.QueueLimitReached;
            claim_limit = @min(limit, @as(usize, @intCast(queue_limit_i64 - active_depth)));
        }

        var sql: std.ArrayList(u8) = .empty;
        defer sql.deinit(allocator);
        try sql.print(allocator, "SELECT tenant_id, event_id, destination, event_type, aggregate_id, payload, attempts, available_at_ms, created_at_ms, {s} AS lane " ++
            "FROM outbox WHERE tenant_id = ? AND state = 'pending' AND available_at_ms <= ?", .{lanes.lane_sql});
        for (lanes.busy, 0..) |_, index| try sql.appendSlice(allocator, if (index == 0) " AND lane NOT IN (?" else ", ?");
        if (lanes.busy.len != 0) try sql.appendSlice(allocator, ")");
        try sql.appendSlice(allocator, " ORDER BY available_at_ms, created_at_ms, event_id LIMIT ?;");
        const select = try tx.prepare(sql.items);
        defer select.deinit();
        try select.bindText(1, tenant_id);
        try select.bindInt64(2, now_ms);
        for (lanes.busy, 3..) |lane, index| try select.bindText(@intCast(index), lane);
        try select.bindInt64(@intCast(3 + lanes.busy.len), @as(i64, @intCast(claim_limit)));

        var claimed_lane: ?[]u8 = null;
        errdefer if (claimed_lane) |lane| allocator.free(lane);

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
            const lane = select.readText(9) orelse return error.InvalidOutboxRow;
            if (claimed_lane) |first| {
                if (!std.mem.eql(u8, first, lane)) continue;
                if (!lanes.batches(first)) break;
            } else claimed_lane = try allocator.dupe(u8, lane);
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
        return .{ .events = owned_events, .lane = claimed_lane };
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

    /// Put a leased event back that was not tried: like `scheduleRetry`, but
    /// the claim does not count as an attempt.
    pub fn putBack(self: Repository, tenant_id: []const u8, event_id: []const u8, lease_token: []const u8, available_at_ms: i64) !bool {
        try validateTenant(tenant_id);
        try validateTimestamp(available_at_ms);
        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        const tx = transaction.db();
        const stmt = try tx.prepare(
            "UPDATE outbox SET state = 'pending', attempts = max(0, attempts - 1), available_at_ms = ?, lease_expires_at_ms = NULL, lease_token = NULL " ++
                "WHERE tenant_id = ? AND event_id = ? AND state = 'processing' AND lease_token = ?;",
        );
        defer stmt.deinit();
        try stmt.bindInt64(1, available_at_ms);
        try stmt.bindText(2, tenant_id);
        try stmt.bindText(3, event_id);
        try stmt.bindText(4, lease_token);
        try stmt.expectDone();
        const matched = tx.changes() == 1;
        try transaction.commit();
        return matched;
    }

    /// Make every claimed row ready again. For the only process that relays
    /// this outbox, before its relay starts: whoever claimed the rows is gone,
    /// and waiting for their leases to expire only delays them.
    pub fn releaseLeases(self: Repository, tenant_id: []const u8) !usize {
        try validateTenant(tenant_id);
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("UPDATE outbox SET state = 'pending', lease_expires_at_ms = NULL, lease_token = NULL WHERE tenant_id = ? AND state = 'processing';");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.expectDone();
        return @intCast(self.db.changes());
    }

    /// When the next waiting row is due, or null when none waits.
    pub fn nextDue(self: Repository, tenant_id: []const u8, now_ms: i64) !?i64 {
        try validateTenant(tenant_id);
        self.db.lock();
        defer self.db.unlock();
        const stmt = try self.db.prepare("SELECT available_at_ms FROM outbox WHERE tenant_id = ? AND state = 'pending' AND available_at_ms > ? ORDER BY available_at_ms LIMIT 1;");
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindInt64(2, now_ms);
        return switch (stmt.step()) {
            .row => stmt.readInt64(0),
            .done => null,
            .other => error.SqliteStepFailed,
        };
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
            "DELETE FROM outbox WHERE rowid IN (SELECT rowid FROM outbox " ++
                "WHERE tenant_id = ? AND state = 'delivered' AND delivered_at_ms < ? ORDER BY delivered_at_ms, event_id LIMIT ?);",
        );
        defer stmt.deinit();
        try stmt.bindText(1, tenant_id);
        try stmt.bindInt64(2, cutoff_ms);
        try stmt.bindInt64(3, @as(i64, @intCast(limit)));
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

        const stmt = try self.db.prepare(depth_sql);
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

        const stmt = try self.db.prepare(depth_for_sql);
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

const dbstore = @import("../../../lib/db/dbstore.zig");
const migrations = @import("../../migrations.zig");

const TestDb = struct {
    db: *@import("../../../lib/db.zig").Db,
    path: []u8,

    fn open(tmp: *std.testing.TmpDir) !TestDb {
        const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        defer std.testing.allocator.free(directory);
        const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "outbox.db" });
        errdefer std.testing.allocator.free(path);
        const db = try dbstore.create(std.testing.allocator, path);
        errdefer db.destroy();
        try migrations.run(db);
        return .{ .db = db, .path = path };
    }

    fn close(self: *TestDb) void {
        self.db.destroy();
        std.testing.allocator.free(self.path);
    }
};

const Snapshot = struct {
    state: []u8,
    attempts: i64,
    lease_token: ?[]u8,
    lease_expires_at_ms: ?i64,
    delivered_at_ms: ?i64,

    fn deinit(self: *Snapshot) void {
        std.testing.allocator.free(self.state);
        if (self.lease_token) |token| std.testing.allocator.free(token);
    }
};

fn state(db: *@import("../../../lib/db.zig").Db, event_id: []const u8) !Snapshot {
    const stmt = try db.prepare(
        "SELECT state, attempts, lease_token, lease_expires_at_ms, delivered_at_ms FROM outbox WHERE event_id = ?;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, event_id);
    try stmt.expectRow();
    const state_copy = try std.testing.allocator.dupe(u8, stmt.readText(0).?);
    errdefer std.testing.allocator.free(state_copy);
    const token_copy = if (stmt.columnType(2) == .null) null else try std.testing.allocator.dupe(u8, stmt.readText(2).?);
    errdefer if (token_copy) |token| std.testing.allocator.free(token);
    return .{
        .state = state_copy,
        .attempts = stmt.readInt64(1),
        .lease_token = token_copy,
        .lease_expires_at_ms = if (stmt.columnType(3) == .null) null else stmt.readInt64(3),
        .delivered_at_ms = if (stmt.columnType(4) == .null) null else stmt.readInt64(4),
    };
}

test "outbox claim orders every ready tie breaker and persists lease state" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();

    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES " ++
            "('tenant-a', 'z', 'mqtt', 'update', 'a', X'', 10, 20)," ++
            "('tenant-a', 'a', 'mqtt', 'update', 'a', X'01', 10, 20)," ++
            "('tenant-a', 'old', 'mqtt', 'update', 'a', X'', 10, 10)," ++
            "('tenant-a', 'future', 'mqtt', 'update', 'a', X'03', 11, 1);",
    );

    var batch = try Repository.init(fixture.db).claimReady(std.testing.allocator, "tenant-a", 10, max_batch_size, 25);
    defer batch.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 3), batch.events.len);
    try std.testing.expectEqualStrings("old", batch.events[0].event_id);
    try std.testing.expectEqualStrings("a", batch.events[1].event_id);
    try std.testing.expectEqualStrings("z", batch.events[2].event_id);
    try std.testing.expectEqual(@as(usize, 0), batch.events[0].payload.len);

    var claimed = try state(fixture.db, "old");
    defer claimed.deinit();
    try std.testing.expectEqualStrings("processing", claimed.state);
    try std.testing.expectEqual(@as(i64, 1), claimed.attempts);
    try std.testing.expectEqual(@as(i64, 35), claimed.lease_expires_at_ms.?);
    try std.testing.expectEqualStrings(batch.events[0].lease_token, claimed.lease_token.?);
    try std.testing.expectEqual(@as(usize, 32), batch.events[0].lease_token.len);
    try std.testing.expect(claimed.delivered_at_ms == null);
    var untouched = try state(fixture.db, "future");
    defer untouched.deinit();
    try std.testing.expectEqualStrings("pending", untouched.state);
    try std.testing.expectEqual(@as(i64, 0), untouched.attempts);
}

test "outbox claim returns independently owned event fields" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES" ++
            "('tenant-a', 'one', 'mqtt', 'update', 'aggregate-one', X'0102', 0, 0)," ++
            "('tenant-a', 'two', 'http', 'delete', 'aggregate-two', X'0304', 0, 1);",
    );

    var batch = try Repository.init(fixture.db).claimReady(std.testing.allocator, "tenant-a", 0, 2, 10);
    defer batch.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), batch.events.len);

    batch.events[0].destination[0] = 'X';
    batch.events[0].event_type[0] = 'X';
    batch.events[0].aggregate_id[0] = 'X';
    batch.events[0].payload[0] = 0xff;
    try std.testing.expectEqualStrings("http", batch.events[1].destination);
    try std.testing.expectEqualStrings("delete", batch.events[1].event_type);
    try std.testing.expectEqualStrings("aggregate-two", batch.events[1].aggregate_id);
    try std.testing.expectEqualSlices(u8, &[_]u8{ 0x03, 0x04 }, batch.events[1].payload);
}

test "outbox delivery fencing rejects wrong duplicate stale and unknown acknowledgements" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', 'event', 'mqtt', 'update', 'a', X'01', 0, 0);");

    const repository = Repository.init(fixture.db);
    var first = try repository.claimReady(std.testing.allocator, "tenant-a", 10, 1, 10);
    defer first.deinit(std.testing.allocator);
    const token = try std.testing.allocator.dupe(u8, first.events[0].lease_token);
    defer std.testing.allocator.free(token);

    try std.testing.expect(!try repository.acknowledgeDelivered("tenant-a", "event", "wrong", 11));
    try std.testing.expect(!try repository.acknowledgeDelivered("tenant-a", "missing", token, 11));
    var still_processing = try state(fixture.db, "event");
    defer still_processing.deinit();
    try std.testing.expectEqualStrings("processing", still_processing.state);
    try std.testing.expectEqual(@as(i64, 20), still_processing.lease_expires_at_ms.?);

    try std.testing.expect(try repository.acknowledgeDelivered("tenant-a", "event", token, 11));
    var delivered = try state(fixture.db, "event");
    defer delivered.deinit();
    try std.testing.expectEqualStrings("delivered", delivered.state);
    try std.testing.expectEqual(@as(i64, 11), delivered.delivered_at_ms.?);
    try std.testing.expect(delivered.lease_token == null);
    try std.testing.expect(delivered.lease_expires_at_ms == null);
    try std.testing.expect(!try repository.acknowledgeDelivered("tenant-a", "event", token, 12));
    try std.testing.expectEqual(@as(usize, 0), try repository.recoverExpired("tenant-a", 100));
}

test "outbox recovery only resets processing rows at or before the boundary" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, state, available_at_ms, created_at_ms, lease_expires_at_ms, lease_token) VALUES " ++
            "('tenant-a', 'before', 'mqtt', 'update', 'a', X'01', 'processing', 0, 0, 9, 'before-token')," ++
            "('tenant-a', 'exact', 'mqtt', 'update', 'a', X'02', 'processing', 0, 1, 10, 'exact-token')," ++
            "('tenant-a', 'after', 'mqtt', 'update', 'a', X'03', 'processing', 0, 2, 11, 'after-token')," ++
            "('tenant-a', 'pending', 'mqtt', 'update', 'a', X'04', 'pending', 0, 3, NULL, NULL)," ++
            "('tenant-a', 'delivered', 'mqtt', 'update', 'a', X'05', 'delivered', 0, 4, 1, 'delivered-token')," ++
            "('tenant-a', 'dead', 'mqtt', 'update', 'a', X'06', 'dead', 0, 5, 1, 'dead-token');",
    );

    const count = try Repository.init(fixture.db).recoverExpired("tenant-a", 10);
    try std.testing.expectEqual(@as(usize, 2), count);
    for ([_][]const u8{ "before", "exact" }) |event_id| {
        var recovered = try state(fixture.db, event_id);
        defer recovered.deinit();
        try std.testing.expectEqualStrings("pending", recovered.state);
        try std.testing.expect(recovered.lease_token == null);
        try std.testing.expect(recovered.lease_expires_at_ms == null);
        try std.testing.expect(recovered.delivered_at_ms == null);
    }
    for ([_][]const u8{ "after", "pending", "delivered", "dead" }) |event_id| {
        var unchanged = try state(fixture.db, event_id);
        defer unchanged.deinit();
        try std.testing.expectEqualStrings(if (std.mem.eql(u8, event_id, "pending")) "pending" else if (std.mem.eql(u8, event_id, "delivered")) "delivered" else if (std.mem.eql(u8, event_id, "dead")) "dead" else "processing", unchanged.state);
    }
}

test "outbox recovery clears stale delivery metadata on expired processing rows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, state, available_at_ms, created_at_ms, lease_expires_at_ms, lease_token, delivered_at_ms) VALUES" ++
            "('tenant-a', 'expired', 'mqtt', 'update', 'a', X'01', 'processing', 0, 0, 10, 'old-token', 9);",
    );

    try std.testing.expectEqual(@as(usize, 1), try Repository.init(fixture.db).recoverExpired("tenant-a", 10));
    var recovered = try state(fixture.db, "expired");
    defer recovered.deinit();
    try std.testing.expectEqualStrings("pending", recovered.state);
    try std.testing.expect(recovered.lease_token == null);
    try std.testing.expect(recovered.lease_expires_at_ms == null);
    try std.testing.expect(recovered.delivered_at_ms == null);
}

test "outbox claim handles empty queues and rejects timestamp overflow" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    const repository = Repository.init(fixture.db);

    var empty = try repository.claimReady(std.testing.allocator, "tenant-a", 0, 1, 1);
    defer empty.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), empty.events.len);
    try std.testing.expectError(error.TimestampOverflow, repository.claimReady(std.testing.allocator, "tenant-a", std.math.maxInt(i64), 1, 1));
    try std.testing.expectError(error.InvalidLeaseDuration, repository.claimReady(std.testing.allocator, "tenant-a", 0, 1, -1));
    try std.testing.expectError(error.InvalidLeaseDuration, repository.claimReady(std.testing.allocator, "tenant-a", 0, 1, 86_400_001));
    try std.testing.expectError(error.InvalidBatchLimit, repository.claimReady(std.testing.allocator, "tenant-a", 0, 0, 1));
}

test "outbox lease survives reopen and claim recovers an expired row" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    const path = try std.testing.allocator.dupe(u8, fixture.path);
    defer std.testing.allocator.free(path);

    try fixture.db.exec("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', 'event', 'mqtt', 'update', 'a', X'0102', 0, 0);");
    const repository = Repository.init(fixture.db);
    var first = try repository.claimReady(std.testing.allocator, "tenant-a", 10, 1, 10);
    defer first.deinit(std.testing.allocator);
    const old_token = try std.testing.allocator.dupe(u8, first.events[0].lease_token);
    defer std.testing.allocator.free(old_token);
    fixture.close();

    var reopened = try dbstore.create(std.testing.allocator, path);
    defer reopened.destroy();
    try migrations.run(reopened);
    var second = try Repository.init(reopened).claimReady(std.testing.allocator, "tenant-a", 20, 1, 10);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), second.events.len);
    try std.testing.expect(!std.mem.eql(u8, old_token, second.events[0].lease_token));
    try std.testing.expectEqual(@as(i64, 1), second.events[0].attempts);
    try std.testing.expectEqual(@as(i64, 30), second.events[0].lease_expires_at_ms);
    var claimed = try state(reopened, "event");
    defer claimed.deinit();
    try std.testing.expectEqual(@as(i64, 2), claimed.attempts);
    try std.testing.expect(!try Repository.init(reopened).acknowledgeDelivered("tenant-a", "event", old_token, 21));
    try std.testing.expect(try Repository.init(reopened).acknowledgeDelivered("tenant-a", "event", second.events[0].lease_token, 21));
}

test "outbox claim allocation failure rolls back its lease" {
    var saw_failure = false;
    for (0..24) |fail_index| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var fixture = try TestDb.open(&tmp);
        defer fixture.close();
        try fixture.db.exec("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', 'event', 'mqtt', 'update', 'a', X'0102', 0, 0);");

        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const result = Repository.init(fixture.db).claimReady(failing.allocator(), "tenant-a", 0, 1, 10);
        if (result) |batch| {
            var owned = batch;
            owned.deinit(failing.allocator());
        } else |err| switch (err) {
            error.OutOfMemory => {
                saw_failure = true;
                var unchanged = try state(fixture.db, "event");
                defer unchanged.deinit();
                try std.testing.expectEqualStrings("pending", unchanged.state);
                try std.testing.expectEqual(@as(i64, 0), unchanged.attempts);
            },
            else => return err,
        }
    }
    try std.testing.expect(saw_failure);
}

test "outbox retry and dead transitions are fenced and preserve attempts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('tenant-a', 'event', 'mqtt', 'update', 'a', X'01', 0, 0);");
    const repository = Repository.init(fixture.db);

    var batch = try repository.claimReady(std.testing.allocator, "tenant-a", 0, 1, 10);
    defer batch.deinit(std.testing.allocator);
    const event = batch.events[0];
    try std.testing.expect(!try repository.scheduleRetry("tenant-a", event.event_id, "stale", 20, "ignored"));
    try std.testing.expect(try repository.scheduleRetry("tenant-a", event.event_id, event.lease_token, 20, "temporary"));
    var retried = try state(fixture.db, "event");
    defer retried.deinit();
    try std.testing.expectEqualStrings("pending", retried.state);
    try std.testing.expectEqual(@as(i64, 1), retried.attempts);
    try std.testing.expect(retried.lease_token == null);
    const retry_row = try fixture.db.prepare("SELECT available_at_ms, last_error FROM outbox WHERE event_id = 'event';");
    defer retry_row.deinit();
    try retry_row.expectRow();
    try std.testing.expectEqual(@as(i64, 20), retry_row.readInt64(0));
    try std.testing.expectEqualStrings("temporary", retry_row.readText(1).?);

    var second = try repository.claimReady(std.testing.allocator, "tenant-a", 20, 1, 10);
    defer second.deinit(std.testing.allocator);
    try std.testing.expect(!try repository.deadLetter("tenant-a", second.events[0].event_id, "stale", "ignored"));

    // A worker that lost its lease must not be able to change the row after
    // recovery and a newer claim, for either retry or dead-letter outcomes.
    const stale_token = try std.testing.allocator.dupe(u8, second.events[0].lease_token);
    defer std.testing.allocator.free(stale_token);
    try std.testing.expectEqual(@as(usize, 1), try repository.recoverExpired("tenant-a", 30));
    var third = try repository.claimReady(std.testing.allocator, "tenant-a", 30, 1, 10);
    defer third.deinit(std.testing.allocator);
    try std.testing.expect(!try repository.scheduleRetry("tenant-a", third.events[0].event_id, stale_token, 40, "stale retry"));
    try std.testing.expect(!try repository.deadLetter("tenant-a", third.events[0].event_id, stale_token, "stale dead"));
    var active = try state(fixture.db, "event");
    defer active.deinit();
    try std.testing.expectEqualStrings("processing", active.state);
    try std.testing.expect(try repository.deadLetter("tenant-a", third.events[0].event_id, third.events[0].lease_token, "permanent"));
    var dead = try state(fixture.db, "event");
    defer dead.deinit();
    try std.testing.expectEqualStrings("dead", dead.state);
    try std.testing.expect(dead.lease_token == null);
    const diagnostic = try fixture.db.prepare("SELECT event_id, hex(payload), attempts, last_error FROM outbox WHERE event_id = 'event';");
    defer diagnostic.deinit();
    try diagnostic.expectRow();
    try std.testing.expectEqualStrings("event", diagnostic.readText(0).?);
    try std.testing.expectEqualStrings("01", diagnostic.readText(1).?);
    try std.testing.expectEqual(@as(i64, 3), diagnostic.readInt64(2));
    try std.testing.expectEqualStrings("permanent", diagnostic.readText(3).?);
    var not_claimable = try repository.claimReady(std.testing.allocator, "tenant-a", 100, 1, 10);
    defer not_claimable.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), not_claimable.events.len);
}

test "outbox retention is bounded and replay is explicit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, attempts, state, available_at_ms, created_at_ms, delivered_at_ms, last_error) VALUES " ++
            "('tenant-a', 'old', 'mqtt', 'update', 'a', X'01', 0, 'delivered', 0, 0, 9, NULL)," ++
            "('tenant-a', 'boundary', 'mqtt', 'update', 'a', X'02', 0, 'delivered', 0, 1, 10, NULL)," ++
            "('tenant-a', 'pending', 'mqtt', 'update', 'a', X'03', 0, 'pending', 0, 2, NULL, NULL)," ++
            "('tenant-a', 'dead', 'mqtt', 'update', 'a', X'04', 0, 'dead', 0, 3, NULL, 'bad')," ++
            "('tenant-a', 'exhausted', 'mqtt', 'update', 'a', X'05', 5, 'dead', 0, 4, NULL, 'exhausted');",
    );
    try fixture.db.exec("UPDATE outbox SET lease_expires_at_ms = 99, lease_token = 'stale-token', delivered_at_ms = 25 WHERE event_id = 'dead';");
    const repository = Repository.init(fixture.db);
    try std.testing.expectError(error.InvalidRetentionLimit, repository.retainDelivered("tenant-a", 10, 0));
    try std.testing.expectEqual(@as(usize, 1), try repository.retainDelivered("tenant-a", 10, max_retention_batch_size));
    var count = try fixture.db.prepare("SELECT COUNT(*) FROM outbox WHERE state = 'delivered';");
    defer count.deinit();
    try count.expectRow();
    try std.testing.expectEqual(@as(i64, 1), count.readInt64(0));
    const boundary = try fixture.db.prepare("SELECT COUNT(*) FROM outbox WHERE event_id = 'boundary';");
    defer boundary.deinit();
    try boundary.expectRow();
    try std.testing.expectEqual(@as(i64, 1), boundary.readInt64(0));
    const untouched = try fixture.db.prepare("SELECT COUNT(*) FROM outbox WHERE event_id IN ('pending', 'dead', 'exhausted');");
    defer untouched.deinit();
    try untouched.expectRow();
    try std.testing.expectEqual(@as(i64, 3), untouched.readInt64(0));
    try std.testing.expectEqual(@as(usize, 1), try repository.replayDead("tenant-a", 30, 1));
    var replayed = try state(fixture.db, "dead");
    defer replayed.deinit();
    try std.testing.expectEqualStrings("pending", replayed.state);
    try std.testing.expectEqual(@as(i64, 0), replayed.attempts);
    try std.testing.expect(replayed.lease_token == null);
    try std.testing.expect(replayed.lease_expires_at_ms == null);
    try std.testing.expect(replayed.delivered_at_ms == null);
    const replay_row = try fixture.db.prepare("SELECT event_id, hex(payload), available_at_ms, last_error FROM outbox WHERE event_id = 'dead';");
    defer replay_row.deinit();
    try replay_row.expectRow();
    try std.testing.expectEqualStrings("dead", replay_row.readText(0).?);
    try std.testing.expectEqualStrings("04", replay_row.readText(1).?);
    try std.testing.expectEqual(@as(i64, 30), replay_row.readInt64(2));
    try std.testing.expect(replay_row.columnType(3) == .null);

    var replayed_exhausted = try repository.claimReady(std.testing.allocator, "tenant-a", 30, 3, 10);
    defer replayed_exhausted.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), replayed_exhausted.events.len);
    try std.testing.expectEqualStrings("pending", replayed_exhausted.events[0].event_id);
    try std.testing.expectEqualStrings("dead", replayed_exhausted.events[1].event_id);
}

test "outbox dead events of one destination are listed and replayed alone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, attempts, state, available_at_ms, created_at_ms, delivered_at_ms, last_error) VALUES " ++
            "('tenant-a', 'l1', 'links:on-delete', 'on-delete', 'posts/p1', X'7B7D', 5, 'dead', 0, 1, NULL, 'busy')," ++
            "('tenant-a', 'l2', 'links:on-delete', 'on-delete', 'posts/p2', X'7B7D', 5, 'dead', 0, 2, NULL, NULL)," ++
            "('tenant-a', 'l3', 'links:on-delete', 'on-delete', 'posts/p3', X'7B7D', 0, 'pending', 0, 3, NULL, NULL)," ++
            "('tenant-a', 'f1', 'function:audit', 'http', 'audit', X'01', 5, 'dead', 0, 0, NULL, 'boom')," ++
            "('tenant-b', 'l9', 'links:on-delete', 'on-delete', 'posts/p9', X'7B7D', 5, 'dead', 0, 0, NULL, 'busy');",
    );
    const repository = Repository.init(fixture.db);
    const allocator = std.testing.allocator;
    const dead = try repository.listDeadFor(allocator, "tenant-a", "links:on-delete", 100);
    defer {
        for (dead) |*event| event.deinit(allocator);
        allocator.free(dead);
    }
    try std.testing.expectEqual(@as(usize, 2), dead.len);
    try std.testing.expectEqualStrings("l1", dead[0].event_id);
    try std.testing.expectEqualStrings("posts/p1", dead[0].aggregate_id);
    try std.testing.expectEqualStrings("{}", dead[0].payload);
    try std.testing.expectEqual(@as(i64, 5), dead[0].attempts);
    try std.testing.expectEqualStrings("busy", dead[0].last_error.?);
    try std.testing.expect(dead[1].last_error == null);

    // By id: a pending event, another destination's and another tenant's
    // are not touched.
    try std.testing.expectEqual(@as(usize, 1), try repository.replayDeadFor("tenant-a", "links:on-delete", &.{ "l1", "l3", "f1", "l9", "nothing" }, 30, 100));
    var replayed = try state(fixture.db, "l1");
    defer replayed.deinit();
    try std.testing.expectEqualStrings("pending", replayed.state);
    try std.testing.expectEqual(@as(i64, 0), replayed.attempts);
    // All of the destination's: only l2 is left.
    try std.testing.expectEqual(@as(usize, 1), try repository.replayDeadFor("tenant-a", "links:on-delete", null, 30, 100));
    try std.testing.expectEqual(@as(usize, 0), try repository.replayDeadFor("tenant-a", "links:on-delete", null, 30, 100));
    var function_event = try state(fixture.db, "f1");
    defer function_event.deinit();
    try std.testing.expectEqualStrings("dead", function_event.state);
    try std.testing.expectError(error.InvalidReplayLimit, repository.replayDeadFor("tenant-a", "links:on-delete", &.{ "a", "b" }, 30, 1));
    try std.testing.expectError(error.InvalidBatchLimit, repository.listDeadFor(allocator, "tenant-a", "links:on-delete", 0));
}

test "outbox queue depth counts only active delivery rows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, state, available_at_ms, created_at_ms) VALUES " ++
            "('tenant-a', 'pending', 'mqtt', 'update', 'a', X'01', 'pending', 0, 0)," ++
            "('tenant-a', 'dead', 'mqtt', 'update', 'a', X'02', 'dead', 0, 1)," ++
            "('tenant-a', 'delivered', 'mqtt', 'update', 'a', X'03', 'delivered', 0, 2);",
    );
    try std.testing.expectEqual(@as(usize, 1), try Repository.init(fixture.db).queueDepth("tenant-a"));
}

test "outbox queries of the relay and the cleanup do not read delivered rows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    // Without the statistics of ANALYZE, as in a database that is new.
    for ([_][]const u8{
        processing_sql,
        depth_sql,
        depth_for_sql,
        "SELECT rowid FROM outbox WHERE tenant_id = ? AND state = 'delivered' AND delivered_at_ms < ? ORDER BY delivered_at_ms, event_id LIMIT ?;",
        "SELECT rowid FROM outbox WHERE tenant_id = ? AND state = 'dead' ORDER BY created_at_ms, event_id LIMIT ?;",
        "SELECT event_id FROM outbox WHERE tenant_id = ? AND state = 'pending' AND available_at_ms <= ? ORDER BY available_at_ms, created_at_ms, event_id LIMIT ?;",
    }) |sql| {
        const explain = try std.mem.concat(std.testing.allocator, u8, &.{ "EXPLAIN QUERY PLAN ", sql });
        defer std.testing.allocator.free(explain);
        const plan = try fixture.db.prepare(explain);
        defer plan.deinit();
        while (try plan.next()) {
            const step = plan.readText(3).?;
            errdefer std.debug.print("{s}\n{s}\n", .{ sql, step });
            try std.testing.expect(std.mem.find(u8, step, "sqlite_autoindex") == null);
            try std.testing.expect(!std.mem.startsWith(u8, step, "SCAN outbox"));
            try std.testing.expect(std.mem.find(u8, step, "TEMP B-TREE") == null);
        }
    }
}

test "outbox tenant scope fences colliding event identities" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES " ++
            "('tenant-a', 'same-event', 'mqtt', 'update', 'same-aggregate', X'01', 0, 0)," ++
            "('tenant-b', 'same-event', 'mqtt', 'update', 'same-aggregate', X'02', 0, 0);",
    );
    const repository = Repository.init(fixture.db);
    var first = try repository.claimReady(std.testing.allocator, "tenant-a", 0, 1, 10);
    defer first.deinit(std.testing.allocator);
    var second = try repository.claimReady(std.testing.allocator, "tenant-b", 0, 1, 10);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &[_]u8{0x01}, first.events[0].payload);
    try std.testing.expectEqualSlices(u8, &[_]u8{0x02}, second.events[0].payload);
    try std.testing.expect(!try repository.acknowledgeDelivered("tenant-b", first.events[0].event_id, first.events[0].lease_token, 1));
    try std.testing.expect(try repository.acknowledgeDelivered("tenant-a", first.events[0].event_id, first.events[0].lease_token, 1));
    try std.testing.expect(try repository.acknowledgeDelivered("tenant-b", second.events[0].event_id, second.events[0].lease_token, 1));
}

test "outbox tenant scope fences retry and replay transitions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES " ++
            "('tenant-a', 'same-event', 'mqtt', 'update', 'same-aggregate', X'01', 0, 0)," ++
            "('tenant-b', 'same-event', 'mqtt', 'update', 'same-aggregate', X'02', 0, 0);",
    );
    const repository = Repository.init(fixture.db);
    var claimed = try repository.claimReady(std.testing.allocator, "tenant-a", 0, 1, 10);
    defer claimed.deinit(std.testing.allocator);
    const event = claimed.events[0];
    try std.testing.expect(!try repository.scheduleRetry("tenant-b", event.event_id, event.lease_token, 20, "wrong tenant"));
    try std.testing.expect(!try repository.deadLetter("tenant-b", event.event_id, event.lease_token, "wrong tenant"));
    var active = try fixture.db.prepare("SELECT state, attempts, available_at_ms FROM outbox WHERE tenant_id = 'tenant-a' AND event_id = 'same-event';");
    defer active.deinit();
    try active.expectRow();
    try std.testing.expectEqualStrings("processing", active.readText(0).?);
    try std.testing.expectEqual(@as(i64, 1), active.readInt64(1));
    try std.testing.expectEqual(@as(i64, 0), active.readInt64(2));

    try fixture.db.exec(
        "UPDATE outbox SET state = 'dead', attempts = 4, last_error = 'dead-a' WHERE tenant_id = 'tenant-a' AND event_id = 'same-event';" ++
            "UPDATE outbox SET state = 'dead', attempts = 5, last_error = 'dead-b' WHERE tenant_id = 'tenant-b' AND event_id = 'same-event';",
    );
    try std.testing.expectEqual(@as(usize, 1), try repository.replayDead("tenant-b", 30, 1));
    const replay = try fixture.db.prepare("SELECT tenant_id, state, attempts, hex(payload), last_error FROM outbox WHERE event_id = 'same-event' ORDER BY tenant_id;");
    defer replay.deinit();
    try replay.expectRow();
    try std.testing.expectEqualStrings("tenant-a", replay.readText(0).?);
    try std.testing.expectEqualStrings("dead", replay.readText(1).?);
    try std.testing.expectEqual(@as(i64, 4), replay.readInt64(2));
    try std.testing.expectEqualStrings("01", replay.readText(3).?);
    try std.testing.expectEqualStrings("dead-a", replay.readText(4).?);
    try replay.expectRow();
    try std.testing.expectEqualStrings("tenant-b", replay.readText(0).?);
    try std.testing.expectEqualStrings("pending", replay.readText(1).?);
    try std.testing.expectEqual(@as(i64, 0), replay.readInt64(2));
    try std.testing.expectEqualStrings("02", replay.readText(3).?);
    try std.testing.expect(replay.columnType(4) == .null);
    try std.testing.expect(replay.step() == .done);
}

test "outbox schema does not silently default a missing tenant" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();

    const columns = try fixture.db.prepare("PRAGMA table_info(outbox);");
    defer columns.deinit();
    var found_tenant = false;
    while (true) {
        switch (columns.step()) {
            .done => break,
            .other => return error.SqliteStepFailed,
            .row => {
                if (!std.mem.eql(u8, columns.readText(1).?, "tenant_id")) continue;
                found_tenant = true;
                try std.testing.expectEqual(@as(i64, 1), columns.readInt(3));
                try std.testing.expect(columns.columnType(4) == .null);
            },
        }
    }
    try std.testing.expect(found_tenant);
    try std.testing.expectError(error.SqliteExecFailed, fixture.db.exec("INSERT INTO outbox(event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES('missing-tenant', 'mqtt', 'update', 'aggregate', X'01', 0, 0);"));
}

test "outbox tenant-required migration preserves rows from the compatibility schema" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "legacy-outbox.db" });
    defer std.testing.allocator.free(path);
    const db = try dbstore.create(std.testing.allocator, path);
    defer db.destroy();

    try db.exec(
        "CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY, name TEXT NOT NULL, applied_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP);" ++
            "INSERT INTO schema_migrations(version, name) VALUES(1, 'users'), (2, 'tenants'), (3, 'outbox');" ++
            "CREATE TABLE outbox (tenant_id TEXT NOT NULL DEFAULT 'tenant-a', event_id TEXT NOT NULL PRIMARY KEY, destination TEXT NOT NULL, event_type TEXT NOT NULL, aggregate_id TEXT NOT NULL, payload BLOB NOT NULL, state TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0, available_at_ms INTEGER NOT NULL, created_at_ms INTEGER NOT NULL, lease_expires_at_ms INTEGER, lease_token TEXT, delivered_at_ms INTEGER, last_error TEXT);" ++
            "INSERT INTO outbox(event_id, destination, event_type, aggregate_id, payload, attempts, state, available_at_ms, created_at_ms, lease_token) VALUES('legacy-event', 'mqtt', 'updated', 'aggregate', X'00FF10', 2, 'processing', 10, 11, 'legacy-token');",
    );

    try migrations.run(db);

    const row = try db.prepare("SELECT tenant_id, event_id, hex(payload), attempts, state, lease_token FROM outbox;");
    defer row.deinit();
    try row.expectRow();
    try std.testing.expectEqualStrings("tenant-a", row.readText(0).?);
    try std.testing.expectEqualStrings("legacy-event", row.readText(1).?);
    try std.testing.expectEqualStrings("00FF10", row.readText(2).?);
    try std.testing.expectEqual(@as(i64, 2), row.readInt64(3));
    try std.testing.expectEqualStrings("processing", row.readText(4).?);
    try std.testing.expectEqualStrings("legacy-token", row.readText(5).?);
    try std.testing.expect(row.step() == .done);
}

test "outbox bounded claim caps how many rows are claimed at a time" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES " ++
            "('tenant-a', 'one', 'mqtt', 'update', 'a', X'01', 0, 0)," ++
            "('tenant-a', 'two', 'mqtt', 'update', 'a', X'02', 0, 1)," ++
            "('tenant-a', 'three', 'mqtt', 'update', 'a', X'03', 0, 2);",
    );
    const repository = Repository.init(fixture.db);

    var first = try repository.claimReadyBounded(std.testing.allocator, "tenant-a", 0, 10, 10, 2);
    defer first.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), first.events.len);
    try std.testing.expectEqual(@as(usize, 3), try repository.queueDepth("tenant-a"));
    // Both leases are held; the row that waits is not counted against them.
    try std.testing.expectError(error.QueueLimitReached, repository.claimReadyBounded(std.testing.allocator, "tenant-a", 0, 10, 10, 2));
    var second = try repository.claimReadyBounded(std.testing.allocator, "tenant-a", 0, 10, 10, 3);
    defer second.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), second.events.len);
}

test "outbox claims come from one lane, and not from a busy one" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture = try TestDb.open(&tmp);
    defer fixture.close();
    try fixture.db.exec(
        "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES " ++
            "('tenant-a', 'f1', 'function:f', 'x', 'a', X'01', 0, 0)," ++
            "('tenant-a', 's1', 'stream:one', 'x', 'a', X'01', 0, 1)," ++
            "('tenant-a', 'f2', 'function:f', 'x', 'a', X'01', 0, 2)," ++
            "('tenant-a', 's2', 'stream:two', 'x', 'a', X'01', 0, 3);",
    );
    const repository = Repository.init(fixture.db);
    var lanes: Repository.Lanes = .{
        .lane_sql = "CASE WHEN destination LIKE 'stream:%' THEN 'stream:' ELSE destination END",
        .batches = struct {
            fn streams(lane: []const u8) bool {
                return std.mem.eql(u8, lane, "stream:");
            }
        }.streams,
    };
    var one = try repository.claim(std.testing.allocator, "tenant-a", 0, 10, 10, null, lanes);
    defer one.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("function:f", one.lane.?);
    try std.testing.expectEqual(@as(usize, 1), one.events.len);
    lanes.busy = &.{"function:f"};
    var streams = try repository.claim(std.testing.allocator, "tenant-a", 0, 10, 10, null, lanes);
    defer streams.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), streams.events.len);
    try std.testing.expectEqualStrings("s2", streams.events[1].event_id);
    lanes.busy = &.{ "stream:", "function:f" };
    var none = try repository.claim(std.testing.allocator, "tenant-a", 0, 10, 10, null, lanes);
    defer none.deinit(std.testing.allocator);
    try std.testing.expect(none.lane == null and none.events.len == 0);
}
