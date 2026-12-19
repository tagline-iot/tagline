//! Immutable device profile RPC handlers, implemented from devices.thrift.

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
const Timestamp = @import("timestamp.zig");
const Validate = @import("validate.zig");
const Result = @import("../../../lib/result.zig").Result;
const Thrift = @import("../../../lib/thrift/wire.zig");

pub const Write = struct {
    group_id: domain.ResourceId,
    application_id: domain.ResourceId,
    name: []const u8,
    profile_revision: domain.Revision,
    lorawan_version: Common.LorawanVersion,
    region: Common.Region,
    device_class: Common.DeviceClass,
    activation_mode: Common.ActivationMode,
    adr_enabled: bool,
    max_data_rate: ?i64,
    rx1_delay: i64,
    ping_slot_periodicity: ?i64,
    class_b_timeout_s: ?i64,
};

pub fn validateCreate(arena: Allocator, input: ?*const Devices.DeviceProfileCreate) Allocator.Error!Result(Write, ApiError) {
    const value = input orelse return .{ .err = ApiError.invalidArg("device_profile", "missing") };
    const group = Validate.resourceId("device_profile.device_group_id", value.device_group_id);
    if (group == .err) return .{ .err = group.err };
    const app = Validate.resourceId("device_profile.application_id", value.application_id);
    if (app == .err) return .{ .err = app.err };
    const name = Validate.name("device_profile.name", value.name);
    if (name == .err) return .{ .err = name.err };
    if (value.profile_revision < 1) return .{ .err = ApiError.invalidArg("device_profile.profile_revision", "out_of_range") };
    const lorawan = Validate.lorawanVersion("device_profile.lorawan_version", value.lorawan_version);
    if (lorawan == .err) return .{ .err = lorawan.err };
    const region = Validate.region("device_profile.region", value.region);
    if (region == .err) return .{ .err = region.err };
    const class = Validate.deviceClass("device_profile.device_class", value.device_class);
    if (class == .err) return .{ .err = class.err };
    const activation = Validate.activationMode("device_profile.activation_mode", value.activation_mode);
    if (activation == .err) return .{ .err = activation.err };
    if (value.max_data_rate) |rate| if (rate < 0 or rate > 7) return .{ .err = ApiError.invalidArg("device_profile.max_data_rate", "out_of_range") };
    if (value.rx1_delay < 1 or value.rx1_delay > 15) return .{ .err = ApiError.invalidArg("device_profile.rx1_delay", "out_of_range") };
    if (value.device_class != .B and value.ping_slot_periodicity != null) return .{ .err = ApiError.invalidArg("device_profile.ping_slot_periodicity", "unsupported_feature") };
    if (value.device_class != .B and value.class_b_timeout_s != null) return .{ .err = ApiError.invalidArg("device_profile.class_b_timeout_s", "unsupported_feature") };
    if (value.ping_slot_periodicity) |period| if (period < 0 or period > 7) return .{ .err = ApiError.invalidArg("device_profile.ping_slot_periodicity", "out_of_range") };
    if (value.class_b_timeout_s) |timeout| if (timeout < 1) return .{ .err = ApiError.invalidArg("device_profile.class_b_timeout_s", "out_of_range") };
    return .{ .ok = .{
        .group_id = group.ok,
        .application_id = app.ok,
        .name = try arena.dupe(u8, name.ok),
        .profile_revision = domain.Revision.ofInt64(value.profile_revision) catch return .{ .err = ApiError.invalidArg("device_profile.profile_revision", "out_of_range") },
        .lorawan_version = value.lorawan_version,
        .region = value.region,
        .device_class = value.device_class,
        .activation_mode = value.activation_mode,
        .adr_enabled = value.adr_enabled,
        .max_data_rate = if (value.max_data_rate) |v| v else null,
        .rx1_delay = value.rx1_delay,
        .ping_slot_periodicity = if (value.device_class == .B) (value.ping_slot_periodicity orelse 7) else null,
        .class_b_timeout_s = if (value.device_class == .B) (value.class_b_timeout_s orelse 7200) else null,
    } };
}

