//! Device group management RPC handlers, implemented from the v1 Thrift contract.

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
const Devices = @import("devices.zig").Devices;
const Scope = @import("scope.zig").Scope;
const Tenancy = @import("tenancy.zig").Tenancy;
const Validate = @import("validate.zig");
const Timestamp = @import("timestamp.zig");
const Result = @import("../../../lib/result.zig").Result;
const Thrift = @import("../../../lib/thrift/wire.zig");

pub const Write = struct { network_policy_id: domain.ResourceId, name: []const u8, description: ?[]const u8, enabled: bool };

pub fn validateWrite(arena: Allocator, value: ?*const Devices.DeviceGroupWrite) Allocator.Error!Result(Write, ApiError) {
    const input = value orelse return .{ .err = ApiError.invalidArg("device_group", "missing") };
    const policy_id = Validate.resourceId("device_group.network_policy_id", input.network_policy_id);
    if (policy_id == .err) return .{ .err = policy_id.err };
    const name = Validate.name("device_group.name", input.name);
    if (name == .err) return .{ .err = name.err };
    var description: ?[]const u8 = null;
    if (input.description) |text| {
        const valid = Validate.description("device_group.description", text);
        if (valid == .err) return .{ .err = valid.err };
        description = try arena.dupe(u8, valid.ok);
    }
    return .{ .ok = .{ .network_policy_id = policy_id.ok, .name = try arena.dupe(u8, name.ok), .description = description, .enabled = input.enabled } };
}

