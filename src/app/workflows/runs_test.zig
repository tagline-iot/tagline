//! Workflow runs through the real relay and worker pool (ADR-0016 Runs and
//! Execution).

const std = @import("std");

const fn_support = @import("../functions/test/support.zig");
const service_mod = @import("../functions/service.zig");
const definition = @import("definition.zig");
const runs_repo = @import("../repository/impl/workflow_runs_repository.zig");
const dbstore = @import("../../lib/db/dbstore.zig");

const testing = std.testing;
const Fixture = fn_support.Fixture;

const add_source =
    \\export function handler(e, ctx) {
    \\  return { sum: e.a + e.b, workflow: ctx.workflow, trigger: ctx.trigger, trace: ctx.traceId };
    \\}
;
const boom_source =
    \\export function handler(e) { throw Object.assign(new Error("none left of " + e.sku), { code: "out-of-stock" }); }
;
/// Busy for 300 ms, to keep a run in a known state for a while.
const slow_source =
    \\export function handler(e) { const t = Date.now(); while (Date.now() - t < 300) {} return e; }
;
const slow_manifest = "{\"limits\":{\"cpu_ms\":2000}}";

const calc =
    \\{"start": "prep", "states": {
    \\  "prep": {"type": "pass", "result": {"a": 2, "b": 3}, "resultPath": "$.args", "next": "add"},
    \\  "add":  {"type": "task", "function": "add", "inputPath": "$.args", "resultPath": "$.sum", "next": "done"},
    \\  "done": {"type": "succeed", "outputPath": "$.sum"}}}
;

fn putWorkflow(fixture: *Fixture, name: []const u8, json: []const u8) !void {
    var diagnostic: definition.Diagnostic = .{};
    _ = fixture.service.putWorkflow("acme", name, json, &diagnostic) catch |err| {
        std.debug.print("{s}\n", .{diagnostic.message()});
        return err;
    };
}

fn startRun(fixture: *Fixture, name: []const u8, input: []const u8, run_id: ?[]const u8) ![]u8 {
    var diagnostic: definition.Diagnostic = .{};
    const started = try fixture.service.startWorkflowRun(testing.allocator, "acme", name, input, run_id, &diagnostic);
    return started.run_id;
}

const RunEnded = struct {
    fixture: *Fixture,
    name: []const u8,
    run_id: []const u8,

    fn done(self: *RunEnded) bool {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const view = self.fixture.service.getWorkflowRun(arena.allocator(), "acme", self.name, self.run_id) catch return false;
        return view.run.status != .running;
    }
};

fn waitForRun(fixture: *Fixture, arena: std.mem.Allocator, name: []const u8, run_id: []const u8) !service_mod.RunView {
    var ended = RunEnded{ .fixture = fixture, .name = name, .run_id = run_id };
    try fixture.runUntil(&ended, RunEnded.done);
    return fixture.service.getWorkflowRun(arena, "acme", name, run_id);
}

fn states(arena: std.mem.Allocator, view: service_mod.RunView) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (view.history) |entry| try out.print(arena, "{s}:{s}:{s} ", .{ entry.state, entry.type, if (entry.succeeded) "ok" else "failed" });
    return out.items;
}

