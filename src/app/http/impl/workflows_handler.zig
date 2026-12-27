//! Workflow definition endpoints (ADR-0016 Definitions).
//!
//!     PUT    /api/workflows/:tenant/:name                    store a new version; the body is the definition
//!     GET    /api/workflows/:tenant                          list, with current versions
//!     GET    /api/workflows/:tenant/:name                    the current version and the list of versions
//!     GET    /api/workflows/:tenant/:name/versions/:version  one version
//!     POST   /api/workflows/:tenant/:name/rollback           make {"version"?} current, by default the previous one
//!     DELETE /api/workflows/:tenant/:name                    remove the workflow and its versions
//!     POST   /api/workflows/:tenant/:name/runs               start a run: {"input"?, "runId"?}
//!     GET    /api/workflows/:tenant/:name/runs               list runs: ?status=&before=&limit=
//!     GET    /api/workflows/:tenant/:name/runs/:runId        one run with its history and branch runs
//!     POST   /api/workflows/:tenant/:name/runs/:runId/cancel cancel a running run

const std = @import("std");

const context_mod = @import("../../../lib/http/context.zig");
const support = @import("../functions_support.zig");
const response_mod = @import("../../../lib/http/response.zig");
const definition_mod = @import("../../workflows/definition.zig");
const workflows_repo = @import("../../repository/impl/workflows_repository.zig");
const runs_repo = @import("../../repository/impl/workflow_runs_repository.zig");

const Context = context_mod.Context;
const service = support.service;
const unavailable = support.unavailable;
const fail = support.fail;
const params = support.params;

/// 201 with the new version, or 200 when the definition equals the
/// current version, which is kept.
pub fn put(ctx: *Context) !void {
    const workflows = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    var diagnostic: definition_mod.Diagnostic = .{};
    const saved = workflows.putWorkflow(target.tenant, target.name, ctx.req.body, &diagnostic) catch |err| return switch (err) {
        error.InvalidName => fail(ctx, .bad_request, "invalid_name", "tenant and workflow names use lowercase letters, digits, '-' and '_' (at most 64)"),
        error.TenantNotFound => fail(ctx, .not_found, "tenant_not_found", "no such tenant"),
        error.InvalidDefinition => fail(ctx, .bad_request, "invalid_definition", diagnostic.message()),
        error.FunctionNotFound => fail(ctx, .bad_request, "function_not_found", diagnostic.message()),
        else => err,
    };
    try ctx.res.setJsonStatus(if (saved.created) .created else .ok, .{
        .tenant = target.tenant,
        .name = target.name,
        .version = saved.version,
        .created = saved.created,
    });
}

const Summary = struct {
    name: []const u8,
    version: i64,
    createdAtMs: i64,
    updatedAtMs: i64,
};

pub fn list(ctx: *Context) !void {
    const workflows = service(ctx) orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    const rows = try workflows.listWorkflows(ctx.allocator, tenant);
    defer workflows_repo.freeWorkflows(ctx.allocator, rows);
    const items = try ctx.allocator.alloc(Summary, rows.len);
    defer ctx.allocator.free(items);
    for (rows, items) |row, *item| item.* = .{ .name = row.name, .version = row.current_version, .createdAtMs = row.created_at_ms, .updatedAtMs = row.updated_at_ms };
    try ctx.res.setJson(.{ .tenant = tenant, .workflows = items });
}

pub fn get(ctx: *Context) !void {
    return describe(ctx, null);
}

pub fn getVersion(ctx: *Context) !void {
    const raw = ctx.param("version") orelse return error.BadRequest;
    const version = std.fmt.parseInt(i64, raw, 10) catch return fail(ctx, .bad_request, "invalid_version", "version must be a positive number");
    if (version < 1) return fail(ctx, .bad_request, "invalid_version", "version must be a positive number");
    return describe(ctx, version);
}