const Method = enum { list, get, create, update, delete };
const Response = union(enum) { list: Devices.DeviceGroupPage, device_group: Devices.DeviceGroup, deleted: void };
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

    pub fn listDeviceGroups(self: *Handler, reply: anytype, args: Devices.DeviceGroupService.listDeviceGroups_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .list) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.page) |page| state.page = .{ .limit = page.limit, .cursor = if (page.cursor) |c| state.arena().dupe(u8, c) catch return state.immediateFail(error.OutOfMemory) else null };
        state.begin();
    }

    pub fn getDeviceGroup(self: *Handler, reply: anytype, args: Devices.DeviceGroupService.getDeviceGroup_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .get) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.device_group_id) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
        state.begin();
    }

    pub fn createDeviceGroup(self: *Handler, reply: anytype, args: Devices.DeviceGroupService.createDeviceGroup_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .create) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.device_group) |value| state.write_value = .{
            .network_policy_id = state.arena().dupe(u8, value.network_policy_id) catch return state.immediateFail(error.OutOfMemory),
            .name = state.arena().dupe(u8, value.name) catch return state.immediateFail(error.OutOfMemory),
            .description = if (value.description) |v| state.arena().dupe(u8, v) catch return state.immediateFail(error.OutOfMemory) else null,
            .enabled = value.enabled,
        };
        state.begin();
    }

    pub fn updateDeviceGroup(self: *Handler, reply: anytype, args: Devices.DeviceGroupService.updateDeviceGroup_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .update) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.device_group_id) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
        state.expected_revision = args.expected_revision;
        if (args.device_group) |value| state.write_value = .{
            .network_policy_id = state.arena().dupe(u8, value.network_policy_id) catch return state.immediateFail(error.OutOfMemory),
            .name = state.arena().dupe(u8, value.name) catch return state.immediateFail(error.OutOfMemory),
            .description = if (value.description) |v| state.arena().dupe(u8, v) catch return state.immediateFail(error.OutOfMemory) else null,
            .enabled = value.enabled,
        };
        state.begin();
    }

    pub fn deleteDeviceGroup(self: *Handler, reply: anytype, args: Devices.DeviceGroupService.deleteDeviceGroup_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .delete) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.device_group_id) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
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
        id: ?domain.ResourceId = null,
        expected_revision: ?i64 = null,
        write_value: ?Devices.DeviceGroupWrite = null,
        auth_pending: bool = true,
        store_pending: bool = false,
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
            self.operation.start(self.service.request_env, self, self.arena(), .tenant_scoped, if (self.method == .list or self.method == .get) .profiles_read else .profiles_write, Request.connectionLimiter(self.responder.call.connection_context), null, self.request_context, .{ .context = self, .call = authRetired }, runAfterAuth, requestDone) catch self.immediateFail(error.InvalidArgument);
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

        fn parseId(self: *Self) Result(domain.ResourceId, ApiError) {
            const text = self.raw_id orelse return .{ .err = ApiError.invalidArg("device_group_id", "missing") };
            return .{ .ok = domain.ResourceId.ofString(text) catch return .{ .err = ApiError.invalidArg("device_group_id", "malformed") } };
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
            self.startStore(.write);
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
            const rows = Store.Management.DeviceGroups.list(db, self.arena(), self.authorized.?.tenant, .{ .limit = @intCast(page.limit), .cursor = page.cursor });
            const result = switch (rows) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device_group", .id = "", .field = "page.cursor" }, err) } },
            };
            const out = try self.arena().alloc(Devices.DeviceGroup, result.items.len);
            for (result.items, out) |row, *value| value.* = switch (try toDeviceGroup(self.arena(), row)) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = err } },
            };
            return .{ .ok = .{ .ok = .{ .list = .{ .device_groups = out, .next_cursor = result.next_cursor } } } };
        }
        fn readOne(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const row = Store.Management.DeviceGroups.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
            return switch (row) {
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device_group", .id = self.raw_id.?, .field = "device_group_id" }, err) } },
                .ok => |value| switch (try toDeviceGroup(self.arena(), value)) {
                    .ok => |v| .{ .ok = .{ .ok = .{ .device_group = v } } },
                    .err => |err| .{ .ok = .{ .err = err } },
                },
            };
        }
        fn writeCreate(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            if (self.policyError(db)) |err| return .{ .ok = .{ .err = err } };
            const id = self.service.services.generateId();
            var idem: ?Store.Management.Idempotency = null;
            if (self.request_context.?.idempotency_key) |key| {
                const w = self.write.?;
                const canonical = try std.json.Stringify.valueAlloc(self.arena(), .{ w.network_policy_id.toString(), w.name, w.description, w.enabled }, .{});
                var hash: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(canonical, &hash, .{});
                idem = .{ .key = key, .fingerprint = &hash };
            }
            const created = Store.Management.DeviceGroups.create(db, self.arena(), self.authorized.?.tenant, self.management_context.?, idem, id, .{ .network_policy_id = self.write.?.network_policy_id, .name = self.write.?.name, .description = self.write.?.description, .enabled = self.write.?.enabled });
            const receipt = switch (created) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device_group", .id = "", .field = "device_group" }, err) } },
            };
            const row = Store.Management.DeviceGroups.createdRow(self.arena(), receipt);
            return switch (row) {
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device_group", .id = "", .field = "" }, err) } },
                .ok => |value| switch (try toDeviceGroup(self.arena(), value)) {
                    .ok => |v| .{ .ok = .{ .ok = .{ .device_group = v } } },
                    .err => |err| .{ .ok = .{ .err = err } },
                },
            };
        }
        fn writeUpdate(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            if (self.policyError(db)) |err| return .{ .ok = .{ .err = err } };
            const revision = Validate.revision("expected_revision", self.expected_revision.?).ok;
            const result = Store.Management.DeviceGroups.update(db, self.arena(), self.authorized.?.tenant, self.management_context.?, self.id.?, revision, .{ .network_policy_id = self.write.?.network_policy_id, .name = self.write.?.name, .description = self.write.?.description, .enabled = self.write.?.enabled });
            switch (result) {
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device_group", .id = self.raw_id.?, .field = "device_group" }, err) } },
                .ok => {},
            }
            return self.readOne(db);
        }
        fn policyError(self: *Self, db: *Store.T) ?ApiError {
            const policy = self.write.?.network_policy_id;
            return switch (Store.Management.NetworkPolicies.get(db, self.arena(), self.authorized.?.tenant, policy)) {
                .ok => null,
                .err => |err| ApiErrors.ofManagement(.{ .resource = "network_policy", .id = self.write_value.?.network_policy_id, .field = "device_group.network_policy_id" }, err),
            };
        }
        fn writeDelete(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const row = Store.Management.DeviceGroups.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
            const value = switch (row) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device_group", .id = self.raw_id.?, .field = "device_group_id" }, err) } },
            };
            return switch (Store.Management.DeviceGroups.delete(db, self.arena(), self.authorized.?.tenant, self.management_context.?, self.id.?, value.revision)) {
                .ok => .{ .ok = .{ .ok = .{ .deleted = {} } } },
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device_group", .id = self.raw_id.?, .field = "device_group_id" }, err) } },
            };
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
                    .ok => |v| self.handler_done.?(&self.operation, .{ .ok = v }),
                    .err => |err| self.handler_done.?(&self.operation, .{ .err = err }),
                },
            }
            self.store_pending = false;
            self.maybeDestroy();
        }
        fn mapStoreError(err: Store.Management.Error) ApiError {
            return ApiErrors.ofManagement(.{ .resource = "device_group", .id = "", .field = "" }, err);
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
                    var reply: Devices.DeviceGroupService.AsyncDispatcher(Handler, Call).listDeviceGroups_reply = .{ .responder = self.responder };
                    reply.ok(value.list);
                },
                .get, .create, .update => {
                    const app = value.device_group;
                    switch (self.method) {
                        .get => {
                            var reply: Devices.DeviceGroupService.AsyncDispatcher(Handler, Call).getDeviceGroup_reply = .{ .responder = self.responder };
                            reply.ok(app);
                        },
                        .create => {
                            var reply: Devices.DeviceGroupService.AsyncDispatcher(Handler, Call).createDeviceGroup_reply = .{ .responder = self.responder };
                            reply.ok(app);
                        },
                        .update => {
                            var reply: Devices.DeviceGroupService.AsyncDispatcher(Handler, Call).updateDeviceGroup_reply = .{ .responder = self.responder };
                            reply.ok(app);
                        },
                        else => unreachable,
                    }
                },
                .delete => {
                    var reply: Devices.DeviceGroupService.AsyncDispatcher(Handler, Call).deleteDeviceGroup_reply = .{ .responder = self.responder };
                    reply.ok();
                },
            }
        }
        fn sendDeclared(self: *Self, failure: Declared) void {
            switch (self.method) {
                .list => {
                    const e = translate(Devices.DeviceGroupService.listDeviceGroups_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Devices.DeviceGroupService.AsyncDispatcher(Handler, Call).listDeviceGroups_reply = .{ .responder = self.responder };
                    reply.declared(e);
                },
                .get => {
                    const e = translate(Devices.DeviceGroupService.getDeviceGroup_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Devices.DeviceGroupService.AsyncDispatcher(Handler, Call).getDeviceGroup_reply = .{ .responder = self.responder };
                    reply.declared(e);
                },
                .create => {
                    const e = translate(Devices.DeviceGroupService.createDeviceGroup_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Devices.DeviceGroupService.AsyncDispatcher(Handler, Call).createDeviceGroup_reply = .{ .responder = self.responder };
                    reply.declared(e);
                },
                .update => {
                    const e = translate(Devices.DeviceGroupService.updateDeviceGroup_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Devices.DeviceGroupService.AsyncDispatcher(Handler, Call).updateDeviceGroup_reply = .{ .responder = self.responder };
                    reply.declared(e);
                },
                .delete => {
                    const e = translate(Devices.DeviceGroupService.deleteDeviceGroup_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Devices.DeviceGroupService.AsyncDispatcher(Handler, Call).deleteDeviceGroup_reply = .{ .responder = self.responder };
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

fn toDeviceGroup(arena: Allocator, row: Store.Management.DeviceGroups.Row) Allocator.Error!Result(Devices.DeviceGroup, ApiError) {
    const created = Timestamp.ofSql(row.created_at) orelse return .{ .err = .internal };
    const updated = Timestamp.ofSql(row.updated_at) orelse return .{ .err = .internal };
    return .{ .ok = .{
        .id = try arena.dupe(u8, row.id.toString()),
        .tenant_id = try arena.dupe(u8, row.tenant_id.toString()),
        .network_policy_id = try arena.dupe(u8, row.network_policy_id.toString()),
        .name = try arena.dupe(u8, row.name),
        .description = if (row.description) |value| try arena.dupe(u8, value) else null,
        .enabled = row.enabled,
        .revision = row.revision.toInt64(),
        .created_at = created,
        .updated_at = updated,
    } };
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
// source: vendor/tagline-idl/tagline/v1/devices.thrift (DeviceGroupService)
// note: implemented from contract because original OCaml source is absent from this checkout.
