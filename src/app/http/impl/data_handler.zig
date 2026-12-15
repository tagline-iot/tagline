//! Tenant documents over HTTP (ADR-0005).
//!
//!     GET    /api/data/:tenant/:collection/:id     read; ETag is the version;
//!                                                  ?include=field:collection,...
//!     PUT    /api/data/:tenant/:collection/:id     replace or create
//!     PATCH  /api/data/:tenant/:collection/:id     RFC 7396 merge patch
//!     DELETE /api/data/:tenant/:collection/:id     delete
//!     POST   /api/data/:tenant/:collection         create with a generated id
//!     POST   /api/query/:tenant/:collection        {where, orderBy, limit, cursor, include}
//!     POST   /api/batch-get/:tenant/:collection    {ids, include}: documents by id, in order
//!
//! `include` resolves references (ADR-0014): the answer gets
//! `"included": {collection: {id: document}}` beside the documents. An
//! include without a collection follows the field's declared link. A
//! delete that a link with `onDelete: restrict` forbids is 409. The
//! `nullify` and `cascade` rules run after the delete, from the outbox
//! (ADR-0015); a link that lets a cascade reach a `restrict` target is 409.
//!     GET    /api/changes/:tenant?after=&limit=    the change feed
//!     GET    /api/indexes/:tenant/:collection      declared indexes
//!     PUT    /api/indexes/:tenant/:collection/:field
//!     DELETE /api/indexes/:tenant/:collection/:field
//!     GET    /api/links/:tenant/:collection        declared links
//!     PUT    /api/links/:tenant/:collection/:field {target, onDelete}
//!     DELETE /api/links/:tenant/:collection/:field
//!     GET    /api/link-actions/:tenant         dead nullify/cascade batches
//!     POST   /api/link-actions/:tenant/requeue {eventIds?}: queue them again
//!
//! Writes take an optional `If-Match: <version>`; `If-Match: 0` on PUT
//! means "only if it does not exist". Writes provision a missing tenant;
//! reads of a missing tenant are 404.

const std = @import("std");
const functions = @import("functions");

const context_mod = @import("../../../lib/http/context.zig");
const response_mod = @import("../../../lib/http/response.zig");
const kv = @import("../../../lib/db/kv.zig");
const service_mod = @import("../../functions/service.zig");
const change_feed = @import("../../functions/change_feed.zig");

const Context = context_mod.Context;
const documents = kv.documents;

pub const max_change_page: usize = 1000;

fn fail(ctx: *Context, status: response_mod.Status, code: []const u8, message: []const u8) !void {
    try ctx.res.setJsonStatus(status, .{ .@"error" = code, .message = message });
}

fn unavailable(ctx: *Context) !void {
    try fail(ctx, .service_unavailable, "data_unavailable", "the data service is not running");
}

const Target = struct {
    service: *service_mod.Service,
    store: *kv.Store,
    tenant: []const u8,
};

/// Resolve the tenant's store, or answer the request and return null.
fn target(ctx: *Context, provision: bool) !?Target {
    const service = ctx.services.functions orelse {
        try unavailable(ctx);
        return null;
    };
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    const store = service.documentStore(tenant, provision) catch |err| {
        switch (err) {
            error.InvalidName => try fail(ctx, .bad_request, "invalid_tenant", "tenant names use lowercase letters, digits, '-' and '_' (at most 64)"),
            error.TenantNotFound => try fail(ctx, .not_found, "tenant_not_found", "no such tenant"),
            error.NotStarted => try unavailable(ctx),
            else => return err,
        }
        return null;
    };
    return .{ .service = service, .store = store, .tenant = tenant };
}

