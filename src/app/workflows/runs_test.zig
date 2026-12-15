//! Workflow runs through the real relay and worker pool (ADR-0016 Runs and
//! Execution).

const std = @import("std");

const service_test = @import("../functions/service_test.zig");
const service_mod = @import("../functions/service.zig");
const definition = @import("definition.zig");
const runs_repo = @import("../repository/impl/workflow_runs_repository.zig");
const sqlite = @import("../../lib/db/sqlite.zig");

const testing = std.testing;
const Fixture = service_test.Fixture;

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

fn tenantDb(fixture: *Fixture) !*@import("../../lib/db.zig").Db {
    const path = try std.fs.path.join(testing.allocator, &.{ fixture.tenant_directory, "acme.db" });
    defer testing.allocator.free(path);
    return sqlite.create(testing.allocator, path);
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
