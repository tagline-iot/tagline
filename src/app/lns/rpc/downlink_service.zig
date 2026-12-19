//! Downlink management RPC handlers.
//! OCaml `lib/lns_rpc/downlink_service.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const domain = @import("../domain.zig");
const Store = @import("../store.zig");
const Db = @import("../../../lib/db/lns_storage/db.zig");
const DbQuery = @import("../../../lib/db/lns_storage/query.zig");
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
const Cursor = @import("traffic_cursor.zig").TrafficCursor;
const Notifier = @import("notifier.zig").Notifier;
const Timestamp = @import("timestamp.zig");
const Scope = @import("scope.zig").Scope;
const Validate = @import("validate.zig");
const Result = @import("../../../lib/result.zig").Result;
const Thrift = @import("../../../lib/thrift/wire.zig");

fn mapPriority(value: []const u8) Traffic.DownlinkPriority {
    if (std.mem.eql(u8, value, "normal")) return .NORMAL;
    if (std.mem.eql(u8, value, "high")) return .HIGH;
    return .UNKNOWN;
}
fn mapStatus(value: []const u8) Traffic.DownlinkStatus {
    if (std.mem.eql(u8, value, "queued")) return .QUEUED;
    if (std.mem.eql(u8, value, "claimed")) return .CLAIMED;
    if (std.mem.eql(u8, value, "scheduled")) return .SCHEDULED;
    if (std.mem.eql(u8, value, "sent")) return .SENT;
    if (std.mem.eql(u8, value, "acknowledged")) return .ACKNOWLEDGED;
    if (std.mem.eql(u8, value, "failed")) return .FAILED;
    if (std.mem.eql(u8, value, "expired")) return .EXPIRED;
    if (std.mem.eql(u8, value, "cancelled")) return .CANCELLED;
    return .UNKNOWN;
}
fn mapAttemptStatus(value: []const u8) Traffic.DownlinkAttemptStatus {
    if (std.mem.eql(u8, value, "planned")) return .PLANNED;
    if (std.mem.eql(u8, value, "submitted")) return .SUBMITTED;
    if (std.mem.eql(u8, value, "accepted")) return .ACCEPTED;
    if (std.mem.eql(u8, value, "rejected")) return .REJECTED;
    if (std.mem.eql(u8, value, "timeout")) return .TIMEOUT;
    return .UNKNOWN;
}
fn mapDownlinkStoreError(arena: Allocator, err: Store.Management.Error, dev_eui: domain.Eui64) ApiError {
    const text = dev_eui.toString();
    const owned = arena.dupe(u8, &text) catch return .internal;
    return switch (err) {
        .not_found => .{ .not_found = .{ .resource = "device_session", .id = owned } },
        .conflict => |v| .{ .conflict = .{ .revision_mismatch = v.current_revision } },
        .already_exists => .{ .conflict = .already_exists },
        .resource_in_use => .{ .internal = {} },
        .idempotency_key_reused => .{ .conflict = .idempotency_key_reused },
        .invalid_input => ApiError.invalidArg("downlink", "invalid_input"),
        .unavailable => .{ .unavailable = .storage_unavailable },
    };
}

fn activeActivation(db: *Db, tenant: domain.TenantId, dev_eui: domain.Eui64) anyerror!?i64 {
    const text = dev_eui.toString();
    var rows = try db.query("SELECT s.activation_id FROM device_sessions s JOIN device_activations a USING (tenant_id, activation_id) WHERE s.tenant_id = ? AND s.dev_eui = ? AND s.active = 1 AND a.ended_at IS NULL", &.{ Db.text(tenant.toString()), Db.text(&text) });
    defer rows.deinit();
    if (!try rows.next()) return null;
    return rows.columnInt(0);
}

fn maxPayload(data_rate: []const u8) ?usize {
    if (std.mem.eql(u8, data_rate, "SF12BW125") or std.mem.eql(u8, data_rate, "SF11BW125") or std.mem.eql(u8, data_rate, "SF10BW125")) return 51;
    if (std.mem.eql(u8, data_rate, "SF9BW125")) return 115;
    if (std.mem.eql(u8, data_rate, "SF8BW125") or std.mem.eql(u8, data_rate, "SF7BW125") or std.mem.eql(u8, data_rate, "SF7BW250") or std.mem.eql(u8, data_rate, "50000")) return 222;
    return null;
}

const Method = enum { enqueue, list, get, cancel, enqueue_typed };
const Response = union(enum) { downlink: Traffic.Downlink, page: Traffic.DownlinkPage };
const Declared = union(enum) {
    unauthenticated: Common.Unauthenticated,
    denied: Common.PermissionDenied,
    invalid: Common.InvalidArgument,
    not_found: Common.NotFound,
    conflict: Common.Conflict,
    overloaded: Common.Overloaded,
    unavailable: Common.Unavailable,
};