test "a run goes through pass and task states to succeed, with the data flow and one trace" {
    var fixture: Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "add", "{}", add_source);
    try putWorkflow(&fixture, "calc", calc);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const run_id = try startRun(&fixture, "calc", "{\"user\":\"ann\"}", null);
    defer testing.allocator.free(run_id);
    try testing.expectEqual(@as(usize, 32), run_id.len);
    const view = try waitForRun(&fixture, a, "calc", run_id);
    const run = view.run;
    try testing.expectEqual(runs_repo.Status.succeeded, run.status);
    try testing.expectEqual(@as(i64, 1), run.version);
    try testing.expectEqualStrings("{\"user\":\"ann\"}", run.input);
    const expected = try std.fmt.allocPrint(a, "{{\"sum\":5,\"workflow\":{{\"name\":\"calc\",\"runId\":\"{s}\",\"state\":\"add\",\"attempt\":1}},\"trigger\":\"workflow\",\"trace\":\"{s}\"}}", .{ run_id, run.trace_id });
    try testing.expectEqualStrings(expected, run.output.?);
    try testing.expect(run.ended_at_ms != null);
    try testing.expectEqualStrings("prep:pass:ok add:task:ok done:succeed:ok ", try states(a, view));
    try testing.expectEqualStrings("{\"user\":\"ann\",\"args\":{\"a\":2,\"b\":3}}", view.history[0].output.?);

    // The task left an invocation record on the run's trace.
    const records = try fixture.service.listInvocations(a, "acme", .{ .trigger = service_mod.workflow_trigger });
    try testing.expectEqual(@as(usize, 1), records.len);
    try testing.expectEqualStrings("add", records[0].function);
    try testing.expectEqualStrings(run.trace_id, records[0].trace_id.?);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "wf:{s}:2", .{run_id}), records[0].id);

    const listed = try fixture.service.listWorkflowRuns(a, "acme", "calc", .succeeded, null, 10);
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqual(@as(usize, 0), (try fixture.service.listWorkflowRuns(a, "acme", "calc", .running, null, 10)).len);
}

test "a failing task fails the run with its error code; starts are checked and idempotent" {
    var fixture: Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "boom", "{}", boom_source);
    _ = try fixture.service.deploy("acme", "slow", slow_manifest, slow_source);
    try putWorkflow(&fixture, "reserve", "{\"start\": \"take\", \"states\": {\"take\": {\"type\": \"task\", \"function\": \"boom\", \"next\": \"ok\"}, \"ok\": {\"type\": \"succeed\"}}}");
    try putWorkflow(&fixture, "wait", "{\"start\": \"s\", \"states\": {\"s\": {\"type\": \"task\", \"function\": \"slow\", \"end\": true}}}");
    try putWorkflow(&fixture, "rejected", "{\"start\": \"no\", \"states\": {\"no\": {\"type\": \"fail\", \"error\": \"rejected\", \"cause\": \"by rule\"}}}");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const failed_id = try startRun(&fixture, "reserve", "{\"sku\":\"x1\"}", "order-1");
    defer testing.allocator.free(failed_id);
    try testing.expectEqualStrings("order-1", failed_id);
    const failed = try waitForRun(&fixture, a, "reserve", failed_id);
    try testing.expectEqual(runs_repo.Status.failed, failed.run.status);
    try testing.expectEqualStrings("out-of-stock", failed.run.@"error".?);
    try testing.expectEqualStrings("Error: none left of x1", failed.run.cause.?);
    try testing.expect(failed.run.output == null);
    try testing.expectEqualStrings("take:task:failed ", try states(a, failed));

    const rejected_id = try startRun(&fixture, "rejected", "{}", null);
    defer testing.allocator.free(rejected_id);
    const rejected = try waitForRun(&fixture, a, "rejected", rejected_id);
    try testing.expectEqualStrings("rejected", rejected.run.@"error".?);
    try testing.expectEqualStrings("by rule", rejected.run.cause.?);

    // The same runId starts nothing; on another workflow it conflicts.
    var diagnostic: definition.Diagnostic = .{};
    const again = try fixture.service.startWorkflowRun(a, "acme", "reserve", "{}", "order-1", &diagnostic);
    try testing.expect(!again.created);
    try testing.expectError(error.RunIdConflict, fixture.service.startWorkflowRun(a, "acme", "wait", "{}", "order-1", &diagnostic));
    try testing.expectError(error.InvalidRunId, fixture.service.startWorkflowRun(a, "acme", "wait", "{}", "bad id", &diagnostic));
    try testing.expectError(error.InvalidInput, fixture.service.startWorkflowRun(a, "acme", "wait", "{", null, &diagnostic));
    try testing.expectError(error.WorkflowNotFound, fixture.service.startWorkflowRun(a, "acme", "nope", "{}", null, &diagnostic));
    try testing.expectError(error.RunNotFound, fixture.service.getWorkflowRun(a, "acme", "wait", "order-1"));

    // A workflow is not deleted while a run has not ended.
    const slow_id = try startRun(&fixture, "wait", "{}", null);
    defer testing.allocator.free(slow_id);
    try testing.expectError(error.WorkflowRunning, fixture.service.deleteWorkflow("acme", "wait"));
    _ = try waitForRun(&fixture, a, "wait", slow_id);
    try fixture.service.deleteWorkflow("acme", "wait");

    // A task whose function is gone is refused at the start. (There is no
    // API to remove a function yet: remove its row.)
    try fixture.app.db().exec("DELETE FROM functions WHERE tenant_id = 'acme' AND name = 'boom';");
    try testing.expectError(error.FunctionNotFound, fixture.service.startWorkflowRun(a, "acme", "reserve", "{}", null, &diagnostic));
    try testing.expectEqualStrings("state \"take\": function \"boom\" is not deployed", diagnostic.message());
}

