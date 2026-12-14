//! Invocation records (ADR-0012), admin only.
//!
//!     GET /api/invocations/:tenant       ?function= &status=ok|failed|<kind> &trigger= &trace=<trace-id>
//!                                        &before=<seq> (newest first) | &after=<seq> (oldest first)
//!                                        &limit= (default 50, at most 200)
//!     GET /api/invocations/:tenant/:id   the latest attempt, with its error stack and logs
//!
//! A list answers `{tenant, invocations, before?}`; pass `before` back to read
//! the next, older page.

const std = @import("std");

const context_mod = @import("../../../lib/http/context.zig");
const response_mod = @import("../../../lib/http/response.zig");
const service_mod = @import("../../functions/service.zig");

const Context = context_mod.Context;
const Record = service_mod.InvocationRecord;

fn unavailable(ctx: *Context) !void {
    try ctx.res.setJsonStatus(.service_unavailable, .{ .@"error" = "functions_unavailable", .message = "the functions runtime is not running" });
}

fn fail(ctx: *Context, status: response_mod.Status, code: []const u8, message: []const u8) !void {
    try ctx.res.setJsonStatus(status, .{ .@"error" = code, .message = message });
}

fn tenantNotFound(ctx: *Context) !void {
    return fail(ctx, .not_found, "tenant_not_found", "no such tenant");
}

pub fn list(ctx: *Context) !void {
    const service = ctx.services.functions orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var filter = service_mod.InvocationFilter{};
    filter.function = try ctx.req.queryParamAlloc(a, "function");
    filter.trigger = try ctx.req.queryParamAlloc(a, "trigger");
    filter.trace_id = try ctx.req.queryParamAlloc(a, "trace");
    if (try ctx.req.queryParamAlloc(a, "status")) |status| filter.status = .parse(status);
    filter.before = number(ctx, "before") catch return fail(ctx, .bad_request, "invalid_query", "before takes a record's seq");
    filter.after = number(ctx, "after") catch return fail(ctx, .bad_request, "invalid_query", "after takes a record's seq");
    if (filter.before != null and filter.after != null) return fail(ctx, .bad_request, "invalid_query", "pass before or after, not both");
    if (number(ctx, "limit") catch return fail(ctx, .bad_request, "invalid_query", "limit takes a number from 1 to 200")) |limit| {
        if (limit < 1 or limit > 200) return fail(ctx, .bad_request, "invalid_query", "limit takes a number from 1 to 200");
        filter.limit = @intCast(limit);
    }

    const records = service.listInvocations(a, tenant, filter) catch |err| return switch (err) {
        error.TenantNotFound => tenantNotFound(ctx),
        else => err,
    };

    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try json.beginObject();
    try json.objectField("tenant");
    try json.write(tenant);
    try json.objectField("invocations");
    try json.beginArray();
    for (records) |record| try writeRecord(&json, record, false);
    try json.endArray();
    // A full page going back may have older records behind it.
    if (filter.after == null and records.len == filter.limit) {
        try json.objectField("before");
        try json.write(records[records.len - 1].seq);
    }
    try json.endObject();
    ctx.res.setOwnedBody(.ok, "application/json", try out.toOwnedSlice());
}

pub fn get(ctx: *Context) !void {
    const service = ctx.services.functions orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    const id = ctx.param("id") orelse return error.BadRequest;
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const record = (service.getInvocation(arena.allocator(), tenant, id) catch |err| return switch (err) {
        error.TenantNotFound => tenantNotFound(ctx),
        else => err,
    }) orelse return fail(ctx, .not_found, "invocation_not_found", "no record of that invocation; records are kept for a limited time");

    var out: std.Io.Writer.Allocating = .init(ctx.allocator);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };
    try writeRecord(&json, record, true);
    ctx.res.setOwnedBody(.ok, "application/json", try out.toOwnedSlice());
}

fn number(ctx: *Context, name: []const u8) !?i64 {
    const text = ctx.req.queryParam(name) orelse return null;
    return try std.fmt.parseInt(i64, text, 10);
}

/// `{seq, id, function, version, trigger, attempt, startedAtMs, queueMs,
/// durationMs, status, traceId?, parentId?, error?}`, and with `full` the
/// error stack, `logs`, `logsDropped`, `hostCalls` (`{kind: {calls, ms}}`)
/// and the captured `event`.
fn writeRecord(json: *std.json.Stringify, record: Record, full: bool) !void {
    try json.beginObject();
    inline for (.{
        .{ "seq", record.seq },
        .{ "id", record.id },
        .{ "function", record.function },
        .{ "version", record.version },
        .{ "trigger", record.trigger },
        .{ "attempt", record.attempt },
        .{ "startedAtMs", record.started_at_ms },
        .{ "queueMs", record.queue_ms },
        .{ "durationMs", record.duration_ms },
        .{ "status", record.status },
    }) |field| {
        try json.objectField(field[0]);
        try json.write(field[1]);
    }
    inline for (.{ .{ "traceId", record.trace_id }, .{ "parentId", record.parent_id } }) |field| if (field[1]) |value| {
        try json.objectField(field[0]);
        try json.write(value);
    };
    if (record.error_message != null or record.error_name != null) {
        try json.objectField("error");
        try json.beginObject();
        if (record.error_name) |name| {
            try json.objectField("name");
            try json.write(name);
        }
        try json.objectField("message");
        try json.write(record.error_message orelse "");
        if (full) if (record.error_stack) |stack| {
            try json.objectField("stack");
            try json.write(stack);
        };
        try json.endObject();
    }
    if (full) {
        // Each stored line is a JSON object the service wrote.
        try json.objectField("logs");
        try json.beginArray();
        var lines = std.mem.splitScalar(u8, record.logs, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            try json.beginWriteRaw();
            try json.writer.writeAll(line);
            json.endWriteRaw();
        }
        try json.endArray();
        try json.objectField("logsDropped");
        try json.write(record.logs_dropped);
        // JSON the service wrote: an object, and the redacted event.
        inline for (.{ .{ "hostCalls", record.host_calls }, .{ "event", record.event } }) |field| if (field[1]) |raw| {
            try json.objectField(field[0]);
            try json.beginWriteRaw();
            try json.writer.writeAll(raw);
            json.endWriteRaw();
        };
    }
    try json.endObject();
}