fn describe(ctx: *Context, version: ?i64) !void {
    const workflows = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    var view = workflows.getWorkflow(ctx.allocator, target.tenant, target.name, version) catch |err| return notFound(ctx, err);
    defer view.deinit(ctx.allocator);
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const definition = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), view.version.definition, .{}) catch .null;
    const versions = try arena.allocator().alloc(struct { version: i64, createdAtMs: i64 }, view.versions.len);
    for (view.versions, versions) |info, *out| out.* = .{ .version = info.version, .createdAtMs = info.created_at_ms };
    try ctx.res.setJson(.{
        .tenant = target.tenant,
        .name = view.workflow.name,
        .version = view.version.version,
        .currentVersion = view.workflow.current_version,
        .createdAtMs = view.workflow.created_at_ms,
        .updatedAtMs = view.workflow.updated_at_ms,
        .versionCreatedAtMs = view.version.created_at_ms,
        .versions = versions,
        .definition = definition,
    });
}

pub fn rollback(ctx: *Context) !void {
    const Runner = struct {
        service: *support.Service,
        pub fn rollback(self: @This(), target: support.Target, version: ?i64) !i64 {
            var diagnostic: definition_mod.Diagnostic = .{};
            return self.service.rollbackWorkflow(target.tenant, target.name, version, &diagnostic);
        }
    };
    const deployed = service(ctx) orelse return unavailable(ctx);
    return support.answerRollback(ctx, params(ctx) orelse return error.BadRequest, Runner{ .service = deployed });
}

pub fn delete(ctx: *Context) !void {
    const workflows = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    workflows.deleteWorkflow(target.tenant, target.name) catch |err| return switch (err) {
        error.WorkflowRunning => fail(ctx, .conflict, "workflow_running", "a run of the workflow has not ended"),
        else => notFound(ctx, err),
    };
    ctx.res.setText(.no_content, "");
}

const StartBody = struct {
    input: ?std.json.Value = null,
    runId: ?[]const u8 = null,
};

/// 202 with the run's ID; `created` is false when a run with the given
/// `runId` already existed, which makes the start idempotent.
pub fn startRun(ctx: *Context) !void {
    const workflows = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body = if (ctx.req.body.len == 0) StartBody{} else std.json.parseFromSliceLeaky(StartBody, a, ctx.req.body, .{}) catch
        return fail(ctx, .bad_request, "invalid_body", "expected {\"input\"?, \"runId\"?}");
    const input = if (body.input) |value| try std.json.Stringify.valueAlloc(a, value, .{}) else "{}";
    var diagnostic: definition_mod.Diagnostic = .{};
    const started = workflows.startWorkflowRun(a, target.tenant, target.name, input, body.runId, &diagnostic) catch |err| return switch (err) {
        error.InvalidName => fail(ctx, .bad_request, "invalid_name", "tenant and workflow names use lowercase letters, digits, '-' and '_' (at most 64)"),
        error.InvalidRunId => fail(ctx, .bad_request, "invalid_run_id", "runId is 1-64 letters, digits, '-', '_' or '.'"),
        error.InvalidInput => fail(ctx, .bad_request, "invalid_input", "the input is larger than 256 KiB"),
        error.FunctionNotFound => fail(ctx, .bad_request, "function_not_found", diagnostic.message()),
        error.InvalidDefinition => fail(ctx, .internal_server_error, "invalid_definition", diagnostic.message()),
        error.RunIdConflict => fail(ctx, .conflict, "run_id_conflict", "a run of another workflow has this runId"),
        else => notFound(ctx, err),
    };
    try ctx.res.setJsonStatus(.accepted, .{ .tenant = target.tenant, .name = target.name, .runId = started.run_id, .created = started.created });
}