/// A second connection to the tenant's database. The relay thread writes
/// the outbox on its own connection: wait for its lock as the service's
/// connection does, instead of failing at once with "database is locked".
fn tenantDb(fixture: *Fixture) !*@import("../../lib/db.zig").Db {
    const path = try std.fs.path.join(testing.allocator, &.{ fixture.tenant_directory, "acme.db" });
    defer testing.allocator.free(path);
    const db = try dbstore.create(testing.allocator, path);
    errdefer db.destroy();
    try db.exec("PRAGMA busy_timeout = 5000;");
    return db;
}

const Delivered = struct {
    fixture: *Fixture,
    event_id: []const u8,

    fn done(self: *Delivered) bool {
        const db = tenantDb(self.fixture) catch return false;
        defer db.destroy();
        const stmt = db.prepare("SELECT state FROM outbox WHERE event_id = ?;") catch return false;
        defer stmt.deinit();
        stmt.bindText(1, self.event_id) catch return false;
        if (stmt.step() != .row) return false;
        return std.mem.eql(u8, stmt.readText(0) orelse "", "delivered");
    }
};

test "a step delivered again changes nothing" {
    var fixture: Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "add", "{}", add_source);
    try putWorkflow(&fixture, "calc", calc);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const run_id = try startRun(&fixture, "calc", "{}", "dup");
    defer testing.allocator.free(run_id);
    const before = try waitForRun(&fixture, a, "calc", run_id);

    // The task's step, and the first step, queued again under other IDs.
    {
        const db = try tenantDb(&fixture);
        defer db.destroy();
        try db.exec(
            "INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES" ++
                "('acme', 'again-2', 'workflow:calc', 'step', 'dup', '{\"runId\":\"dup\",\"transition\":2}', 0, 0)," ++
                "('acme', 'again-1', 'workflow:calc', 'step', 'dup', '{\"runId\":\"dup\",\"transition\":1}', 0, 0);",
        );
    }
    var first = Delivered{ .fixture = &fixture, .event_id = "again-2" };
    try fixture.runUntil(&first, Delivered.done);
    var second = Delivered{ .fixture = &fixture, .event_id = "again-1" };
    try fixture.runUntil(&second, Delivered.done);

    const after = try fixture.service.getWorkflowRun(a, "acme", "calc", run_id);
    try testing.expectEqual(before.run.transition, after.run.transition);
    try testing.expectEqual(before.run.updated_at_ms, after.run.updated_at_ms);
    try testing.expectEqual(before.history.len, after.history.len);
    // The function did not run again.
    try testing.expectEqual(@as(usize, 1), (try fixture.service.listInvocations(a, "acme", .{ .function = "add" })).len);
}

