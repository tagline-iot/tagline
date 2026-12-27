//! `GET /api/deployments`: every tenant's functions, jobs (workers) and
//! workflows at their current versions, for the platform admin page.

const std = @import("std");

const context_mod = @import("../../../lib/http/context.zig");
const support = @import("../functions_support.zig");
const workers_mod = @import("workers_handler.zig");
const versioned = @import("../../repository/versioned.zig");

const Value = std.json.Value;

/// What the three kinds share.
const Item = struct {
    tenant: []const u8,
    name: []const u8,
    description: []const u8,
    version: i64,
    previousVersion: ?i64,
    latestVersion: i64,
    deployedAtMs: i64,
    /// Functions: the manifest's triggers.
    triggers: Value = .null,
    /// Jobs: the function they run, and the source that starts it.
    function: Value = .null,
    source: Value = .null,
    paused: bool = false,
    /// Null while the job is paused.
    status: ?workers_mod.Status = null,
};

pub fn list(ctx: *context_mod.Context) !void {
    const service = support.service(ctx) orelse return support.unavailable(ctx);
    var arena_state = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deployed = try service.listDeployments(arena);
    const jobs = try items(arena, deployed.workers, "description");
    // Both lists come from the same rows, by tenant and name.
    for (jobs, try service.listWorkers(arena, null)) |*job, *view| {
        const live = try workers_mod.describe(arena, view);
        job.paused = live.paused;
        job.status = live.status;
    }
    try ctx.res.setJson(.{
        .functions = try items(arena, deployed.functions, "description"),
        .jobs = jobs,
        .workflows = try items(arena, deployed.workflows, "comment"),
    });
}

fn items(arena: std.mem.Allocator, rows: []const versioned.Deployed, description: []const u8) ![]Item {
    const out = try arena.alloc(Item, rows.len);
    for (rows, out) |row, *item| {
        const document = std.json.parseFromSliceLeaky(Value, arena, row.document, .{}) catch Value.null;
        const text = field(document, description);
        item.* = .{
            .tenant = row.tenant_id,
            .name = row.name,
            .description = if (text == .string) text.string else "",
            .version = row.version,
            .previousVersion = row.previous,
            .latestVersion = row.latest,
            .deployedAtMs = row.created_at_ms,
            .triggers = field(document, "triggers"),
            .function = field(document, "function"),
            .source = field(document, "source"),
        };
    }
    return out;
}

fn field(document: Value, name: []const u8) Value {
    return switch (document) {
        .object => |object| object.get(name) orelse .null,
        else => .null,
    };
}

const testing = std.testing;
const functions_mod = @import("functions_handler.zig");
const workflows_mod = @import("workflows_handler.zig");
const Services = @import("../../../lib/http/services.zig").Services;
const Request = @import("../../../lib/http/request.zig").Request;

const Reply = struct { status: u16, body: []const u8 };

fn call(arena: std.mem.Allocator, services: Services, handler: anytype, name: []const u8, body: []const u8) !Reply {
    var ctx = context_mod.Context.init(testing.allocator, services, Request.init(.POST, "/", "/", body, &.{}));
    defer ctx.deinit();
    try ctx.setParams(&.{ .{ .name = "tenant", .value = "acme" }, .{ .name = "name", .value = name } });
    try handler(&ctx);
    return .{ .status = ctx.res.status.code(), .body = try arena.dupe(u8, ctx.res.body) };
}

fn expectReply(reply: Reply, status: u16, part: []const u8) !void {
    if (reply.status == status and std.mem.find(u8, reply.body, part) != null) return;
    std.debug.print("expected {d} with {s}, got {d}: {s}\n", .{ status, part, reply.status, reply.body });
    return error.TestUnexpectedResult;
}

