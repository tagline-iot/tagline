//! Worker management endpoints (ADR-0008).
//!
//!     PUT    /api/workers/:tenant/:name          create or replace; the body is the spec
//!     GET    /api/workers/:tenant                list with live status
//!     GET    /api/workers/:tenant/:name          one worker with live status
//!     POST   /api/workers/:tenant/:name/pause    stop it, keeping it registered
//!     POST   /api/workers/:tenant/:name/resume
//!     POST   /api/workers/:tenant/:name/rollback return to {"version"?}, by default the previous revision
//!     DELETE /api/workers/:tenant/:name

const std = @import("std");
const functions = @import("functions");

const context_mod = @import("../../../lib/http/context.zig");
const support = @import("../functions_support.zig");
const service_mod = @import("../../functions/service.zig");
const time_mod = @import("../../../lib/time.zig");

const Context = context_mod.Context;
const service = support.service;
const unavailable = support.unavailable;
const fail = support.fail;
const params = support.params;

pub const max_spec_bytes = 64 * 1024;

pub fn put(ctx: *Context) !void {
    const workers = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    if (ctx.req.body.len > max_spec_bytes) return fail(ctx, .bad_request, "invalid_spec", "the spec is larger than 64 KiB");
    const revision = workers.putWorker(target.tenant, target.name, ctx.req.body) catch |err| return switch (err) {
        error.InvalidName => fail(ctx, .bad_request, "invalid_name", "tenant and worker names use lowercase letters, digits, '-' and '_' (at most 64)"),
        error.InvalidSpec => fail(ctx, .bad_request, "invalid_spec", "expected {\"function\", \"source\", \"batch\"?, \"max_pending_batches\"?} without unknown fields"),
        error.InvalidFunction => fail(ctx, .bad_request, "invalid_spec", "function must be a function name"),
        error.InvalidSource => fail(ctx, .bad_request, "invalid_spec", "the source is invalid: for mqtt check url (mqtt://host[:port]), topics (1-16 filters), qos (0 or 1), client_id and keepalive_s (5-3600); for cron, schedule must be a 5-field expression or macro that can fire"),
        error.UnsupportedSource => fail(ctx, .bad_request, "invalid_spec", "unsupported source: the types are mqtt (mqtt:// only) and cron"),
        error.InvalidBatch => fail(ctx, .bad_request, "invalid_spec", "a batch limit is out of range"),
        error.FunctionNotFound => fail(ctx, .not_found, "function_not_found", "deploy the worker's function first"),
        error.NotStarted => unavailable(ctx),
        else => err,
    };
    try ctx.res.setJsonStatus(.created, .{ .tenant = target.tenant, .name = target.name, .revision = revision });
}

pub fn list(ctx: *Context) !void {
    const workers = service(ctx) orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    const views = try workers.listWorkers(ctx.allocator, tenant);
    defer service_mod.freeWorkerViews(ctx.allocator, views);
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const items = try arena.allocator().alloc(Item, views.len);
    for (views, items) |*view, *item| item.* = try describe(arena.allocator(), view);
    try ctx.res.setJson(.{ .tenant = tenant, .workers = items });
}

pub fn get(ctx: *Context) !void {
    const workers = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    var view = workers.getWorker(ctx.allocator, target.tenant, target.name) catch |err| return notFound(ctx, err);
    defer view.deinit(ctx.allocator);
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    try ctx.res.setJson(try describe(arena.allocator(), &view));
}

pub fn pause(ctx: *Context) !void {
    return setPaused(ctx, true);
}

pub fn @"resume"(ctx: *Context) !void {
    return setPaused(ctx, false);
}

fn setPaused(ctx: *Context, paused: bool) !void {
    const workers = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    workers.setWorkerPaused(target.tenant, target.name, paused) catch |err| return notFound(ctx, err);
    return get(ctx);
}

pub fn rollback(ctx: *Context) !void {
    const Runner = struct {
        service: *support.Service,
        pub fn rollback(self: @This(), target: support.Target, version: ?i64) !i64 {
            return self.service.rollbackWorker(target.tenant, target.name, version);
        }
    };
    const deployed = service(ctx) orelse return unavailable(ctx);
    return support.answerRollback(ctx, params(ctx) orelse return error.BadRequest, Runner{ .service = deployed });
}

pub fn delete(ctx: *Context) !void {
    const workers = service(ctx) orelse return unavailable(ctx);
    const target = params(ctx) orelse return error.BadRequest;
    workers.deleteWorker(target.tenant, target.name) catch |err| return notFound(ctx, err);
    ctx.res.setText(.no_content, "");
}

fn notFound(ctx: *Context, err: anyerror) !void {
    return switch (err) {
        error.WorkerNotFound => fail(ctx, .not_found, "worker_not_found", "no such worker"),
        error.NotStarted => unavailable(ctx),
        else => err,
    };
}

pub const Status = struct {
    state: []const u8,
    sinceMs: i64,
    lastError: ?[]const u8,
    received: u64,
    batches: u64,
    dropped: u64,
    reconnects: u64,
    pendingBatches: usize,
    lastMessageAtMs: ?i64,
    /// Cron workers: when the next run is due.
    nextRunAtMs: ?i64,
};

pub const Item = struct {
    name: []const u8,
    revision: i64,
    paused: bool,
    createdAtMs: i64,
    updatedAtMs: i64,
    spec: std.json.Value,
    /// Null while paused, or before the runner of this revision starts.
    status: ?Status,
};

pub fn describe(arena: std.mem.Allocator, view: *const service_mod.WorkerView) !Item {
    const worker = view.worker;
    return .{
        .name = worker.name,
        .revision = worker.revision,
        .paused = worker.paused,
        .createdAtMs = worker.created_at_ms,
        .updatedAtMs = worker.updated_at_ms,
        .spec = std.json.parseFromSliceLeaky(std.json.Value, arena, worker.spec, .{}) catch .null,
        .status = if (view.status) |*status| .{
            .state = @tagName(status.state),
            .sinceMs = status.since_ms,
            .lastError = if (status.lastError()) |text| try arena.dupe(u8, text) else null,
            .received = status.received,
            .batches = status.batches,
            .dropped = status.dropped,
            .reconnects = status.reconnects,
            .pendingBatches = status.pending,
            .lastMessageAtMs = status.last_message_at_ms,
            .nextRunAtMs = nextRun(worker.spec),
        } else null,
    };
}

fn nextRun(spec_json: []const u8) ?i64 {
    var buffer: [16 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    var spec = functions.worker.parse(fixed.allocator(), spec_json) catch return null;
    defer spec.deinit();
    return switch (spec.source) {
        .cron => |cron| cron.parsed.next(time_mod.milliTimestamp()),
        else => null,
    };
}
