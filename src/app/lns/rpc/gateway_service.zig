//! Gateway management RPC handlers, implemented from the v1 Thrift contract.

const std = @import("std");
const Allocator = std.mem.Allocator;
const domain = @import("../domain.zig");
const Store = @import("../store.zig");
const Db = @import("../../../lib/db/lns_storage.zig").Db;
const ApiErrors = @import("api_error.zig");
const ApiError = ApiErrors.ApiError;
const Notifier = @import("notifier.zig");
const JoinClient = @import("../join_client.zig");
const Authenticator = @import("authenticator.zig").Authenticator;
const Common = @import("common.zig").Common;
const Request = @import("request.zig");
const RequestContext = @import("request_context.zig");
const ServiceEnv = @import("service_env.zig").ServiceEnv;
const StoreCallModule = @import("store_call.zig");
const StoreCall = StoreCallModule.StoreCall;
const Network = @import("network.zig").Network;
const Scope = @import("scope.zig").Scope;
const Tenancy = @import("tenancy.zig").Tenancy;
const Validate = @import("validate.zig");
const Timestamp = @import("timestamp.zig");
const Result = @import("../../../lib/result.zig").Result;
const Thrift = @import("../../../lib/thrift/wire.zig");

pub const Write = Store.Management.Gateways.Write;

const InputWrite = struct {
    area_id: ?[]const u8,
    name: []const u8,
    description: ?[]const u8,
    transport: Common.GatewayTransport,
    tx_rf_chain: i32,
    antenna_gain_db: f64,
    latitude: ?f64,
    longitude: ?f64,
    altitude_m: ?f64,
    enabled: bool,
    beacon_enabled: ?bool,
    class_b_downlink: ?bool,
};

pub fn validateWrite(arena: Allocator, value: ?*const InputWrite) Allocator.Error!Result(Write, ApiError) {
    const input = value orelse return .{ .err = ApiError.invalidArg("gateway", "missing") };
    var area_id: ?domain.ResourceId = null;
    if (input.area_id) |raw| {
        const parsed = Validate.resourceId("gateway.area_id", raw);
        if (parsed == .err) return .{ .err = parsed.err };
        area_id = parsed.ok;
    }
    const name = Validate.name("gateway.name", input.name);
    if (name == .err) return .{ .err = name.err };
    var description: ?[]const u8 = null;
    if (input.description) |text| {
        const valid = Validate.description("gateway.description", text);
        if (valid == .err) return .{ .err = valid.err };
        description = try arena.dupe(u8, valid.ok);
    }
    const transport = Validate.gatewayTransport("gateway.transport", input.transport);
    if (transport == .err) return .{ .err = transport.err };
    const chain = Validate.int32Range("gateway.tx_rf_chain", 0, 1, input.tx_rf_chain);
    if (chain == .err) return .{ .err = chain.err };
    const gain = Validate.floatRange("gateway.antenna_gain_db", -10, 30, input.antenna_gain_db);
    if (gain == .err) return .{ .err = gain.err };
    var latitude: ?f64 = null;
    if (input.latitude) |v| {
        const parsed = Validate.floatRange("gateway.latitude", -90, 90, v);
        if (parsed == .err) return .{ .err = parsed.err };
        latitude = parsed.ok;
    }
    var longitude: ?f64 = null;
    if (input.longitude) |v| {
        const parsed = Validate.floatRange("gateway.longitude", -180, 180, v);
        if (parsed == .err) return .{ .err = parsed.err };
        longitude = parsed.ok;
    }
    var altitude: ?f64 = null;
    if (input.altitude_m) |v| {
        const parsed = Validate.floatRange("gateway.altitude_m", -1000, 10000, v);
        if (parsed == .err) return .{ .err = parsed.err };
        altitude = parsed.ok;
    }
    if ((latitude == null) != (longitude == null)) return .{ .err = ApiError.invalidArg(if (latitude == null) "gateway.latitude" else "gateway.longitude", "missing") };
    return .{ .ok = .{ .area_id = area_id, .name = try arena.dupe(u8, name.ok), .description = description, .transport = transport.ok, .tx_rf_chain = chain.ok, .antenna_gain_db = gain.ok, .latitude = latitude, .longitude = longitude, .altitude_m = altitude, .enabled = input.enabled, .beacon_enabled = input.beacon_enabled orelse false, .class_b_downlink = input.class_b_downlink orelse false } };
}

