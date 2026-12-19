//! Application event polling and the tenant audit log.
//! OCaml `lib/lns_rpc/event_service.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const AsyncCore = @import("../../../lib/async/async_core.zig");
const Db = @import("../../../lib/db/lns_storage/db.zig");
const DbQuery = @import("../../../lib/db/lns_storage/query.zig");
const domain = @import("../domain.zig");
const Store = @import("../store.zig");
const ApiErrors = @import("api_error.zig");
const ApiError = ApiErrors.ApiError;
const Authenticator = @import("authenticator.zig").Authenticator;
const Common = @import("common.zig").Common;
const Request = @import("request.zig");
const RequestContext = @import("request_context.zig");
const ServiceEnv = @import("service_env.zig").ServiceEnv;
const StoreCallModule = @import("store_call.zig");
const StoreCall = StoreCallModule.StoreCall;
const Traffic = @import("traffic.zig").Traffic;
const TrafficRead = @import("traffic_read.zig");
const Cursor = @import("traffic_cursor.zig").TrafficCursor;
const Timestamp = @import("timestamp.zig");
const Result = @import("../../../lib/result.zig").Result;
const Thrift = @import("../../../lib/thrift/wire.zig");

const poll_stream = "application-events";
const audit_stream = "audit-events";

fn jsonField(object: std.json.ObjectMap, name: []const u8) ?std.json.Value {
    return object.get(name);
}
fn jsonObject(object: std.json.ObjectMap, name: []const u8) ?std.json.ObjectMap {
    const value = jsonField(object, name) orelse return null;
    return if (value == .object) value.object else null;
}
fn jsonString(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = jsonField(object, name) orelse return null;
    return if (value == .string) value.string else null;
}
fn jsonInt(object: std.json.ObjectMap, name: []const u8) ?i64 {
    const value = jsonField(object, name) orelse return null;
    return switch (value) {
        .integer => |n| n,
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch null,
        else => null,
    };
}
fn jsonNumber(value: std.json.Value) ?f64 {
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}
fn decodeBase64(arena: Allocator, encoded: []const u8) Allocator.Error![]const u8 {
    const size = std.base64.standard.Decoder.calcSizeForSlice(encoded) catch return error.OutOfMemory;
    const out = try arena.alloc(u8, size);
    std.base64.standard.Decoder.decode(out, encoded) catch return error.OutOfMemory;
    return out;
}
fn eventOptionalInt(db: *Db, object: std.json.ObjectMap, name: []const u8) DbQuery.Fault!?i64 {
    const value = jsonField(object, name) orelse return null;
    if (value == .null) return null;
    return switch (value) {
        .integer => |n| n,
        .number_string => |text| std.fmt.parseInt(i64, text, 10) catch DbQuery.storageFail(db, "invalid application event JSON"),
        else => DbQuery.storageFail(db, "invalid application event JSON"),
    };
}
fn eventOptionalString(db: *Db, object: std.json.ObjectMap, name: []const u8) DbQuery.Fault!?[]const u8 {
    const value = jsonField(object, name) orelse return null;
    if (value == .null) return null;
    return if (value == .string) value.string else DbQuery.storageFail(db, "invalid application event JSON");
}
fn auditResult(value: []const u8) ?Traffic.AuditResult {
    if (std.mem.eql(u8, value, "success")) return .SUCCESS;
    if (std.mem.eql(u8, value, "denied")) return .DENIED;
    if (std.mem.eql(u8, value, "invalid")) return .INVALID;
    if (std.mem.eql(u8, value, "conflict")) return .CONFLICT;
    if (std.mem.eql(u8, value, "failed")) return .FAILED;
    return .UNKNOWN;
}

