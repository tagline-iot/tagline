//! Retained uplink projection and RPC service scaffolding.
//! OCaml `lib/lns_rpc/uplink_service.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Db = @import("../../../lib/db/lns_storage.zig").Db;
const DbQuery = @import("../../../lib/db/lns_storage/query.zig");
const domain = @import("../domain.zig");
const Store = @import("../store.zig");
const Traffic = @import("traffic.zig").Traffic;
const TrafficRead = @import("traffic_read.zig");
const Cursor = @import("traffic_cursor.zig").TrafficCursor;
const Timestamp = @import("timestamp.zig");
const ApiError = @import("api_error.zig").ApiError;
const ApiErrors = @import("api_error.zig");
const Authenticator = @import("authenticator.zig").Authenticator;
const Common = @import("common.zig").Common;
const Request = @import("request.zig");
const RequestContext = @import("request_context.zig");
const ServiceEnv = @import("service_env.zig").ServiceEnv;
const StoreCall = @import("store_call.zig").StoreCall;
const Result = @import("../../../lib/result.zig").Result;
const Thrift = @import("../../../lib/thrift/wire.zig");

const stream = "uplinks";
const select_frames = "SELECT id, dev_eui, activation_id, correlation_id, dev_addr, fcnt_up, fport, confirmed, phy_payload, application_payload, received_at FROM uplink_frames WHERE tenant_id = ? ";
fn columnInt32(rows: *const Db.Rows, index: usize) i32 { return @intCast(rows.columnInt(index)); }

fn receptionRows(db: *Db, arena: Allocator, tenant: []const u8, id: i64) anyerror![]const Traffic.UplinkReception {
    var rows = try db.query("SELECT gateway_eui, concentrator_tmst, frequency_hz, data_rate, rssi, snr, received_at, station_xtime, station_rctx FROM uplink_receptions WHERE tenant_id = ? AND uplink_id = ? ORDER BY snr DESC, rssi DESC, received_at, gateway_eui", &.{ Db.text(tenant), Db.int(id) });
    defer rows.deinit();
    var out: std.ArrayList(Traffic.UplinkReception) = .empty;
    while (try rows.next()) {
        const received = TrafficRead.timestamp(db, rows.columnText(6)) catch return error.StorageFailed;
        try out.append(arena, .{
            .gateway_eui = try arena.dupe(u8, rows.columnText(0)),
            .concentrator_tmst = TrafficRead.optional(i64, &rows, 1, Db.Rows.columnInt),
            .frequency_hz = rows.columnInt(2),
            .data_rate = try arena.dupe(u8, rows.columnText(3)),
            .coding_rate = null,
            .channel = null,
            .rssi = if (TrafficRead.optional(f64, &rows, 4, Db.Rows.columnDouble)) |v| TrafficRead.rssi(v) else null,
            .snr = TrafficRead.optional(f64, &rows, 5, Db.Rows.columnDouble),
            .received_at = received,
            .station_xtime = TrafficRead.optional(i64, &rows, 7, Db.Rows.columnInt),
            .station_rctx = TrafficRead.optional(i64, &rows, 8, Db.Rows.columnInt),
        });
    }
    return out.items;
}

fn project(db: *Db, arena: Allocator, tenant: []const u8, rows: *const Db.Rows) anyerror!Traffic.Uplink {
    const id = rows.columnInt(0);
    const received = TrafficRead.timestamp(db, rows.columnText(10)) catch return error.StorageFailed;
    const address = domain.DevAddr.ofInt64(rows.columnInt(4)) catch return error.StorageFailed;
    const dev_addr = address.toString();
    const confirmed = rows.columnInt(7) != 0;
    const receptions = try receptionRows(db, arena, tenant, id);
    return .{
        .id = try std.fmt.allocPrint(arena, "{d}", .{id}),
        .tenant_id = try arena.dupe(u8, tenant),
        .dev_eui = try arena.dupe(u8, rows.columnText(1)),
        .activation_id = try std.fmt.allocPrint(arena, "{d}", .{rows.columnInt(2)}),
        .correlation_id = try std.fmt.allocPrint(arena, "{d}", .{rows.columnInt(3)}),
        .dev_addr = try arena.dupe(u8, &dev_addr),
        .mtype = if (confirmed) .CONFIRMED_DATA_UP else .UNCONFIRMED_DATA_UP,
        .fcnt_up = rows.columnInt(5),
        .fport = TrafficRead.optional(i32, rows, 6, columnInt32),
        .confirmed = confirmed,
        .phy_payload = try arena.dupe(u8, rows.columnBlob(8)),
        .application_payload = if (rows.isNull(9)) null else try arena.dupe(u8, rows.columnBlob(9)),
        .received_at = received,
        .receptions = receptions,
        .payload_decode = null,
    };
}