fn documentError(ctx: *Context, err: anyerror) !void {
    return switch (err) {
        error.NotFound => fail(ctx, .not_found, "not_found", "no such document"),
        error.DuplicateKey => fail(ctx, .conflict, "already_exists", "the document already exists"),
        error.Conflict => fail(ctx, .conflict, "conflict", "the document's version does not match If-Match"),
        error.InvalidCollection => fail(ctx, .bad_request, "invalid_collection", "collection names use letters, digits, '-' and '_', start with a letter or digit, and are at most 64 bytes"),
        error.InvalidDocumentId => fail(ctx, .bad_request, "invalid_id", "document ids are UTF-8 without '/' or NUL, at most 256 bytes"),
        error.InvalidDocument => fail(ctx, .bad_request, "invalid_document", "the body must be a JSON object"),
        error.DocumentTooLarge => fail(ctx, .bad_request, "document_too_large", "the document is larger than the limit"),
        error.InvalidQuery, error.InvalidLimit => fail(ctx, .bad_request, "invalid_query", "expected {\"where\": [[field, op, value]], \"orderBy\": field | [field, \"asc\"|\"desc\"], \"limit\": n, \"cursor\": c, \"include\": [{\"field\": f, \"from\": collection}]}"),
        error.InvalidField => fail(ctx, .bad_request, "invalid_field", "field paths are dot-separated names"),
        error.InvalidCursor => fail(ctx, .bad_request, "invalid_cursor", "the cursor does not belong to this query"),
        error.QueryTooExpensive => fail(ctx, .unprocessable_entity, "query_too_expensive", "the query scanned too much; declare an index on the filtered or ordered field"),
        error.IndexRequired => fail(ctx, .unprocessable_entity, "index_required", "declare an index on the filtered or ordered field"),
        error.ChangeFeedTruncated => fail(ctx, .gone, "change_feed_truncated", "changes after this position were pruned; resume from the head"),
        error.UnknownLink => fail(ctx, .bad_request, "unknown_link", "an include without a collection needs a declared link on the field (/api/links)"),
        error.LinkConflict => fail(ctx, .conflict, "link_conflict", "a cascade could delete from a collection that a link with onDelete restrict protects"),
        error.LinkActionsUnavailable => fail(ctx, .conflict, "link_actions_unavailable", "this store cannot queue the nullify and cascade work of a delete"),
        error.TooManyIds => fail(ctx, .bad_request, "too_many_ids", "too many ids: at most 100 in one batch, and 1000 referenced ids in one read"),
        error.Busy => {
            try ctx.res.setHeader("Retry-After", "1");
            try fail(ctx, .service_unavailable, "busy", "the tenant database is busy; retry later");
        },
        else => err,
    };
}

/// `If-Match` as a version: absent is null, `*` is null, `"3"` and `3` are 3.
fn ifMatch(ctx: *Context) !?i64 {
    const raw = ctx.req.header("If-Match") orelse return null;
    const value = std.mem.trim(u8, std.mem.trim(u8, raw, " \t"), "\"");
    if (std.mem.eql(u8, value, "*")) return null;
    return std.fmt.parseInt(i64, value, 10) catch error.InvalidIfMatch;
}

fn setVersionHeader(ctx: *Context, version: i64) !void {
    var buffer: [24]u8 = undefined;
    try ctx.res.setOwnedHeader("ETag", try std.fmt.bufPrint(&buffer, "\"{d}\"", .{version}));
}

fn sendOwnedJson(ctx: *Context, status: response_mod.Status, out: *std.ArrayList(u8)) !void {
    const body = try out.toOwnedSlice(ctx.res.allocator);
    ctx.res.setOwnedBody(status, "application/json", body);
}

fn writeResult(ctx: *Context, t: Target, id: []const u8, result: ?documents.Write, created_status: response_mod.Status) !void {
    const written = result orelse {
        ctx.res.setText(.no_content, "");
        return;
    };
    t.service.documentsChanged(t.tenant);
    if (written.op != .delete) try setVersionHeader(ctx, written.version);
    if (written.op == .delete) {
        ctx.res.setText(.no_content, "");
        return;
    }
    try ctx.res.setJsonStatus(if (written.op == .create) created_status else .ok, .{ .id = id, .version = written.version, .seq = written.seq });
}

pub fn get(ctx: *Context) !void {
    const t = (try target(ctx, false)) orelse return;
    const collection = ctx.param("collection") orelse return error.BadRequest;
    const id = ctx.param("id") orelse return error.BadRequest;
    const limits = t.service.documentLimits();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(ctx.res.allocator);
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    if (try ctx.req.queryParamAlloc(arena.allocator(), "include")) |param| {
        const parsed = documents.parseIncludeParam(arena.allocator(), param, limits) catch |err| return documentError(ctx, err);
        const include = documents.linkedIncludes(t.store, arena.allocator(), collection, parsed) catch |err| return documentError(ctx, err);
        var resolved = (documents.getIncluding(t.store, ctx.allocator, collection, id, include, limits) catch |err| return documentError(ctx, err)) orelse
            return fail(ctx, .not_found, "not_found", "no such document");
        defer resolved.deinit();
        try setVersionHeader(ctx, resolved.document.version);
        try functions.host.writeDocumentJson(&out, ctx.res.allocator, resolved.document);
        out.items.len -= 1; // the closing brace
        try out.appendSlice(ctx.res.allocator, ",\"included\":");
        try functions.host.writeIncludedJson(&out, ctx.res.allocator, resolved.included);
        try out.append(ctx.res.allocator, '}');
        return sendOwnedJson(ctx, .ok, &out);
    }
    var document = (documents.get(t.store, ctx.allocator, collection, id, limits) catch |err| return documentError(ctx, err)) orelse
        return fail(ctx, .not_found, "not_found", "no such document");
    defer document.deinit();
    try setVersionHeader(ctx, document.version);
    try functions.host.writeDocumentJson(&out, ctx.res.allocator, document);
    try sendOwnedJson(ctx, .ok, &out);
}