const Method = enum { list, get, create, delete };
const Response = union(enum) { list: Devices.DeviceProfilePage, profile: Devices.DeviceProfile, deleted: void };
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

    pub fn listDeviceProfiles(self: *Handler, reply: anytype, args: Devices.DeviceProfileService.listDeviceProfiles_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .list) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.page) |page| state.page = .{ .limit = page.limit, .cursor = if (page.cursor) |c| state.arena().dupe(u8, c) catch return state.immediateFail(error.OutOfMemory) else null };
        state.begin();
    }

    pub fn getDeviceProfile(self: *Handler, reply: anytype, args: Devices.DeviceProfileService.getDeviceProfile_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .get) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.device_profile_id) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
        state.begin();
    }

    pub fn createDeviceProfile(self: *Handler, reply: anytype, args: Devices.DeviceProfileService.createDeviceProfile_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .create) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.device_profile) |value| state.create_value = .{
            .device_group_id = state.arena().dupe(u8, value.device_group_id) catch return state.immediateFail(error.OutOfMemory),
            .application_id = state.arena().dupe(u8, value.application_id) catch return state.immediateFail(error.OutOfMemory),
            .name = state.arena().dupe(u8, value.name) catch return state.immediateFail(error.OutOfMemory),
            .profile_revision = value.profile_revision,
            .lorawan_version = value.lorawan_version,
            .region = value.region,
            .device_class = value.device_class,
            .activation_mode = value.activation_mode,
            .adr_enabled = value.adr_enabled,
            .max_data_rate = value.max_data_rate,
            .rx1_delay = value.rx1_delay,
            .ping_slot_periodicity = value.ping_slot_periodicity,
            .class_b_timeout_s = value.class_b_timeout_s,
        };
        state.begin();
    }

    pub fn deleteDeviceProfile(self: *Handler, reply: anytype, args: Devices.DeviceProfileService.deleteDeviceProfile_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .delete) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.device_profile_id) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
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
        create_value: ?Devices.DeviceProfileCreate = null,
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
                .delete => raw.delete(),
            }
        }
        fn parseId(self: *Self) Result(domain.ResourceId, ApiError) {
            const text = self.raw_id orelse return .{ .err = ApiError.invalidArg("device_profile_id", "missing") };
            return .{ .ok = domain.ResourceId.ofString(text) catch return .{ .err = ApiError.invalidArg("device_profile_id", "malformed") } };
        }
        fn list(self: *Self) void {
            if (Validate.page(self.page) == .err) return self.finishApi(Validate.page(self.page).err);
            self.startStore(.read);
        }
        fn get(self: *Self) void {
            const id = self.parseId();
            if (id == .err) return self.finishApi(id.err);
            self.raw_id = self.arena().dupe(u8, self.raw_id.?) catch return self.immediateFail(error.OutOfMemory);
            self.id = id.ok;
            self.startStore(.read);
        }
        fn create(self: *Self) void {
            self.write = switch (validateCreate(self.arena(), if (self.create_value) |*v| v else null) catch return self.immediateFail(error.OutOfMemory)) {
                .ok => |value| value,
                .err => |err| return self.finishApi(err),
            };
            self.startStore(.write);
        }
        fn delete(self: *Self) void {
            const id = self.parseId();
            if (id == .err) return self.finishApi(id.err);
            self.id = id.ok;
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
                .delete => self.writeDelete(db),
            };
        }
        fn readList(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const page = Validate.page(self.page).ok;
            const rows = Store.Management.DeviceProfiles.list(db, self.arena(), self.authorized.?.tenant, .{ .limit = @intCast(page.limit), .cursor = page.cursor });
            const result = switch (rows) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device_profile", .id = "", .field = "page.cursor" }, err) } },
            };
            const out = try self.arena().alloc(Devices.DeviceProfile, result.items.len);
            for (result.items, out) |row, *value| value.* = switch (try toDeviceProfile(self.arena(), row)) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = err } },
            };
            return .{ .ok = .{ .ok = .{ .list = .{ .device_profiles = out, .next_cursor = result.next_cursor } } } };
        }
        fn readOne(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const row = Store.Management.DeviceProfiles.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
            return switch (row) {
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device_profile", .id = self.raw_id.?, .field = "device_profile_id" }, err) } },
                .ok => |value| switch (try toDeviceProfile(self.arena(), value)) {
                    .ok => |v| .{ .ok = .{ .ok = .{ .profile = v } } },
                    .err => |err| .{ .ok = .{ .err = err } },
                },
            };
        }
        fn writeCreate(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const write = self.write.?;
            if (self.missingParent(db, "device_group", write.group_id)) |err| return .{ .ok = .{ .err = err } };
            if (self.missingParent(db, "application", write.application_id)) |err| return .{ .ok = .{ .err = err } };
            const id = self.service.services.generateId();
            var idem: ?Store.Management.Idempotency = null;
            if (self.request_context.?.idempotency_key) |key| {
                const canonical = try std.json.Stringify.valueAlloc(self.arena(), .{ write.group_id.toString(), write.application_id.toString(), write.name, write.profile_revision.toInt64(), write.lorawan_version, write.region, write.device_class, write.activation_mode, write.adr_enabled, write.max_data_rate, write.rx1_delay, write.ping_slot_periodicity, write.class_b_timeout_s }, .{});
                var hash: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(canonical, &hash, .{});
                idem = .{ .key = key, .fingerprint = &hash };
            }
            const created = Store.Management.DeviceProfiles.create(db, self.arena(), self.authorized.?.tenant, self.management_context.?, idem, id, .{
                .group_id = write.group_id,
                .application_id = write.application_id,
                .name = write.name,
                .profile_revision = write.profile_revision,
                .adr_enabled = write.adr_enabled,
                .max_data_rate = write.max_data_rate,
                .rx1_delay = write.rx1_delay,
                .device_class = deviceClassText(write.device_class),
                .ping_slot_periodicity = write.ping_slot_periodicity,
                .class_b_timeout_s = write.class_b_timeout_s,
            });
            const receipt = switch (created) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device_profile", .id = "", .field = "device_profile" }, err) } },
            };
            const row = Store.Management.DeviceProfiles.createdRow(self.arena(), receipt);
            return switch (row) {
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device_profile", .id = "", .field = "" }, err) } },
                .ok => |value| switch (try toDeviceProfile(self.arena(), value)) {
                    .ok => |v| .{ .ok = .{ .ok = .{ .profile = v } } },
                    .err => |err| .{ .ok = .{ .err = err } },
                },
            };
        }
        fn missingParent(self: *Self, db: *Store.T, comptime resource_name: []const u8, id: domain.ResourceId) ?ApiError {
            if (std.mem.eql(u8, resource_name, "device_group")) {
                return switch (Store.Management.DeviceGroups.get(db, self.arena(), self.authorized.?.tenant, id)) {
                    .ok => null,
                    .err => |err| ApiErrors.ofManagement(.{ .resource = resource_name, .id = self.create_value.?.device_group_id, .field = "device_profile.device_group_id" }, err),
                };
            }
            return switch (Store.Management.Applications.get(db, self.arena(), self.authorized.?.tenant, id)) {
                .ok => null,
                .err => |err| ApiErrors.ofManagement(.{ .resource = resource_name, .id = self.create_value.?.application_id, .field = "device_profile.application_id" }, err),
            };
        }
        fn writeDelete(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const row = Store.Management.DeviceProfiles.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
            const value = switch (row) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device_profile", .id = self.raw_id.?, .field = "device_profile_id" }, err) } },
            };
            return switch (Store.Management.DeviceProfiles.delete(db, self.arena(), self.authorized.?.tenant, self.management_context.?, self.id.?, value.profile_revision)) {
                .ok => .{ .ok = .{ .ok = .{ .deleted = {} } } },
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device_profile", .id = self.raw_id.?, .field = "device_profile_id" }, err) } },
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
            return ApiErrors.ofManagement(.{ .resource = "device_profile", .id = "", .field = "" }, err);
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
                    var reply: Devices.DeviceProfileService.AsyncDispatcher(Handler, Call).listDeviceProfiles_reply = .{ .responder = self.responder };
                    reply.ok(value.list);
                },
                .get, .create => {
                    const profile = value.profile;
                    if (self.method == .get) {
                        var reply: Devices.DeviceProfileService.AsyncDispatcher(Handler, Call).getDeviceProfile_reply = .{ .responder = self.responder };
                        reply.ok(profile);
                    } else {
                        var reply: Devices.DeviceProfileService.AsyncDispatcher(Handler, Call).createDeviceProfile_reply = .{ .responder = self.responder };
                        reply.ok(profile);
                    }
                },
                .delete => {
                    var reply: Devices.DeviceProfileService.AsyncDispatcher(Handler, Call).deleteDeviceProfile_reply = .{ .responder = self.responder };
                    reply.ok();
                },
            }
        }
        fn sendDeclared(self: *Self, failure: Declared) void {
            switch (self.method) {
                .list => {
                    const e = translate(Devices.DeviceProfileService.listDeviceProfiles_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Devices.DeviceProfileService.AsyncDispatcher(Handler, Call).listDeviceProfiles_reply = .{ .responder = self.responder };
                    reply.declared(e);
                },
                .get => {
                    const e = translate(Devices.DeviceProfileService.getDeviceProfile_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Devices.DeviceProfileService.AsyncDispatcher(Handler, Call).getDeviceProfile_reply = .{ .responder = self.responder };
                    reply.declared(e);
                },
                .create => {
                    const e = translate(Devices.DeviceProfileService.createDeviceProfile_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Devices.DeviceProfileService.AsyncDispatcher(Handler, Call).createDeviceProfile_reply = .{ .responder = self.responder };
                    reply.declared(e);
                },
                .delete => {
                    const e = translate(Devices.DeviceProfileService.deleteDeviceProfile_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Devices.DeviceProfileService.AsyncDispatcher(Handler, Call).deleteDeviceProfile_reply = .{ .responder = self.responder };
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

fn deviceClassText(value: Common.DeviceClass) []const u8 {
    return switch (value) {
        .A => "A",
        .B => "B",
        .C => "C",
        else => unreachable,
    };
}
fn toDeviceProfile(arena: Allocator, row: Store.Management.DeviceProfiles.Row) Allocator.Error!Result(Devices.DeviceProfile, ApiError) {
    const created = Timestamp.ofSql(row.created_at) orelse return .{ .err = .internal };
    const published = if (row.published_at) |value| Timestamp.ofSql(value) orelse return .{ .err = .internal } else null;
    const profile_class: Common.DeviceClass = if (std.mem.eql(u8, row.device_class, "A")) .A else if (std.mem.eql(u8, row.device_class, "B")) .B else if (std.mem.eql(u8, row.device_class, "C")) .C else return .{ .err = .internal };
    return .{ .ok = .{
        .id = try arena.dupe(u8, row.id.toString()),
        .tenant_id = try arena.dupe(u8, row.tenant_id.toString()),
        .device_group_id = try arena.dupe(u8, row.group_id.toString()),
        .application_id = try arena.dupe(u8, row.application_id.toString()),
        .name = try arena.dupe(u8, row.name),
        .profile_revision = @intCast(row.profile_revision.toInt64()),
        .lorawan_version = .V1_0_4,
        .region = .EU868,
        .device_class = profile_class,
        .activation_mode = .OTAA,
        .adr_enabled = row.adr_enabled,
        .max_data_rate = if (row.max_data_rate) |v| @intCast(v) else null,
        .rx1_delay = @intCast(row.rx1_delay),
        .published_at = published,
        .created_at = created,
        .ping_slot_periodicity = if (row.ping_slot_periodicity) |v| @intCast(v) else null,
        .class_b_timeout_s = if (row.class_b_timeout_s) |v| @intCast(v) else null,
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
// source: vendor/tagline-idl/tagline/v1/devices.thrift (DeviceProfileService)
// note: implemented from contract because original OCaml source is absent from this checkout.