test "a run resumes after a restart, and keeps the definition version it started with" {
    var fixture: Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "slow", slow_manifest, slow_source);
    const version = struct {
        fn json(comptime label: []const u8) []const u8 {
            return "{\"start\": \"one\", \"states\": {" ++
                "\"one\": {\"type\": \"task\", \"function\": \"slow\", \"next\": \"two\"}," ++
                "\"two\": {\"type\": \"task\", \"function\": \"slow\", \"next\": \"label\"}," ++
                "\"label\": {\"type\": \"pass\", \"result\": \"" ++ label ++ "\", \"end\": true}}}";
        }
    };
    try putWorkflow(&fixture, "steps", version.json("v1"));
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const run_id = try startRun(&fixture, "steps", "{}", null);
    defer testing.allocator.free(run_id);
    // The first task is running: a new version now does not change the run.
    try putWorkflow(&fixture, "steps", version.json("v2"));
    try fixture.restartService();
    const resumed = try fixture.service.getWorkflowRun(a, "acme", "steps", run_id);
    try testing.expectEqual(runs_repo.Status.running, resumed.run.status);

    const view = try waitForRun(&fixture, a, "steps", run_id);
    try testing.expectEqual(runs_repo.Status.succeeded, view.run.status);
    try testing.expectEqual(@as(i64, 1), view.run.version);
    try testing.expectEqualStrings("\"v1\"", view.run.output.?);
    // Each state ran once.
    try testing.expectEqualStrings("one:task:ok two:task:ok label:pass:ok ", try states(a, view));

    // A run started now uses version 2.
    const later_id = try startRun(&fixture, "steps", "{}", null);
    defer testing.allocator.free(later_id);
    const later = try waitForRun(&fixture, a, "steps", later_id);
    try testing.expectEqual(@as(i64, 2), later.run.version);
    try testing.expectEqualStrings("\"v2\"", later.run.output.?);
}