pub fn cancelRun(ctx: *Context) !void {
    const workflows = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    const run_id = ctx.param("runId") orelse return error.BadRequest;
    workflows.cancelWorkflowRun(target.tenant, target.name, run_id, "an API request") catch |err| return switch (err) {
        error.RunEnded => fail(ctx, .conflict, "run_ended", "the run has already ended"),
        error.BranchRun => fail(ctx, .conflict, "branch_run", "this run is a branch of a parallel state; cancel its parent run"),
        else => notFound(ctx, err),
    };
    try ctx.res.setJson(.{ .tenant = target.tenant, .name = target.name, .runId = run_id, .status = "cancelled" });
}

const max_runs_page = 100;

pub fn listRuns(ctx: *Context) !void {
    const workflows = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    const status: ?runs_repo.Status = if (ctx.req.queryParam("status")) |raw|
        std.meta.stringToEnum(runs_repo.Status, raw) orelse return fail(ctx, .bad_request, "invalid_status", "status is running, succeeded, failed or cancelled")
    else
        null;
    const before: ?i64 = if (ctx.req.queryParam("before")) |raw| std.fmt.parseInt(i64, raw, 10) catch return fail(ctx, .bad_request, "invalid_before", "before is a cursor from a previous page") else null;
    const limit: usize = if (ctx.req.queryParam("limit")) |raw| blk: {
        const n = std.fmt.parseInt(usize, raw, 10) catch 0;
        if (n < 1 or n > max_runs_page) return fail(ctx, .bad_request, "invalid_limit", "limit is 1 to 100");
        break :blk n;
    } else 50;
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const runs = workflows.listWorkflowRuns(a, target.tenant, target.name, status, before, limit) catch |err| return notFound(ctx, err);
    const items = try a.alloc(RunJson, runs.len);
    for (runs, items) |run, *item| item.* = try runJson(a, run);
    try ctx.res.setJson(.{
        .tenant = target.tenant,
        .name = target.name,
        .runs = items,
        .next = if (runs.len == limit) runs[runs.len - 1].seq else null,
    });
}

pub fn getRun(ctx: *Context) !void {
    const workflows = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    const run_id = ctx.param("runId") orelse return error.BadRequest;
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const view = workflows.getWorkflowRun(a, target.tenant, target.name, run_id) catch |err| return notFound(ctx, err);
    const history = try a.alloc(HistoryJson, view.history.len);
    for (view.history, history) |entry, *out| out.* = .{
        .transition = entry.transition,
        .state = entry.state,
        .type = entry.type,
        .attempt = entry.attempt,
        .status = if (entry.succeeded) "succeeded" else "failed",
        .output = parsed(a, entry.output),
        .@"error" = entry.@"error",
        .cause = entry.cause,
        .startedAtMs = entry.started_at_ms,
        .endedAtMs = entry.ended_at_ms,
    };
    const branches = try a.alloc(BranchJson, view.branches.len);
    for (view.branches, branches) |branch, *out| out.* = .{ .branch = branch.branch_index, .runId = branch.run_id, .status = @tagName(branch.status) };
    const run = try runJson(a, view.run);
    try ctx.res.setJson(.{
        .runId = run.runId,
        .workflow = run.workflow,
        .version = run.version,
        .status = run.status,
        .state = run.state,
        .transition = run.transition,
        .input = parsed(a, view.run.input),
        .output = run.output,
        .@"error" = run.@"error",
        .cause = run.cause,
        .traceId = run.traceId,
        .startedAtMs = run.startedAtMs,
        .updatedAtMs = run.updatedAtMs,
        .endedAtMs = run.endedAtMs,
        .parentRunId = if (view.run.parent) |parent| parent.run_id else null,
        .branches = branches,
        .history = history,
    });
}

const RunJson = struct {
    runId: []const u8,
    workflow: []const u8,
    version: i64,
    status: []const u8,
    state: ?[]const u8,
    transition: i64,
    output: std.json.Value,
    @"error": ?[]const u8,
    cause: ?[]const u8,
    traceId: []const u8,
    startedAtMs: i64,
    updatedAtMs: i64,
    endedAtMs: ?i64,
    cursor: i64,
};

