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

/// Columns and the table `parallel` states need (wf-parallel), added to
/// tenant databases created before them.
const parallel_columns = [_]struct { name: []const u8, definition: []const u8 }{
    // A branch's run: its parent, the parent transition that forked it,
    // and its branch.
    .{ .name = "parent_run_id", .definition = "TEXT" },
    .{ .name = "parent_transition", .definition = "INTEGER" },
    .{ .name = "branch_index", .definition = "INTEGER" },
    // Where the branch's states are in the definition: `price:0`, or
    // nested `price:0/inner:1`; empty for a top-level run.
    .{ .name = "branch_path", .definition = "TEXT NOT NULL DEFAULT ''" },
    // A parent at a `parallel` state: the branches it still waits for,
    // and the failure of the first branch that failed.
    .{ .name = "branches_pending", .definition = "INTEGER" },
    .{ .name = "branch_error", .definition = "TEXT" },
    .{ .name = "branch_cause", .definition = "TEXT" },
};

pub fn ensureSchema(db: *Db) !void {
    try db.exec(schema);
    for (parallel_columns) |column| {
        if (try hasColumn(db, column.name)) continue;
        var buffer: [160]u8 = undefined;
        const sql = try std.fmt.bufPrint(&buffer, "ALTER TABLE workflow_runs ADD COLUMN {s} {s};", .{ column.name, column.definition });
        try db.exec(sql);
    }
    try db.exec(
        "CREATE INDEX IF NOT EXISTS workflow_runs_by_end ON workflow_runs(ended_at_ms) WHERE ended_at_ms IS NOT NULL;" ++
            "CREATE INDEX IF NOT EXISTS workflow_runs_by_parent ON workflow_runs(parent_run_id, parent_transition, branch_index) WHERE parent_run_id IS NOT NULL;" ++
            "CREATE TABLE IF NOT EXISTS workflow_branch_results (" ++
            "parent_run_id TEXT NOT NULL, parent_transition INTEGER NOT NULL, branch_index INTEGER NOT NULL, output TEXT NOT NULL, " ++
            "PRIMARY KEY (parent_run_id, parent_transition, branch_index));",
    );
}

fn hasColumn(db: *Db, name: []const u8) !bool {
    db.lock();
    defer db.unlock();
    const stmt = try db.prepare("SELECT 1 FROM pragma_table_info('workflow_runs') WHERE name = ?;");
    defer stmt.deinit();
    try stmt.bindText(1, name);
    return stmt.step() == .row;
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
    /// Set for the run of a `parallel` branch.
    parent: ?Parent = null,
    /// Empty for a top-level run.
    branch_path: []const u8 = "",
    /// Set while the run waits at a `parallel` state for its branches;
    /// 0 once they have all ended.
    branches_pending: ?i64 = null,
    /// The failure of the first branch that failed.
    branch_failure: ?Transition.Failure = null,
};