test "retry runs a failing task again with backoff; catch routes the error; an unmatched error fails the run" {
    var fixture: Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "flaky", "{}",
        \\export function handler(e, ctx) {
        \\  if (ctx.workflow.attempt < 3) throw Object.assign(new Error("busy, attempt " + ctx.workflow.attempt), { code: "busy" });
        \\  return { attempt: ctx.workflow.attempt };
        \\}
    );
    _ = try fixture.service.deploy("acme", "boom", "{}", boom_source);
    try putWorkflow(&fixture, "retrying",
        \\{"start": "t", "states": {
        \\  "t": {"type": "task", "function": "flaky", "end": true,
        \\        "retry": [{"errors": ["busy"], "maxAttempts": 2, "backoffMs": 100, "backoffRate": 2}]}}}
    );
    try putWorkflow(&fixture, "catching",
        \\{"start": "t", "states": {
        \\  "t": {"type": "task", "function": "boom", "next": "ok",
        \\        "retry": [{"errors": ["timeout"], "maxAttempts": 5}],
        \\        "catch": [{"errors": ["out-of-stock"], "next": "restock", "resultPath": "$.problem"}]},
        \\  "restock": {"type": "pass", "result": "ordered", "resultPath": "$.restock", "next": "ok"},
        \\  "ok": {"type": "succeed"}}}
    );
    try putWorkflow(&fixture, "unmatched",
        \\{"start": "t", "states": {
        \\  "t": {"type": "task", "function": "boom", "end": true,
        \\        "retry": [{"errors": ["busy"], "maxAttempts": 5}],
        \\        "catch": [{"errors": ["timeout"], "next": "t"}]}}}
    );
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const retried_id = try startRun(&fixture, "retrying", "{}", null);
    defer testing.allocator.free(retried_id);
    const retried = try waitForRun(&fixture, a, "retrying", retried_id);
    try testing.expectEqual(runs_repo.Status.succeeded, retried.run.status);
    try testing.expectEqualStrings("{\"attempt\":3}", retried.run.output.?);
    try testing.expectEqualStrings("t:task:failed t:task:failed t:task:ok ", try states(a, retried));
    try testing.expectEqualStrings("busy", retried.history[0].@"error".?);
    try testing.expectEqualStrings("Error: busy, attempt 2", retried.history[1].cause.?);
    try testing.expectEqual(@as(i64, 3), retried.history[2].attempt);
    // The backoff held each retry back: 100 ms, then 200 ms.
    try testing.expect(retried.history[1].started_at_ms - retried.history[0].ended_at_ms >= 100);
    try testing.expect(retried.history[2].started_at_ms - retried.history[1].ended_at_ms >= 200);
    // Each attempt is its own invocation.
    try testing.expectEqual(@as(usize, 3), (try fixture.service.listInvocations(a, "acme", .{ .function = "flaky" })).len);

    const caught_id = try startRun(&fixture, "catching", "{\"sku\":\"x1\"}", null);
    defer testing.allocator.free(caught_id);
    const caught = try waitForRun(&fixture, a, "catching", caught_id);
    try testing.expectEqual(runs_repo.Status.succeeded, caught.run.status);
    try testing.expectEqualStrings("{\"sku\":\"x1\",\"problem\":{\"error\":\"out-of-stock\",\"cause\":\"Error: none left of x1\"},\"restock\":\"ordered\"}", caught.run.output.?);
    try testing.expectEqualStrings("t:task:failed restock:pass:ok ok:succeed:ok ", try states(a, caught));

    const failed_id = try startRun(&fixture, "unmatched", "{\"sku\":\"y\"}", null);
    defer testing.allocator.free(failed_id);
    const failed = try waitForRun(&fixture, a, "unmatched", failed_id);
    try testing.expectEqual(runs_repo.Status.failed, failed.run.status);
    try testing.expectEqualStrings("out-of-stock", failed.run.@"error".?);
    try testing.expectEqualStrings("t:task:failed ", try states(a, failed));
}

const choose_and_wait =
    \\{"start": "pause", "states": {
    \\  "pause": {"type": "wait", "seconds": 1, "next": "route"},
    \\  "route": {"type": "choice", "choices": [{"path": "$.total", "gt": 100, "next": "big"}], "default": "small"},
    \\  "big": {"type": "pass", "result": "big", "end": true},
    \\  "small": {"type": "pass", "result": "small", "end": true}}}
;

test "wait holds a run back, then choice routes it; a wait survives a restart" {
    var fixture: Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    // Deploying a function creates the tenant; the workflow needs none.
    _ = try fixture.service.deploy("acme", "add", "{}", add_source);
    try putWorkflow(&fixture, "route", choose_and_wait);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const big_id = try startRun(&fixture, "route", "{\"total\":500}", null);
    defer testing.allocator.free(big_id);
    const small_id = try startRun(&fixture, "route", "{\"total\":5}", null);
    defer testing.allocator.free(small_id);
    // The wait is a step queued for later, so it survives a restart.
    try fixture.restartService();
    const waiting = try fixture.service.getWorkflowRun(a, "acme", "route", big_id);
    try testing.expectEqual(runs_repo.Status.running, waiting.run.status);
    try testing.expectEqualStrings("route", waiting.run.state.?);

    const big = try waitForRun(&fixture, a, "route", big_id);
    try testing.expectEqualStrings("\"big\"", big.run.output.?);
    try testing.expectEqualStrings("pause:wait:ok route:choice:ok big:pass:ok ", try states(a, big));
    try testing.expect(big.history[1].started_at_ms - big.history[0].ended_at_ms >= 1000);
    const small = try waitForRun(&fixture, a, "route", small_id);
    try testing.expectEqualStrings("\"small\"", small.run.output.?);
}