/// A branch run of the latest `parallel` state; GET it by its run id.
const BranchJson = struct {
    branch: i64,
    runId: []const u8,
    status: []const u8,
};

const HistoryJson = struct {
    transition: i64,
    state: []const u8,
    type: []const u8,
    attempt: i64,
    status: []const u8,
    output: std.json.Value,
    @"error": ?[]const u8,
    cause: ?[]const u8,
    startedAtMs: i64,
    endedAtMs: i64,
};

fn runJson(arena: std.mem.Allocator, run: runs_repo.Run) !RunJson {
    return .{
        .runId = run.run_id,
        .workflow = run.workflow,
        .version = run.version,
        .status = @tagName(run.status),
        .state = run.state,
        .transition = run.transition,
        .output = parsed(arena, run.output),
        .@"error" = run.@"error",
        .cause = run.cause,
        .traceId = run.trace_id,
        .startedAtMs = run.started_at_ms,
        .updatedAtMs = run.updated_at_ms,
        .endedAtMs = run.ended_at_ms,
        .cursor = run.seq,
    };
}

/// Stored JSON as a value to embed; null when absent.
fn parsed(arena: std.mem.Allocator, json: ?[]const u8) std.json.Value {
    const text = json orelse return .null;
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch .null;
}

fn notFound(ctx: *Context, err: anyerror) !void {
    return switch (err) {
        error.RunNotFound => fail(ctx, .not_found, "run_not_found", "no such run of the workflow"),
        error.TenantNotFound => fail(ctx, .not_found, "tenant_not_found", "no such tenant"),
        error.NotStarted => unavailable(ctx),
        error.WorkflowNotFound => fail(ctx, .not_found, "workflow_not_found", "no such workflow"),
        error.WorkflowVersionNotFound => fail(ctx, .not_found, "version_not_found", "no such version of the workflow"),
        else => err,
    };
}

