//! Workflow runs in a tenant database (ADR-0016 Runs and Execution).
//!
//! A run is a row in `workflow_runs`; each transition adds a row to
//! `workflow_history` (the last `max_history` kept). A run advances through
//! outbox events with destination `workflow:<name>` and event ID
//! `wf:<runId>:<transition>`: `start` queues the first, `commit` applies
//! one transition and queues the next, in one transaction. `commit` checks
//! that the run is still at the transition the event names, so a duplicate
//! delivery changes nothing.

const std = @import("std");
const functions = @import("functions");

const db_mod = @import("../../../lib/db.zig");
const outbox = @import("outbox_repository.zig");

const Db = db_mod.Db;

pub const destination_prefix = functions.manifest.workflow_destination_prefix;
pub const step_event_type = "step";
pub const max_history = 100;
/// History rows keep a state's output or error up to this size.
pub const max_history_value_bytes = 16 * 1024;

pub const schema =
    "CREATE TABLE IF NOT EXISTS workflow_runs (" ++
    "seq INTEGER PRIMARY KEY AUTOINCREMENT, run_id TEXT NOT NULL UNIQUE, " ++
    "workflow TEXT NOT NULL, version INTEGER NOT NULL CHECK (version > 0), " ++
    "status TEXT NOT NULL CHECK (status IN ('running', 'succeeded', 'failed', 'cancelled')), " ++
    "state TEXT, transition INTEGER NOT NULL CHECK (transition > 0), attempt INTEGER NOT NULL DEFAULT 1, " ++
    "input TEXT NOT NULL, data TEXT NOT NULL, output TEXT, error TEXT, cause TEXT, trace_id TEXT NOT NULL, " ++
    "started_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL, ended_at_ms INTEGER);" ++
    "CREATE INDEX IF NOT EXISTS workflow_runs_by_workflow ON workflow_runs(workflow, status, seq);" ++
    "CREATE TABLE IF NOT EXISTS workflow_history (" ++
    "run_id TEXT NOT NULL, transition INTEGER NOT NULL, state TEXT NOT NULL, type TEXT NOT NULL, attempt INTEGER NOT NULL, " ++
    "status TEXT NOT NULL CHECK (status IN ('succeeded', 'failed')), output TEXT, error TEXT, cause TEXT, " ++
    "started_at_ms INTEGER NOT NULL, ended_at_ms INTEGER NOT NULL, " ++
    "PRIMARY KEY (run_id, transition));";

pub fn ensureSchema(db: *Db) !void {
    try db.exec(schema);
}

pub const Status = enum { running, succeeded, failed, cancelled };

/// Run IDs given by a caller: 1-64 of letters, digits, `-`, `_` and `.`.
pub fn validRunId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64) return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return false;
    }
    return true;
}

/// A run. Slices are owned by the allocator given to `get` or `list`.
pub const Run = struct {
    seq: i64,
    run_id: []const u8,
    workflow: []const u8,
    version: i64,
    status: Status,
    /// The state to run next; null once the run has ended.
    state: ?[]const u8,
    transition: i64,
    attempt: i64,
    input: []const u8,
    /// The current state's input; the output once the run succeeded.
    data: []const u8,
    output: ?[]const u8,
    @"error": ?[]const u8,
    cause: ?[]const u8,
    trace_id: []const u8,
    started_at_ms: i64,
    updated_at_ms: i64,
    ended_at_ms: ?i64,
};

pub const HistoryEntry = struct {
    transition: i64,
    state: []const u8,
    type: []const u8,
    attempt: i64,
    succeeded: bool,
    output: ?[]const u8,
    @"error": ?[]const u8,
    cause: ?[]const u8,
    started_at_ms: i64,
    ended_at_ms: i64,
};

pub const StartInput = struct {
    tenant_id: []const u8,
    run_id: []const u8,
    workflow: []const u8,
    version: i64,
    start_state: []const u8,
    input: []const u8,
    trace_id: []const u8,
    now_ms: i64,
};