const fan_out =
    \\{"start": "both", "states": {
    \\  "both": {"type": "parallel", "inputPath": "$.args", "resultPath": "$.parts", "next": "done", "branches": [
    \\    {"start": "add", "states": {"add": {"type": "task", "function": "add", "outputPath": "$.sum", "end": true}}},
    \\    {"start": "slow", "states": {
    \\      "slow": {"type": "task", "function": "slow", "next": "inner"},
    \\      "inner": {"type": "parallel", "end": true, "branches": [
    \\        {"start": "x", "states": {"x": {"type": "pass", "result": "x", "end": true}}},
    \\        {"start": "y", "states": {"y": {"type": "pass", "inputPath": "$.a", "end": true}}}]}}}]},
    \\  "done": {"type": "succeed"}}}
;

test "parallel runs its branches as child runs and joins their outputs in branch order, nested and across a restart" {
    var fixture: Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "add", "{}", add_source);
    _ = try fixture.service.deploy("acme", "slow", slow_manifest, slow_source);
    try putWorkflow(&fixture, "fan", fan_out);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const run_id = try startRun(&fixture, "fan", "{\"args\":{\"a\":2,\"b\":3}}", null);
    defer testing.allocator.free(run_id);
    // Branch 0 ends well before the slow branch 1: the parent waits.
    const Forked = struct {
        fixture: *Fixture,
        run_id: []const u8,
        fn done(self: *@This()) bool {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const view = self.fixture.service.getWorkflowRun(arena.allocator(), "acme", "fan", self.run_id) catch return false;
            return view.branches.len == 2 and view.branches[0].status == .succeeded;
        }
    };
    var forked = Forked{ .fixture = &fixture, .run_id = run_id };
    try fixture.runUntil(&forked, Forked.done);
    try fixture.restartService();

    const view = try waitForRun(&fixture, a, "fan", run_id);
    try testing.expectEqual(runs_repo.Status.succeeded, view.run.status);
    const output = try std.json.parseFromSliceLeaky(std.json.Value, a, view.run.output.?, .{});
    const parts = output.object.get("parts").?.array.items;
    try testing.expectEqual(@as(usize, 2), parts.len);
    try testing.expectEqual(@as(i64, 5), parts[0].integer);
    try testing.expectEqualStrings("[\"x\",2]", try std.json.Stringify.valueAlloc(a, parts[1], .{}));
    try testing.expectEqualStrings("both:parallel:ok done:succeed:ok ", try states(a, view));
    try testing.expectEqual(@as(usize, 2), view.branches.len);

    // A branch's run is readable, has its own history, and shares the trace.
    const slow_branch = try fixture.service.getWorkflowRun(a, "acme", "fan", view.branches[1].run_id);
    try testing.expectEqualStrings(run_id, slow_branch.run.parent.?.run_id);
    try testing.expectEqualStrings("slow:task:ok inner:parallel:ok ", try states(a, slow_branch));
    try testing.expectEqualStrings(view.run.trace_id, slow_branch.run.trace_id);
    try testing.expectEqual(@as(usize, 2), slow_branch.branches.len);
    // Only the top-level run is listed.
    try testing.expectEqual(@as(usize, 1), (try fixture.service.listWorkflowRuns(a, "acme", "fan", null, null, 50)).len);
    // The task in the branch ran in the workflow's context.
    const records = try fixture.service.listInvocations(a, "acme", .{ .function = "add" });
    try testing.expectEqual(@as(usize, 1), records.len);
}