pub fn put(ctx: *Context) !void {
    const expected = ifMatch(ctx) catch return fail(ctx, .bad_request, "invalid_if_match", "If-Match must be a version number or *");
    const t = (try target(ctx, true)) orelse return;
    const collection = ctx.param("collection") orelse return error.BadRequest;
    const id = ctx.param("id") orelse return error.BadRequest;
    const result = documents.write(t.store, .{ .set = .{ .collection = collection, .id = id, .data = ctx.req.body, .expected_version = expected } }, t.service.documentLimits()) catch |err| return documentError(ctx, err);
    try writeResult(ctx, t, id, result, .created);
}

pub fn patch(ctx: *Context) !void {
    const expected = ifMatch(ctx) catch return fail(ctx, .bad_request, "invalid_if_match", "If-Match must be a version number or *");
    const t = (try target(ctx, true)) orelse return;
    const collection = ctx.param("collection") orelse return error.BadRequest;
    const id = ctx.param("id") orelse return error.BadRequest;
    const result = documents.write(t.store, .{ .update = .{ .collection = collection, .id = id, .patch = ctx.req.body, .expected_version = expected } }, t.service.documentLimits()) catch |err| return documentError(ctx, err);
    try writeResult(ctx, t, id, result, .ok);
}

pub fn delete(ctx: *Context) !void {
    const expected = ifMatch(ctx) catch return fail(ctx, .bad_request, "invalid_if_match", "If-Match must be a version number or *");
    const t = (try target(ctx, false)) orelse return;
    const collection = ctx.param("collection") orelse return error.BadRequest;
    const id = ctx.param("id") orelse return error.BadRequest;
    const limits = t.service.documentLimits();
    const result = documents.write(t.store, .{ .delete = .{ .collection = collection, .id = id, .expected_version = expected } }, limits) catch |err| {
        if (err != error.Referenced) return documentError(ctx, err);
        return referenced(ctx, t, collection, id, limits);
    };
    if (result == null) return fail(ctx, .not_found, "not_found", "no such document");
    try writeResult(ctx, t, id, result, .ok);
}

/// 409 naming a document that still refers to the one being deleted.
fn referenced(ctx: *Context, t: Target, collection: []const u8, id: []const u8, limits: documents.Limits) !void {
    const generic = "the document is still referenced through a link with onDelete restrict";
    const reference = (documents.referencedBy(t.store, ctx.allocator, collection, id, limits) catch null) orelse
        return fail(ctx, .conflict, "referenced", generic);
    defer reference.deinit(ctx.allocator);
    const message = try std.fmt.allocPrint(ctx.allocator, "{s} {s} refers to it in {s} (onDelete restrict)", .{ reference.collection, reference.id, reference.field });
    defer ctx.allocator.free(message);
    try ctx.res.setJsonStatus(.conflict, .{ .@"error" = "referenced", .message = message, .collection = reference.collection, .id = reference.id, .field = reference.field });
}

pub fn create(ctx: *Context) !void {
    const t = (try target(ctx, true)) orelse return;
    const collection = ctx.param("collection") orelse return error.BadRequest;
    var bytes: [16]u8 = undefined;
    std.c.arc4random_buf(&bytes, bytes.len);
    const id = std.fmt.bytesToHex(bytes, .lower);
    const result = documents.write(t.store, .{ .create = .{ .collection = collection, .id = &id, .data = ctx.req.body } }, t.service.documentLimits()) catch |err| return documentError(ctx, err);
    try writeResult(ctx, t, &id, result, .created);
}

pub fn query(ctx: *Context) !void {
    const t = (try target(ctx, false)) orelse return;
    const collection = ctx.param("collection") orelse return error.BadRequest;
    const limits = t.service.documentLimits();
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const body = std.mem.trim(u8, ctx.req.body, " \t\r\n");
    var spec = documents.parseQuery(arena.allocator(), if (body.len == 0) "{}" else body, limits) catch |err| return documentError(ctx, err);
    spec.include = documents.linkedIncludes(t.store, arena.allocator(), collection, spec.include) catch |err| return documentError(ctx, err);
    var page = documents.query(t.store, ctx.allocator, collection, spec, limits) catch |err| return documentError(ctx, err);
    defer page.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(ctx.res.allocator);
    try functions.host.writeQueryPageJson(&out, ctx.res.allocator, page, spec.include.len > 0);
    try sendOwnedJson(ctx, .ok, &out);
}