pub const Input = struct {
    dev_eui: domain.Eui64,
    correlation_id: []const u8,
    fport: i64,
    payload: []const u8,
    priority: Store.Management.Downlinks.Priority,
    expires_at_ms: ?i64,
};

pub fn validateEnqueue(arena: Allocator, value: ?*const Traffic.DownlinkEnqueue) Allocator.Error!Result(Input, ApiError) {
    const request = value orelse return .{ .err = ApiError.invalidArg("downlink", "missing") };
    const dev_eui = domain.Eui64.ofString(request.dev_eui) catch return .{ .err = ApiError.invalidArg("downlink.dev_eui", "malformed") };
    if (request.fport < 1 or request.fport > 223) return .{ .err = ApiError.invalidArg("downlink.fport", "out_of_range") };
    if (request.correlation_id.len == 0) return .{ .err = ApiError.invalidArg("downlink.correlation_id", "empty") };
    if (request.correlation_id.len > 128) return .{ .err = ApiError.invalidArg("downlink.correlation_id", "too_long") };
    for (request.correlation_id) |c| if (c < 0x21 or c > 0x7e) return .{ .err = ApiError.invalidArg("downlink.correlation_id", "malformed") };
    if (request.confirmed) return .{ .err = ApiError.invalidArg("downlink.confirmed", "unsupported_feature") };
    if (request.payload.len == 0) return .{ .err = ApiError.invalidArg("downlink.payload", "empty") };
    if (request.payload.len > 222) return .{ .err = ApiError.invalidArg("downlink.payload", "too_long") };
    const priority: Store.Management.Downlinks.Priority = switch (request.priority) {
        .NORMAL => .normal,
        .HIGH => .high,
        else => return .{ .err = ApiError.invalidArg("downlink.priority", "unknown_enum_value") },
    };
    return .{ .ok = .{
        .dev_eui = dev_eui,
        .correlation_id = try arena.dupe(u8, request.correlation_id),
        .fport = request.fport,
        .payload = try arena.dupe(u8, request.payload),
        .priority = priority,
        .expires_at_ms = request.expires_at,
    } };
}

pub const Service = struct {
    allocator: Allocator,
    request_env: *Request.Env,
    services: *ServiceEnv,
    authenticator: *Authenticator,
    cursors: *Cursor,
    notifier: Notifier,

    pub fn init(allocator: Allocator, request_env: *Request.Env, services: *ServiceEnv, authenticator: *Authenticator, cursors: *Cursor, notifier: Notifier) Service {
        return .{ .allocator = allocator, .request_env = request_env, .services = services, .authenticator = authenticator, .cursors = cursors, .notifier = notifier };
    }
    pub fn handler(self: *Service) Handler {
        return .{ .service = self };
    }
};