/// Where a branch run reports when it ends.
pub const Parent = struct {
    run_id: []const u8,
    /// The parent's transition that forked the branch; the parent waits at
    /// the next one.
    transition: i64,
    branch_index: i64,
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

/// A run a function started (`tagline:workflow`), from its event's payload.
pub const StartRequest = struct {
    runId: []const u8,
    input: std.json.Value,
    traceId: ?[]const u8 = null,
};

pub fn parseStart(arena: std.mem.Allocator, payload: []const u8) !StartRequest {
    const Envelope = struct { start: StartRequest };
    const parsed = try std.json.parseFromSliceLeaky(Envelope, arena, payload, .{});
    if (!validRunId(parsed.start.runId)) return error.InvalidStart;
    return parsed.start;
}

pub const Cancelled = enum { cancelled, not_found, ended, branch };

/// Cancel a running top-level run and its branch runs, now. A step already
/// in flight finds the run ended and commits nothing.
pub fn cancel(db: *Db, run_id: []const u8, cause: []const u8, now_ms: i64) !Cancelled {
    var transaction = try db.beginTransaction();
    errdefer transaction.rollback();
    const tx = transaction.db();
    {
        const stmt = try tx.prepare("SELECT status, parent_run_id IS NOT NULL FROM workflow_runs WHERE run_id = ?;");
        defer stmt.deinit();
        try stmt.bindText(1, run_id);
        if (stmt.step() != .row) {
            transaction.rollback();
            return .not_found;
        }
        const status = stmt.readText(0) orelse "";
        const is_branch = stmt.readInt64(1) != 0;
        if (is_branch or !std.mem.eql(u8, status, "running")) {
            transaction.rollback();
            return if (is_branch) .branch else .ended;
        }
    }
    const stmt = try tx.prepare(
        "WITH RECURSIVE doomed(id) AS (SELECT ?1 " ++
            "UNION SELECT r.run_id FROM workflow_runs r JOIN doomed d ON r.parent_run_id = d.id WHERE r.status = 'running') " ++
            "UPDATE workflow_runs SET status = 'cancelled', state = NULL, branches_pending = NULL, error = 'cancelled', cause = ?2, " ++
            "updated_at_ms = ?3, ended_at_ms = ?3 WHERE run_id IN doomed AND status = 'running';",
    );
    defer stmt.deinit();
    try stmt.bindText(1, run_id);
    try stmt.bindText(2, cause);
    try stmt.bindInt64(3, now_ms);
    try stmt.expectDone();
    try transaction.commit();
    return .cancelled;
}

/// Delete at most `limit` runs that ended before `cutoff_ms`, with their
/// history; a branch run waits until its parent has ended too.
pub fn prune(db: *Db, cutoff_ms: i64, limit: usize) !usize {
    var transaction = try db.beginTransaction();
    errdefer transaction.rollback();
    const tx = transaction.db();
    try tx.exec("CREATE TEMP TABLE IF NOT EXISTS workflow_pruned(run_id TEXT PRIMARY KEY);");
    try tx.exec("DELETE FROM workflow_pruned;");
    {
        const stmt = try tx.prepare(
            "INSERT INTO workflow_pruned(run_id) SELECT r.run_id FROM workflow_runs r " ++
                "WHERE r.status <> 'running' AND r.ended_at_ms < ?1 " ++
                "AND (r.parent_run_id IS NULL OR NOT EXISTS (SELECT 1 FROM workflow_runs p WHERE p.run_id = r.parent_run_id AND p.status = 'running')) " ++
                "ORDER BY r.ended_at_ms LIMIT ?2;",
        );
        defer stmt.deinit();
        try stmt.bindInt64(1, cutoff_ms);
        try stmt.bindInt64(2, @as(i64, @intCast(limit)));
        try stmt.expectDone();
    }
    try tx.exec("DELETE FROM workflow_history WHERE run_id IN (SELECT run_id FROM workflow_pruned);");
    try tx.exec("DELETE FROM workflow_branch_results WHERE parent_run_id IN (SELECT run_id FROM workflow_pruned);");
    try tx.exec("DELETE FROM workflow_runs WHERE run_id IN (SELECT run_id FROM workflow_pruned);");
    const pruned = tx.changes();
    try transaction.commit();
    return @intCast(pruned);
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
    /// For a branch's run: the parent that waits for it to end.
    parent: ?Parent = null,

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
            const stmt = try tx.prepare("UPDATE workflow_runs SET state = ?3, data = ?4, attempt = ?5, transition = transition + 1, updated_at_ms = ?6, " ++
                "branches_pending = NULL, branch_error = NULL, branch_cause = NULL" ++ guard);
            defer stmt.deinit();
            try bindGuard(stmt, t);
            try stmt.bindText(3, next.state);
            try stmt.bindText(4, next.data);
            try stmt.bindInt64(5, next.attempt);
            try stmt.bindInt64(6, t.now_ms);
            try stmt.expectDone();
        },
        .succeeded => |succeeded| {
            const stmt = try tx.prepare("UPDATE workflow_runs SET status = 'succeeded', state = NULL, data = ?3, output = ?3, updated_at_ms = ?4, ended_at_ms = ?4, branches_pending = NULL" ++ guard);
            defer stmt.deinit();
            try bindGuard(stmt, t);
            try stmt.bindText(3, succeeded.output);
            try stmt.bindInt64(4, t.now_ms);
            try stmt.expectDone();
        },
        .failed => |failed| {
            const stmt = try tx.prepare("UPDATE workflow_runs SET status = 'failed', state = NULL, error = ?3, cause = ?4, updated_at_ms = ?5, ended_at_ms = ?5, branches_pending = NULL" ++ guard);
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
    // The results of a join are used: drop them.
    {
        const stmt = try tx.prepare("DELETE FROM workflow_branch_results WHERE parent_run_id = ?;");
        defer stmt.deinit();
        try stmt.bindText(1, t.run_id);
        try stmt.expectDone();
    }
    switch (t.outcome) {
        .next => |next| try enqueueStep(tx, t.tenant_id, t.workflow, t.run_id, t.transition + 1, t.now_ms, t.now_ms + next.delay_ms),
        .succeeded => |succeeded| if (t.parent) |parent| try branchSucceeded(tx, t, parent, succeeded.output),
        .failed => |failed| if (t.parent) |parent| try branchFailed(tx, t, parent, failed),
    }
    try transaction.commit();
    return .applied;
}

/// A branch ended well: keep its output and count it off. The last branch
/// queues the parent's join step. Branches end in transactions of their
/// own, one at a time, so exactly one sees the count reach 0.
fn branchSucceeded(tx: *Db, t: Transition, parent: Parent, output: []const u8) !void {
    {
        const stmt = try tx.prepare("INSERT OR REPLACE INTO workflow_branch_results(parent_run_id, parent_transition, branch_index, output) VALUES(?, ?, ?, ?);");
        defer stmt.deinit();
        try stmt.bindText(1, parent.run_id);
        try stmt.bindInt64(2, parent.transition);
        try stmt.bindInt64(3, parent.branch_index);
        try stmt.bindText(4, output);
        try stmt.expectDone();
    }
    const stmt = try tx.prepare(
        "UPDATE workflow_runs SET branches_pending = branches_pending - 1, updated_at_ms = ?3 " ++
            "WHERE run_id = ?1 AND transition = ?2 AND status = 'running' AND branches_pending > 0 RETURNING branches_pending;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, parent.run_id);
    try stmt.bindInt64(2, parent.transition + 1);
    try stmt.bindInt64(3, t.now_ms);
    if (stmt.step() != .row) return; // The parent stopped waiting: a branch failed.
    const pending = stmt.readInt64(0);
    if (pending == 0) try enqueueStep(tx, t.tenant_id, t.workflow, parent.run_id, parent.transition + 1, t.now_ms, t.now_ms);
}

/// A branch failed: the parent stops waiting, with this failure; the other
/// branches, and their own branches, are cancelled.
fn branchFailed(tx: *Db, t: Transition, parent: Parent, failure: Transition.Failure) !void {
    {
        const stmt = try tx.prepare(
            "UPDATE workflow_runs SET branches_pending = 0, branch_error = ?3, branch_cause = ?4, updated_at_ms = ?5 " ++
                "WHERE run_id = ?1 AND transition = ?2 AND status = 'running' AND branches_pending > 0;",
        );
        defer stmt.deinit();
        try stmt.bindText(1, parent.run_id);
        try stmt.bindInt64(2, parent.transition + 1);
        try stmt.bindText(3, failure.@"error");
        try stmt.bindOptionalText(4, failure.cause);
        try stmt.bindInt64(5, t.now_ms);
        try stmt.expectDone();
        // Another branch failed first.
        if (tx.changes() == 0) return;
    }
    {
        const stmt = try tx.prepare(
            "WITH RECURSIVE doomed(id) AS (" ++
                "SELECT run_id FROM workflow_runs WHERE parent_run_id = ?1 AND parent_transition = ?2 AND status = 'running' " ++
                "UNION SELECT r.run_id FROM workflow_runs r JOIN doomed d ON r.parent_run_id = d.id WHERE r.status = 'running') " ++
                "UPDATE workflow_runs SET status = 'cancelled', state = NULL, branches_pending = NULL, error = 'branch-failed', updated_at_ms = ?3, ended_at_ms = ?3 " ++
                "WHERE run_id IN doomed;",
        );
        defer stmt.deinit();
        try stmt.bindText(1, parent.run_id);
        try stmt.bindInt64(2, parent.transition);
        try stmt.bindInt64(3, t.now_ms);
        try stmt.expectDone();
    }
    try enqueueStep(tx, t.tenant_id, t.workflow, parent.run_id, parent.transition + 1, t.now_ms, t.now_ms);
}

pub const Branch = struct {
    run_id: []const u8,
    branch_index: i64,
    branch_path: []const u8,
    start_state: []const u8,
};

pub const ForkInput = struct {
    tenant_id: []const u8,
    run_id: []const u8,
    workflow: []const u8,
    version: i64,
    /// The parent's transition at the `parallel` state.
    transition: i64,
    /// The `parallel` state's input: each branch's input.
    input: []const u8,
    trace_id: []const u8,
    branches: []const Branch,
    now_ms: i64,
};

/// Start a run for each branch of a `parallel` state and make the parent
/// wait for them, at its next transition, in one transaction.
pub fn fork(db: *Db, input: ForkInput) !Committed {
    var transaction = try db.beginTransaction();
    errdefer transaction.rollback();
    const tx = transaction.db();
    {
        const stmt = try tx.prepare(
            "UPDATE workflow_runs SET transition = transition + 1, branches_pending = ?3, branch_error = NULL, branch_cause = NULL, updated_at_ms = ?4 " ++
                "WHERE run_id = ?1 AND transition = ?2 AND status = 'running';",
        );
        defer stmt.deinit();
        try stmt.bindText(1, input.run_id);
        try stmt.bindInt64(2, input.transition);
        try stmt.bindInt64(3, @as(i64, @intCast(input.branches.len)));
        try stmt.bindInt64(4, input.now_ms);
        try stmt.expectDone();
        if (tx.changes() == 0) {
            transaction.rollback();
            return .stale;
        }
    }
    for (input.branches) |branch| {
        const stmt = try tx.prepare(
            "INSERT INTO workflow_runs(run_id, workflow, version, status, state, transition, attempt, input, data, trace_id, started_at_ms, updated_at_ms, " ++
                "parent_run_id, parent_transition, branch_index, branch_path) " ++
                "VALUES(?1, ?2, ?3, 'running', ?4, 1, 1, ?5, ?5, ?6, ?7, ?7, ?8, ?9, ?10, ?11);",
        );
        defer stmt.deinit();
        try stmt.bindText(1, branch.run_id);
        try stmt.bindText(2, input.workflow);
        try stmt.bindInt64(3, input.version);
        try stmt.bindText(4, branch.start_state);
        try stmt.bindText(5, input.input);
        try stmt.bindText(6, input.trace_id);
        try stmt.bindInt64(7, input.now_ms);
        try stmt.bindText(8, input.run_id);
        try stmt.bindInt64(9, input.transition);
        try stmt.bindInt64(10, branch.branch_index);
        try stmt.bindText(11, branch.branch_path);
        try stmt.expectDone();
        try enqueueStep(tx, input.tenant_id, input.workflow, branch.run_id, 1, input.now_ms, input.now_ms);
    }
    try transaction.commit();
    return .applied;
}

/// The outputs of the branches the parent forked at `transition`, in
/// branch order. Null when one is missing.
pub fn branchOutputs(db: *Db, allocator: std.mem.Allocator, run_id: []const u8, transition: i64, count: usize) !?[]const []const u8 {
    db.lock();
    defer db.unlock();
    const stmt = try db.prepare("SELECT branch_index, output FROM workflow_branch_results WHERE parent_run_id = ? AND parent_transition = ? ORDER BY branch_index;");
    defer stmt.deinit();
    try stmt.bindText(1, run_id);
    try stmt.bindInt64(2, transition);
    const outputs = try allocator.alloc([]const u8, count);
    var found: usize = 0;
    while (stmt.step() == .row) {
        const index = stmt.readInt64(0);
        if (index != @as(i64, @intCast(found)) or found == count) return null;
        outputs[found] = try allocator.dupe(u8, stmt.readText(1) orelse return null);
        found += 1;
    }
    return if (found == count) outputs else null;
}

pub const ChildSummary = struct {
    run_id: []const u8,
    branch_index: i64,
    status: Status,
};

/// The runs of the latest `parallel` state a run forked, by branch.
pub fn children(db: *Db, allocator: std.mem.Allocator, run_id: []const u8) ![]ChildSummary {
    db.lock();
    defer db.unlock();
    const stmt = try db.prepare(
        "SELECT run_id, branch_index, status FROM workflow_runs WHERE parent_run_id = ?1 " ++
            "AND parent_transition = (SELECT MAX(parent_transition) FROM workflow_runs WHERE parent_run_id = ?1) ORDER BY branch_index;",
    );
    defer stmt.deinit();
    try stmt.bindText(1, run_id);
    var out: std.ArrayList(ChildSummary) = .empty;
    errdefer out.deinit(allocator);
    while (stmt.step() == .row) try out.append(allocator, .{
        .run_id = try allocator.dupe(u8, stmt.readText(0) orelse return error.InvalidRun),
        .branch_index = stmt.readInt64(1),
        .status = std.meta.stringToEnum(Status, stmt.readText(2) orelse "") orelse return error.InvalidRun,
    });
    return out.toOwnedSlice(allocator);
}

fn bindGuard(stmt: db_mod.Statement, t: Transition) !void {
    try stmt.bindText(1, t.run_id);
    try stmt.bindInt64(2, t.transition);
}

const run_columns = "seq, run_id, workflow, version, status, state, transition, attempt, input, data, output, error, cause, trace_id, started_at_ms, updated_at_ms, ended_at_ms, " ++
    "parent_run_id, parent_transition, branch_index, branch_path, branches_pending, branch_error, branch_cause";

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
/// `before` cursor (a run's `seq`). The runs of branches are not listed.
pub fn list(db: *Db, allocator: std.mem.Allocator, workflow: []const u8, status: ?Status, before: ?i64, limit: usize) ![]Run {
    db.lock();
    defer db.unlock();
    const stmt = try db.prepare(
        "SELECT " ++ run_columns ++ " FROM workflow_runs WHERE workflow = ?1 AND parent_run_id IS NULL AND (?2 IS NULL OR status = ?2) AND (?3 IS NULL OR seq < ?3) " ++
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
        .parent = if (try dupe(allocator, stmt.readText(17))) |parent_id| .{
            .run_id = parent_id,
            .transition = stmt.readInt64(18),
            .branch_index = stmt.readInt64(19),
        } else null,
        .branch_path = try dupe(allocator, stmt.readText(20)) orelse "",
        .branches_pending = if (stmt.isNull(21)) null else stmt.readInt64(21),
        .branch_failure = if (try dupe(allocator, stmt.readText(22))) |code| .{ .@"error" = code, .cause = try dupe(allocator, stmt.readText(23)) } else null,
    };
}

fn dupe(allocator: std.mem.Allocator, text: ?[]const u8) !?[]const u8 {
    return if (text) |value| try allocator.dupe(u8, value) else null;
}

const testing = std.testing;

fn openTenant(tmp: *std.testing.TmpDir) !*Db {
    const dbstore = @import("../../../lib/db/dbstore.zig");
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const path = try std.fs.path.join(testing.allocator, &.{ directory, "tenant.db" });
    defer testing.allocator.free(path);
    const db = try dbstore.create(testing.allocator, path);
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

fn endBranch(db: *Db, run_id: []const u8, parent: Parent, outcome: Transition.Outcome) !Committed {
    return commit(db, .{ .tenant_id = "acme", .run_id = run_id, .workflow = "w", .transition = 1, .state = "s", .state_type = "task", .attempt = 1, .started_at_ms = 0, .now_ms = 50, .outcome = outcome, .parent = parent });
}

fn stepCount(db: *Db, event_id: []const u8) !i64 {
    const stmt = try db.prepare("SELECT COUNT(*) FROM outbox WHERE event_id = ?;");
    defer stmt.deinit();
    try stmt.bindText(1, event_id);
    try stmt.expectRow();
    return stmt.readInt64(0);
}

test "fork starts a run per branch; the last branch to end queues the join once; a failed branch cancels the rest" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db = try openTenant(&tmp);
    defer db.destroy();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try start(db, .{ .tenant_id = "acme", .run_id = "p", .workflow = "w", .version = 1, .start_state = "par", .input = "{\"x\":1}", .trace_id = "t", .now_ms = 0 });
    const branches = [_]Branch{
        .{ .run_id = "b0", .branch_index = 0, .branch_path = "par:0", .start_state = "s" },
        .{ .run_id = "b1", .branch_index = 1, .branch_path = "par:1", .start_state = "s" },
    };
    const input: ForkInput = .{ .tenant_id = "acme", .run_id = "p", .workflow = "w", .version = 1, .transition = 1, .input = "{\"x\":1}", .trace_id = "t", .branches = &branches, .now_ms = 10 };
    try testing.expectEqual(Committed.applied, try fork(db, input));
    try testing.expectEqual(Committed.stale, try fork(db, input));
    var parent = (try get(db, a, "p")).?;
    try testing.expectEqual(@as(?i64, 2), parent.branches_pending);
    try testing.expectEqual(@as(i64, 2), parent.transition);
    const child = (try get(db, a, "b1")).?;
    try testing.expectEqualStrings("p", child.parent.?.run_id);
    try testing.expectEqual(@as(i64, 1), child.parent.?.branch_index);
    try testing.expectEqualStrings("par:1", child.branch_path);
    try testing.expectEqualStrings("{\"x\":1}", child.data);
    try testing.expectEqual(@as(i64, 1), try stepCount(db, "wf:b0:1"));
    // Branch runs are not listed with the workflow's runs.
    try testing.expectEqual(@as(usize, 1), (try list(db, a, "w", null, null, 10)).len);
    try testing.expectEqual(@as(usize, 2), (try children(db, a, "p")).len);

    // Branch 1 ends first; the join waits for branch 0.
    _ = try endBranch(db, "b1", child.parent.?, .{ .succeeded = .{ .output = "\"one\"" } });
    try testing.expectEqual(@as(i64, 0), try stepCount(db, "wf:p:2"));
    try testing.expect(try branchOutputs(db, a, "p", 1, 2) == null);
    _ = try endBranch(db, "b0", .{ .run_id = "p", .transition = 1, .branch_index = 0 }, .{ .succeeded = .{ .output = "\"zero\"" } });
    try testing.expectEqual(@as(i64, 1), try stepCount(db, "wf:p:2"));
    const outputs = (try branchOutputs(db, a, "p", 1, 2)).?;
    try testing.expectEqualStrings("\"zero\"", outputs[0]);
    try testing.expectEqualStrings("\"one\"", outputs[1]);
    parent = (try get(db, a, "p")).?;
    try testing.expectEqual(@as(?i64, 0), parent.branches_pending);
    // The join uses the outputs and drops them.
    _ = try commit(db, .{ .tenant_id = "acme", .run_id = "p", .workflow = "w", .transition = 2, .state = "par", .state_type = "parallel", .attempt = 1, .started_at_ms = 0, .now_ms = 60, .outcome = .{ .next = .{ .state = "par2", .data = "[\"zero\",\"one\"]" } } });
    try testing.expect(try branchOutputs(db, a, "p", 1, 2) == null);

    // A second parallel: branch c1 has a branch of its own; c0 fails.
    const second = [_]Branch{
        .{ .run_id = "c0", .branch_index = 0, .branch_path = "par2:0", .start_state = "s" },
        .{ .run_id = "c1", .branch_index = 1, .branch_path = "par2:1", .start_state = "s" },
    };
    var input2 = input;
    input2.transition = 3;
    input2.branches = &second;
    _ = try fork(db, input2);
    const nested = [_]Branch{.{ .run_id = "g", .branch_index = 0, .branch_path = "par2:1/in:0", .start_state = "s" }};
    _ = try fork(db, .{ .tenant_id = "acme", .run_id = "c1", .workflow = "w", .version = 1, .transition = 1, .input = "{}", .trace_id = "t", .branches = &nested, .now_ms = 20 });
    _ = try endBranch(db, "c0", .{ .run_id = "p", .transition = 3, .branch_index = 0 }, .{ .failed = .{ .@"error" = "out-of-stock", .cause = "none" } });
    parent = (try get(db, a, "p")).?;
    try testing.expectEqual(@as(?i64, 0), parent.branches_pending);
    try testing.expectEqualStrings("out-of-stock", parent.branch_failure.?.@"error");
    try testing.expectEqual(Status.cancelled, (try get(db, a, "c1")).?.status);
    try testing.expectEqual(Status.cancelled, (try get(db, a, "g")).?.status);
    try testing.expectEqual(@as(i64, 1), try stepCount(db, "wf:p:4"));
    // A cancelled branch's own end changes nothing.
    try testing.expectEqual(Committed.stale, try endBranch(db, "c1", .{ .run_id = "p", .transition = 3, .branch_index = 1 }, .{ .succeeded = .{ .output = "1" } }));
}

test "cancel ends a run and its branches; prune deletes runs that ended long ago" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const db = try openTenant(&tmp);
    defer db.destroy();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "p", "done" }) |id| _ = try start(db, .{ .tenant_id = "acme", .run_id = id, .workflow = "w", .version = 1, .start_state = "s", .input = "{}", .trace_id = "t", .now_ms = 0 });
    const branches = [_]Branch{.{ .run_id = "b", .branch_index = 0, .branch_path = "s:0", .start_state = "x" }};
    _ = try fork(db, .{ .tenant_id = "acme", .run_id = "p", .workflow = "w", .version = 1, .transition = 1, .input = "{}", .trace_id = "t", .branches = &branches, .now_ms = 1 });
    _ = try commit(db, .{ .tenant_id = "acme", .run_id = "done", .workflow = "w", .transition = 1, .state = "s", .state_type = "pass", .attempt = 1, .started_at_ms = 0, .now_ms = 100, .outcome = .{ .succeeded = .{ .output = "1" } } });

    try testing.expectEqual(Cancelled.branch, try cancel(db, "b", "by admin", 200));
    try testing.expectEqual(Cancelled.ended, try cancel(db, "done", "by admin", 200));
    try testing.expectEqual(Cancelled.not_found, try cancel(db, "nope", "by admin", 200));
    try testing.expectEqual(Cancelled.cancelled, try cancel(db, "p", "by admin", 200));
    const parent = (try get(db, a, "p")).?;
    try testing.expectEqual(Status.cancelled, parent.status);
    try testing.expectEqualStrings("cancelled", parent.@"error".?);
    try testing.expectEqualStrings("by admin", parent.cause.?);
    try testing.expectEqual(@as(?i64, 200), parent.ended_at_ms);
    try testing.expectEqual(Status.cancelled, (try get(db, a, "b")).?.status);
    try testing.expectEqual(Cancelled.ended, try cancel(db, "p", "again", 300));
    // The step in flight commits nothing.
    try testing.expectEqual(Committed.stale, try commit(db, .{ .tenant_id = "acme", .run_id = "p", .workflow = "w", .transition = 2, .state = "s", .state_type = "parallel", .attempt = 1, .started_at_ms = 0, .now_ms = 300, .outcome = .{ .succeeded = .{ .output = "1" } } }));

    // "done" ended at 100, "p" and "b" at 200.
    try testing.expectEqual(@as(usize, 0), try prune(db, 100, 10));
    try testing.expectEqual(@as(usize, 1), try prune(db, 150, 10));
    try testing.expect(try get(db, a, "done") == null);
    try testing.expectEqual(@as(usize, 0), (try history(db, a, "done")).len);
    try testing.expectEqual(@as(usize, 1), try prune(db, 1000, 1));
    try testing.expectEqual(@as(usize, 1), try prune(db, 1000, 1));
    try testing.expect(try get(db, a, "p") == null);
    try testing.expect(try get(db, a, "b") == null);
    // A branch whose parent still runs is kept.
    _ = try start(db, .{ .tenant_id = "acme", .run_id = "q", .workflow = "w", .version = 1, .start_state = "s", .input = "{}", .trace_id = "t", .now_ms = 0 });
    const more = [_]Branch{.{ .run_id = "c", .branch_index = 0, .branch_path = "s:0", .start_state = "x" }};
    _ = try fork(db, .{ .tenant_id = "acme", .run_id = "q", .workflow = "w", .version = 1, .transition = 1, .input = "{}", .trace_id = "t", .branches = &more, .now_ms = 1 });
    _ = try endBranch(db, "c", .{ .run_id = "q", .transition = 1, .branch_index = 0 }, .{ .succeeded = .{ .output = "1" } });
    try testing.expectEqual(@as(usize, 0), try prune(db, 1000, 10));

    const request = try parseStart(a, "{\"start\":{\"runId\":\"r-1\",\"input\":{\"a\":[1]},\"traceId\":\"abc\"}}");
    try testing.expectEqualStrings("r-1", request.runId);
    try testing.expectEqualStrings("abc", request.traceId.?);
    try testing.expectError(error.InvalidStart, parseStart(a, "{\"start\":{\"runId\":\"bad id\",\"input\":1}}"));
}