/// Single-event-loop waiter registry. A poller slot is held only while a
/// long-poll request is waiting; ready reads do not consume a slot.
pub const Pollers = struct {
    pub const Waiter = struct {
        tenant: []const u8 = "",
        context: ?*anyopaque = null,
        wake: ?*const fn (?*anyopaque) void = null,
        next: ?*Waiter = null,
        registered: bool = false,
    };

    max_per_tenant: usize,
    retry_after_ms: i64,
    waiters: ?*Waiter = null,

    pub fn init(max_per_tenant: usize, retry_after_ms: i64) error{InvalidArgument}!Pollers {
        if (max_per_tenant == 0 or retry_after_ms < 0) return error.InvalidArgument;
        return .{ .max_per_tenant = max_per_tenant, .retry_after_ms = retry_after_ms };
    }

    fn register(self: *Pollers, waiter: *Waiter, tenant: []const u8, context: ?*anyopaque, wake: *const fn (?*anyopaque) void) bool {
        var count: usize = 0;
        var current = self.waiters;
        while (current) |entry| : (current = entry.next) if (std.mem.eql(u8, entry.tenant, tenant)) {
            count += 1;
        };
        if (count >= self.max_per_tenant) return false;
        waiter.* = .{ .tenant = tenant, .context = context, .wake = wake, .next = self.waiters, .registered = true };
        self.waiters = waiter;
        return true;
    }

    fn unregister(self: *Pollers, waiter: *Waiter) void {
        if (!waiter.registered) return;
        var link = &self.waiters;
        while (link.*) |entry| {
            if (entry == waiter) {
                link.* = entry.next;
                break;
            }
            link = &entry.next;
        }
        waiter.registered = false;
        waiter.next = null;
    }

    /// Call after committing application events for a tenant.
    pub fn eventsCommitted(self: *Pollers, tenant: domain.TenantId) void {
        const name = tenant.toString();
        var current = self.waiters;
        while (current) |entry| {
            const next = entry.next;
            if (std.mem.eql(u8, entry.tenant, name)) entry.wake.?(entry.context);
            current = next;
        }
    }
};

pub const Service = struct {
    allocator: Allocator,
    request_env: *Request.Env,
    services: *ServiceEnv,
    authenticator: *Authenticator,
    cursors: *Cursor,
    pollers: *Pollers,

    pub fn init(allocator: Allocator, request_env: *Request.Env, services: *ServiceEnv, authenticator: *Authenticator, cursors: *Cursor, pollers: *Pollers) Service {
        return .{ .allocator = allocator, .request_env = request_env, .services = services, .authenticator = authenticator, .cursors = cursors, .pollers = pollers };
    }
    pub fn handler(self: *Service) Handler {
        return .{ .service = self };
    }
    pub fn eventsCommitted(self: *Service, tenant: domain.TenantId) void {
        self.pollers.eventsCommitted(tenant);
    }
};

pub const Handler = struct {
    service: *Service,

    pub fn poll(self: *Handler, reply: anytype, args: Traffic.EventService.poll_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .poll) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.after_cursor_input = if (args.after_cursor) |v| state.arena().dupe(u8, v) catch return state.immediateFail(error.OutOfMemory) else null;
        state.max_events_input = args.max_events;
        state.wait_ms_input = args.wait_ms;
        state.begin();
    }

    pub fn listEvents(self: *Handler, reply: anytype, args: Traffic.EventService.listEvents_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .list_audit) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.page) |page| state.page = .{ .limit = page.limit, .cursor = if (page.cursor) |c| state.arena().dupe(u8, c) catch return state.immediateFail(error.OutOfMemory) else null };
        state.begin();
    }
};

const Method = enum { poll, list_audit };
const Response = union(enum) { batch: Traffic.EventBatch, audit_page: Traffic.AuditEventPage };
const Declared = union(enum) {
    unauthenticated: Common.Unauthenticated,
    denied: Common.PermissionDenied,
    invalid: Common.InvalidArgument,
    overloaded: Common.Overloaded,
    unavailable: Common.Unavailable,
};

fn allocateState(comptime Call: type, service: *Service, responder: Thrift.Rpc.Responder(Call), method: Method) Allocator.Error!*CallState(Call) {
    const state = try service.allocator.create(CallState(Call));
    state.* = .{ .service = service, .responder = responder, .method = method, .arena_state = std.heap.ArenaAllocator.init(service.allocator) };
    return state;
}