pub const Read = struct {
    pub fn one(db: *Db, arena: Allocator, tenant: []const u8, id: i64) anyerror!?Traffic.Uplink {
        var rows = try db.query(select_frames ++ "AND id = ?", &.{ Db.text(tenant), Db.int(id) });
        defer rows.deinit();
        if (!try rows.next()) return null;
        const result = try project(db, arena, tenant, &rows);
        if (try rows.next()) return error.Corrupt;
        return result;
    }

    pub fn page(db: *Db, arena: Allocator, cursors: *const Cursor, tenant_id: domain.TenantId, request: ?@import("common.zig").Common.PageRequest) anyerror!Result(Cursor.Finished(Traffic.Uplink), ApiError) {
        const tenant = tenant_id.toString();
        const parsed = try cursors.page(arena, stream, tenant, request);
        if (parsed == .err) return .{ .err = parsed.err };
        const position = parsed.ok.position;
        const args = [_]Db.Data{ Db.text(tenant), if (position) |p| Db.text(p.time) else .null, if (position) |p| Db.text(p.time) else .null, if (position) |p| Db.text(p.id) else .null, Db.int(@intCast(parsed.ok.limit + 1)) };
        const reader = struct {
            db: *Db,
            tenant: []const u8,
            pub fn read(self: @This(), allocator: Allocator, rows: *const Db.Rows) DbQuery.Fault!Cursor.Row(Traffic.Uplink) {
                const time = try allocator.dupe(u8, rows.columnText(10));
                const id = try std.fmt.allocPrint(allocator, "{d}", .{rows.columnInt(0)});
                return .{ .time = time, .id = id, .item = project(self.db, allocator, self.tenant, rows) catch return DbQuery.storageFail(self.db, "invalid uplink row") };
            }
        }{ .db = db, .tenant = tenant };
        const rows = DbQuery.collect(Cursor.Row(Traffic.Uplink), arena, db, select_frames ++ "AND (? IS NULL OR (received_at, id) < (?, CAST(? AS INTEGER))) ORDER BY received_at DESC, id DESC LIMIT ?", &args, reader) catch return .{ .err = .{ .unavailable = .storage_unavailable } };
        const finished = try cursors.finish(Traffic.Uplink, arena, stream, tenant, parsed.ok.limit, rows);
        return .{ .ok = finished };
    }
};

const Method = enum { list, get };
const Response = union(enum) { page: Traffic.UplinkPage, uplink: Traffic.Uplink };
const Declared = union(enum) {
    unauthenticated: Common.Unauthenticated,
    denied: Common.PermissionDenied,
    invalid: Common.InvalidArgument,
    not_found: Common.NotFound,
    overloaded: Common.Overloaded,
    unavailable: Common.Unavailable,
};

pub const Service = struct {
    allocator: Allocator,
    request_env: *Request.Env,
    services: *ServiceEnv,
    authenticator: *Authenticator,
    cursors: *Cursor,

    pub fn init(allocator: Allocator, request_env: *Request.Env, services: *ServiceEnv, authenticator: *Authenticator, cursors: *Cursor) Service {
        return .{ .allocator = allocator, .request_env = request_env, .services = services, .authenticator = authenticator, .cursors = cursors };
    }
    pub fn handler(self: *Service) Handler { return .{ .service = self }; }
};

pub const Handler = struct {
    service: *Service,
    pub fn listUplinks(self: *Handler, reply: anytype, args: Traffic.UplinkService.listUplinks_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .list) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.page) |page| state.page = .{ .limit = page.limit, .cursor = if (page.cursor) |c| state.arena().dupe(u8, c) catch return state.immediateFail(error.OutOfMemory) else null };
        state.begin();
    }
    pub fn getUplink(self: *Handler, reply: anytype, args: Traffic.UplinkService.getUplink_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .get) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.uplink_id) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
        state.begin();
    }
};