test "a failed branch cancels the others and fails the parallel state, which catch handles" {
    var fixture: Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "boom", "{}", boom_source);
    _ = try fixture.service.deploy("acme", "slow", slow_manifest, slow_source);
    const branches =
        \\"branches": [
        \\    {"start": "s", "states": {"s": {"type": "task", "function": "slow", "next": "s2"}, "s2": {"type": "task", "function": "slow", "end": true}}},
        \\    {"start": "b", "states": {"b": {"type": "task", "function": "boom", "end": true}}}]
    ;
    try putWorkflow(&fixture, "caught", "{\"start\": \"p\", \"states\": {\"p\": {\"type\": \"parallel\", \"next\": \"ok\", " ++ branches ++
        ", \"catch\": [{\"errors\": [\"out-of-stock\"], \"next\": \"ok\", \"resultPath\": \"$.problem\"}]}, \"ok\": {\"type\": \"succeed\"}}}");
    try putWorkflow(&fixture, "uncaught", "{\"start\": \"p\", \"states\": {\"p\": {\"type\": \"parallel\", \"end\": true, " ++ branches ++ "}}}");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const caught_id = try startRun(&fixture, "caught", "{\"sku\":\"z\"}", null);
    defer testing.allocator.free(caught_id);
    const caught = try waitForRun(&fixture, a, "caught", caught_id);
    try testing.expectEqual(runs_repo.Status.succeeded, caught.run.status);
    try testing.expectEqualStrings("{\"sku\":\"z\",\"problem\":{\"error\":\"out-of-stock\",\"cause\":\"Error: none left of z\"}}", caught.run.output.?);
    try testing.expectEqualStrings("p:parallel:failed ok:succeed:ok ", try states(a, caught));
    try testing.expectEqual(runs_repo.Status.cancelled, caught.branches[0].status);
    try testing.expectEqual(runs_repo.Status.failed, caught.branches[1].status);

    const failed_id = try startRun(&fixture, "uncaught", "{\"sku\":\"w\"}", null);
    defer testing.allocator.free(failed_id);
    const failed = try waitForRun(&fixture, a, "uncaught", failed_id);
    try testing.expectEqual(runs_repo.Status.failed, failed.run.status);
    try testing.expectEqualStrings("out-of-stock", failed.run.@"error".?);

    // The cancelled branch does not go on: its slow task ran at most once.
    try fixture.runFor(700);
    const cancelled = try fixture.service.getWorkflowRun(a, "acme", "caught", caught.branches[0].run_id);
    try testing.expectEqual(runs_repo.Status.cancelled, cancelled.run.status);
    try testing.expect(cancelled.history.len <= 1);
}

const starter_manifest = "{\"grants\":{\"workflows\":[\"calc\",\"gone\"],\"kv\":{\"write\":true}}}";
const starter_source =
    \\import { start } from "tagline:workflow";
    \\import { transaction } from "tagline:data";
    \\export function handler(e, ctx) {
    \\  if (e.mode === "plain") return { runId: start("calc", e.input, { runId: e.runId }) };
    \\  if (e.mode === "gone") return { runId: start("gone", {}, { runId: e.runId }) };
    \\  transaction((tx) => {
    \\    tx.put("started", e.runId);
    \\    start("calc", e.input, { runId: e.runId });
    \\    if (e.mode === "rollback") throw new Error("changed my mind");
    \\  });
    \\  return { runId: e.runId, trace: ctx.traceId };
    \\}
;