pub const Started = union(enum) {
    created,
    /// A run with this ID exists for the same workflow: the start is
    /// idempotent.
    exists,
    /// The ID is taken by a run of another workflow.
    conflict,
};

/// Record a run and queue its first step, atomically.
pub fn start(db: *Db, input: StartInput) !Started {
    var transaction = try db.beginTransaction();
    errdefer transaction.rollback();
    const tx = transaction.db();
    const existing: ?bool = blk: {
        const stmt = try tx.prepare("SELECT workflow = ? FROM workflow_runs WHERE run_id = ?;");
        defer stmt.deinit();
        try stmt.bindText(1, input.workflow);
        try stmt.bindText(2, input.run_id);
        break :blk if (stmt.step() == .row) stmt.readInt64(0) != 0 else null;
    };
    if (existing) |same| {
        transaction.rollback();
        return if (same) .exists else .conflict;
    }
    {
        const stmt = try tx.prepare(
            "INSERT INTO workflow_runs(run_id, workflow, version, status, state, transition, attempt, input, data, trace_id, started_at_ms, updated_at_ms) " ++
                "VALUES(?1, ?2, ?3, 'running', ?4, 1, 1, ?5, ?5, ?6, ?7, ?7);",
        );
        defer stmt.deinit();
        try stmt.bindText(1, input.run_id);
        try stmt.bindText(2, input.workflow);
        try stmt.bindInt64(3, input.version);
        try stmt.bindText(4, input.start_state);
        try stmt.bindText(5, input.input);
        try stmt.bindText(6, input.trace_id);
        try stmt.bindInt64(7, input.now_ms);
        try stmt.expectDone();
    }
    try enqueueStep(tx, input.tenant_id, input.workflow, input.run_id, 1, input.now_ms, input.now_ms);
    try transaction.commit();
    return .created;
}

/// What an outbox step event carries.
pub const Step = struct {
    runId: []const u8,
    transition: i64,
};

pub fn parseStep(arena: std.mem.Allocator, payload: []const u8) !Step {
    const step = try std.json.parseFromSliceLeaky(Step, arena, payload, .{});
    if (!validRunId(step.runId) or step.transition < 1) return error.InvalidStep;
    return step;
}

fn enqueueStep(tx: *Db, tenant_id: []const u8, workflow: []const u8, run_id: []const u8, transition: i64, now_ms: i64, available_at_ms: i64) !void {
    var buffers: [3][160]u8 = undefined;
    const destination = try std.fmt.bufPrint(&buffers[0], "{s}{s}", .{ destination_prefix, workflow });
    const event_id = try std.fmt.bufPrint(&buffers[1], "wf:{s}:{d}", .{ run_id, transition });
    const payload = try std.fmt.bufPrint(&buffers[2], "{{\"runId\":\"{s}\",\"transition\":{d}}}", .{ run_id, transition });
    try outbox.enqueueInTransaction(tx, .{
        .tenant_id = tenant_id,
        .event_id = event_id,
        .destination = destination,
        .event_type = step_event_type,
        .aggregate_id = run_id,
        .payload = payload,
        .available_at_ms = available_at_ms,
        .created_at_ms = now_ms,
    });
}

/// One applied state: where the run goes, and what the history records.
pub const Transition = struct {
    tenant_id: []const u8,
    run_id: []const u8,
    workflow: []const u8,
    /// The transition the step event named.
    transition: i64,
    state: []const u8,
    state_type: []const u8,
    attempt: i64,
    started_at_ms: i64,
    now_ms: i64,
    outcome: Outcome,
    /// A failure the state recovered from, by a retry or a catch: the
    /// history records it although the run goes on.
    failure: ?Failure = null,

    pub const Failure = struct { @"error": []const u8, cause: ?[]const u8 };

    pub const Outcome = union(enum) {
        /// Go on to `state` with `data` as its input: another state, or the
        /// same one again for a retry.
        next: Next,
        succeeded: struct { output: []const u8 },
        failed: Failure,
    };

    pub const Next = struct {
        state: []const u8,
        data: []const u8,
        /// The next step waits this long (`wait`, a retry's backoff).
        delay_ms: i64 = 0,
        /// The next state's attempt: 1, or one more for a retry.
        attempt: i64 = 1,
    };
};