const testing = std.testing;
const request_mod = @import("../../../lib/http/request.zig");
const services_mod = @import("../../../lib/http/services.zig");

fn testContext(fixture: anytype, target: []const u8, params: []const context_mod.RouteParam) !Context {
    var services: services_mod.Services = undefined;
    services.functions = fixture.service;
    var ctx = Context.init(testing.allocator, services, request_mod.Request.init(.GET, target, "/", "", &.{}));
    errdefer ctx.deinit();
    try ctx.setParams(params);
    return ctx;
}

test "invocation records are listed, paged and read with their logs" {
    const service_test = @import("../../functions/service_test.zig");
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    _ = try fixture.service.deploy("acme", "pay", "{}",
        \\import { log } from "tagline:log";
        \\export function handler(event) { log.warn("checking", { n: event.n }); if (event.n > 1) throw new Error("too many"); return event.n; }
    );
    for ([_][]const u8{ "{\"n\":1}", "{\"n\":2}", "{\"n\":3}" }) |event| _ = try fixture.invokeHttp("acme", "pay", event);

    var failed = try testContext(&fixture, "/api/invocations/acme?status=failed&limit=1", &.{.{ .name = "tenant", .value = "acme" }});
    defer failed.deinit();
    try list(&failed);
    try testing.expectEqual(.ok, failed.res.status);
    const parsed = try std.json.parseFromSlice(struct {
        tenant: []const u8,
        invocations: []const struct { seq: i64, id: []const u8, status: []const u8, @"error": struct { name: []const u8, message: []const u8 } },
        before: i64,
    }, testing.allocator, failed.res.body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 1), parsed.value.invocations.len);
    const newest = parsed.value.invocations[0];
    try testing.expectEqualStrings("exception", newest.status);
    try testing.expectEqualStrings("too many", newest.@"error".message);
    try testing.expectEqual(newest.seq, parsed.value.before);

    var older_target: [128]u8 = undefined;
    var older = try testContext(&fixture, try std.fmt.bufPrint(&older_target, "/api/invocations/acme?status=failed&before={d}", .{parsed.value.before}), &.{.{ .name = "tenant", .value = "acme" }});
    defer older.deinit();
    try list(&older);
    try testing.expect(std.mem.find(u8, older.res.body, "\"status\":\"exception\"") != null);
    try testing.expect(std.mem.find(u8, older.res.body, "\"before\"") == null);
    try testing.expect(std.mem.find(u8, older.res.body, "\"status\":\"ok\"") == null);

    var one = try testContext(&fixture, "/", &.{ .{ .name = "tenant", .value = "acme" }, .{ .name = "id", .value = newest.id } });
    defer one.deinit();
    try get(&one);
    try testing.expectEqual(.ok, one.res.status);
    try testing.expect(std.mem.find(u8, one.res.body, "\"stack\":\"    at handler (pay.js:2:") != null);
    try testing.expect(std.mem.find(u8, one.res.body, "\"traceId\":\"") != null);
    try testing.expect(std.mem.find(u8, one.res.body, "\"parentId\"") == null);
    try testing.expect(std.mem.find(u8, one.res.body, "\"level\":\"warn\",\"message\":\"checking\",\"attrs\":{\"n\":3}}],\"logsDropped\":0}") != null);

    const missing = [_]struct { []const u8, []const context_mod.RouteParam, response_mod.Status }{
        .{ "/", &.{ .{ .name = "tenant", .value = "acme" }, .{ .name = "id", .value = "nope" } }, .not_found },
        .{ "/", &.{ .{ .name = "tenant", .value = "globex" }, .{ .name = "id", .value = "nope" } }, .not_found },
    };
    for (missing) |case| {
        var ctx = try testContext(&fixture, case[0], case[1]);
        defer ctx.deinit();
        try get(&ctx);
        try testing.expectEqual(case[2], ctx.res.status);
    }
    for ([_][]const u8{ "/x?limit=0", "/x?before=abc", "/x?before=1&after=2" }) |target| {
        var ctx = try testContext(&fixture, target, &.{.{ .name = "tenant", .value = "acme" }});
        defer ctx.deinit();
        try list(&ctx);
        try testing.expectEqual(.bad_request, ctx.res.status);
    }
}