/// `{"ids": [...]}` → `{"docs": [document | null, ...]}`, in the order of
/// the ids (ADR-0014 Batch get).
pub fn batchGet(ctx: *Context) !void {
    const t = (try target(ctx, false)) orelse return;
    const collection = ctx.param("collection") orelse return error.BadRequest;
    const limits = t.service.documentLimits();
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const body = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), ctx.req.body, .{}) catch
        return fail(ctx, .bad_request, "invalid_body", "expected {\"ids\": [id, ...]}");
    const object = switch (body) {
        .object => |object| object,
        else => return fail(ctx, .bad_request, "invalid_body", "expected {\"ids\": [id, ...]}"),
    };
    const ids_value = object.get("ids") orelse return fail(ctx, .bad_request, "invalid_body", "expected {\"ids\": [id, ...]}");
    const ids = functions.host.idsOf(arena.allocator(), ids_value, limits) catch |err| return documentError(ctx, err);
    const parsed = documents.parseIncludeValue(arena.allocator(), object.get("include") orelse .null, limits) catch |err| return documentError(ctx, err);
    const include = documents.linkedIncludes(t.store, arena.allocator(), collection, parsed) catch |err| return documentError(ctx, err);
    var resolved = documents.getManyIncluding(t.store, ctx.allocator, collection, ids, include, limits) catch |err| return documentError(ctx, err);
    defer resolved.deinit();
    const allocator = ctx.res.allocator;
    const list = try functions.host.writeDocumentsJson(allocator, resolved.documents);
    defer allocator.free(list);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.print(allocator, "{{\"docs\":{s}", .{list});
    if (include.len > 0) {
        try out.appendSlice(allocator, ",\"included\":");
        try functions.host.writeIncludedJson(&out, allocator, resolved.included);
    }
    try out.append(allocator, '}');
    try sendOwnedJson(ctx, .ok, &out);
}

pub fn changes(ctx: *Context) !void {
    const t = (try target(ctx, false)) orelse return;
    const after = if (ctx.req.queryParam("after")) |raw| std.fmt.parseInt(i64, raw, 10) catch return fail(ctx, .bad_request, "invalid_after", "after must be a sequence number") else 0;
    const limit = if (ctx.req.queryParam("limit")) |raw| std.fmt.parseInt(usize, raw, 10) catch return fail(ctx, .bad_request, "invalid_limit", "limit must be a positive number") else 100;
    if (after < 0 or limit == 0 or limit > max_change_page) return fail(ctx, .bad_request, "invalid_limit", "after must be at least 0 and limit between 1 and 1000");
    var page = documents.changesSince(t.store, ctx.allocator, after, limit) catch |err| return documentError(ctx, err);
    defer page.deinit();
    const allocator = ctx.res.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"changes\":[");
    for (page.changes, 0..) |change, index| {
        if (index != 0) try out.append(allocator, ',');
        const json = try change_feed.eventJson(allocator, change);
        defer allocator.free(json);
        try out.appendSlice(allocator, json);
    }
    try out.print(allocator, "],\"head\":{d},\"next\":{d}}}", .{ page.head, page.next(after) });
    try sendOwnedJson(ctx, .ok, &out);
}

pub fn listIndexes(ctx: *Context) !void {
    const t = (try target(ctx, false)) orelse return;
    const collection = ctx.param("collection") orelse return error.BadRequest;
    const fields = documents.listIndexes(t.store, ctx.allocator, collection) catch |err| return documentError(ctx, err);
    defer documents.freeStrings(ctx.allocator, fields);
    try ctx.res.setJson(.{ .collection = collection, .fields = fields });
}

pub fn ensureIndex(ctx: *Context) !void {
    const t = (try target(ctx, true)) orelse return;
    const collection = ctx.param("collection") orelse return error.BadRequest;
    const field = ctx.param("field") orelse return error.BadRequest;
    var transaction = t.store.beginTransaction() catch |err| return documentError(ctx, err);
    documents.ensureIndex(&transaction, collection, field, t.service.documentLimits()) catch |err| {
        transaction.rollback() catch {};
        return documentError(ctx, err);
    };
    transaction.commit() catch |err| return documentError(ctx, err);
    try ctx.res.setJson(.{ .collection = collection, .field = field });
}

pub fn dropIndex(ctx: *Context) !void {
    const t = (try target(ctx, false)) orelse return;
    const collection = ctx.param("collection") orelse return error.BadRequest;
    const field = ctx.param("field") orelse return error.BadRequest;
    var transaction = t.store.beginTransaction() catch |err| return documentError(ctx, err);
    const dropped = documents.dropIndex(&transaction, collection, field, t.service.documentLimits()) catch |err| {
        transaction.rollback() catch {};
        return documentError(ctx, err);
    };
    transaction.commit() catch |err| return documentError(ctx, err);
    if (!dropped) return fail(ctx, .not_found, "not_found", "no such index");
    ctx.res.setText(.no_content, "");
}

pub fn listLinks(ctx: *Context) !void {
    const t = (try target(ctx, false)) orelse return;
    const collection = ctx.param("collection") orelse return error.BadRequest;
    const links = documents.listLinks(t.store, ctx.allocator, collection) catch |err| return documentError(ctx, err);
    defer documents.freeLinks(ctx.allocator, links);
    const Item = struct { field: []const u8, target: []const u8, onDelete: []const u8 };
    const items = try ctx.allocator.alloc(Item, links.len);
    defer ctx.allocator.free(items);
    for (links, items) |link, *item| item.* = .{ .field = link.field, .target = link.target, .onDelete = @tagName(link.on_delete) };
    try ctx.res.setJson(.{ .collection = collection, .links = items });
}