test "the parallel columns are added to a tenant database created before them" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dbstore = @import("../../../lib/db/dbstore.zig");
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const path = try std.fs.path.join(testing.allocator, &.{ directory, "old.db" });
    defer testing.allocator.free(path);
    const db = try dbstore.create(testing.allocator, path);
    defer db.destroy();
    // The wf-runs schema, with a run in it.
    try db.exec(
        "CREATE TABLE workflow_runs (seq INTEGER PRIMARY KEY AUTOINCREMENT, run_id TEXT NOT NULL UNIQUE, workflow TEXT NOT NULL, version INTEGER NOT NULL, " ++
            "status TEXT NOT NULL, state TEXT, transition INTEGER NOT NULL, attempt INTEGER NOT NULL DEFAULT 1, input TEXT NOT NULL, data TEXT NOT NULL, " ++
            "output TEXT, error TEXT, cause TEXT, trace_id TEXT NOT NULL, started_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL, ended_at_ms INTEGER);" ++
            "INSERT INTO workflow_runs(run_id, workflow, version, status, state, transition, input, data, trace_id, started_at_ms, updated_at_ms) " ++
            "VALUES('old', 'w', 1, 'running', 'a', 1, '{}', '{}', 't', 0, 0);",
    );
    try ensureSchema(db);
    try ensureSchema(db);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const run = (try get(db, arena.allocator(), "old")).?;
    try testing.expect(run.parent == null);
    try testing.expectEqualStrings("", run.branch_path);
    try testing.expect(run.branches_pending == null);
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