test "a function starts runs: in a transaction only if it commits, idempotent by runId, on its trace" {
    var fixture: Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "add", "{}", add_source);
    try putWorkflow(&fixture, "calc", calc);
    try putWorkflow(&fixture, "gone", calc);
    _ = try fixture.service.deploy("acme", "starter", starter_manifest, starter_source);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var committed = try fixture.invokeHttp("acme", "starter", "{\"mode\":\"tx\",\"runId\":\"from-fn\",\"input\":{\"k\":1}}");
    try testing.expectEqual(@as(u16, 200), committed.status);
    const trace = (try std.json.parseFromSliceLeaky(std.json.Value, a, try a.dupe(u8, committed.text()), .{})).object.get("trace").?.string;
    const run = try waitForRun(&fixture, a, "calc", "from-fn");
    try testing.expectEqual(runs_repo.Status.succeeded, run.run.status);
    try testing.expect(std.mem.startsWith(u8, run.run.output.?, "{\"sum\":5,"));
    // The run continues the function's trace.
    try testing.expectEqualStrings(trace, run.run.trace_id);

    const rolled_back = try fixture.invokeHttp("acme", "starter", "{\"mode\":\"rollback\",\"runId\":\"never\"}");
    try testing.expectEqual(@as(u16, 500), rolled_back.status);
    // A start with the same runId again starts nothing new.
    const again = try fixture.invokeHttp("acme", "starter", "{\"mode\":\"plain\",\"runId\":\"from-fn\",\"input\":{\"k\":2}}");
    try testing.expectEqual(@as(u16, 200), again.status);
    var generated = try fixture.invokeHttp("acme", "starter", "{\"mode\":\"plain\"}");
    const generated_id = (try std.json.parseFromSliceLeaky(std.json.Value, a, try a.dupe(u8, generated.text()), .{})).object.get("runId").?.string;
    try testing.expectEqual(@as(usize, 32), generated_id.len);
    _ = try waitForRun(&fixture, a, "calc", generated_id);
    // A granted workflow that does not exist: start throws not-found.
    try fixture.service.deleteWorkflow("acme", "gone");
    var missing = try fixture.invokeHttp("acme", "starter", "{\"mode\":\"gone\",\"runId\":\"lost\"}");
    try testing.expectEqual(@as(u16, 500), missing.status);
    try testing.expect(std.mem.find(u8, missing.text(), "the workflow does not exist") != null);

    try fixture.runFor(300);
    try testing.expectError(error.RunNotFound, fixture.service.getWorkflowRun(a, "acme", "calc", "never"));
    const kept = try fixture.service.getWorkflowRun(a, "acme", "calc", "from-fn");
    try testing.expectEqualStrings("{\"k\":1}", kept.run.input);
    try testing.expectEqual(@as(usize, 2), (try fixture.service.listWorkflowRuns(a, "acme", "calc", null, null, 50)).len);
}

test "cancel stops a run mid-wait; ended runs past the retention are pruned at the next start" {
    var fixture: Fixture = undefined;
    try fixture.initWith(.{ .workflow_run_retention_ms = 0 });
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "add", "{}", add_source);
    try putWorkflow(&fixture, "route", choose_and_wait);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const first = try startRun(&fixture, "route", "{\"total\":1}", null);
    defer testing.allocator.free(first);
    // Wait until the wait has queued the next step for a second later.
    const Waiting = struct {
        fixture: *Fixture,
        run_id: []const u8,
        fn done(self: *@This()) bool {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const view = self.fixture.service.getWorkflowRun(arena.allocator(), "acme", "route", self.run_id) catch return false;
            return view.history.len == 1;
        }
    };
    var waiting = Waiting{ .fixture = &fixture, .run_id = first };
    try fixture.runUntil(&waiting, Waiting.done);
    try fixture.service.cancelWorkflowRun("acme", "route", first, "a test");
    try testing.expectError(error.RunEnded, fixture.service.cancelWorkflowRun("acme", "route", first, "a test"));
    // The wait's step comes due and commits nothing.
    try fixture.runFor(1300);
    const cancelled = try fixture.service.getWorkflowRun(a, "acme", "route", first);
    try testing.expectEqual(runs_repo.Status.cancelled, cancelled.run.status);
    try testing.expectEqualStrings("cancelled by a test", cancelled.run.cause.?);
    try testing.expectEqualStrings("pause:wait:ok ", try states(a, cancelled));

    // The next start prunes it: the retention is 0 here.
    const second = try startRun(&fixture, "route", "{\"total\":1}", null);
    defer testing.allocator.free(second);
    try testing.expectError(error.RunNotFound, fixture.service.getWorkflowRun(a, "acme", "route", first));
    try testing.expectEqual(runs_repo.Status.running, (try fixture.service.getWorkflowRun(a, "acme", "route", second)).run.status);
}