/// `{"target": collection, "onDelete": "ignore" | "restrict" | "nullify" |
/// "cascade"}`; onDelete defaults to ignore.
pub fn ensureLink(ctx: *Context) !void {
    const usage = "expected {\"target\": collection, \"onDelete\": \"ignore\" | \"restrict\" | \"nullify\" | \"cascade\"}";
    const t = (try target(ctx, true)) orelse return;
    const collection = ctx.param("collection") orelse return error.BadRequest;
    const field = ctx.param("field") orelse return error.BadRequest;
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const Body = struct { target: []const u8, onDelete: []const u8 = "ignore" };
    const body = std.json.parseFromSliceLeaky(Body, arena.allocator(), ctx.req.body, .{}) catch return fail(ctx, .bad_request, "invalid_body", usage);
    const on_delete = std.meta.stringToEnum(documents.OnDelete, body.onDelete) orelse return fail(ctx, .bad_request, "invalid_body", usage);
    var transaction = t.store.beginTransaction() catch |err| return documentError(ctx, err);
    documents.ensureLink(&transaction, collection, field, body.target, on_delete, t.service.documentLimits()) catch |err| {
        transaction.rollback() catch {};
        return documentError(ctx, err);
    };
    transaction.commit() catch |err| return documentError(ctx, err);
    try ctx.res.setJson(.{ .collection = collection, .field = field, .target = body.target, .onDelete = @tagName(on_delete) });
}

pub fn dropLink(ctx: *Context) !void {
    const t = (try target(ctx, false)) orelse return;
    const collection = ctx.param("collection") orelse return error.BadRequest;
    const field = ctx.param("field") orelse return error.BadRequest;
    var transaction = t.store.beginTransaction() catch |err| return documentError(ctx, err);
    const dropped = documents.dropLink(&transaction, collection, field, t.service.documentLimits()) catch |err| {
        transaction.rollback() catch {};
        return documentError(ctx, err);
    };
    transaction.commit() catch |err| return documentError(ctx, err);
    if (!dropped) return fail(ctx, .not_found, "not_found", "no such link");
    ctx.res.setText(.no_content, "");
}

/// Dead nullify and cascade batches (ADR-0015): the work of a delete that
/// failed `max_attempts` times. Their references are still in place.
pub fn listDeadLinkActions(ctx: *Context) !void {
    const t = (try target(ctx, false)) orelse return;
    const dead = try t.service.deadLinkActions(ctx.allocator, t.tenant);
    defer {
        for (dead) |*event| event.deinit(ctx.allocator);
        ctx.allocator.free(dead);
    }
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const Item = struct { eventId: []const u8, collection: ?[]const u8, id: ?[]const u8, part: ?u32, attempts: i64, createdAtMs: i64, lastError: ?[]const u8 };
    const items = try arena.allocator().alloc(Item, dead.len);
    for (dead, items) |event, *item| {
        // A payload that does not parse is listed too: it is why the batch
        // died, and requeueing it fails again.
        const parsed: ?documents.LinkEvent = documents.LinkEvent.parse(arena.allocator(), event.payload) catch null;
        item.* = .{
            .eventId = event.event_id,
            .collection = if (parsed) |p| p.collection else null,
            .id = if (parsed) |p| p.id else null,
            .part = if (parsed) |p| p.part else null,
            .attempts = event.attempts,
            .createdAtMs = event.created_at_ms,
            .lastError = event.last_error,
        };
    }
    try ctx.res.setJson(.{ .dead = items });
}

/// Body: `{"eventIds": [...]}` for those events, or empty for the oldest
/// 100. Answers `{"requeued": n}`.
pub fn requeueLinkActions(ctx: *Context) !void {
    const usage = "expected an empty body or {\"eventIds\": [event id, ...]} with at most 100 ids";
    const t = (try target(ctx, false)) orelse return;
    var arena = std.heap.ArenaAllocator.init(ctx.allocator);
    defer arena.deinit();
    const Body = struct { eventIds: ?[]const []const u8 = null };
    const body: Body = if (std.mem.trim(u8, ctx.req.body, " \t\r\n").len == 0) .{} else std.json.parseFromSliceLeaky(Body, arena.allocator(), ctx.req.body, .{}) catch
        return fail(ctx, .bad_request, "invalid_body", usage);
    if (body.eventIds) |ids| if (ids.len == 0 or ids.len > 100) return fail(ctx, .bad_request, "invalid_body", usage);
    const count = try t.service.requeueLinkActions(t.tenant, body.eventIds);
    try ctx.res.setJson(.{ .requeued = count });
}