pub const Committed = enum {
    applied,
    /// The run had moved on, or ended: a duplicate delivery.
    stale,
};

/// Apply one transition: the run's new state, its history entry and its
/// next step, in one transaction, if the run is still at `transition`.
pub fn commit(db: *Db, t: Transition) !Committed {
    var transaction = try db.beginTransaction();
    errdefer transaction.rollback();
    const tx = transaction.db();
    const guard = " WHERE run_id = ?1 AND transition = ?2 AND status = 'running';";
    switch (t.outcome) {
        .next => |next| {
            const stmt = try tx.prepare("UPDATE workflow_runs SET state = ?3, data = ?4, attempt = ?5, transition = transition + 1, updated_at_ms = ?6" ++ guard);
            defer stmt.deinit();
            try bindGuard(stmt, t);
            try stmt.bindText(3, next.state);
            try stmt.bindText(4, next.data);
            try stmt.bindInt64(5, next.attempt);
            try stmt.bindInt64(6, t.now_ms);
            try stmt.expectDone();
        },
        .succeeded => |succeeded| {
            const stmt = try tx.prepare("UPDATE workflow_runs SET status = 'succeeded', state = NULL, data = ?3, output = ?3, updated_at_ms = ?4, ended_at_ms = ?4" ++ guard);
            defer stmt.deinit();
            try bindGuard(stmt, t);
            try stmt.bindText(3, succeeded.output);
            try stmt.bindInt64(4, t.now_ms);
            try stmt.expectDone();
        },
        .failed => |failed| {
            const stmt = try tx.prepare("UPDATE workflow_runs SET status = 'failed', state = NULL, error = ?3, cause = ?4, updated_at_ms = ?5, ended_at_ms = ?5" ++ guard);
            defer stmt.deinit();
            try bindGuard(stmt, t);
            try stmt.bindText(3, failed.@"error");
            try stmt.bindOptionalText(4, failed.cause);
            try stmt.bindInt64(5, t.now_ms);
            try stmt.expectDone();
        },
    }
    if (tx.changes() == 0) {
        transaction.rollback();
        return .stale;
    }
    {
        const stmt = try tx.prepare(
            "INSERT INTO workflow_history(run_id, transition, state, type, attempt, status, output, error, cause, started_at_ms, ended_at_ms) " ++
                "VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);",
        );
        defer stmt.deinit();
        try stmt.bindText(1, t.run_id);
        try stmt.bindInt64(2, t.transition);
        try stmt.bindText(3, t.state);
        try stmt.bindText(4, t.state_type);
        try stmt.bindInt64(5, t.attempt);
        // A retry passes nothing on: the state runs again on the same data.
        const output: ?[]const u8 = switch (t.outcome) {
            .next => |next| if (next.attempt > 1) null else next.data,
            .succeeded => |succeeded| succeeded.output,
            .failed => null,
        };
        const failure: ?Transition.Failure = switch (t.outcome) {
            .failed => |failed| failed,
            else => t.failure,
        };
        try stmt.bindText(6, if (failure != null) "failed" else "succeeded");
        try stmt.bindOptionalText(7, if (output) |text| (if (text.len <= max_history_value_bytes) text else null) else null);
        try stmt.bindOptionalText(8, if (failure) |f| f.@"error" else null);
        try stmt.bindOptionalText(9, if (failure) |f| f.cause else null);
        try stmt.bindInt64(10, t.started_at_ms);
        try stmt.bindInt64(11, t.now_ms);
        try stmt.expectDone();
    }
    if (t.transition > max_history) {
        const stmt = try tx.prepare("DELETE FROM workflow_history WHERE run_id = ? AND transition <= ?;");
        defer stmt.deinit();
        try stmt.bindText(1, t.run_id);
        try stmt.bindInt64(2, t.transition - max_history);
        try stmt.expectDone();
    }
    switch (t.outcome) {
        .next => |next| try enqueueStep(tx, t.tenant_id, t.workflow, t.run_id, t.transition + 1, t.now_ms, t.now_ms + next.delay_ms),
        else => {},
    }
    try transaction.commit();
    return .applied;
}