pub const Handler = struct {
    service: *Service,

    pub fn enqueueDownlink(self: *Handler, reply: anytype, args: Traffic.DownlinkService.enqueueDownlink_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .enqueue) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.downlink) |input| state.enqueue_input = .{
            .dev_eui = state.arena().dupe(u8, input.dev_eui) catch return state.immediateFail(error.OutOfMemory),
            .correlation_id = state.arena().dupe(u8, input.correlation_id) catch return state.immediateFail(error.OutOfMemory),
            .fport = input.fport,
            .confirmed = input.confirmed,
            .payload = state.arena().dupe(u8, input.payload) catch return state.immediateFail(error.OutOfMemory),
            .priority = input.priority,
            .expires_at = input.expires_at,
        };
        state.begin();
    }

    pub fn listDownlinks(self: *Handler, reply: anytype, args: Traffic.DownlinkService.listDownlinks_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .list) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.page) |page| state.page = .{ .limit = page.limit, .cursor = if (page.cursor) |c| state.arena().dupe(u8, c) catch return state.immediateFail(error.OutOfMemory) else null };
        state.begin();
    }

    pub fn getDownlink(self: *Handler, reply: anytype, args: Traffic.DownlinkService.getDownlink_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .get) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.downlink_id) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
        state.begin();
    }

    pub fn cancelDownlink(self: *Handler, reply: anytype, args: Traffic.DownlinkService.cancelDownlink_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .cancel) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.downlink_id) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
        state.begin();
    }

    pub fn enqueueTypedDownlink(self: *Handler, reply: anytype, args: Traffic.DownlinkService.enqueueTypedDownlink_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .enqueue_typed) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        _ = args.downlink;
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
        enqueue_input: ?Traffic.DownlinkEnqueue = null,
        raw_id: ?[]const u8 = null,
        id: ?i64 = null,
        auth_pending: bool = true,
        store_pending: bool = false,
        completed: bool = false,
        handler_done: ?*const fn (*Operation, anyerror!Result(Response, ApiError)) void = null,
        authorized: ?RequestContext.Authorized = null,
        management_context: ?Store.Management.Context = null,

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
            const write = self.method == .enqueue or self.method == .cancel or self.method == .enqueue_typed;
            self.operation.start(self.service.request_env, self, self.arena(), .tenant_scoped, if (write) .downlinks_write else .downlinks_read, Request.connectionLimiter(self.responder.call.connection_context), null, self.request_context, .{ .context = self, .call = authRetired }, runAfterAuth, requestDone) catch self.immediateFail(error.InvalidArgument);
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
            if (raw.method == .enqueue_typed) return raw.finishApi(ApiError.invalidArg("downlink", "unsupported_feature"));
            if (raw.method == .enqueue) {
                const valid = validateEnqueue(raw.arena(), if (raw.enqueue_input) |*v| v else null) catch return raw.immediateFail(error.OutOfMemory);
                if (valid == .err) return raw.finishApi(valid.err);
                raw.startStore(.write);
                return;
            }
            if (raw.method == .list) {
                const page = raw.service.cursors.page(raw.arena(), "downlinks", authorized.tenant.toString(), raw.page) catch return raw.immediateFail(error.OutOfMemory);
                if (page == .err) return raw.finishApi(page.err);
                raw.startStore(.read);
                return;
            }
            const parsed = raw.parseId();
            if (parsed == .err) return raw.finishApi(parsed.err);
            raw.id = parsed.ok;
            if (raw.method == .cancel) raw.management_context = StoreCallModule.managementContext(&authorized, raw.service.services.clock.now(), raw.service.services.random);
            raw.startStore(if (raw.method == .cancel) .write else .read);
        }
        fn parseId(self: *Self) Result(i64, ApiError) {
            const value = self.raw_id orelse return .{ .err = ApiError.invalidArg("downlink_id", "missing") };
            if (value.len == 0) return .{ .err = ApiError.invalidArg("downlink_id", "malformed") };
            for (value) |c| if (c < '0' or c > '9') return .{ .err = ApiError.invalidArg("downlink_id", "malformed") };
            const id = std.fmt.parseInt(i64, value, 10) catch return .{ .err = ApiError.invalidArg("downlink_id", "malformed") };
            if (id <= 0) return .{ .err = .{ .not_found = .{ .resource = "downlink", .id = value } } };
            if (!std.mem.eql(u8, value, std.fmt.allocPrint(self.arena(), "{d}", .{id}) catch return .{ .err = .internal })) return .{ .err = .{ .not_found = .{ .resource = "downlink", .id = value } } };
            return .{ .ok = id };
        }
        fn startStore(self: *Self, mode: StoreCall.Mode) void {
            self.storage = .{ .context = self, .operation = storageRun, .map_job_error = mapStoreError, .done = storageDone };
            self.store_pending = true;
            if (self.storage.start(&self.service.services.store, mode, self.authorized.?.trace)) |err| {
                self.store_pending = false;
                self.finishApi(err);
            }
        }
        fn storageRun(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            return switch (self.method) {
                .enqueue => self.writeEnqueue(db),
                .list => self.readList(db),
                .get => self.readGet(db),
                .cancel => self.writeCancel(db),
                .enqueue_typed => unreachable,
            };
        }
        fn writeEnqueue(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const input = self.enqueue_input.?;
            const valid = validateEnqueue(self.arena(), &input) catch return error.OutOfMemory;
            if (valid == .err) return .{ .ok = .{ .err = valid.err } };
            const value = valid.ok;
            const tenant = self.authorized.?.tenant;
            const now = self.service.services.clock.now();
            const digest = try self.fingerprint(input, value);
            const context = self.management_context orelse StoreCallModule.managementContext(&self.authorized.?, now, self.service.services.random);
            const idempotency = if (self.request_context) |request| if (request.idempotency_key) |key| Store.Management.Idempotency{ .key = key, .fingerprint = &digest } else null else null;
            if (idempotency) |idem| {
                const replay = self.lookupReplay(db, idem, context.now_ms) catch return error.OutOfMemory;
                switch (replay) {
                    .err => |err| return .{ .ok = .{ .err = err } },
                    .ok => |receipt| if (receipt) |existing| return .{ .ok = .{ .ok = .{ .downlink = try self.queuedDownlink(input, existing) } } },
                }
            }
            if (input.expires_at) |expiry| {
                if (expiry <= now or expiry -% now > 604_800_000) return .{ .ok = .{ .err = ApiError.invalidArg("downlink.expires_at", "out_of_range") } };
            }
            const device_text = value.dev_eui.toString();
            const device_args = [_]Db.Data{ Db.text(tenant.toString()), Db.text(&device_text) };
            if (try DbQuery.countRows(db, "SELECT 1 FROM devices WHERE tenant_id = ? AND dev_eui = ?", &device_args) == 0) {
                const dev_text = value.dev_eui.toString();
                return .{ .ok = .{ .err = .{ .not_found = .{ .resource = "device", .id = try self.arena().dupe(u8, &dev_text) } } } };
            }
            if (try DbQuery.countRows(db, "SELECT 1 FROM device_sessions s JOIN device_activations a USING (tenant_id, activation_id) WHERE s.tenant_id = ? AND s.dev_eui = ? AND s.active = 1 AND a.ended_at IS NULL", &device_args) == 0) {
                const dev_text = value.dev_eui.toString();
                return .{ .ok = .{ .err = .{ .not_found = .{ .resource = "device_session", .id = try self.arena().dupe(u8, &dev_text) } } } };
            }
            const pending_args = [_]Db.Data{ Db.text(tenant.toString()), Db.text(&device_text), Db.int(now) };
            if (try DbQuery.countRows(db, "SELECT 1 FROM downlink_queue WHERE tenant_id = ? AND dev_eui = ? AND fport IS NOT NULL AND status IN ('queued', 'claimed') AND (expires_at_ms IS NULL OR expires_at_ms > ?) LIMIT 100", &pending_args) >= 100)
                return .{ .ok = .{ .err = .{ .overloaded = .{ .retry_after_ms = 1000 } } } };
            const rate_args = [_]Db.Data{ Db.text(tenant.toString()), Db.int((try activeActivation(db, tenant, value.dev_eui)) orelse 0) };
            const latest_rate = try DbQuery.collect([]const u8, self.arena(), db, "SELECT r.data_rate FROM uplink_frames u JOIN uplink_receptions r ON r.tenant_id = u.tenant_id AND r.uplink_id = u.id WHERE u.tenant_id = ? AND u.activation_id = ? ORDER BY u.fcnt_up DESC, u.id DESC, r.snr DESC, r.rssi DESC, r.gateway_eui LIMIT 1", &rate_args, DbQuery.text_reader);
            if (latest_rate.len > 0) if (maxPayload(latest_rate[0])) |max| {
                if (value.payload.len > max) return .{ .ok = .{ .err = ApiError.invalidArg("downlink.payload", "too_long") } };
            };
            const enqueued = Store.Management.Downlinks.enqueue(db, self.arena(), tenant, context, idempotency, .{ .correlation_id = value.correlation_id, .dev_eui = value.dev_eui, .fport = value.fport, .payload = value.payload, .priority = value.priority, .expires_at_ms = value.expires_at_ms });
            const receipt = switch (enqueued) {
                .ok => |queued| queued,
                .err => |err| return .{ .ok = .{ .err = mapDownlinkStoreError(self.arena(), err, value.dev_eui) } },
            };
            const item = try self.queuedDownlink(input, receipt);
            self.service.notifier.notify(.{ .downlink_queued = .{ .tenant = tenant, .downlink_id = item.id, .device = value.dev_eui } });
            return .{ .ok = .{ .ok = .{ .downlink = item } } };
        }
        fn fingerprint(self: *Self, input: Traffic.DownlinkEnqueue, value: Input) Allocator.Error![32]u8 {
            const payload64 = try self.arena().alloc(u8, std.base64.standard.Encoder.calcSize(value.payload.len));
            const encoded = std.base64.standard.Encoder.encode(payload64, value.payload);
            const expires: ?[]const u8 = if (value.expires_at_ms) |ms| try std.fmt.allocPrint(self.arena(), "{d}", .{ms}) else null;
            const canonical = try std.json.Stringify.valueAlloc(self.arena(), .{ input.dev_eui, input.correlation_id, input.fport, encoded, @tagName(value.priority), expires }, .{});
            var digest: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(canonical, &digest, .{});
            return digest;
        }
        fn lookupReplay(self: *Self, db: *Store.T, idem: Store.Management.Idempotency, now_ms: i64) anyerror!Result(?Store.Management.Downlinks.Enqueued, ApiError) {
            if (idem.key.len == 0 or idem.key.len > 128) return .{ .err = ApiError.invalidArg("ctx.idempotency_key", "malformed") };
            for (idem.key) |c| if (c < 0x21 or c > 0x7e) return .{ .err = ApiError.invalidArg("ctx.idempotency_key", "malformed") };
            const args = [_]Db.Data{ Db.text(self.authorized.?.tenant.toString()), Db.text(idem.key), Db.int(now_ms -% 86_400_000) };
            var rows = try db.query("SELECT request_fingerprint, result_json FROM command_results WHERE tenant_id = ? AND message_type = 'downlinks.enqueue' AND idempotency_key = ? AND outcome = 'accepted' AND committed_at > strftime('%Y-%m-%d %H:%M:%f', ? / 1000.0, 'unixepoch')", &args);
            defer rows.deinit();
            if (!try rows.next()) return .{ .ok = null };
            if (!std.mem.eql(u8, rows.columnBlob(0), idem.fingerprint)) return .{ .err = .{ .conflict = .idempotency_key_reused } };
            const parsed = try std.json.parseFromSlice(std.json.Value, self.arena(), rows.columnText(1), .{});
            const items = switch (parsed.value) {
                .array => |v| v.items,
                else => return .{ .err = .internal },
            };
            if (items.len != 3 or items[0] != .string or items[1] != .string or items[2] != .string) return .{ .err = .internal };
            const id = std.fmt.parseInt(i64, items[0].string, 10) catch return .{ .err = .internal };
            const activation = domain.ActivationId.ofString(items[1].string) catch return .{ .err = .internal };
            const created = std.fmt.parseInt(i64, items[2].string, 10) catch return .{ .err = .internal };
            return .{ .ok = .{ .id = id, .activation_id = activation, .created_at_ms = created } };
        }
        fn readGet(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const item = self.readDownlink(db, self.id.?) catch |err| {
                if (err == error.NotFound) return .{ .ok = .{ .err = .{ .not_found = .{ .resource = "downlink", .id = self.raw_id.? } } } };
                return err;
            };
            return .{ .ok = .{ .ok = .{ .downlink = item } } };
        }
        fn readList(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const tenant = self.authorized.?.tenant.toString();
            const page = self.service.cursors.page(self.arena(), "downlinks", tenant, self.page) catch return error.OutOfMemory;
            if (page == .err) return .{ .ok = .{ .err = page.err } };
            const pos = page.ok.position;
            const args = [_]Db.Data{ Db.text(tenant), if (pos) |p| Db.text(p.time) else .null, if (pos) |p| Db.text(p.time) else .null, if (pos) |p| Db.text(p.id) else .null, Db.int(@intCast(page.ok.limit + 1)) };
            const id_reader = struct {
                pub fn read(_: @This(), allocator: Allocator, rows: *const Db.Rows) DbQuery.Fault!Cursor.Row(i64) {
                    return .{ .time = try allocator.dupe(u8, rows.columnText(1)), .id = try allocator.dupe(u8, rows.columnText(0)), .item = rows.columnInt(0) };
                }
            }{};
            const rows = DbQuery.collect(Cursor.Row(i64), self.arena(), db, "SELECT id, created_at_ms FROM downlink_queue WHERE tenant_id = ? AND fport IS NOT NULL AND (? IS NULL OR (created_at_ms, id) < (CAST(? AS INTEGER), CAST(? AS INTEGER))) ORDER BY created_at_ms DESC, id DESC LIMIT ?", &args, id_reader) catch return .{ .ok = .{ .err = .{ .unavailable = .storage_unavailable } } };
            const ordered = try self.arena().alloc(Cursor.Row(Traffic.Downlink), rows.len);
            for (rows, ordered) |row, *value| value.* = .{ .time = row.time, .id = row.id, .item = self.readDownlink(db, row.item) catch return .{ .ok = .{ .err = .{ .unavailable = .storage_unavailable } } } };
            const finished = try self.service.cursors.finish(Traffic.Downlink, self.arena(), "downlinks", tenant, page.ok.limit, ordered);
            return .{ .ok = .{ .ok = .{ .page = .{ .downlinks = finished.items, .next_cursor = finished.next_cursor } } } };
        }
        fn writeCancel(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            try db.begin();
            errdefer db.rollback();
            const item = self.readDownlink(db, self.id.?) catch |err| {
                if (err == error.NotFound) {
                    try db.commit();
                    return .{ .ok = .{ .err = .{ .not_found = .{ .resource = "downlink", .id = self.raw_id.? } } } };
                }
                return err;
            };
            if ((item.status != .QUEUED and item.status != .CLAIMED) or item.frame_counter != null) {
                try db.commit();
                return .{ .ok = .{ .err = .{ .conflict = .not_cancellable } } };
            }
            const tenant = self.authorized.?.tenant.toString();
            const id = self.id.?;
            const now = self.management_context.?.now_ms;
            try self.preserveAck(db, tenant, id, now);
            try db.run("UPDATE downlink_queue SET status = 'cancelled' WHERE tenant_id = ? AND id = ?", &.{ Db.text(tenant), Db.int(id) });
            const context = self.management_context.?;
            const detail = try std.json.Stringify.valueAlloc(self.arena(), .{ .fields = .{"status"} }, .{});
            try db.run("INSERT INTO audit_events (id, tenant_id, actor_type, actor_id, action, resource_type, resource_id, correlation_id, result, detail_json, created_at) VALUES (lower(hex(randomblob(16))), ?, 'api_key', ?, 'cancel', 'downlink', ?, ?, 'success', ?, strftime('%Y-%m-%d %H:%M:%f', ? / 1000.0, 'unixepoch'))", &.{ Db.text(tenant), Db.text(context.key_id.toString()), Db.text(self.raw_id.?), Db.text(try std.fmt.allocPrint(self.arena(), "{d}", .{context.correlation_id.toInt64()})), Db.text(detail), Db.int(now) });
            try self.cancellationEvent(db, tenant, id, now, context.correlation_id.toInt64());
            try db.commit();
            self.service.notifier.notify(.{ .application_events_committed = .{ .tenant = self.authorized.?.tenant } });
            var cancelled = item;
            cancelled.status = .CANCELLED;
            cancelled.ack_required = false;
            cancelled.updated_at = @max(item.updated_at, now);
            return .{ .ok = .{ .ok = .{ .downlink = cancelled } } };
        }

        fn preserveAck(self: *Self, db: *Store.T, tenant: []const u8, id: i64, now: i64) anyerror!void {
            const obligation = blk: {
                var rows = try db.query("SELECT dev_eui, activation_id, ack_expires_at_ms, ack_uplink_id FROM downlink_queue WHERE tenant_id = ? AND id = ? AND ack_required = 1", &.{ Db.text(tenant), Db.int(id) });
                defer rows.deinit();
                if (!try rows.next()) break :blk null;
                break :blk .{ try self.arena().dupe(u8, rows.columnText(0)), rows.columnInt(1), rows.columnInt(2), rows.columnInt(3) };
            };
            const saved = obligation orelse return;
            const device = saved[0];
            const activation = saved[1];
            const expiry = saved[2];
            const uplink = saved[3];
            try db.run("UPDATE downlink_queue SET ack_required = 0, ack_expires_at_ms = NULL, ack_uplink_id = NULL WHERE tenant_id = ? AND id = ?", &.{ Db.text(tenant), Db.int(id) });
            if (expiry > now) try db.run("INSERT INTO downlink_queue (tenant_id, dev_eui, activation_id, payload, priority, status, created_at_ms, ack_required, ack_expires_at_ms, ack_uplink_id) VALUES (?, ?, ?, x'', 'high', 'queued', ?, 1, ?, ?)", &.{ Db.text(tenant), Db.text(device), Db.int(activation), Db.int(now), Db.int(expiry), Db.int(uplink) });
        }

        fn cancellationEvent(self: *Self, db: *Store.T, tenant: []const u8, id: i64, now: i64, correlation_id: i64) anyerror!void {
            const linked = blk: {
                var rows = try db.query("SELECT p.application_id, q.dev_eui, a.activation_id, a.dev_addr FROM downlink_queue q JOIN devices d USING (tenant_id, dev_eui) JOIN device_profiles p ON p.tenant_id = d.tenant_id AND p.id = d.device_profile_id JOIN device_activations a ON a.tenant_id = q.tenant_id AND a.activation_id = q.activation_id WHERE q.tenant_id = ? AND q.id = ?", &.{ Db.text(tenant), Db.int(id) });
                defer rows.deinit();
                if (!try rows.next()) break :blk null;
                break :blk .{ try self.arena().dupe(u8, rows.columnText(0)), try self.arena().dupe(u8, rows.columnText(1)), rows.columnInt(2), rows.columnInt(3) };
            };
            const value = linked orelse return;
            const app = value[0];
            const dev = value[1];
            const activation = try std.fmt.allocPrint(self.arena(), "{d}", .{value[2]});
            const addr = try std.fmt.allocPrint(self.arena(), "{x:0>8}", .{value[3]});
            const id_text = try std.fmt.allocPrint(self.arena(), "{d}", .{id});
            const payload = try std.json.Stringify.valueAlloc(self.arena(), .{ .version = 1, .event_id = try std.fmt.allocPrint(self.arena(), "downlink-{d}", .{id}), .dev_eui = dev, .activation_id = activation, .dev_addr = addr, .downlink_id = id_text, .status = "cancelled" }, .{});
            try db.run("INSERT INTO application_event_sequences (tenant_id, last_sequence) VALUES (?, 1) ON CONFLICT (tenant_id) DO UPDATE SET last_sequence = last_sequence + 1", &.{Db.text(tenant)});
            try db.run("INSERT INTO application_events (tenant_id, sequence, application_id, correlation_id, event_type, payload_json, created_at) SELECT tenant_id, last_sequence, ?, ?, 'application.downlink', ?, strftime('%Y-%m-%d %H:%M:%f', ? / 1000.0, 'unixepoch') FROM application_event_sequences WHERE tenant_id = ?", &.{ Db.text(app), Db.int(correlation_id), Db.text(payload), Db.int(now), Db.text(tenant) });
        }

        fn queuedDownlink(self: *Self, input: Traffic.DownlinkEnqueue, receipt: Store.Management.Downlinks.Enqueued) anyerror!Traffic.Downlink {
            const id_text = try std.fmt.allocPrint(self.arena(), "{d}", .{receipt.id});
            const activation = try std.fmt.allocPrint(self.arena(), "{d}", .{receipt.activation_id.toInt64()});
            return .{ .id = id_text, .tenant_id = self.authorized.?.tenant.toString(), .dev_eui = input.dev_eui, .activation_id = activation, .correlation_id = input.correlation_id, .fport = input.fport, .confirmed = false, .payload = input.payload, .priority = input.priority, .status = .QUEUED, .frame_counter = null, .ack_required = false, .expires_at = input.expires_at, .attempts = &.{}, .created_at = receipt.created_at_ms, .updated_at = receipt.created_at_ms, .payload_schema = null };
        }
        fn readDownlink(self: *Self, db: *Store.T, id: i64) anyerror!Traffic.Downlink {
            var wire = blk: {
                var rows = try db.query("SELECT id, dev_eui, activation_id, correlation_id, fport, confirmed, payload, priority, status, frame_counter, ack_required, expires_at_ms, created_at_ms, claimed_at_ms, payload_schema_id, payload_schema_version, payload_schema_hash, (SELECT max(created_at) FROM audit_events WHERE tenant_id = q.tenant_id AND resource_type = 'downlink' AND resource_id = CAST(q.id AS TEXT) AND action = 'cancel') FROM downlink_queue q WHERE tenant_id = ? AND id = ? AND fport IS NOT NULL", &.{ Db.text(self.authorized.?.tenant.toString()), Db.int(id) });
                defer rows.deinit();
                if (!try rows.next()) return error.NotFound;
                var item = Traffic.Downlink{
                    .id = try std.fmt.allocPrint(self.arena(), "{d}", .{rows.columnInt(0)}),
                    .tenant_id = self.authorized.?.tenant.toString(),
                    .dev_eui = try self.arena().dupe(u8, rows.columnText(1)),
                    .activation_id = if (rows.isNull(2)) null else try std.fmt.allocPrint(self.arena(), "{d}", .{rows.columnInt(2)}),
                    .correlation_id = try self.arena().dupe(u8, rows.columnText(3)),
                    .fport = if (rows.isNull(4)) null else @intCast(rows.columnInt(4)),
                    .confirmed = rows.columnInt(5) != 0,
                    .payload = try self.arena().dupe(u8, rows.columnBlob(6)),
                    .priority = mapPriority(rows.columnText(7)),
                    .status = mapStatus(rows.columnText(8)),
                    .frame_counter = if (rows.isNull(9)) null else rows.columnInt(9),
                    .ack_required = rows.columnInt(10) != 0,
                    .expires_at = if (rows.isNull(11)) null else rows.columnInt(11),
                    .attempts = &.{},
                    .created_at = rows.columnInt(12),
                    .updated_at = @max(rows.columnInt(12), if (rows.isNull(13)) 0 else rows.columnInt(13)),
                    .payload_schema = null,
                };
                if (!rows.isNull(17)) item.updated_at = @max(item.updated_at, Timestamp.ofSql(rows.columnText(17)) orelse return error.InvalidTimestamp);
                break :blk item;
            };
            const attempt_args = [_]Db.Data{ Db.text(self.authorized.?.tenant.toString()), Db.int(id) };
            const attempt_reader = struct {
                fn optionalInt(rs: *const Db.Rows, col: usize) ?i64 {
                    return if (rs.isNull(col)) null else rs.columnInt(col);
                }
                fn optionalText(allocator: Allocator, rs: *const Db.Rows, col: usize) Allocator.Error!?[]const u8 {
                    return if (rs.isNull(col)) null else try allocator.dupe(u8, rs.columnText(col));
                }
                pub fn read(_: @This(), allocator: Allocator, rs: *const Db.Rows) DbQuery.Fault!Traffic.DownlinkAttempt {
                    return .{
                        .attempt = @intCast(rs.columnInt(0)),
                        .gateway_eui = try optionalText(allocator, rs, 1),
                        .rx_window = if (rs.isNull(2)) null else switch (rs.columnInt(2)) {
                            1 => .RX1,
                            2 => .RX2,
                            else => .UNKNOWN,
                        },
                        .concentrator_tmst = optionalInt(rs, 3),
                        .frequency_hz = optionalInt(rs, 4),
                        .data_rate = try optionalText(allocator, rs, 5),
                        .coding_rate = try optionalText(allocator, rs, 6),
                        .power_dbm = if (rs.isNull(7)) null else @intCast(rs.columnInt(7)),
                        .status = mapAttemptStatus(rs.columnText(8)),
                        .tx_ack_code = try optionalText(allocator, rs, 9),
                        .created_at = rs.columnInt(10),
                        .completed_at = optionalInt(rs, 11),
                        .station_xtime = optionalInt(rs, 12),
                        .station_rctx = optionalInt(rs, 13),
                        .rx_delay_s = if (rs.isNull(14)) null else @intCast(rs.columnInt(14)),
                        .gps_time_us = optionalInt(rs, 15),
                        .immediate = if (rs.isNull(16)) null else rs.columnInt(16) != 0,
                    };
                }
            }{};
            const attempts = try DbQuery.collect(Traffic.DownlinkAttempt, self.arena(), db, "SELECT attempt, gateway_eui, rx_window, concentrator_tmst, frequency_hz, data_rate, coding_rate, power_dbm, status, tx_ack_code, created_at_ms, completed_at_ms, station_xtime, station_rctx, rx_delay_s, gps_time_us, immediate FROM downlink_attempts WHERE tenant_id = ? AND downlink_id = ? ORDER BY attempt", &attempt_args, attempt_reader);
            wire.attempts = attempts;
            for (attempts) |attempt| wire.updated_at = @max(wire.updated_at, attempt.completed_at orelse attempt.created_at);
            return wire;
        }
        fn mapStoreError(err: Store.Management.Error) ApiError {
            return ApiErrors.ofManagement(.{ .resource = "downlink", .id = "", .field = "downlink" }, err);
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
                    .ok => |response| raw.finishOk(response),
                },
            }
            raw.maybeDestroy();
        }
        fn requestDone(self: *Self, outcome: Request.Outcome(Response, Declared)) void {
            if (self.completed) return;
            self.completed = true;
            if (self.isActive()) switch (outcome) {
                .ok => |v| self.sendResponse(v),
                .declared => |v| self.sendDeclared(v),
                .failed => |request_id| self.responder.internalError(request_id),
            };
            self.maybeDestroy();
        }
        fn finishApi(self: *Self, err: ApiError) void {
            if (!self.operation.finished) self.handler_done.?(&self.operation, .{ .err = err });
        }
        fn finishOk(self: *Self, response: Response) void {
            if (!self.operation.finished) self.handler_done.?(&self.operation, .{ .ok = response });
        }
        fn sendResponse(self: *Self, response: Response) void {
            switch (self.method) {
                .list => {
                    var reply: Traffic.DownlinkService.AsyncDispatcher(Handler, Call).listDownlinks_reply = .{ .responder = self.responder };
                    reply.ok(response.page);
                },
                else => {
                    switch (self.method) {
                        .enqueue => {
                            var reply: Traffic.DownlinkService.AsyncDispatcher(Handler, Call).enqueueDownlink_reply = .{ .responder = self.responder };
                            reply.ok(response.downlink);
                        },
                        .get => {
                            var reply: Traffic.DownlinkService.AsyncDispatcher(Handler, Call).getDownlink_reply = .{ .responder = self.responder };
                            reply.ok(response.downlink);
                        },
                        .cancel => {
                            var reply: Traffic.DownlinkService.AsyncDispatcher(Handler, Call).cancelDownlink_reply = .{ .responder = self.responder };
                            reply.ok(response.downlink);
                        },
                        .enqueue_typed => unreachable,
                        .list => unreachable,
                    }
                },
            }
        }
        fn sendDeclared(self: *Self, failure: Declared) void {
            switch (self.method) {
                .enqueue => {
                    const e = translate(Traffic.DownlinkService.enqueueDownlink_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Traffic.DownlinkService.AsyncDispatcher(Handler, Call).enqueueDownlink_reply = .{ .responder = self.responder };
                    reply.declared(e);
                },
                .list => {
                    const e = translate(Traffic.DownlinkService.listDownlinks_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Traffic.DownlinkService.AsyncDispatcher(Handler, Call).listDownlinks_reply = .{ .responder = self.responder };
                    reply.declared(e);
                },
                .get => {
                    const e = translate(Traffic.DownlinkService.getDownlink_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Traffic.DownlinkService.AsyncDispatcher(Handler, Call).getDownlink_reply = .{ .responder = self.responder };
                    reply.declared(e);
                },
                .cancel => {
                    const e = translate(Traffic.DownlinkService.cancelDownlink_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Traffic.DownlinkService.AsyncDispatcher(Handler, Call).cancelDownlink_reply = .{ .responder = self.responder };
                    reply.declared(e);
                },
                .enqueue_typed => {
                    const e = translate(Traffic.DownlinkService.enqueueTypedDownlink_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Traffic.DownlinkService.AsyncDispatcher(Handler, Call).enqueueTypedDownlink_reply = .{ .responder = self.responder };
                    reply.declared(e);
                },
            }
        }
        fn immediateFail(self: *Self, err: anyerror) void {
            self.auth_pending = false;
            if (!self.completed) {
                self.completed = true;
                if (self.isActive()) self.responder.fail(err);
            }
            self.maybeDestroy();
        }
        fn maybeDestroy(self: *Self) void {
            if (!self.completed or self.auth_pending or self.store_pending) return;
            self.arena_state.deinit();
            self.service.allocator.destroy(self);
        }
    };
}

fn translate(comptime Exc: type, failure: Declared) ?Exc {
    return switch (failure) {
        .unauthenticated => |v| make(Exc, "unauthenticated", v),
        .denied => |v| make(Exc, "denied", v),
        .invalid => |v| make(Exc, "invalid", v),
        .not_found => |v| make(Exc, "not_found", v),
        .conflict => |v| make(Exc, "conflict", v),
        .overloaded => |v| make(Exc, "overloaded", v),
        .unavailable => |v| make(Exc, "unavailable", v),
    };
}
fn make(comptime Exc: type, comptime field: []const u8, value: anytype) ?Exc {
    if (!@hasField(Exc, field)) return null;
    return @unionInit(Exc, field, value);
}