const PollStage = enum { initial, recheck };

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
        after_cursor_input: ?[]const u8 = null,
        max_events_input: ?i32 = null,
        wait_ms_input: ?i32 = null,
        after_cursor: []const u8 = "",
        after_sequence: i64 = 0,
        limit: usize = 0,
        wait_ms: i32 = 0,
        poll_stage: PollStage = .initial,
        waiter: Pollers.Waiter = .{},
        timer: AsyncCore.Clock.Timer = .{ .task = .{ .run = timerFired } },
        waiting: bool = false,
        wake_pending: bool = false,
        timed_out: bool = false,
        auth_pending: bool = true,
        store_pending: bool = false,
        completed: bool = false,
        handler_done: ?*const fn (*Operation, anyerror!Result(Response, ApiError)) void = null,
        authorized: ?RequestContext.Authorized = null,

        fn arena(self: *Self) Allocator {
            return self.arena_state.allocator();
        }
        fn copyRequest(self: *Self, context: ?*const Common.RequestContext) Allocator.Error!void {
            const source = context orelse return;
            const copy = try self.arena().create(Common.RequestContext);
            copy.* = .{
                .api_key = try self.arena().dupe(u8, source.api_key),
                .request_id = if (source.request_id) |v| try self.arena().dupe(u8, v) else null,
                .idempotency_key = if (source.idempotency_key) |v| try self.arena().dupe(u8, v) else null,
                .acting_tenant_id = if (source.acting_tenant_id) |v| try self.arena().dupe(u8, v) else null,
                .traceparent = if (source.traceparent) |v| try self.arena().dupe(u8, v) else null,
                .tracestate = if (source.tracestate) |v| try self.arena().dupe(u8, v) else null,
            };
            self.request_context = copy;
        }
        fn begin(self: *Self) void {
            self.operation.start(self.service.request_env, self, self.arena(), .tenant_scoped, .events_read, Request.connectionLimiter(self.responder.call.connection_context), if (self.method == .poll) 40 else null, self.request_context, .{ .context = self, .call = authRetired }, runAfterAuth, requestDone) catch self.immediateFail(error.InvalidArgument);
        }
        fn isActive(self: *Self) bool {
            const call = self.responder.call;
            return call.generation == self.responder.generation and !call.cancel.canceled and !call.done;
        }
        fn authRetired(raw: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.auth_pending = false;
            self.maybeDestroy();
        }
        fn runAfterAuth(raw: *Self, authorized: RequestContext.Authorized, done: Operation.HandlerDone) void {
            raw.handler_done = done;
            raw.authorized = authorized;
            switch (raw.method) {
                .poll => raw.startPoll(),
                .list_audit => raw.startAuditList(),
            }
        }
        fn startPoll(self: *Self) void {
            self.after_cursor = self.after_cursor_input orelse return self.finishApi(ApiError.invalidArg("after_cursor", "missing"));
            if (self.after_cursor.len > 512) return self.finishApi(ApiError.invalidArg("after_cursor", "malformed"));
            if (self.after_cursor.len == 0) {
                self.after_sequence = 0;
            } else {
                const decoded = self.service.cursors.decode(self.arena(), poll_stream, self.authorized.?.tenant.toString(), "after_cursor", self.after_cursor) catch return self.immediateFail(error.OutOfMemory);
                if (decoded == .err) return self.finishApi(decoded.err);
                self.after_sequence = std.fmt.parseInt(i64, decoded.ok, 10) catch return self.finishApi(ApiError.invalidArg("after_cursor", "malformed"));
                if (self.after_sequence <= 0) return self.finishApi(ApiError.invalidArg("after_cursor", "malformed"));
            }
            const max_events = self.max_events_input orelse return self.finishApi(ApiError.invalidArg("max_events", "missing"));
            if (max_events < 1 or max_events > 100) return self.finishApi(ApiError.invalidArg("max_events", "out_of_range"));
            self.limit = @intCast(max_events);
            self.wait_ms = self.wait_ms_input orelse return self.finishApi(ApiError.invalidArg("wait_ms", "missing"));
            if (self.wait_ms < 0 or self.wait_ms > 30_000) return self.finishApi(ApiError.invalidArg("wait_ms", "out_of_range"));
            self.startStore();
        }
        fn startAuditList(self: *Self) void {
            const page = self.service.cursors.page(self.arena(), audit_stream, self.authorized.?.tenant.toString(), if (self.page) |p| p else null) catch return self.immediateFail(error.OutOfMemory);
            if (page == .err) return self.finishApi(page.err);
            self.startStore();
        }
        fn startStore(self: *Self) void {
            self.storage = .{ .context = self, .operation = storageRun, .map_job_error = mapStoreError, .done = storageDone };
            self.store_pending = true;
            if (self.storage.start(&self.service.services.store, .read, self.authorized.?.trace)) |err| {
                self.store_pending = false;
                self.finishApi(err);
            }
        }
        fn storageRun(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            return switch (self.method) {
                .poll => self.readBatch(db),
                .list_audit => self.readAuditList(db),
            };
        }
        fn readBatch(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const rows = DbQuery.collect(EventRow, self.arena(), db, "SELECT seq.last_sequence, e.sequence, e.application_id, e.event_type, e.payload_json, e.correlation_id, e.created_at FROM application_event_sequences seq LEFT JOIN application_events e ON e.tenant_id = seq.tenant_id AND e.sequence > ? WHERE seq.tenant_id = ? ORDER BY e.sequence LIMIT ?", &.{ Db.int(self.after_sequence), Db.text(self.authorized.?.tenant.toString()), Db.int(@intCast(self.limit)) }, EventReader{ .self = self }) catch return .{ .ok = .{ .err = .{ .unavailable = .storage_unavailable } } };
            var truncated = false;
            if (rows.len > 0) {
                if (rows[0].sequence) |first| truncated = first - self.after_sequence > 1 else truncated = rows[0].high_water > self.after_sequence;
            }
            const events = try self.arena().alloc(Traffic.Event, rows.len);
            var count: usize = 0;
            for (rows) |row| if (row.event) |event| {
                events[count] = event;
                count += 1;
            };
            var next = self.after_cursor;
            if (count > 0) next = events[count - 1].cursor;
            return .{ .ok = .{ .ok = .{ .batch = .{ .events = events[0..count], .next_cursor = next, .truncated = truncated } } } };
        }
        fn readAuditList(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const page = self.service.cursors.page(self.arena(), audit_stream, self.authorized.?.tenant.toString(), if (self.page) |p| p else null) catch return error.OutOfMemory;
            if (page == .err) return .{ .ok = .{ .err = page.err } };
            const position = page.ok.position;
            const args = [_]Db.Data{ Db.text(self.authorized.?.tenant.toString()), if (position) |p| Db.text(p.time) else .null, if (position) |p| Db.text(p.time) else .null, if (position) |p| Db.text(p.id) else .null, Db.int(@intCast(page.ok.limit + 1)) };
            const rows = DbQuery.collect(Cursor.Row(Traffic.AuditEvent), self.arena(), db, "WITH history AS (SELECT 'a-' || id AS id, action, resource_type, resource_id, correlation_id, result, CASE WHEN actor_type = 'api_key' THEN actor_id END AS actor_key_id, created_at FROM audit_events WHERE tenant_id = ?) SELECT * FROM history WHERE (? IS NULL OR (created_at, id) < (?, ?)) ORDER BY created_at DESC, id DESC LIMIT ?", &args, AuditReader{ .tenant = self.authorized.?.tenant.toString() }) catch return .{ .ok = .{ .err = .{ .unavailable = .storage_unavailable } } };
            const finished = try self.service.cursors.finish(Traffic.AuditEvent, self.arena(), audit_stream, self.authorized.?.tenant.toString(), page.ok.limit, rows);
            return .{ .ok = .{ .ok = .{ .audit_page = .{ .events = finished.items, .next_cursor = finished.next_cursor } } } };
        }
        fn storageDone(raw: *Self, result: anyerror!Result(StoreResult, ApiError)) void {
            raw.store_pending = false;
            const outer = result catch {
                raw.finishApi(.{ .unavailable = .storage_unavailable });
                raw.maybeDestroy();
                return;
            };
            switch (outer) {
                .err => |err| raw.finishApi(err),
                .ok => switch (outer.ok) {
                    .err => |err| raw.finishApi(err),
                    .ok => |response| raw.afterStorage(response),
                },
            }
            raw.maybeDestroy();
        }
        fn afterStorage(self: *Self, response: Response) void {
            switch (response) {
                .audit_page => self.finishOk(response),
                .batch => |batch| {
                    if (batch.events.len > 0 or batch.truncated or self.wait_ms == 0) return self.finishOk(.{ .batch = batch });
                    if (self.timed_out) return self.finishOk(.{ .batch = self.emptyBatch() });
                    if (self.poll_stage == .initial) {
                        if (!self.service.pollers.register(&self.waiter, self.authorized.?.tenant.toString(), self, pollerWake)) return self.finishApi(.{ .overloaded = .{ .retry_after_ms = self.service.pollers.retry_after_ms } });
                        self.waiting = true;
                        Request.clock(self.service.request_env).sleep(&self.timer, @as(u64, @intCast(self.wait_ms)) * 1_000_000);
                        self.poll_stage = .recheck;
                        self.startStore();
                    } else if (self.wake_pending) {
                        self.wake_pending = false;
                        self.startStore();
                    }
                },
            }
        }
        fn emptyBatch(self: *Self) Traffic.EventBatch {
            return .{ .events = &.{}, .next_cursor = self.after_cursor, .truncated = false };
        }
        fn pollerWake(raw: ?*anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw.?));
            if (!self.waiting or self.operation.finished) return;
            if (self.store_pending) {
                self.wake_pending = true;
            } else self.startStore();
        }
        fn timerFired(task: *AsyncCore.Task) void {
            const timer: *AsyncCore.Clock.Timer = @fieldParentPtr("task", task);
            const self: *Self = @fieldParentPtr("timer", timer);
            if (!self.waiting or self.operation.finished) return;
            self.timed_out = true;
            if (self.store_pending) return;
            self.finishOk(.{ .batch = self.emptyBatch() });
        }
        fn cleanupWait(self: *Self) void {
            if (self.waiting) {
                self.waiting = false;
                self.service.pollers.unregister(&self.waiter);
            }
            Request.clock(self.service.request_env).cancel(&self.timer);
        }
        fn mapStoreError(err: Store.Management.Error) ApiError {
            return ApiErrors.ofManagement(.{ .resource = "event", .id = "", .field = "" }, err);
        }
        fn finishApi(self: *Self, err: ApiError) void {
            if (!self.operation.finished) self.handler_done.?(&self.operation, .{ .err = err });
        }
        fn finishOk(self: *Self, response: Response) void {
            if (!self.operation.finished) self.handler_done.?(&self.operation, .{ .ok = response });
        }
        fn requestDone(self: *Self, outcome: Request.Outcome(Response, Declared)) void {
            if (self.completed) return;
            self.completed = true;
            self.cleanupWait();
            if (self.isActive()) switch (outcome) {
                .ok => |v| self.sendResponse(v),
                .declared => |v| self.sendDeclared(v),
                .failed => |request_id| self.responder.internalError(request_id),
            };
            self.maybeDestroy();
        }
        fn sendResponse(self: *Self, response: Response) void {
            switch (self.method) {
                .poll => {
                    var reply: Traffic.EventService.AsyncDispatcher(Handler, Call).poll_reply = .{ .responder = self.responder };
                    reply.ok(response.batch);
                },
                .list_audit => {
                    var reply: Traffic.EventService.AsyncDispatcher(Handler, Call).listEvents_reply = .{ .responder = self.responder };
                    reply.ok(response.audit_page);
                },
            }
        }
        fn sendDeclared(self: *Self, failure: Declared) void {
            switch (self.method) {
                .poll => {
                    const exc = translate(Traffic.EventService.poll_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Traffic.EventService.AsyncDispatcher(Handler, Call).poll_reply = .{ .responder = self.responder };
                    reply.declared(exc);
                },
                .list_audit => {
                    const exc = translate(Traffic.EventService.listEvents_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Traffic.EventService.AsyncDispatcher(Handler, Call).listEvents_reply = .{ .responder = self.responder };
                    reply.declared(exc);
                },
            }
        }
        fn immediateFail(self: *Self, err: anyerror) void {
            self.auth_pending = false;
            if (!self.completed) {
                self.completed = true;
                if (self.isActive()) self.responder.fail(err);
            }
            self.cleanupWait();
            self.maybeDestroy();
        }
        fn maybeDestroy(self: *Self) void {
            if (!self.completed or self.auth_pending or self.store_pending or self.waiting) return;
            self.arena_state.deinit();
            self.service.allocator.destroy(self);
        }

        const EventRow = struct { high_water: i64, sequence: ?i64, event: ?Traffic.Event };
        const EventReader = struct {
            self: *Self,
            pub fn read(reader: @This(), allocator: Allocator, rows: *const Db.Rows) DbQuery.Fault!EventRow {
                const high = rows.columnInt(0);
                if (rows.isNull(1)) return .{ .high_water = high, .sequence = null, .event = null };
                const sequence = rows.columnInt(1);
                return .{ .high_water = high, .sequence = sequence, .event = try reader.self.decodeEvent(allocator, rows, sequence) };
            }
        };
        const AuditReader = struct {
            tenant: []const u8,
            pub fn read(reader: @This(), allocator: Allocator, rows: *const Db.Rows) DbQuery.Fault!Cursor.Row(Traffic.AuditEvent) {
                const time = try allocator.dupe(u8, rows.columnText(7));
                const id = try allocator.dupe(u8, rows.columnText(0));
                const result = auditResult(rows.columnText(5));
                const item = Traffic.AuditEvent{
                    .id = id,
                    .tenant_id = reader.tenant,
                    .category = .AUDIT,
                    .event_type = try allocator.dupe(u8, rows.columnText(1)),
                    .resource_type = try allocator.dupe(u8, rows.columnText(2)),
                    .resource_id = try allocator.dupe(u8, rows.columnText(3)),
                    .correlation_id = try allocator.dupe(u8, rows.columnText(4)),
                    .audit_result = result,
                    .actor_key_id = if (rows.isNull(6)) null else try allocator.dupe(u8, rows.columnText(6)),
                    .created_at = Timestamp.ofSql(time) orelse return DbQuery.storageFail(rows.db, "invalid audit event timestamp"),
                };
                return .{ .time = time, .id = id, .item = item };
            }
        };

        fn decodeEvent(self: *Self, allocator: Allocator, rows: *const Db.Rows, sequence: i64) DbQuery.Fault!Traffic.Event {
            const parsed = std.json.parseFromSlice(std.json.Value, allocator, rows.columnText(4), .{}) catch return DbQuery.storageFail(rows.db, "invalid application event JSON");
            const object = switch (parsed.value) {
                .object => |v| v,
                else => return DbQuery.storageFail(rows.db, "invalid application event JSON"),
            };
            const event_id = jsonString(object, "event_id") orelse return DbQuery.storageFail(rows.db, "invalid application event JSON");
            const version = jsonInt(object, "version") orelse return DbQuery.storageFail(rows.db, "invalid application event JSON");
            const dev_eui = jsonString(object, "dev_eui") orelse return DbQuery.storageFail(rows.db, "invalid application event JSON");
            const activation_id = jsonString(object, "activation_id") orelse return DbQuery.storageFail(rows.db, "invalid application event JSON");
            const dev_addr = jsonString(object, "dev_addr") orelse return DbQuery.storageFail(rows.db, "invalid application event JSON");
            const event_type = rows.columnText(3);
            var uplink: ?*const Traffic.UplinkEventData = null;
            var downlink: ?*const Traffic.DownlinkEventData = null;
            const kind: Traffic.EventType = if (std.mem.eql(u8, event_type, "application.join")) .APPLICATION_JOIN else if (std.mem.eql(u8, event_type, "application.uplink")) .APPLICATION_UPLINK else if (std.mem.eql(u8, event_type, "application.downlink")) .APPLICATION_DOWNLINK else return DbQuery.storageFail(rows.db, "unknown application event type");
            if (kind == .APPLICATION_UPLINK) {
                const best = jsonObject(object, "best_reception") orelse return DbQuery.storageFail(rows.db, "invalid application uplink event");
                const encoded = jsonString(object, "payload_base64") orelse return DbQuery.storageFail(rows.db, "invalid application uplink event");
                const payload = decodeBase64(allocator, encoded) catch return DbQuery.storageFail(rows.db, "invalid application uplink payload");
                const reception = Traffic.ReceptionSummary{
                    .gateway_eui = jsonString(best, "gateway_eui") orelse return DbQuery.storageFail(rows.db, "invalid application reception"),
                    .rssi = if (jsonField(best, "rssi")) |v| if (v == .null) null else TrafficRead.rssi(jsonNumber(v) orelse return DbQuery.storageFail(rows.db, "invalid reception RSSI")) else null,
                    .snr = if (jsonField(best, "snr")) |v| if (v == .null) null else jsonNumber(v) orelse return DbQuery.storageFail(rows.db, "invalid reception SNR") else null,
                    .frequency_hz = jsonInt(best, "frequency_hz") orelse return DbQuery.storageFail(rows.db, "invalid reception frequency"),
                    .data_rate = jsonString(best, "data_rate") orelse return DbQuery.storageFail(rows.db, "invalid reception data rate"),
                };
                const received_text = jsonString(object, "received_at") orelse return DbQuery.storageFail(rows.db, "invalid uplink timestamp");
                const data = try allocator.create(Traffic.UplinkEventData);
                data.* = .{ .uplink_id = event_id, .fcnt_up = jsonInt(object, "fcnt_up") orelse return DbQuery.storageFail(rows.db, "invalid uplink counter"), .fport = @intCast(jsonInt(object, "fport") orelse return DbQuery.storageFail(rows.db, "invalid uplink port")), .payload = payload, .received_at = Timestamp.ofSql(received_text) orelse return DbQuery.storageFail(rows.db, "invalid uplink timestamp"), .best_reception = reception };
                uplink = data;
            } else if (kind == .APPLICATION_DOWNLINK) {
                const status = jsonString(object, "status") orelse return DbQuery.storageFail(rows.db, "invalid downlink event");
                const status_value: Traffic.DownlinkStatus = if (std.mem.eql(u8, status, "acknowledged")) .ACKNOWLEDGED else if (std.mem.eql(u8, status, "failed")) .FAILED else if (std.mem.eql(u8, status, "expired")) .EXPIRED else if (std.mem.eql(u8, status, "cancelled")) .CANCELLED else return DbQuery.storageFail(rows.db, "invalid downlink status");
                const data = try allocator.create(Traffic.DownlinkEventData);
                data.* = .{ .downlink_id = jsonString(object, "downlink_id") orelse return DbQuery.storageFail(rows.db, "invalid downlink event"), .status = status_value, .frame_counter = try eventOptionalInt(rows.db, object, "frame_counter"), .tx_ack_code = try eventOptionalString(rows.db, object, "tx_ack_code") };
                downlink = data;
            }
            const tenant = self.authorized.?.tenant.toString();
            const created_text = rows.columnText(6);
            const cursor = try self.service.cursors.encode(allocator, poll_stream, tenant, try std.fmt.allocPrint(allocator, "{d}", .{sequence}));
            return .{ .cursor = cursor, .event_id = event_id, .event_type = kind, .version = @intCast(version), .tenant_id = tenant, .application_id = try allocator.dupe(u8, rows.columnText(2)), .dev_eui = dev_eui, .activation_id = activation_id, .dev_addr = dev_addr, .correlation_id = try std.fmt.allocPrint(allocator, "{d}", .{rows.columnInt(5)}), .created_at = Timestamp.ofSql(created_text) orelse return DbQuery.storageFail(rows.db, "invalid application event timestamp"), .uplink = uplink, .downlink = downlink };
        }
    };
}

fn translate(comptime Exc: type, failure: Declared) ?Exc {
    return switch (failure) {
        .unauthenticated => |v| make(Exc, "unauthenticated", v),
        .denied => |v| make(Exc, "denied", v),
        .invalid => |v| make(Exc, "invalid", v),
        .overloaded => |v| make(Exc, "overloaded", v),
        .unavailable => |v| make(Exc, "unavailable", v),
    };
}
fn make(comptime Exc: type, comptime field: []const u8, value: anytype) ?Exc {
    if (!@hasField(Exc, field)) return null;
    return @unionInit(Exc, field, value);
}

// PORT STATUS
// source: lib/lns_rpc/event_service.ml (+ .mli)
// todos: 0    confidence: medium
// note: Pollers is a single-loop waiter list; committed-event notifications
//       wake tenant waiters and each waiter rechecks durable SQLite state.