const Method = enum { list, get, create, update, delete };
const Response = union(enum) { list: Network.GatewayPage, gateway: Network.Gateway, deleted: void };
const Declared = union(enum) {
    unauthenticated: Common.Unauthenticated,
    denied: Common.PermissionDenied,
    invalid: Common.InvalidArgument,
    not_found: Common.NotFound,
    conflict: Common.Conflict,
    in_use: Common.ResourceInUse,
    overloaded: Common.Overloaded,
    unavailable: Common.Unavailable,
};

pub const Service = struct {
    allocator: Allocator,
    request_env: *Request.Env,
    services: *ServiceEnv,
    authenticator: *Authenticator,
    notifier: Notifier.Notifier,
    join_client: *JoinClient.Client,

    pub fn init(allocator: Allocator, request_env: *Request.Env, services: *ServiceEnv, authenticator: *Authenticator, notifier: Notifier.Notifier, join_client: *JoinClient.Client) Service {
        return .{ .allocator = allocator, .request_env = request_env, .services = services, .authenticator = authenticator, .notifier = notifier, .join_client = join_client };
    }
    pub fn handler(self: *Service) Handler {
        return .{ .service = self };
    }
};

pub const Handler = struct {
    service: *Service,

    pub fn listGateways(self: *Handler, reply: anytype, args: Network.GatewayService.listGateways_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .list) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.page) |page| state.page = .{ .limit = page.limit, .cursor = if (page.cursor) |c| state.arena().dupe(u8, c) catch return state.immediateFail(error.OutOfMemory) else null };
        state.begin();
    }

    pub fn getGateway(self: *Handler, reply: anytype, args: Network.GatewayService.getGateway_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .get) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.gateway_eui) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
        state.begin();
    }

    pub fn createGateway(self: *Handler, reply: anytype, args: Network.GatewayService.createGateway_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .create) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.gateway) |value| state.write_value = copyInputWrite(state.arena(), value) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.gateway) |value| state.arena().dupe(u8, value.gateway_eui) catch return state.immediateFail(error.OutOfMemory) else null;
        state.begin();
    }

    pub fn updateGateway(self: *Handler, reply: anytype, args: Network.GatewayService.updateGateway_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .update) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.gateway_eui) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
        state.expected_revision = args.expected_revision;
        if (args.gateway) |value| state.write_value = copyInputWrite(state.arena(), value) catch return state.immediateFail(error.OutOfMemory);
        state.begin();
    }

    pub fn deleteGateway(self: *Handler, reply: anytype, args: Network.GatewayService.deleteGateway_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .delete) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.gateway_eui) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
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
        id: ?domain.Eui64 = null,
        expected_revision: ?i64 = null,
        write_value: ?InputWrite = null,
        auth_pending: bool = true,
        store_pending: bool = false,
        join_pending: bool = false,
        delete_lease_active: bool = false,
        delete_lease_token: ?[]const u8 = null,
        pending_response: ?Response = null,
        pending_error: ?ApiError = null,
        completed: bool = false,
        handler_done: ?*const fn (*Operation, anyerror!Result(Response, ApiError)) void = null,
        authorized: ?RequestContext.Authorized = null,
        write: ?Write = null,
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
            self.operation.start(self.service.request_env, self, self.arena(), .tenant_scoped, if (self.method == .list or self.method == .get) .gateways_read else .gateways_write, Request.connectionLimiter(self.responder.call.connection_context), null, self.request_context, .{ .context = self, .call = authRetired }, runAfterAuth, requestDone) catch self.immediateFail(error.InvalidArgument);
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
                .list => raw.list(),
                .get => raw.get(),
                .create => raw.create(),
                .update => raw.update(),
                .delete => raw.delete(),
            }
        }

        fn parseId(self: *Self) Result(domain.Eui64, ApiError) {
            const text = self.raw_id orelse return .{ .err = ApiError.invalidArg("gateway_eui", "missing") };
            return .{ .ok = domain.Eui64.ofString(text) catch return .{ .err = ApiError.invalidArg("gateway_eui", "malformed") } };
        }
        fn list(self: *Self) void {
            if (Validate.page(self.page) == .err) return self.finishApi(Validate.page(self.page).err);
            self.startStore(.read);
        }
        fn get(self: *Self) void {
            const parsed = self.parseId();
            if (parsed == .err) return self.finishApi(parsed.err);
            self.id = parsed.ok;
            self.startStore(.read);
        }
        fn create(self: *Self) void {
            const parsed = self.parseId();
            if (parsed == .err) return self.finishApi(parsed.err);
            self.id = parsed.ok;
            self.write = switch (validateWrite(self.arena(), if (self.write_value) |*v| v else null) catch return self.immediateFail(error.OutOfMemory)) {
                .ok => |value| value,
                .err => |err| return self.finishApi(err),
            };
            self.startStore(.write);
        }
        fn update(self: *Self) void {
            const parsed = self.parseId();
            if (parsed == .err) return self.finishApi(parsed.err);
            self.id = parsed.ok;
            const revision = Validate.revision("expected_revision", self.expected_revision orelse return self.finishApi(ApiError.invalidArg("expected_revision", "missing")));
            if (revision == .err) return self.finishApi(revision.err);
            self.write = switch (validateWrite(self.arena(), if (self.write_value) |*v| v else null) catch return self.immediateFail(error.OutOfMemory)) {
                .ok => |value| value,
                .err => |err| return self.finishApi(err),
            };
            self.startStore(.write);
        }
        fn delete(self: *Self) void {
            const parsed = self.parseId();
            if (parsed == .err) return self.finishApi(parsed.err);
            self.id = parsed.ok;
            self.beginDeleteLease();
        }

        fn beginDeleteLease(self: *Self) void {
            self.join_pending = true;
            self.service.join_client.beginGatewayHandoffQuiescence(self.arena(), self.authorized.?.trace, self.authorized.?.request_id, self.authorized.?.tenant, self.id.?, self, deleteLeaseAcquired);
        }

        fn deleteLeaseAcquired(raw: ?*anyopaque, result: Result(JoinClient.Join.GatewayHandoffQuiescence, JoinClient.CommissioningError)) void {
            const self: *Self = @ptrCast(@alignCast(raw.?));
            self.join_pending = false;
            switch (result) {
                .err => self.pending_error = joinError(self.arena(), result.err),
                .ok => |lease| {
                    self.delete_lease_token = self.arena().dupe(u8, lease.token) catch {
                        self.pending_error = .internal;
                        self.releaseDeleteLease(lease.token);
                        return;
                    };
                    self.delete_lease_active = true;
                    if (lease.retained_handoff_ids.len != 0) {
                        const refs = self.arena().alloc(ApiErrors.ResourceRef, lease.retained_handoff_ids.len) catch {
                            self.pending_error = .internal;
                            self.releaseDeleteLease(lease.token);
                            return;
                        };
                        for (lease.retained_handoff_ids, refs) |id, *ref| ref.* = .{ .resource = "join_accept_handoff", .id = id };
                        self.pending_error = .{ .resource_in_use = refs };
                        self.releaseDeleteLease(lease.token);
                    } else if (!self.isActive()) {
                        self.releaseDeleteLease(lease.token);
                    } else {
                        self.startStore(.write);
                    }
                },
            }
            if (self.pending_error != null and self.delete_lease_active == false) self.finishDeleteSequence();
            self.maybeDestroy();
        }

        fn releaseDeleteLease(self: *Self, token: []const u8) void {
            self.join_pending = true;
            self.service.join_client.endGatewayHandoffQuiescence(self.arena(), self.authorized.?.trace, self.authorized.?.request_id, self.authorized.?.tenant, self.id.?, token, self, deleteLeaseReleased);
        }

        fn deleteLeaseReleased(raw: ?*anyopaque, result: Result(void, JoinClient.CommissioningError)) void {
            const self: *Self = @ptrCast(@alignCast(raw.?));
            self.join_pending = false;
            self.delete_lease_active = false;
            if (result == .err and self.pending_error == null) self.pending_error = joinError(self.arena(), result.err);
            self.finishDeleteSequence();
            self.maybeDestroy();
        }

        fn finishDeleteSequence(self: *Self) void {
            if (self.completed) return;
            if (self.pending_error) |err| self.finishApi(err) else if (self.pending_response) |response| {
                if (!self.operation.finished) self.handler_done.?(&self.operation, .{ .ok = response });
            }
        }

        fn startStore(self: *Self, mode: StoreCall.Mode) void {
            if (mode == .write) self.management_context = StoreCallModule.managementContext(&self.authorized.?, self.service.services.clock.now(), self.service.services.random);
            self.storage = .{ .context = self, .operation = storageRun, .map_job_error = mapStoreError, .done = storageDone };
            self.store_pending = true;
            if (self.storage.start(&self.service.services.store, mode, self.authorized.?.trace)) |err| {
                self.store_pending = false;
                self.finishApi(err);
            }
        }
        fn storageRun(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            return switch (self.method) {
                .list => self.readList(db),
                .get => self.readOne(db),
                .create => self.writeCreate(db),
                .update => self.writeUpdate(db),
                .delete => self.writeDelete(db),
            };
        }
        fn readList(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const page = Validate.page(self.page).ok;
            const rows = Store.Management.Gateways.list(db, self.arena(), self.authorized.?.tenant, .{ .limit = @intCast(page.limit), .cursor = page.cursor });
            const result = switch (rows) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "gateway", .id = "", .field = "page.cursor" }, err) } },
            };
            const out = try self.arena().alloc(Network.Gateway, result.items.len);
            for (result.items, out) |row, *value| value.* = switch (try toGateway(db, self.arena(), row)) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = err } },
            };
            return .{ .ok = .{ .ok = .{ .list = .{ .gateways = out, .next_cursor = result.next_cursor } } } };
        }
        fn readOne(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const row = Store.Management.Gateways.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
            return switch (row) {
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "gateway", .id = self.raw_id.?, .field = "gateway_eui" }, err) } },
                .ok => |value| switch (try toGateway(db, self.arena(), value)) {
                    .ok => |v| .{ .ok = .{ .ok = .{ .gateway = v } } },
                    .err => |err| .{ .ok = .{ .err = err } },
                },
            };
        }
        fn writeCreate(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            if (self.policyError(db)) |err| return .{ .ok = .{ .err = err } };
            const id = self.id orelse return .{ .ok = .{ .err = ApiError.invalidArg("gateway.gateway_eui", "missing") } };
            var idem: ?Store.Management.Idempotency = null;
            if (self.request_context.?.idempotency_key) |key| {
                const w = self.write.?;
                const canonical = try canonicalWrite(self.arena(), id, w);
                var hash: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(canonical, &hash, .{});
                idem = .{ .key = key, .fingerprint = &hash };
            }
            const created = Store.Management.Gateways.create(db, self.arena(), self.authorized.?.tenant, self.management_context.?, idem, id, self.write.?);
            const receipt = switch (created) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "gateway", .id = "", .field = "gateway" }, err) } },
            };
            const row = Store.Management.Gateways.createdRow(self.arena(), receipt);
            return switch (row) {
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "gateway", .id = "", .field = "" }, err) } },
                .ok => |value| switch (try toGateway(db, self.arena(), value)) {
                    .ok => |v| .{ .ok = .{ .ok = .{ .gateway = v } } },
                    .err => |err| .{ .ok = .{ .err = err } },
                },
            };
        }
        fn writeUpdate(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            if (self.policyError(db)) |err| return .{ .ok = .{ .err = err } };
            const revision = Validate.revision("expected_revision", self.expected_revision.?).ok;
            const result = Store.Management.Gateways.update(db, self.arena(), self.authorized.?.tenant, self.management_context.?, self.id.?, revision, self.write.?);
            switch (result) {
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "gateway", .id = self.raw_id.?, .field = "gateway" }, err) } },
                .ok => {},
            }
            return self.readOne(db);
        }
        fn policyError(self: *Self, db: *Store.T) ?ApiError {
            const area = self.write.?.area_id orelse return null;
            return switch (Store.Management.Areas.get(db, self.arena(), self.authorized.?.tenant, area)) {
                .ok => null,
                .err => |err| ApiErrors.ofManagement(.{ .resource = "area", .id = area.toString(), .field = "gateway.area_id" }, err),
            };
        }
        fn writeDelete(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const row = Store.Management.Gateways.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
            const value = switch (row) {
                .ok => |v| v,
                .err => |e| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "gateway", .id = self.raw_id.?, .field = "gateway_eui" }, e) } },
            };
            return switch (Store.Management.Gateways.delete(db, self.arena(), self.authorized.?.tenant, self.management_context.?, self.id.?, value.revision)) {
                .ok => .{ .ok = .{ .ok = .{ .deleted = {} } } },
                .err => |e| if (e == .resource_in_use)
                    .{ .ok = .{ .err = .{ .resource_in_use = gatewayDependents(self.arena(), db, self.authorized.?.tenant, self.id.?) catch return .{ .ok = .{ .err = .internal } } } } }
                else
                    .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "gateway", .id = self.raw_id.?, .field = "gateway_eui" }, e) } },
            };
        }

        fn storageDone(self: *Self, result: anyerror!Result(StoreResult, ApiError)) void {
            const outcome = result catch {
                self.store_pending = false;
                if (self.method == .delete) {
                    self.pending_error = .{ .unavailable = .storage_unavailable };
                    self.releaseDeleteLease(self.delete_lease_token.?);
                    self.maybeDestroy();
                    return;
                }
                self.handler_done.?(&self.operation, error.StorageFailed);
                self.maybeDestroy();
                return;
            };
            if (outcome == .ok and outcome.ok == .ok and (self.method == .create or self.method == .update or self.method == .delete)) {
                self.service.notifier.notify(.{ .configuration_changed = .{ .tenant = self.authorized.?.tenant, .target = .{ .gateway = self.id.? }, .change = switch (self.method) {
                    .create => .created,
                    .update => .updated,
                    .delete => .deleted,
                    else => unreachable,
                } } });
            }
            if (self.method == .delete) {
                switch (outcome) {
                    .err => |err| self.pending_error = err,
                    .ok => |inner| switch (inner) {
                        .ok => |v| self.pending_response = v,
                        .err => |err| self.pending_error = err,
                    },
                }
                self.store_pending = false;
                self.releaseDeleteLease(self.delete_lease_token.?);
                self.maybeDestroy();
                return;
            }
            switch (outcome) {
                .err => |err| self.handler_done.?(&self.operation, .{ .err = err }),
                .ok => |inner| switch (inner) {
                    .ok => |v| self.handler_done.?(&self.operation, .{ .ok = v }),
                    .err => |err| self.handler_done.?(&self.operation, .{ .err = err }),
                },
            }
            self.store_pending = false;
            self.maybeDestroy();
        }

        fn mapStoreError(err: Store.Management.Error) ApiError {
            return ApiErrors.ofManagement(.{ .resource = "gateway", .id = "", .field = "" }, err);
        }
        fn finishApi(self: *Self, err: ApiError) void {
            if (!self.operation.finished) self.handler_done.?(&self.operation, .{ .err = err });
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
        fn sendResponse(self: *Self, value: Response) void {
            switch (self.method) {
                .list => {
                    var reply: Network.GatewayService.AsyncDispatcher(Handler, Call).listGateways_reply = .{ .responder = self.responder };
                    reply.ok(value.list);
                },
                .get, .create, .update => {
                    const app = value.gateway;
                    switch (self.method) {
                        .get => {
                            var reply: Network.GatewayService.AsyncDispatcher(Handler, Call).getGateway_reply = .{ .responder = self.responder };
                            reply.ok(app);
                        },
                        .create => {
                            var reply: Network.GatewayService.AsyncDispatcher(Handler, Call).createGateway_reply = .{ .responder = self.responder };
                            reply.ok(app);
                        },
                        .update => {
                            var reply: Network.GatewayService.AsyncDispatcher(Handler, Call).updateGateway_reply = .{ .responder = self.responder };
                            reply.ok(app);
                        },
                        else => unreachable,
                    }
                },
                .delete => {
                    var reply: Network.GatewayService.AsyncDispatcher(Handler, Call).deleteGateway_reply = .{ .responder = self.responder };
                    reply.ok();
                },
            }
        }
        fn sendDeclared(self: *Self, failure: Declared) void {
            switch (self.method) {
                .list => {
                    const e = translate(Network.GatewayService.listGateways_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Network.GatewayService.AsyncDispatcher(Handler, Call).listGateways_reply = .{ .responder = self.responder };
                    reply.declared(e);
                },
                .get => {
                    const e = translate(Network.GatewayService.getGateway_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Network.GatewayService.AsyncDispatcher(Handler, Call).getGateway_reply = .{ .responder = self.responder };
                    reply.declared(e);
                },
                .create => {
                    const e = translate(Network.GatewayService.createGateway_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Network.GatewayService.AsyncDispatcher(Handler, Call).createGateway_reply = .{ .responder = self.responder };
                    reply.declared(e);
                },
                .update => {
                    const e = translate(Network.GatewayService.updateGateway_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Network.GatewayService.AsyncDispatcher(Handler, Call).updateGateway_reply = .{ .responder = self.responder };
                    reply.declared(e);
                },
                .delete => {
                    const e = translate(Network.GatewayService.deleteGateway_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Network.GatewayService.AsyncDispatcher(Handler, Call).deleteGateway_reply = .{ .responder = self.responder };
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
            if (!self.completed or self.auth_pending or self.store_pending or self.join_pending) return;
            self.arena_state.deinit();
            self.service.allocator.destroy(self);
        }
    };
}

fn toGateway(db: *Store.T, arena: Allocator, row: Store.Management.Gateways.Row) anyerror!Result(Network.Gateway, ApiError) {
    const created = Timestamp.ofSql(row.created_at) orelse return .{ .err = .internal };
    const updated = Timestamp.ofSql(row.updated_at) orelse return .{ .err = .internal };
    const eui = row.gateway_eui.toString();
    const transport: Common.GatewayTransport = switch (row.transport) {
        .semtech_udp => .SEMTECH_UDP,
        .basic_station => .BASIC_STATION,
    };
    var status: ?*const Network.GatewayStatus = null;
    var rows = try db.query("SELECT " ++ Store.Rows.GatewayStatus.columns ++ " FROM gateway_status WHERE tenant_id = ? AND gateway_eui = ?", &.{ Db.text(row.tenant_id.toString()), Db.text(&eui) });
    defer rows.deinit();
    if (try rows.next()) {
        const decoded = try Store.Rows.GatewayStatus.ofRow(arena, &rows);
        const observed = switch (decoded) {
            .ok => |v| v,
            .err => return .{ .err = .internal },
        };
        const status_value = try arena.create(Network.GatewayStatus);
        status_value.* = .{
            .remote_endpoint = if (observed.remote_endpoint) |v| try arena.dupe(u8, v) else null,
            .last_seen_at = if (observed.last_seen_at) |v| Timestamp.ofSql(v) orelse return .{ .err = .internal } else null,
            .last_pull_at = if (observed.last_pull_at) |v| Timestamp.ofSql(v) orelse return .{ .err = .internal } else null,
            .last_tx_ack_at = if (observed.last_tx_ack_at) |v| Timestamp.ofSql(v) orelse return .{ .err = .internal } else null,
            .gps_locked = observed.gps_locked,
            .packets_received = observed.packets_received,
            .packets_transmitted = observed.packets_transmitted,
            .tx_failures = observed.tx_failures,
            .updated_at = Timestamp.ofSql(observed.updated_at) orelse return .{ .err = .internal },
        };
        status = status_value;
        if (try rows.next()) return .{ .err = .internal };
    }
    return .{ .ok = .{
        .gateway_eui = try arena.dupe(u8, &eui),
        .tenant_id = try arena.dupe(u8, row.tenant_id.toString()),
        .area_id = if (row.area_id) |id| try arena.dupe(u8, id.toString()) else null,
        .name = try arena.dupe(u8, row.name),
        .description = if (row.description) |value| try arena.dupe(u8, value) else null,
        .transport = transport,
        .tx_rf_chain = @intCast(row.tx_rf_chain),
        .antenna_gain_db = row.antenna_gain_db,
        .latitude = row.latitude,
        .longitude = row.longitude,
        .altitude_m = row.altitude_m,
        .enabled = row.enabled,
        .revision = row.revision.toInt64(),
        .created_at = created,
        .updated_at = updated,
        .status = status,
        .beacon_enabled = row.beacon_enabled,
        .class_b_downlink = row.class_b_downlink,
    } };
}

fn copyInputWrite(arena: Allocator, value: anytype) Allocator.Error!InputWrite {
    return .{
        .area_id = if (value.area_id) |v| try arena.dupe(u8, v) else null,
        .name = try arena.dupe(u8, value.name),
        .description = if (value.description) |v| try arena.dupe(u8, v) else null,
        .transport = value.transport,
        .tx_rf_chain = value.tx_rf_chain,
        .antenna_gain_db = value.antenna_gain_db,
        .latitude = value.latitude,
        .longitude = value.longitude,
        .altitude_m = value.altitude_m,
        .enabled = value.enabled,
        .beacon_enabled = value.beacon_enabled,
        .class_b_downlink = value.class_b_downlink,
    };
}

fn joinError(arena: Allocator, err: JoinClient.CommissioningError) ApiError {
    return switch (err) {
        .unavailable, .timeout, .not_found, .conflict => .{ .unavailable = .join_service_unavailable },
        .invalid_argument => |v| .{ .invalid = .{ .field = v.field, .reason = v.reason } },
        .overloaded => |v| .{ .overloaded = .{ .retry_after_ms = v.retry_after_ms } },
        .resource_in_use => |refs| blk: {
            const out = arena.alloc(ApiErrors.ResourceRef, refs.len) catch break :blk .internal;
            for (refs, out) |ref, *dest| dest.* = .{ .resource = ref.resource, .id = ref.id };
            break :blk .{ .resource_in_use = out };
        },
    };
}

fn canonicalWrite(arena: Allocator, id: domain.Eui64, w: Write) Allocator.Error![]const u8 {
    var values: std.ArrayList(std.json.Value) = .empty;
    const eui = id.toString();
    try values.append(arena, .{ .string = try arena.dupe(u8, &eui) });
    try values.append(arena, if (w.area_id) |area| .{ .string = try arena.dupe(u8, area.toString()) } else .null);
    try values.append(arena, .{ .string = w.name });
    try values.append(arena, if (w.description) |v| .{ .string = v } else .null);
    try values.append(arena, .{ .integer = w.tx_rf_chain });
    try values.append(arena, .{ .float = if (w.antenna_gain_db == 0) 0 else w.antenna_gain_db });
    try values.append(arena, if (w.latitude) |v| .{ .float = if (v == 0) 0 else v } else .null);
    try values.append(arena, if (w.longitude) |v| .{ .float = if (v == 0) 0 else v } else .null);
    try values.append(arena, if (w.altitude_m) |v| .{ .float = if (v == 0) 0 else v } else .null);
    try values.append(arena, .{ .bool = w.enabled });
    if (w.transport == .basic_station) try values.append(arena, .{ .string = w.transport.wire() });
    if (w.beacon_enabled or w.class_b_downlink) {
        try values.append(arena, .{ .bool = w.beacon_enabled });
        try values.append(arena, .{ .bool = w.class_b_downlink });
    }
    return std.json.Stringify.valueAlloc(arena, .{ .array = values.items }, .{});
}

fn gatewayDependents(arena: Allocator, db: *Store.T, tenant: domain.TenantId, gateway: domain.Eui64) anyerror![]const ApiErrors.ResourceRef {
    var refs: std.ArrayList(ApiErrors.ResourceRef) = .empty;
    const tenant_text = tenant.toString();
    const gateway_text = gateway.toString();
    inline for (.{
        .{ .resource = "uplink", .table = "uplink_receptions", .key = "uplink_id" },
        .{ .resource = "downlink", .table = "downlink_attempts", .key = "downlink_id" },
    }) |dep| {
        const sql = "SELECT " ++ dep.key ++ " FROM " ++ dep.table ++ " WHERE tenant_id = ? AND gateway_eui = ? ORDER BY " ++ dep.key ++ " LIMIT ?";
        var rows = try db.query(sql, &.{ Db.text(tenant_text), Db.text(&gateway_text), Db.int(@intCast(ApiErrors.max_dependents - refs.items.len)) });
        defer rows.deinit();
        while (refs.items.len < ApiErrors.max_dependents and try rows.next()) {
            try refs.append(arena, .{ .resource = dep.resource, .id = try arena.dupe(u8, rows.columnText(0)) });
        }
    }
    if (refs.items.len == 0) try refs.append(arena, .{ .resource = "gateway", .id = try arena.dupe(u8, &gateway_text) });
    return refs.items;
}

fn translate(comptime Exc: type, failure: Declared) ?Exc {
    return switch (failure) {
        .unauthenticated => |v| make(Exc, "unauthenticated", v),
        .denied => |v| make(Exc, "denied", v),
        .invalid => |v| make(Exc, "invalid", v),
        .not_found => |v| make(Exc, "not_found", v),
        .conflict => |v| make(Exc, "conflict", v),
        .in_use => |v| make(Exc, "in_use", v),
        .overloaded => |v| make(Exc, "overloaded", v),
        .unavailable => |v| make(Exc, "unavailable", v),
    };
}
fn make(comptime Exc: type, comptime field: []const u8, value: anytype) ?Exc {
    if (!@hasField(Exc, field)) return null;
    return @unionInit(Exc, field, value);
}

// PORT STATUS
// source: vendor/tagline-idl/tagline/v1/network.thrift (GatewayService)
// note: implemented from contract because original OCaml source is absent from this checkout.