test "workflows: put, get, list, versions and delete with their errors" {
    const testing = std.testing;
    const service_test = @import("../../functions/service_test.zig");
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "check", "{}", "export function handler(e) { return e; }");

    var services: @import("../../../lib/http/services.zig").Services = undefined;
    services.functions = fixture.service;
    const request_mod = @import("../../../lib/http/request.zig");
    const one = "{\"start\":\"a\",\"states\":{\"a\":{\"type\":\"task\",\"function\":\"check\",\"end\":true}}}";
    const two = "{\"start\":\"a\",\"states\":{\"a\":{\"type\":\"pass\",\"next\":\"b\"},\"b\":{\"type\":\"succeed\"}}}";
    const Case = struct {
        handler: *const fn (*Context) anyerror!void,
        tenant: []const u8 = "acme",
        name: []const u8 = "orders",
        version: []const u8 = "1",
        body: []const u8 = "",
        status: response_mod.Status,
        contains: []const u8,
    };
    const cases = [_]Case{
        .{ .handler = put, .body = one, .status = .created, .contains = "\"version\":1,\"created\":true" },
        .{ .handler = put, .body = one, .status = .ok, .contains = "\"version\":1,\"created\":false" },
        .{ .handler = put, .body = two, .status = .created, .contains = "\"version\":2" },
        .{ .handler = put, .name = "Bad", .body = one, .status = .bad_request, .contains = "invalid_name" },
        .{ .handler = put, .tenant = "nobody", .body = one, .status = .not_found, .contains = "tenant_not_found" },
        .{ .handler = put, .body = "{\"start\":\"a\",\"states\":{\"a\":{\"type\":\"pass\",\"next\":\"zz\"}}}", .status = .bad_request, .contains = "\"invalid_definition\",\"message\":\"state \\\"a\\\": \\\"next\\\" names no state: \\\"zz\\\"\"" },
        .{ .handler = put, .body = "{\"start\":\"a\",\"states\":{\"a\":{\"type\":\"task\",\"function\":\"missing\",\"end\":true}}}", .status = .bad_request, .contains = "\"function_not_found\",\"message\":\"state \\\"a\\\": function \\\"missing\\\" is not deployed\"" },
        .{ .handler = get, .status = .ok, .contains = "\"version\":2,\"currentVersion\":2" },
        .{ .handler = get, .status = .ok, .contains = "\"versions\":[{\"version\":2," },
        .{ .handler = get, .status = .ok, .contains = "\"definition\":{\"start\":\"a\",\"states\":{\"a\":{\"type\":\"pass\"" },
        .{ .handler = getVersion, .status = .ok, .contains = "\"function\":\"check\"" },
        .{ .handler = getVersion, .version = "9", .status = .not_found, .contains = "version_not_found" },
        .{ .handler = getVersion, .version = "x", .status = .bad_request, .contains = "invalid_version" },
        .{ .handler = list, .status = .ok, .contains = "\"workflows\":[{\"name\":\"orders\",\"version\":2," },
        .{ .handler = delete, .status = .no_content, .contains = "" },
        .{ .handler = delete, .status = .not_found, .contains = "workflow_not_found" },
        .{ .handler = get, .status = .not_found, .contains = "workflow_not_found" },
        .{ .handler = list, .status = .ok, .contains = "\"workflows\":[]" },
    };
    for (cases) |case| {
        var ctx = Context.init(testing.allocator, services, request_mod.Request.init(.GET, "/x", "/x", case.body, &.{}));
        defer ctx.deinit();
        const route_params = [_]context_mod.RouteParam{ .{ .name = "tenant", .value = case.tenant }, .{ .name = "name", .value = case.name }, .{ .name = "version", .value = case.version } };
        try ctx.setParams(&route_params);
        try case.handler(&ctx);
        testing.expectEqual(case.status, ctx.res.status) catch |err| {
            std.debug.print("{s}: {s}\n", .{ case.body, ctx.res.body });
            return err;
        };
        testing.expect(std.mem.find(u8, ctx.res.body, case.contains) != null) catch |err| {
            std.debug.print("{s}: {s}\n", .{ case.body, ctx.res.body });
            return err;
        };
    }
}