test "batch-get reads documents by id in order, null for a missing one" {
    const testing = std.testing;
    const service_test = @import("../../functions/service_test.zig");
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    const store = try fixture.service.documentStore("acme", true);
    _ = try documents.write(store, .{ .create = .{ .collection = "users", .id = "u1", .data = "{\"name\":\"ann\"}" } }, .{});
    _ = try documents.write(store, .{ .create = .{ .collection = "users", .id = "u2", .data = "{\"name\":\"bob\"}" } }, .{});

    var services: @import("../../../lib/http/services.zig").Services = undefined;
    services.functions = fixture.service;
    const Request = @import("../../../lib/http/request.zig").Request;
    const Case = struct { tenant: []const u8, body: []const u8, status: response_mod.Status, contains: []const u8 };
    const cases = [_]Case{
        .{ .tenant = "acme", .body = "{\"ids\":[\"u2\",\"nope\",\"u1\"]}", .status = .ok, .contains = "{\"docs\":[{\"id\":\"u2\",\"data\":{\"name\":\"bob\"}" },
        .{ .tenant = "acme", .body = "{\"ids\":[]}", .status = .ok, .contains = "{\"docs\":[]}" },
        .{ .tenant = "acme", .body = "{\"ids\":[\"u1\"]}", .status = .ok, .contains = "\"version\":1" },
        .{ .tenant = "acme", .body = "[\"u1\"]", .status = .bad_request, .contains = "invalid_body" },
        .{ .tenant = "acme", .body = "{\"ids\":[1]}", .status = .bad_request, .contains = "invalid_id" },
        .{ .tenant = "acme", .body = "{\"ids\":[\"a/b\"]}", .status = .bad_request, .contains = "invalid_id" },
        .{ .tenant = "nobody", .body = "{\"ids\":[\"u1\"]}", .status = .not_found, .contains = "tenant_not_found" },
    };
    for (cases) |case| {
        var ctx = Context.init(testing.allocator, services, Request.init(.POST, "/", "/", case.body, &.{}));
        defer ctx.deinit();
        try ctx.setParams(&.{ .{ .name = "tenant", .value = case.tenant }, .{ .name = "collection", .value = "users" } });
        try batchGet(&ctx);
        testing.expectEqual(case.status, ctx.res.status) catch |err| {
            std.debug.print("{s}: {s}\n", .{ case.body, ctx.res.body });
            return err;
        };
        testing.expect(std.mem.find(u8, ctx.res.body, case.contains) != null) catch |err| {
            std.debug.print("{s}: {s}\n", .{ case.body, ctx.res.body });
            return err;
        };
    }

    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(testing.allocator);
    try many.appendSlice(testing.allocator, "{\"ids\":[");
    for (0..101) |index| try many.print(testing.allocator, "{s}\"d{d}\"", .{ if (index == 0) "" else ",", index });
    try many.appendSlice(testing.allocator, "]}");
    var too_many = Context.init(testing.allocator, services, Request.init(.POST, "/", "/", many.items, &.{}));
    defer too_many.deinit();
    try too_many.setParams(&.{ .{ .name = "tenant", .value = "acme" }, .{ .name = "collection", .value = "users" } });
    try batchGet(&too_many);
    try testing.expectEqual(.bad_request, too_many.res.status);
    try testing.expect(std.mem.find(u8, too_many.res.body, "too_many_ids") != null);
}

test "include: get, query and batch-get answer the referenced documents beside the result" {
    const testing = std.testing;
    const service_test = @import("../../functions/service_test.zig");
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    const store = try fixture.service.documentStore("acme", true);
    _ = try documents.write(store, .{ .create = .{ .collection = "users", .id = "u1", .data = "{\"name\":\"ann\"}" } }, .{});
    _ = try documents.write(store, .{ .create = .{ .collection = "posts", .id = "p1", .data = "{\"authorId\":\"u1\"}" } }, .{});

    var services: @import("../../../lib/http/services.zig").Services = undefined;
    services.functions = fixture.service;
    const Request = @import("../../../lib/http/request.zig").Request;
    const params = [_]context_mod.RouteParam{ .{ .name = "tenant", .value = "acme" }, .{ .name = "collection", .value = "posts" }, .{ .name = "id", .value = "p1" } };
    const Case = struct { handler: *const fn (*Context) anyerror!void, target: []const u8, body: []const u8, status: response_mod.Status, contains: []const u8 };
    const cases = [_]Case{
        .{ .handler = get, .target = "/x?include=authorId%3Ausers", .body = "", .status = .ok, .contains = "\"included\":{\"users\":{\"u1\":{\"id\":\"u1\",\"data\":{\"name\":\"ann\"}" },
        .{ .handler = get, .target = "/x", .body = "", .status = .ok, .contains = "{\"id\":\"p1\",\"data\":{\"authorId\":\"u1\"}" },
        .{ .handler = get, .target = "/x?include=authorId", .body = "", .status = .bad_request, .contains = "unknown_link" },
        .{ .handler = query, .target = "/x", .body = "{\"include\":[{\"field\":\"authorId\",\"from\":\"users\"}]}", .status = .ok, .contains = "\"cursor\":null,\"included\":{\"users\":{\"u1\":" },
        .{ .handler = query, .target = "/x", .body = "{}", .status = .ok, .contains = "\"cursor\":null}" },
        .{ .handler = batchGet, .target = "/x", .body = "{\"ids\":[\"p1\"],\"include\":[{\"field\":\"authorId\",\"from\":\"users\"}]}", .status = .ok, .contains = "\"included\":{\"users\":{\"u1\":" },
        .{ .handler = batchGet, .target = "/x", .body = "{\"ids\":[\"p1\"],\"include\":[{\"field\":\"authorId\",\"from\":\"bad name\"}]}", .status = .bad_request, .contains = "invalid_collection" },
    };
    for (cases) |case| {
        var ctx = Context.init(testing.allocator, services, Request.init(.GET, case.target, "/x", case.body, &.{}));
        defer ctx.deinit();
        try ctx.setParams(&params);
        try case.handler(&ctx);
        testing.expectEqual(case.status, ctx.res.status) catch |err| {
            std.debug.print("{s} {s}: {s}\n", .{ case.target, case.body, ctx.res.body });
            return err;
        };
        testing.expect(std.mem.find(u8, ctx.res.body, case.contains) != null) catch |err| {
            std.debug.print("{s} {s}: {s}\n", .{ case.target, case.body, ctx.res.body });
            return err;
        };
    }
}