fn bindGuard(stmt: db_mod.Statement, t: Transition) !void {
    try stmt.bindText(1, t.run_id);
    try stmt.bindInt64(2, t.transition);
}

const run_columns = "seq, run_id, workflow, version, status, state, transition, attempt, input, data, output, error, cause, trace_id, started_at_ms, updated_at_ms, ended_at_ms";

pub fn get(db: *Db, allocator: std.mem.Allocator, run_id: []const u8) !?Run {
    db.lock();
    defer db.unlock();
    const stmt = try db.prepare("SELECT " ++ run_columns ++ " FROM workflow_runs WHERE run_id = ?;");
    defer stmt.deinit();
    try stmt.bindText(1, run_id);
    if (stmt.step() != .row) return null;
    return try readRun(allocator, stmt);
}

/// A workflow's runs, newest first, optionally of one status, before the
/// `before` cursor (a run's `seq`).
pub fn list(db: *Db, allocator: std.mem.Allocator, workflow: []const u8, status: ?Status, before: ?i64, limit: usize) ![]Run {
    db.lock();
    defer db.unlock();
    const stmt = try db.prepare(
        "SELECT " ++ run_columns ++ " FROM workflow_runs WHERE workflow = ?1 AND (?2 IS NULL OR status = ?2) AND (?3 IS NULL OR seq < ?3) " ++
            "ORDER BY seq DESC LIMIT ?4;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, workflow);
    try stmt.bindOptionalText(2, if (status) |value| @tagName(value) else null);
    try stmt.bindOptionalInt64(3, before);
    try stmt.bindInt64(4, @as(i64, @intCast(limit)));
    var runs: std.ArrayList(Run) = .empty;
    errdefer runs.deinit(allocator);
    while (stmt.step() == .row) try runs.append(allocator, try readRun(allocator, stmt));
    return runs.toOwnedSlice(allocator);
}

/// Runs of a workflow that have not ended.
pub fn countRunning(db: *Db, workflow: []const u8) !i64 {
    db.lock();
    defer db.unlock();
    const stmt = try db.prepare("SELECT COUNT(*) FROM workflow_runs WHERE workflow = ? AND status = 'running';");
    defer stmt.deinit();
    try stmt.bindText(1, workflow);
    try stmt.expectRow();
    return stmt.readInt64(0);
}

/// The kept history of a run, oldest first.
pub fn history(db: *Db, allocator: std.mem.Allocator, run_id: []const u8) ![]HistoryEntry {
    db.lock();
    defer db.unlock();
    const stmt = try db.prepare(
        "SELECT transition, state, type, attempt, status, output, error, cause, started_at_ms, ended_at_ms FROM workflow_history " ++
            "WHERE run_id = ? ORDER BY transition;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, run_id);
    var entries: std.ArrayList(HistoryEntry) = .empty;
    errdefer entries.deinit(allocator);
    while (stmt.step() == .row) {
        try entries.append(allocator, .{
            .transition = stmt.readInt64(0),
            .state = try dupe(allocator, stmt.readText(1)) orelse return error.InvalidRun,
            .type = try dupe(allocator, stmt.readText(2)) orelse return error.InvalidRun,
            .attempt = stmt.readInt64(3),
            .succeeded = std.mem.eql(u8, stmt.readText(4) orelse "", "succeeded"),
            .output = try dupe(allocator, stmt.readText(5)),
            .@"error" = try dupe(allocator, stmt.readText(6)),
            .cause = try dupe(allocator, stmt.readText(7)),
            .started_at_ms = stmt.readInt64(8),
            .ended_at_ms = stmt.readInt64(9),
        });
    }
    return entries.toOwnedSlice(allocator);
}

/// Callers pass an arena: the strings of a run are not freed one by one.
fn readRun(allocator: std.mem.Allocator, stmt: db_mod.Statement) !Run {
    return .{
        .seq = stmt.readInt64(0),
        .run_id = try dupe(allocator, stmt.readText(1)) orelse return error.InvalidRun,
        .workflow = try dupe(allocator, stmt.readText(2)) orelse return error.InvalidRun,
        .version = stmt.readInt64(3),
        .status = std.meta.stringToEnum(Status, stmt.readText(4) orelse "") orelse return error.InvalidRun,
        .state = try dupe(allocator, stmt.readText(5)),
        .transition = stmt.readInt64(6),
        .attempt = stmt.readInt64(7),
        .input = try dupe(allocator, stmt.readText(8)) orelse return error.InvalidRun,
        .data = try dupe(allocator, stmt.readText(9)) orelse return error.InvalidRun,
        .output = try dupe(allocator, stmt.readText(10)),
        .@"error" = try dupe(allocator, stmt.readText(11)),
        .cause = try dupe(allocator, stmt.readText(12)),
        .trace_id = try dupe(allocator, stmt.readText(13)) orelse return error.InvalidRun,
        .started_at_ms = stmt.readInt64(14),
        .updated_at_ms = stmt.readInt64(15),
        .ended_at_ms = if (stmt.isNull(16)) null else stmt.readInt64(16),
    };
}

fn dupe(allocator: std.mem.Allocator, text: ?[]const u8) !?[]const u8 {
    return if (text) |value| try allocator.dupe(u8, value) else null;
}

const testing = std.testing;

fn openTenant(tmp: *std.testing.TmpDir) !*Db {
    const sqlite = @import("../../../lib/db/sqlite.zig");
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const path = try std.fs.path.join(testing.allocator, &.{ directory, "tenant.db" });
    defer testing.allocator.free(path);
    const db = try sqlite.create(testing.allocator, path);
    errdefer db.destroy();
    try db.exec(
        "CREATE TABLE outbox (tenant_id TEXT NOT NULL, event_id TEXT NOT NULL, destination TEXT NOT NULL, event_type TEXT NOT NULL, aggregate_id TEXT NOT NULL, " ++
            "payload BLOB NOT NULL, state TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0, available_at_ms INTEGER NOT NULL, created_at_ms INTEGER NOT NULL, " ++
            "lease_expires_at_ms INTEGER, lease_token TEXT, delivered_at_ms INTEGER, last_error TEXT, PRIMARY KEY (tenant_id, event_id));",
    );
    try ensureSchema(db);
    try ensureSchema(db);
    return db;
}

fn outboxIds(db: *Db, allocator: std.mem.Allocator) ![]const u8 {
    const stmt = try db.prepare("SELECT group_concat(event_id || '>' || destination || '>' || payload, ' ') FROM (SELECT * FROM outbox ORDER BY created_at_ms, event_id);");
    defer stmt.deinit();
    try stmt.expectRow();
    return allocator.dupe(u8, stmt.readText(0) orelse "");
}

test "a run starts once per ID, advances one transition at a time, and ignores stale steps" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db = try openTenant(&tmp);
    defer db.destroy();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const input: StartInput = .{ .tenant_id = "acme", .run_id = "r1", .workflow = "orders", .version = 2, .start_state = "a", .input = "{\"n\":1}", .trace_id = "t1", .now_ms = 10 };
    try testing.expectEqual(Started.created, try start(db, input));
    try testing.expectEqual(Started.exists, try start(db, input));
    var other = input;
    other.workflow = "billing";
    try testing.expectEqual(Started.conflict, try start(db, other));
    try testing.expectEqualStrings("wf:r1:1>workflow:orders>{\"runId\":\"r1\",\"transition\":1}", try outboxIds(db, a));

    const step = try parseStep(a, "{\"runId\":\"r1\",\"transition\":1}");
    try testing.expectEqual(@as(i64, 1), step.transition);
    try testing.expectError(error.InvalidStep, parseStep(a, "{\"runId\":\"bad id\",\"transition\":1}"));

    var t: Transition = .{ .tenant_id = "acme", .run_id = "r1", .workflow = "orders", .transition = 1, .state = "a", .state_type = "task", .attempt = 1, .started_at_ms = 11, .now_ms = 12, .outcome = .{ .next = .{ .state = "b", .data = "{\"n\":2}" } } };
    try testing.expectEqual(Committed.applied, try commit(db, t));
    // The same step again finds the run moved on.
    try testing.expectEqual(Committed.stale, try commit(db, t));
    var run = (try get(db, a, "r1")).?;
    try testing.expectEqual(@as(i64, 2), run.transition);
    try testing.expectEqualStrings("b", run.state.?);
    try testing.expectEqualStrings("{\"n\":2}", run.data);
    try testing.expectEqualStrings("{\"n\":1}", run.input);
    try testing.expectEqual(@as(i64, 2), run.version);
    try testing.expectEqualStrings(
        "wf:r1:1>workflow:orders>{\"runId\":\"r1\",\"transition\":1} wf:r1:2>workflow:orders>{\"runId\":\"r1\",\"transition\":2}",
        try outboxIds(db, a),
    );

    t.transition = 2;
    t.state = "b";
    t.state_type = "succeed";
    t.outcome = .{ .succeeded = .{ .output = "{\"done\":true}" } };
    try testing.expectEqual(Committed.applied, try commit(db, t));
    run = (try get(db, a, "r1")).?;
    try testing.expectEqual(Status.succeeded, run.status);
    try testing.expect(run.state == null);
    try testing.expectEqualStrings("{\"done\":true}", run.output.?);
    try testing.expectEqual(@as(?i64, 12), run.ended_at_ms);
    // An ended run takes no more steps, and queues none.
    t.transition = 3;
    try testing.expectEqual(Committed.stale, try commit(db, t));
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, try outboxIds(db, a), "wf:r1:"));

    const entries = try history(db, a, "r1");
    try testing.expectEqual(@as(usize, 2), entries.len);
    try testing.expectEqualStrings("task", entries[0].type);
    try testing.expectEqualStrings("{\"n\":2}", entries[0].output.?);
    try testing.expect(entries[1].succeeded);

    // A failed run records its error.
    _ = try start(db, .{ .tenant_id = "acme", .run_id = "r2", .workflow = "orders", .version = 2, .start_state = "a", .input = "{}", .trace_id = "t2", .now_ms = 20 });
    _ = try commit(db, .{ .tenant_id = "acme", .run_id = "r2", .workflow = "orders", .transition = 1, .state = "a", .state_type = "task", .attempt = 1, .started_at_ms = 21, .now_ms = 22, .outcome = .{ .failed = .{ .@"error" = "out-of-stock", .cause = "none left" } } });
    run = (try get(db, a, "r2")).?;
    try testing.expectEqual(Status.failed, run.status);
    try testing.expectEqualStrings("out-of-stock", run.@"error".?);
    try testing.expectEqualStrings("{}", run.data);

    try testing.expectEqual(@as(i64, 0), try countRunning(db, "orders"));
    _ = try start(db, .{ .tenant_id = "acme", .run_id = "r3", .workflow = "orders", .version = 3, .start_state = "a", .input = "{}", .trace_id = "t3", .now_ms = 30 });
    try testing.expectEqual(@as(i64, 1), try countRunning(db, "orders"));

    const all = try list(db, a, "orders", null, null, 10);
    try testing.expectEqual(@as(usize, 3), all.len);
    try testing.expectEqualStrings("r3", all[0].run_id);
    const failed = try list(db, a, "orders", .failed, null, 10);
    try testing.expectEqual(@as(usize, 1), failed.len);
    const older = try list(db, a, "orders", null, all[0].seq, 1);
    try testing.expectEqualStrings("r2", older[0].run_id);
    try testing.expectEqual(@as(usize, 0), (try list(db, a, "billing", null, null, 10)).len);
}