test "runs: start, idempotent start, list and read over HTTP" {
    const testing = std.testing;
    const service_test = @import("../../functions/service_test.zig");
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "double", "{}", "export function handler(e) { return e.n * 2; }");
    var diagnostic: definition_mod.Diagnostic = .{};
    _ = try fixture.service.putWorkflow("acme", "calc", "{\"start\":\"d\",\"states\":{\"d\":{\"type\":\"task\",\"function\":\"double\",\"resultPath\":\"$.twice\",\"end\":true}}}", &diagnostic);
    _ = try fixture.service.putWorkflow("acme", "other", "{\"start\":\"s\",\"states\":{\"s\":{\"type\":\"succeed\"}}}", &diagnostic);
    _ = try fixture.service.putWorkflow("acme", "pause", "{\"start\":\"w\",\"states\":{\"w\":{\"type\":\"wait\",\"seconds\":60,\"end\":true}}}", &diagnostic);

    var services: @import("../../../lib/http/services.zig").Services = undefined;
    services.functions = fixture.service;
    const request_mod = @import("../../../lib/http/request.zig");
    const Call = struct {
        fn run(svc: @import("../../../lib/http/services.zig").Services, handler: *const fn (*Context) anyerror!void, name: []const u8, run_id: []const u8, target: []const u8, body: []const u8, status: response_mod.Status, contains: []const u8) !void {
            var ctx = Context.init(testing.allocator, svc, request_mod.Request.init(.GET, target, "/x", body, &.{}));
            defer ctx.deinit();
            const route_params = [_]context_mod.RouteParam{ .{ .name = "tenant", .value = "acme" }, .{ .name = "name", .value = name }, .{ .name = "runId", .value = run_id } };
            try ctx.setParams(&route_params);
            try handler(&ctx);
            testing.expectEqual(status, ctx.res.status) catch |err| {
                std.debug.print("{s} {s}: {s}\n", .{ target, body, ctx.res.body });
                return err;
            };
            testing.expect(std.mem.find(u8, ctx.res.body, contains) != null) catch |err| {
                std.debug.print("{s} {s}: {s}\n", .{ target, body, ctx.res.body });
                return err;
            };
        }
    };
    try Call.run(services, startRun, "calc", "", "/x", "{\"input\":{\"n\":21},\"runId\":\"h1\"}", .accepted, "\"runId\":\"h1\",\"created\":true");
    try Call.run(services, startRun, "calc", "", "/x", "{\"input\":{\"n\":1},\"runId\":\"h1\"}", .accepted, "\"runId\":\"h1\",\"created\":false");
    try Call.run(services, startRun, "other", "", "/x", "{\"runId\":\"h1\"}", .conflict, "run_id_conflict");
    try Call.run(services, startRun, "calc", "", "/x", "{\"input\":", .bad_request, "invalid_body");
    try Call.run(services, startRun, "nope", "", "/x", "", .not_found, "workflow_not_found");
    try Call.run(services, startRun, "other", "", "/x", "", .accepted, "\"created\":true");

    const Ended = struct {
        fixture: *service_test.Fixture,
        fn done(self: @This()) bool {
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const view = self.fixture.service.getWorkflowRun(arena.allocator(), "acme", "calc", "h1") catch return false;
            return view.run.status != .running;
        }
    };
    try fixture.runUntil(Ended{ .fixture = &fixture }, Ended.done);
    try Call.run(services, getRun, "calc", "h1", "/x", "", .ok, "\"runId\":\"h1\",\"workflow\":\"calc\",\"version\":1,\"status\":\"succeeded\",\"state\":null,\"transition\":1,\"input\":{\"n\":21},\"output\":{\"n\":21,\"twice\":42}");
    try Call.run(services, getRun, "calc", "h1", "/x", "", .ok, "\"history\":[{\"transition\":1,\"state\":\"d\",\"type\":\"task\",\"attempt\":1,\"status\":\"succeeded\",\"output\":{\"n\":21,\"twice\":42}");
    try Call.run(services, getRun, "other", "h1", "/x", "", .not_found, "run_not_found");
    try Call.run(services, listRuns, "calc", "", "/x?status=succeeded", "", .ok, "\"runs\":[{\"runId\":\"h1\"");
    try Call.run(services, listRuns, "calc", "", "/x?status=running", "", .ok, "\"runs\":[],\"next\":null");
    try Call.run(services, listRuns, "calc", "", "/x?limit=1", "", .ok, "\"next\":");
    try Call.run(services, listRuns, "calc", "", "/x?status=paused", "", .bad_request, "invalid_status");
    try Call.run(services, listRuns, "calc", "", "/x?limit=0", "", .bad_request, "invalid_limit");

    try Call.run(services, startRun, "pause", "", "/x", "{\"runId\":\"p1\"}", .accepted, "\"created\":true");
    try Call.run(services, cancelRun, "pause", "p1", "/x", "", .ok, "\"runId\":\"p1\",\"status\":\"cancelled\"");
    try Call.run(services, cancelRun, "pause", "p1", "/x", "", .conflict, "run_ended");
    try Call.run(services, cancelRun, "calc", "p1", "/x", "", .not_found, "run_not_found");
    try Call.run(services, cancelRun, "pause", "zz", "/x", "", .not_found, "run_not_found");
    try Call.run(services, getRun, "pause", "p1", "/x", "", .ok, "\"status\":\"cancelled\",\"state\":null");
    try Call.run(services, getRun, "pause", "p1", "/x", "", .ok, "\"error\":\"cancelled\",\"cause\":\"cancelled by an API request\"");
}