test "links: declared over HTTP, a restricted delete is 409 naming the referring document" {
    const testing = std.testing;
    const service_test = @import("../../functions/service_test.zig");
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    const store = try fixture.service.documentStore("acme", true);
    _ = try documents.write(store, .{ .create = .{ .collection = "users", .id = "u1", .data = "{}" } }, .{});
    _ = try documents.write(store, .{ .create = .{ .collection = "posts", .id = "p1", .data = "{\"authorId\":\"u1\"}" } }, .{});

    var services: @import("../../../lib/http/services.zig").Services = undefined;
    services.functions = fixture.service;
    const Request = @import("../../../lib/http/request.zig").Request;
    const Case = struct { handler: *const fn (*Context) anyerror!void, method: @import("../../../lib/http/request.zig").Method = .GET, collection: []const u8, field_or_id: []const u8, target: []const u8 = "/x", body: []const u8 = "", status: response_mod.Status, contains: []const u8 };
    const cases = [_]Case{
        .{ .handler = ensureLink, .collection = "posts", .field_or_id = "authorId", .body = "{\"target\":\"users\",\"onDelete\":\"restrict\"}", .status = .ok, .contains = "\"onDelete\":\"restrict\"" },
        .{ .handler = ensureLink, .collection = "posts", .field_or_id = "x", .body = "{\"target\":\"users\",\"onDelete\":\"setDefault\"}", .status = .bad_request, .contains = "invalid_body" },
        .{ .handler = ensureLink, .collection = "comments", .field_or_id = "postId", .body = "{\"target\":\"posts\",\"onDelete\":\"cascade\"}", .status = .ok, .contains = "\"onDelete\":\"cascade\"" },
        .{ .handler = ensureLink, .collection = "likes", .field_or_id = "commentId", .body = "{\"target\":\"comments\",\"onDelete\":\"restrict\"}", .status = .conflict, .contains = "link_conflict" },
        .{ .handler = ensureLink, .collection = "posts", .field_or_id = "tagIds", .body = "{\"target\":\"tags\",\"onDelete\":\"nullify\"}", .status = .ok, .contains = "\"onDelete\":\"nullify\"" },
        .{ .handler = ensureLink, .collection = "posts", .field_or_id = "x", .body = "{\"target\":\"bad name\"}", .status = .bad_request, .contains = "invalid_collection" },
        .{ .handler = listLinks, .collection = "posts", .field_or_id = "", .status = .ok, .contains = "\"links\":[{\"field\":\"authorId\",\"target\":\"users\",\"onDelete\":\"restrict\"},{\"field\":\"tagIds\",\"target\":\"tags\",\"onDelete\":\"nullify\"}]" },
        .{ .handler = listIndexes, .collection = "posts", .field_or_id = "", .status = .ok, .contains = "\"fields\":[\"authorId\",\"tagIds\"]" },
        .{ .handler = delete, .collection = "users", .field_or_id = "u1", .status = .conflict, .contains = "\"error\":\"referenced\",\"message\":\"posts p1 refers to it in authorId (onDelete restrict)\"" },
        .{ .handler = get, .collection = "posts", .field_or_id = "p1", .target = "/x?include=authorId", .status = .ok, .contains = "\"included\":{\"users\":{\"u1\":" },
        .{ .handler = query, .collection = "posts", .field_or_id = "", .body = "{\"include\":[{\"field\":\"nothing\"}]}", .status = .bad_request, .contains = "unknown_link" },
        .{ .handler = dropLink, .collection = "posts", .field_or_id = "authorId", .status = .no_content, .contains = "" },
        .{ .handler = dropLink, .collection = "posts", .field_or_id = "authorId", .status = .not_found, .contains = "no such link" },
        .{ .handler = delete, .collection = "users", .field_or_id = "u1", .status = .no_content, .contains = "" },
    };
    for (cases) |case| {
        var ctx = Context.init(testing.allocator, services, Request.init(case.method, case.target, "/x", case.body, &.{}));
        defer ctx.deinit();
        try ctx.setParams(&.{ .{ .name = "tenant", .value = "acme" }, .{ .name = "collection", .value = case.collection }, .{ .name = "field", .value = case.field_or_id }, .{ .name = "id", .value = case.field_or_id } });
        try case.handler(&ctx);
        testing.expectEqual(case.status, ctx.res.status) catch |err| {
            std.debug.print("{s}/{s}: {s}\n", .{ case.collection, case.field_or_id, ctx.res.body });
            return err;
        };
        testing.expect(std.mem.find(u8, ctx.res.body, case.contains) != null) catch |err| {
            std.debug.print("{s}/{s}: {s}\n", .{ case.collection, case.field_or_id, ctx.res.body });
            return err;
        };
    }
}

