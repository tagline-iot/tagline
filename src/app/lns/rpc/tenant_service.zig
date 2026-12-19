//! Tenant administration RPC handlers, implemented from the v1 Thrift contract.

const std = @import("std");
const Allocator = std.mem.Allocator;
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
const Scope = @import("scope.zig").Scope;
const Timestamp = @import("timestamp.zig");
const Tenancy = @import("tenancy.zig").Tenancy;
const Validate = @import("validate.zig");
const Result = @import("../../../lib/result.zig").Result;
const Thrift = @import("../../../lib/thrift/wire.zig");

const Method = enum { list, get, update, delete, bootstrap };
const Response = union(enum) {
    list: Tenancy.TenantPage,
    tenant: Tenancy.Tenant,
    deleted: void,
    bootstrap: Tenancy.TenantBootstrapResult,
};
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

    pub fn init(allocator: Allocator, request_env: *Request.Env, services: *ServiceEnv, authenticator: *Authenticator) Service {
        return .{ .allocator = allocator, .request_env = request_env, .services = services, .authenticator = authenticator };
    }

    pub fn handler(self: *Service) Handler {
        return .{ .service = self };
    }
};

pub const Handler = struct {
    service: *Service,

    pub fn listTenants(self: *Handler, reply: anytype, args: Tenancy.TenantService.listTenants_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .list) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.page) |page| state.page = .{ .limit = page.limit, .cursor = if (page.cursor) |c| state.arena().dupe(u8, c) catch return state.immediateFail(error.OutOfMemory) else null };
        state.begin();
    }

    pub fn getTenant(self: *Handler, reply: anytype, args: Tenancy.TenantService.getTenant_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .get) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.tenant_id) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
        state.begin();
    }

    pub fn updateTenant(self: *Handler, reply: anytype, args: Tenancy.TenantService.updateTenant_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .update) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.tenant_id) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
        state.expected_revision = args.expected_revision;
        if (args.tenant) |value| state.update_value = .{
            .name = state.arena().dupe(u8, value.name) catch return state.immediateFail(error.OutOfMemory),
            .enabled = value.enabled,
        };
        state.begin();
    }

    pub fn deleteTenant(self: *Handler, reply: anytype, args: Tenancy.TenantService.deleteTenant_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .delete) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.tenant_id) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
        state.begin();
    }

    pub fn bootstrap(self: *Handler, reply: anytype, args: Tenancy.TenantService.bootstrap_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .bootstrap) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.request) |value| state.bootstrap_value = .{
            .id = state.arena().dupe(u8, value.id) catch return state.immediateFail(error.OutOfMemory),
            .name = state.arena().dupe(u8, value.name) catch return state.immediateFail(error.OutOfMemory),
            .gateway_eui = state.arena().dupe(u8, value.gateway_eui) catch return state.immediateFail(error.OutOfMemory),
            .gateway_name = state.arena().dupe(u8, value.gateway_name) catch return state.immediateFail(error.OutOfMemory),
            .net_id = state.arena().dupe(u8, value.net_id) catch return state.immediateFail(error.OutOfMemory),
        };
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
        expected_revision: ?i64 = null,
        update_value: ?Tenancy.TenantUpdate = null,
        bootstrap_value: ?Tenancy.TenantBootstrap = null,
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
            self.operation.start(
                self.service.request_env,
                self,
                self.arena(),
                .global,
                switch (self.method) {
                    .list, .get => .tenants_read,
                    .update => .tenants_write,
                    .delete, .bootstrap => .operator,
                },
                Request.connectionLimiter(self.responder.call.connection_context),
                null,
                self.request_context,
                .{ .context = self, .call = authRetired },
                runAfterAuth,
                requestDone,
            ) catch self.immediateFail(error.InvalidArgument);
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
                .update => raw.update(),
                .delete => raw.delete(),
                .bootstrap => raw.bootstrap(),
            }
        }

        fn list(self: *Self) void {
            const valid = Validate.page(self.page);
            if (valid == .err) return self.finishApi(valid.err);
            self.startStore(.read);
        }

        fn get(self: *Self) void {
            if (self.parseId() == .err) return self.finishApi(self.parseId().err);
            self.startStore(.read);
        }

        fn update(self: *Self) void {
            if (self.parseId() == .err) return self.finishApi(self.parseId().err);
            const revision = Validate.revision("expected_revision", self.expected_revision orelse return self.finishApi(ApiError.invalidArg("expected_revision", "missing")));
            if (revision == .err) return self.finishApi(revision.err);
            const input = self.update_value orelse return self.finishApi(ApiError.invalidArg("tenant", "missing"));
            const name = Validate.name("tenant.name", input.name);
            if (name == .err) return self.finishApi(name.err);
            self.startStore(.write);
        }

        fn delete(self: *Self) void {
            if (self.parseId() == .err) return self.finishApi(self.parseId().err);
            self.startStore(.write);
        }

        fn bootstrap(self: *Self) void {
            const req = self.bootstrap_value orelse return self.finishApi(ApiError.invalidArg("request", "missing"));
            if (req.id.len > 55) return self.finishApi(ApiError.invalidArg("request.id", "too_long"));
            if (domain.TenantId.ofString(req.id)) |_| {} else |_| return self.finishApi(ApiError.invalidArg("request.id", "malformed"));
            if (Validate.name("request.name", req.name) == .err) return self.finishApi(Validate.name("request.name", req.name).err);
            if (Validate.name("request.gateway_name", req.gateway_name) == .err) return self.finishApi(Validate.name("request.gateway_name", req.gateway_name).err);
            if (domain.Eui64.ofString(req.gateway_eui)) |_| {} else |_| return self.finishApi(ApiError.invalidArg("request.gateway_eui", "malformed"));
            if (req.net_id.len != 6) return self.finishApi(ApiError.invalidArg("request.net_id", "malformed"));
            for (req.net_id) |c| if (!((c >= '0' and c <= '9') or (c >= 'a' and c <= 'f'))) return self.finishApi(ApiError.invalidArg("request.net_id", "malformed"));
            self.startStore(.write);
        }

        fn parseId(self: *Self) Result(domain.TenantId, ApiError) {
            const raw = self.raw_id orelse return .{ .err = ApiError.invalidArg("tenant_id", "missing") };
            return .{ .ok = domain.TenantId.ofString(raw) catch return .{ .err = ApiError.invalidArg("tenant_id", "malformed") } };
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
                .update => self.writeUpdate(db),
                .delete => self.writeDelete(db),
                .bootstrap => self.writeBootstrap(db),
            };
        }

        fn readList(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const page = Validate.page(self.page).ok;
            const rows = if (self.authorized.?.principal.isOperator())
                Store.Management.Tenants.listAll(db, self.arena(), .{ .limit = @intCast(page.limit), .cursor = page.cursor })
            else blk: {
                if (page.cursor != null) return .{ .ok = .{ .err = ApiError.invalidArg("page.cursor", "malformed") } };
                const own = Store.Management.Tenants.get(db, self.arena(), self.authorized.?.tenant, self.authorized.?.tenant);
                break :blk switch (own) {
                    .ok => |row| Result(Store.Management.Page(Store.Management.Tenants.Row), Store.Management.Error){ .ok = .{ .items = &.{row}, .next_cursor = null } },
                    .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "tenant", .id = self.authorized.?.tenant.toString(), .field = "" }, err) } },
                };
            };
            const result = switch (rows) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "tenant", .id = "", .field = "page.cursor" }, err) } },
            };
            const tenants = try self.arena().alloc(Tenancy.Tenant, result.items.len);
            for (result.items, tenants) |row, *out| out.* = switch (try toTenant(self.arena(), row)) {
                .ok => |tenant| tenant,
                .err => |err| return .{ .ok = .{ .err = err } },
            };
            return .{ .ok = .{ .ok = .{ .list = .{ .tenants = tenants, .next_cursor = result.next_cursor } } } };
        }

        fn readOne(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const id = self.parseId().ok;
            if (!self.authorized.?.principal.isOperator() and !id.eql(self.authorized.?.tenant)) return .{ .ok = .{ .err = .{ .not_found = .{ .resource = "tenant", .id = self.raw_id.? } } } };
            const row = Store.Management.Tenants.get(db, self.arena(), id, id);
            return switch (row) {
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "tenant", .id = self.raw_id.?, .field = "tenant_id" }, err) } },
                .ok => |value| switch (try toTenant(self.arena(), value)) {
                    .ok => |tenant| .{ .ok = .{ .ok = .{ .tenant = tenant } } },
                    .err => |err| .{ .ok = .{ .err = err } },
                },
            };
        }

        fn writeUpdate(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const id = self.parseId().ok;
            if (!self.authorized.?.principal.isOperator() and !id.eql(self.authorized.?.tenant)) return .{ .ok = .{ .err = .{ .not_found = .{ .resource = "tenant", .id = self.raw_id.? } } } };
            const value = self.update_value.?;
            const revision = Validate.revision("expected_revision", self.expected_revision.?).ok;
            const result = Store.Management.Tenants.update(db, self.arena(), id, self.management_context.?, revision, .{ .name = value.name, .enabled = value.enabled });
            switch (result) {
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "tenant", .id = self.raw_id.?, .field = "tenant" }, err) } },
                .ok => {},
            }
            const row = Store.Management.Tenants.get(db, self.arena(), id, id);
            return switch (row) {
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "tenant", .id = self.raw_id.?, .field = "" }, err) } },
                .ok => |v| switch (try toTenant(self.arena(), v)) {
                    .ok => |tenant| .{ .ok = .{ .ok = .{ .tenant = tenant } } },
                    .err => |err| .{ .ok = .{ .err = err } },
                },
            };
        }

        fn writeDelete(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const id = self.parseId().ok;
            const row = Store.Management.Tenants.get(db, self.arena(), id, id);
            const tenant = switch (row) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "tenant", .id = self.raw_id.?, .field = "tenant_id" }, err) } },
            };
            return switch (Store.Management.Tenants.delete(db, self.arena(), id, self.management_context.?, tenant.revision)) {
                .ok => .{ .ok = .{ .ok = .{ .deleted = {} } } },
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "tenant", .id = self.raw_id.?, .field = "tenant_id" }, err) } },
            };
        }

        fn writeBootstrap(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const req = self.bootstrap_value.?;
            const id = domain.TenantId.ofString(req.id) catch unreachable;
            var idem: ?Store.Management.Idempotency = null;
            if (self.request_context.?.idempotency_key) |key| {
                var fingerprint: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(std.mem.concat(self.arena(), u8, &.{ req.id, "\x00", req.name, "\x00", req.gateway_eui, "\x00", req.gateway_name, "\x00", req.net_id }) catch return error.OutOfMemory, &fingerprint, .{});
                idem = .{ .key = key, .fingerprint = &fingerprint };
            }
            const eui = domain.Eui64.ofString(req.gateway_eui) catch unreachable;
            const created = Store.Management.Tenants.bootstrap(db, self.arena(), id, self.management_context.?, idem, .{ .name = req.name, .gateway_eui = eui, .gateway_name = req.gateway_name, .net_id = req.net_id });
            const value = switch (created) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "tenant", .id = req.id, .field = "request" }, err) } },
            };
            const row = Store.Management.Tenants.createdRow(self.arena(), value.tenant);
            const tenant = switch (row) {
                .ok => |v| switch (try toTenant(self.arena(), v)) {
                    .ok => |tenant| tenant,
                    .err => |err| return .{ .ok = .{ .err = err } },
                },
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "tenant", .id = req.id, .field = "" }, err) } },
            };
            return .{ .ok = .{ .ok = .{ .bootstrap = .{
                .tenant = tenant,
                .network_policy_id = try self.arena().dupe(u8, value.network_policy_id.toString()),
                .area_id = try self.arena().dupe(u8, value.area_id.toString()),
                .application_id = try self.arena().dupe(u8, value.application_id.toString()),
                .device_group_id = try self.arena().dupe(u8, value.device_group_id.toString()),
                .device_profile_id = try self.arena().dupe(u8, value.device_profile_id.toString()),
                .gateway_eui = try self.arena().dupe(u8, &value.gateway_eui.toString()),
            } } } };
        }

        fn storageDone(self: *Self, result: anyerror!Result(StoreResult, ApiError)) void {
            const outcome = result catch {
                self.handler_done.?(&self.operation, error.StorageFailed);
                self.store_pending = false;
                self.maybeDestroy();
                return;
            };
            switch (outcome) {
                .err => |err| self.handler_done.?(&self.operation, .{ .err = err }),
                .ok => |inner| switch (inner) {
                    .ok => |value| self.handler_done.?(&self.operation, .{ .ok = value }),
                    .err => |err| self.handler_done.?(&self.operation, .{ .err = err }),
                },
            }
            self.store_pending = false;
            self.maybeDestroy();
        }

        fn mapStoreError(err: Store.Management.Error) ApiError {
            return ApiErrors.ofManagement(.{ .resource = "tenant", .id = "", .field = "" }, err);
        }

        fn finishApi(self: *Self, err: ApiError) void {
            if (self.operation.finished) return;
            self.handler_done.?(&self.operation, .{ .err = err });
        }

        fn requestDone(self: *Self, outcome: Request.Outcome(Response, Declared)) void {
            if (self.completed) return;
            self.completed = true;
            if (self.isActive()) switch (outcome) {
                .ok => |value| self.sendResponse(value),
                .declared => |failure| self.sendDeclared(failure),
                .failed => |request_id| self.responder.internalError(request_id),
            };
            self.maybeDestroy();
        }

        fn sendResponse(self: *Self, value: Response) void {
            switch (self.method) {
                .list => {
                    var reply: Tenancy.TenantService.AsyncDispatcher(Handler, Call).listTenants_reply = .{ .responder = self.responder };
                    reply.ok(value.list);
                },
                .get => {
                    var reply: Tenancy.TenantService.AsyncDispatcher(Handler, Call).getTenant_reply = .{ .responder = self.responder };
                    reply.ok(value.tenant);
                },
                .update => {
                    var reply: Tenancy.TenantService.AsyncDispatcher(Handler, Call).updateTenant_reply = .{ .responder = self.responder };
                    reply.ok(value.tenant);
                },
                .delete => {
                    var reply: Tenancy.TenantService.AsyncDispatcher(Handler, Call).deleteTenant_reply = .{ .responder = self.responder };
                    reply.ok();
                },
                .bootstrap => {
                    var reply: Tenancy.TenantService.AsyncDispatcher(Handler, Call).bootstrap_reply = .{ .responder = self.responder };
                    reply.ok(value.bootstrap);
                },
            }
        }

        fn sendDeclared(self: *Self, failure: Declared) void {
            switch (self.method) {
                .list => {
                    const E = Tenancy.TenantService.listTenants_exception;
                    const mapped = translate(E, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Tenancy.TenantService.AsyncDispatcher(Handler, Call).listTenants_reply = .{ .responder = self.responder };
                    reply.declared(mapped);
                },
                .get => {
                    const E = Tenancy.TenantService.getTenant_exception;
                    const mapped = translate(E, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Tenancy.TenantService.AsyncDispatcher(Handler, Call).getTenant_reply = .{ .responder = self.responder };
                    reply.declared(mapped);
                },
                .update => {
                    const E = Tenancy.TenantService.updateTenant_exception;
                    const mapped = translate(E, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Tenancy.TenantService.AsyncDispatcher(Handler, Call).updateTenant_reply = .{ .responder = self.responder };
                    reply.declared(mapped);
                },
                .delete => {
                    const E = Tenancy.TenantService.deleteTenant_exception;
                    const mapped = translate(E, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Tenancy.TenantService.AsyncDispatcher(Handler, Call).deleteTenant_reply = .{ .responder = self.responder };
                    reply.declared(mapped);
                },
                .bootstrap => {
                    const E = Tenancy.TenantService.bootstrap_exception;
                    const mapped = translate(E, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Tenancy.TenantService.AsyncDispatcher(Handler, Call).bootstrap_reply = .{ .responder = self.responder };
                    reply.declared(mapped);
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

fn toTenant(arena: Allocator, row: Store.Management.Tenants.Row) Allocator.Error!Result(Tenancy.Tenant, ApiError) {
    const created = Timestamp.ofSql(row.created_at) orelse return .{ .err = .internal };
    const updated = Timestamp.ofSql(row.updated_at) orelse return .{ .err = .internal };
    return .{ .ok = .{ .id = try arena.dupe(u8, row.tenant_id.toString()), .name = try arena.dupe(u8, row.name), .enabled = row.enabled, .revision = row.revision.toInt64(), .created_at = created, .updated_at = updated } };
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
// source: vendor/tagline-idl/tagline/v1/tenancy.thrift (TenantService)
// note: original OCaml source was absent from this checkout; implemented against the contract and store management API.
