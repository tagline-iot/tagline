//! Workflow definition endpoints (ADR-0016 Definitions).
//!
//!     PUT    /api/workflows/:tenant/:name                    store a new version; the body is the definition
//!     GET    /api/workflows/:tenant                          list, with current versions
//!     GET    /api/workflows/:tenant/:name                    the current version and the list of versions
//!     GET    /api/workflows/:tenant/:name/versions/:version  one version
//!     DELETE /api/workflows/:tenant/:name                    remove the workflow and its versions

const std = @import("std");

const context_mod = @import("../../../lib/http/context.zig");
const response_mod = @import("../../../lib/http/response.zig");
const service_mod = @import("../../functions/service.zig");
const definition_mod = @import("../../workflows/definition.zig");
const workflows_repo = @import("../../repository/impl/workflows_repository.zig");

const Context = context_mod.Context;

fn service(ctx: *Context) ?*service_mod.Service {
    return ctx.services.functions;
}

fn unavailable(ctx: *Context) !void {
    try ctx.res.setJsonStatus(.service_unavailable, .{ .@"error" = "functions_unavailable", .message = "the functions runtime is not running" });
}

fn fail(ctx: *Context, status: response_mod.Status, code: []const u8, message: []const u8) !void {
    try ctx.res.setJsonStatus(status, .{ .@"error" = code, .message = message });
}

fn params(ctx: *Context) ?struct { tenant: []const u8, name: []const u8 } {
    return .{ .tenant = ctx.param("tenant") orelse return null, .name = ctx.param("name") orelse return null };
}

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

pub fn delete(ctx: *Context) !void {
    const workflows = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    workflows.deleteWorkflow(target.tenant, target.name) catch |err| return notFound(ctx, err);
    ctx.res.setText(.no_content, "");
}

fn notFound(ctx: *Context, err: anyerror) !void {
    return switch (err) {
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