test "link actions over HTTP: dead batches listed, queued again by id or all" {
    const testing = std.testing;
    const service_test = @import("../../functions/service_test.zig");
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();
    const store = try fixture.service.documentStore("acme", true);
    {
        var locked = try store.lockConnection();
        defer locked.release();
        // Dead batches for documents that are not referenced: queued again,
        // they finish at once.
        try locked.conn.exec("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, attempts, state, available_at_ms, created_at_ms, last_error) VALUES " ++
            "('acme', 'on-delete:1', 'links:on-delete', 'on-delete', 'posts/p1', CAST('{\"collection\":\"posts\",\"id\":\"p1\",\"seq\":1,\"part\":2}' AS BLOB), 5, 'dead', 0, 0, 'database is locked')," ++
            "('acme', 'on-delete:2', 'links:on-delete', 'on-delete', 'posts/p2', CAST('not json' AS BLOB), 1, 'dead', 0, 1, NULL);");
    }
    var services: @import("../../../lib/http/services.zig").Services = undefined;
    services.functions = fixture.service;
    const Request = @import("../../../lib/http/request.zig").Request;
    const Case = struct { handler: *const fn (*Context) anyerror!void, body: []const u8 = "", status: response_mod.Status, contains: []const u8 };
    const cases = [_]Case{
        .{ .handler = listDeadLinkActions, .status = .ok, .contains = "{\"dead\":[{\"eventId\":\"on-delete:1\",\"collection\":\"posts\",\"id\":\"p1\",\"part\":2,\"attempts\":5,\"createdAtMs\":0,\"lastError\":\"database is locked\"},{\"eventId\":\"on-delete:2\",\"collection\":null,\"id\":null,\"part\":null,\"attempts\":1,\"createdAtMs\":1,\"lastError\":null}]}" },
        .{ .handler = requeueLinkActions, .body = "{\"eventIds\":[]}", .status = .bad_request, .contains = "invalid_body" },
        .{ .handler = requeueLinkActions, .body = "{\"eventIds\":\"x\"}", .status = .bad_request, .contains = "invalid_body" },
        .{ .handler = requeueLinkActions, .body = "{\"eventIds\":[\"on-delete:1\",\"unknown\"]}", .status = .ok, .contains = "{\"requeued\":1}" },
        // The other one. Its payload does not parse, so the relay will
        // dead-letter it again; the count right after that would race.
        .{ .handler = requeueLinkActions, .body = "", .status = .ok, .contains = "{\"requeued\":1}" },
    };
    for (cases) |case| {
        var ctx = Context.init(testing.allocator, services, Request.init(.POST, "/x", "/x", case.body, &.{}));
        defer ctx.deinit();
        try ctx.setParams(&.{.{ .name = "tenant", .value = "acme" }});
        try case.handler(&ctx);
        testing.expectEqual(case.status, ctx.res.status) catch |err| {
            std.debug.print("{s}\n", .{ctx.res.body});
            return err;
        };
        testing.expect(std.mem.find(u8, ctx.res.body, case.contains) != null) catch |err| {
            std.debug.print("{s}\n", .{ctx.res.body});
            return err;
        };
    }
    var ctx = Context.init(testing.allocator, services, Request.init(.GET, "/x", "/x", "", &.{}));
    defer ctx.deinit();
    try ctx.setParams(&.{.{ .name = "tenant", .value = "nobody" }});
    try listDeadLinkActions(&ctx);
    try testing.expectEqual(response_mod.Status.not_found, ctx.res.status);
}