fn allocateState(comptime Call: type, service: *Service, responder: Thrift.Rpc.Responder(Call), method: Method) Allocator.Error!*CallState(Call) {
    const state = try service.allocator.create(CallState(Call));
    state.* = .{ .service = service, .responder = responder, .method = method, .arena_state = std.heap.ArenaAllocator.init(service.allocator) };
    return state;
}

fn CallState(comptime Call: type) type {
    return struct {
        const Self = @This();
        const Operation = Request.Operation(*Self, Response, Declared);
        const StoreResult = Result(Response, ApiError);
        const StoreOperation = StoreCall.Operation(*Self, StoreResult, Store.Management.Error);
        service: *Service,
        responder: Thrift.Rpc.Responder(Call),
        method: Method,
        arena_state: std.heap.ArenaAllocator,
        operation: Operation = undefined,
        storage: StoreOperation = undefined,
        request_context: ?*const Common.RequestContext = null,
        page: ?Common.PageRequest = null,
        raw_id: ?[]const u8 = null,
        id: ?i64 = null,
        authorized: ?RequestContext.Authorized = null,
        handler_done: ?Operation.HandlerDone = null,
        auth_pending: bool = true,
        store_pending: bool = false,
        completed: bool = false,

        fn arena(self: *Self) Allocator { return self.arena_state.allocator(); }
        fn copyRequest(self: *Self, context: ?*const Common.RequestContext) Allocator.Error!void {
            const source = context orelse return;
            const copy = try self.arena().create(Common.RequestContext);
            copy.* = .{ .api_key = try self.arena().dupe(u8, source.api_key), .request_id = if (source.request_id) |v| try self.arena().dupe(u8, v) else null, .idempotency_key = if (source.idempotency_key) |v| try self.arena().dupe(u8, v) else null, .acting_tenant_id = if (source.acting_tenant_id) |v| try self.arena().dupe(u8, v) else null, .traceparent = if (source.traceparent) |v| try self.arena().dupe(u8, v) else null, .tracestate = if (source.tracestate) |v| try self.arena().dupe(u8, v) else null };
            self.request_context = copy;
        }
        fn begin(self: *Self) void {
            self.operation.start(self.service.request_env, self, self.arena(), .tenant_scoped, .uplinks_read, Request.connectionLimiter(self.responder.call.connection_context), null, self.request_context, .{ .context = self, .call = authRetired }, runAfterAuth, requestDone) catch self.immediateFail(error.InvalidArgument);
        }
        fn isActive(self: *Self) bool { const call = self.responder.call; return call.generation == self.responder.generation and !call.cancel.canceled and !call.done; }
        fn authRetired(raw: *anyopaque) void { const self: *Self = @ptrCast(@alignCast(raw)); self.auth_pending = false; self.maybeDestroy(); }
        fn runAfterAuth(raw: *Self, authorized: RequestContext.Authorized, done: Operation.HandlerDone) void {
            raw.handler_done = done;
            raw.authorized = authorized;
            if (raw.method == .list) {
                const parsed = raw.service.cursors.page(raw.arena(), stream, authorized.tenant.toString(), raw.page) catch return raw.immediateFail(error.OutOfMemory);
                if (parsed == .err) return raw.finishApi(parsed.err);
            } else {
                const value = raw.raw_id orelse return raw.finishApi(ApiError.invalidArg("uplink_id", "missing"));
                if (value.len == 0) return raw.finishApi(ApiError.invalidArg("uplink_id", "malformed"));
                for (value) |c| if (c < '0' or c > '9') return raw.finishApi(ApiError.invalidArg("uplink_id", "malformed"));
                const parsed_id = std.fmt.parseInt(i64, value, 10) catch return raw.finishApi(ApiError.invalidArg("uplink_id", "malformed"));
                if (parsed_id <= 0 or !std.mem.eql(u8, value, std.fmt.allocPrint(raw.arena(), "{d}", .{parsed_id}) catch return raw.immediateFail(error.OutOfMemory))) return raw.finishApi(.{ .not_found = .{ .resource = "uplink", .id = value } });
                raw.id = parsed_id;
            }
            raw.startStore();
        }
        fn startStore(self: *Self) void {
            self.storage = .{ .context = self, .operation = storageRun, .map_job_error = mapStoreError, .done = storageDone };
            self.store_pending = true;
            if (self.storage.start(&self.service.services.store, .read, self.authorized.?.trace)) |err| { self.store_pending = false; self.finishApi(err); }
        }
        fn storageRun(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            if (self.method == .get) {
                const result = Read.one(db, self.arena(), self.authorized.?.tenant.toString(), self.id.?) catch return error.StorageFailed;
                return .{ .ok = if (result) |uplink| .{ .ok = .{ .uplink = uplink } } else .{ .err = .{ .not_found = .{ .resource = "uplink", .id = self.raw_id.? } } } };
            }
            const result = Read.page(db, self.arena(), self.service.cursors, self.authorized.?.tenant, self.page) catch return error.StorageFailed;
            return .{ .ok = switch (result) { .ok => |page| .{ .ok = .{ .page = .{ .uplinks = page.items, .next_cursor = page.next_cursor } } }, .err => |err| .{ .err = err } } };
        }
        fn mapStoreError(err: Store.Management.Error) ApiError { return ApiErrors.ofManagement(.{ .resource = "uplink", .id = "", .field = "uplink" }, err); }
        fn storageDone(raw: *Self, result: anyerror!Result(StoreResult, ApiError)) void {
            raw.store_pending = false;
            const outer = result catch { raw.finishApi(.{ .unavailable = .storage_unavailable }); raw.maybeDestroy(); return; };
            switch (outer) { .err => |err| raw.finishApi(err), .ok => switch (outer.ok) { .err => |err| raw.finishApi(err), .ok => |response| raw.finishOk(response) } }
            raw.maybeDestroy();
        }
        fn requestDone(self: *Self, outcome: Request.Outcome(Response, Declared)) void {
            if (self.completed) return;
            self.completed = true;
            if (self.isActive()) switch (outcome) { .ok => |v| self.sendResponse(v), .declared => |v| self.sendDeclared(v), .failed => |request_id| self.responder.internalError(request_id) };
            self.maybeDestroy();
        }
        fn finishApi(self: *Self, err: ApiError) void { if (!self.operation.finished) self.handler_done.?(&self.operation, .{ .err = err }); }
        fn finishOk(self: *Self, value: Response) void { if (!self.operation.finished) self.handler_done.?(&self.operation, .{ .ok = value }); }
        fn sendResponse(self: *Self, value: Response) void {
            if (self.method == .list) { var reply: Traffic.UplinkService.AsyncDispatcher(Handler, Call).listUplinks_reply = .{ .responder = self.responder }; reply.ok(value.page); }
            else { var reply: Traffic.UplinkService.AsyncDispatcher(Handler, Call).getUplink_reply = .{ .responder = self.responder }; reply.ok(value.uplink); }
        }
        fn sendDeclared(self: *Self, failure: Declared) void {
            if (self.method == .list) { const e = translate(Traffic.UplinkService.listUplinks_exception, failure) orelse return self.responder.fail(error.RequestFailed); var reply: Traffic.UplinkService.AsyncDispatcher(Handler, Call).listUplinks_reply = .{ .responder = self.responder }; reply.declared(e); }
            else { const e = translate(Traffic.UplinkService.getUplink_exception, failure) orelse return self.responder.fail(error.RequestFailed); var reply: Traffic.UplinkService.AsyncDispatcher(Handler, Call).getUplink_reply = .{ .responder = self.responder }; reply.declared(e); }
        }
        fn immediateFail(self: *Self, err: anyerror) void { self.auth_pending = false; if (!self.completed) { self.completed = true; if (self.isActive()) self.responder.fail(err); } self.maybeDestroy(); }
        fn maybeDestroy(self: *Self) void { if (!self.completed or self.auth_pending or self.store_pending) return; self.arena_state.deinit(); self.service.allocator.destroy(self); }
    };
}

fn translate(comptime Exc: type, failure: Declared) ?Exc { return switch (failure) { .unauthenticated => |v| make(Exc, "unauthenticated", v), .denied => |v| make(Exc, "denied", v), .invalid => |v| make(Exc, "invalid", v), .not_found => |v| make(Exc, "not_found", v), .overloaded => |v| make(Exc, "overloaded", v), .unavailable => |v| make(Exc, "unavailable", v) }; }
fn make(comptime Exc: type, comptime field: []const u8, value: anytype) ?Exc { if (!@hasField(Exc, field)) return null; return @unionInit(Exc, field, value); }

// PORT STATUS
// source: lib/lns_rpc/uplink_service.ml (+ .mli)
// status: projection, cursor reads, and async Thrift handlers ported.