test "deployments are listed, rolled back and removed; a function in use stays" {
    const service_test = @import("../../functions/service_test.zig");
    const definition = @import("../../workflows/definition.zig");
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    const service = fixture.service;
    var services: Services = undefined;
    services.functions = service;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = try service.deploy("acme", "report", "{\"description\":\"First\"}", "export const handler = () => 1;");
    _ = try service.deploy("acme", "report", "{\"description\":\"Second\"}", "export const handler = () => 2;");
    _ = try service.deploy("acme", "extra", "{}", "export const handler = () => 3;");
    _ = try service.putWorker("acme", "nightly", "{\"function\":\"report\",\"description\":\"Every night\",\"source\":{\"type\":\"cron\",\"schedule\":\"@daily\"}}");
    _ = try service.putWorker("acme", "nightly", "{\"function\":\"extra\",\"source\":{\"type\":\"cron\",\"schedule\":\"@hourly\"}}");
    var diagnostic: definition.Diagnostic = .{};
    _ = try service.putWorkflow("acme", "flow", "{\"comment\":\"One step\",\"start\":\"a\",\"states\":{\"a\":{\"type\":\"task\",\"function\":\"extra\",\"end\":true}}}", &diagnostic);
    _ = try service.putWorkflow("acme", "flow", "{\"start\":\"a\",\"states\":{\"a\":{\"type\":\"task\",\"function\":\"report\",\"end\":true}}}", &diagnostic);

    const before = try call(arena, services, list, "", "");
    for ([_][]const u8{
        "\"name\":\"report\",\"description\":\"Second\",\"version\":2,\"previousVersion\":1,\"latestVersion\":2",
        "\"name\":\"nightly\",\"description\":\"\",\"version\":2,\"previousVersion\":1",
        "\"name\":\"flow\",\"description\":\"\",\"version\":2,\"previousVersion\":1",
    }) |part| try expectReply(before, 200, part);

    // Functions: the older code runs at once; then forward again by number.
    try expectReply(try call(arena, services, functions_mod.rollback, "report", ""), 200, "\"version\":1");
    var run = try fixture.invokeHttp("acme", "report", "{}");
    try testing.expectEqualStrings("1", run.text());
    try expectReply(try call(arena, services, functions_mod.rollback, "report", ""), 409, "no_previous_version");
    try expectReply(try call(arena, services, functions_mod.rollback, "report", "{\"version\":9}"), 404, "version_not_found");
    try expectReply(try call(arena, services, functions_mod.rollback, "report", "{\"version\":\"x\"}"), 400, "invalid_body");
    try expectReply(try call(arena, services, functions_mod.rollback, "missing", ""), 404, "not_found");
    try expectReply(try call(arena, services, functions_mod.rollback, "report", "{\"version\":2}"), 200, "\"version\":2");

    // A function that a job or a workflow runs is kept.
    try expectReply(try call(arena, services, functions_mod.delete, "extra", ""), 409, "the job \\\"nightly\\\" runs this function");
    try expectReply(try call(arena, services, functions_mod.delete, "report", ""), 409, "the workflow \\\"flow\\\" runs this function");

    // Jobs and workflows.
    try expectReply(try call(arena, services, workers_mod.rollback, "nightly", ""), 200, "\"version\":1");
    try expectReply(try call(arena, services, workflows_mod.rollback, "flow", ""), 200, "\"version\":1");
    const after = try call(arena, services, list, "", "");
    try expectReply(after, 200, "\"description\":\"Every night\",\"version\":1,\"previousVersion\":null,\"latestVersion\":2");
    try expectReply(after, 200, "\"description\":\"One step\",\"version\":1,\"previousVersion\":null,\"latestVersion\":2");
    var worker = try service.getWorker(testing.allocator, "acme", "nightly");
    defer worker.deinit(testing.allocator);
    try expectReply(after, 200, "\"paused\":false,\"status\":{\"state\":");
    try expectReply(after, 200, "\"nextRunAtMs\":1");
    try expectReply(try call(arena, services, workers_mod.pause, "nightly", ""), 200, "\"paused\":true");
    try expectReply(try call(arena, services, list, "", ""), 200, "\"paused\":true,\"status\":null");
    try testing.expect(worker.status != null); // the runner restarted at this revision

    // The newer versions run "extra" and "report"; without them, there is
    // no way forward.
    try expectReply(try call(arena, services, workflows_mod.delete, "flow", ""), 204, "");
    try expectReply(try call(arena, services, functions_mod.delete, "extra", ""), 204, "");
    try expectReply(try call(arena, services, workers_mod.rollback, "nightly", "{\"version\":2}"), 409, "function_not_found");
    try expectReply(try call(arena, services, workers_mod.delete, "nightly", ""), 204, "");
    try expectReply(try call(arena, services, functions_mod.delete, "report", ""), 204, "");
    try expectReply(try call(arena, services, functions_mod.delete, "report", ""), 404, "function_not_found");
    try testing.expectError(error.FunctionNotFound, service.prepareHttp("acme", "report"));
    try expectReply(try call(arena, services, list, "", ""), 200, "{\"functions\":[],\"jobs\":[],\"workflows\":[]}");
}