test "a retry or a caught failure goes on, recorded as failed, and a delay holds the next step back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db = try openTenant(&tmp);
    defer db.destroy();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try start(db, .{ .tenant_id = "acme", .run_id = "r", .workflow = "w", .version = 1, .start_state = "t", .input = "{}", .trace_id = "x", .now_ms = 100 });
    const failure: Transition.Failure = .{ .@"error" = "timeout", .cause = "slow" };
    _ = try commit(db, .{ .tenant_id = "acme", .run_id = "r", .workflow = "w", .transition = 1, .state = "t", .state_type = "task", .attempt = 1, .started_at_ms = 100, .now_ms = 110, .outcome = .{ .next = .{ .state = "t", .data = "{}", .delay_ms = 500, .attempt = 2 } }, .failure = failure });
    var run = (try get(db, a, "r")).?;
    try testing.expectEqual(@as(i64, 2), run.attempt);
    try testing.expectEqualStrings("t", run.state.?);
    const stmt = try db.prepare("SELECT available_at_ms, created_at_ms FROM outbox WHERE event_id = 'wf:r:2';");
    defer stmt.deinit();
    try stmt.expectRow();
    try testing.expectEqual(@as(i64, 610), stmt.readInt64(0));
    try testing.expectEqual(@as(i64, 110), stmt.readInt64(1));

    // Caught: on to another state with the data, attempt back to 1.
    _ = try commit(db, .{ .tenant_id = "acme", .run_id = "r", .workflow = "w", .transition = 2, .state = "t", .state_type = "task", .attempt = 2, .started_at_ms = 610, .now_ms = 620, .outcome = .{ .next = .{ .state = "fix", .data = "{\"error\":{}}" } }, .failure = failure });
    run = (try get(db, a, "r")).?;
    try testing.expectEqual(@as(i64, 1), run.attempt);
    const entries = try history(db, a, "r");
    try testing.expectEqual(@as(usize, 2), entries.len);
    for (entries) |entry| {
        try testing.expect(!entry.succeeded);
        try testing.expectEqualStrings("timeout", entry.@"error".?);
    }
    try testing.expect(entries[0].output == null);
    try testing.expectEqualStrings("{\"error\":{}}", entries[1].output.?);
    try testing.expectEqual(@as(i64, 2), entries[1].attempt);
}

test "history keeps the last 100 transitions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db = try openTenant(&tmp);
    defer db.destroy();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    _ = try start(db, .{ .tenant_id = "acme", .run_id = "r", .workflow = "w", .version = 1, .start_state = "a", .input = "{}", .trace_id = "t", .now_ms = 0 });
    for (1..121) |n| {
        const applied = try commit(db, .{ .tenant_id = "acme", .run_id = "r", .workflow = "w", .transition = @intCast(n), .state = "a", .state_type = "pass", .attempt = 1, .started_at_ms = 0, .now_ms = 0, .outcome = .{ .next = .{ .state = "a", .data = "{}" } } });
        try testing.expectEqual(Committed.applied, applied);
    }
    const entries = try history(db, arena.allocator(), "r");
    try testing.expectEqual(@as(usize, max_history), entries.len);
    try testing.expectEqual(@as(i64, 21), entries[0].transition);
    try testing.expectEqual(@as(i64, 120), entries[entries.len - 1].transition);
}
