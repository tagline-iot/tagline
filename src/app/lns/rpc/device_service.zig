//! Device management RPC handlers, including JoinService credential coordination.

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
const JoinClient = @import("../join_client.zig");
const Devices = @import("devices.zig").Devices;
const Scope = @import("scope.zig").Scope;
const Timestamp = @import("timestamp.zig");
const Validate = @import("validate.zig");
const Result = @import("../../../lib/result.zig").Result;
const Thrift = @import("../../../lib/thrift/wire.zig");

pub const Create = struct {
    dev_eui: domain.Eui64,
    join_eui: domain.Eui64,
    profile_id: domain.ResourceId,
    name: []const u8,
    description: ?[]const u8,
    app_key: []const u8,
    enabled: bool,
};

pub const Update = struct {
    join_eui: domain.Eui64,
    profile_id: domain.ResourceId,
    name: []const u8,
    description: ?[]const u8,
    enabled: bool,
};

pub fn validateCreate(arena: Allocator, input: ?*const Devices.DeviceCreate) Allocator.Error!Result(Create, ApiError) {
    const value = input orelse return .{ .err = ApiError.invalidArg("device", "missing") };
    const dev_eui = domain.Eui64.ofString(value.dev_eui) catch return .{ .err = ApiError.invalidArg("device.dev_eui", "malformed") };
    const join_eui = domain.Eui64.ofString(value.join_eui) catch return .{ .err = ApiError.invalidArg("device.join_eui", "malformed") };
    const profile = Validate.resourceId("device.device_profile_id", value.device_profile_id);
    if (profile == .err) return .{ .err = profile.err };
    const name = Validate.name("device.name", value.name);
    if (name == .err) return .{ .err = name.err };
    if (value.app_key.len != 16) return .{ .err = ApiError.invalidArg("device.app_key", "malformed") };
    return .{ .ok = .{
        .dev_eui = dev_eui,
        .join_eui = join_eui,
        .profile_id = profile.ok,
        .name = try arena.dupe(u8, name.ok),
        .description = if (value.description) |d| blk: {
            const valid = Validate.description("device.description", d);
            if (valid == .err) return .{ .err = valid.err };
            break :blk try arena.dupe(u8, valid.ok);
        } else null,
        .app_key = try arena.dupe(u8, value.app_key),
        .enabled = value.enabled,
    } };
}

pub fn validateUpdate(arena: Allocator, input: ?*const Devices.DeviceUpdate) Allocator.Error!Result(Update, ApiError) {
    const value = input orelse return .{ .err = ApiError.invalidArg("device", "missing") };
    const join_eui = domain.Eui64.ofString(value.join_eui) catch return .{ .err = ApiError.invalidArg("device.join_eui", "malformed") };
    const profile = Validate.resourceId("device.device_profile_id", value.device_profile_id);
    if (profile == .err) return .{ .err = profile.err };
    const name = Validate.name("device.name", value.name);
    if (name == .err) return .{ .err = name.err };
    return .{ .ok = .{
        .join_eui = join_eui,
        .profile_id = profile.ok,
        .name = try arena.dupe(u8, name.ok),
        .description = if (value.description) |d| blk: {
            const valid = Validate.description("device.description", d);
            if (valid == .err) return .{ .err = valid.err };
            break :blk try arena.dupe(u8, valid.ok);
        } else null,
        .enabled = value.enabled,
    } };
}

const Method = enum { list, get, create, update, delete, session };
const Response = union(enum) { list: Devices.DevicePage, device: Devices.Device, deleted: void, session: Devices.DeviceSession };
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
const Stage = enum { normal, create_profile_check, create_write, create_rollback, update_read, update_write, delete_read, delete_write, session_read };

pub const Service = struct {
    allocator: Allocator,
    request_env: *Request.Env,
    services: *ServiceEnv,
    authenticator: *Authenticator,
    join_client: *JoinClient.Client,

    pub fn init(allocator: Allocator, request_env: *Request.Env, services: *ServiceEnv, authenticator: *Authenticator, join_client: *JoinClient.Client) Service {
        return .{ .allocator = allocator, .request_env = request_env, .services = services, .authenticator = authenticator, .join_client = join_client };
    }
    pub fn handler(self: *Service) Handler {
        return .{ .service = self };
    }
};

pub const Handler = struct {
    service: *Service,

    pub fn listDevices(self: *Handler, reply: anytype, args: Devices.DeviceService.listDevices_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .list) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.page) |page| state.page = .{ .limit = page.limit, .cursor = if (page.cursor) |c| state.arena().dupe(u8, c) catch return state.immediateFail(error.OutOfMemory) else null };
        state.begin();
    }
    pub fn getDevice(self: *Handler, reply: anytype, args: Devices.DeviceService.getDevice_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .get) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_eui = if (args.dev_eui) |e| state.arena().dupe(u8, e) catch return state.immediateFail(error.OutOfMemory) else null;
        state.begin();
    }
    pub fn createDevice(self: *Handler, reply: anytype, args: Devices.DeviceService.createDevice_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .create) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.device) |d| state.create_input = .{
            .dev_eui = state.arena().dupe(u8, d.dev_eui) catch return state.immediateFail(error.OutOfMemory),
            .join_eui = state.arena().dupe(u8, d.join_eui) catch return state.immediateFail(error.OutOfMemory),
            .device_profile_id = state.arena().dupe(u8, d.device_profile_id) catch return state.immediateFail(error.OutOfMemory),
            .name = state.arena().dupe(u8, d.name) catch return state.immediateFail(error.OutOfMemory),
            .description = if (d.description) |v| state.arena().dupe(u8, v) catch return state.immediateFail(error.OutOfMemory) else null,
            .app_key = state.arena().dupe(u8, d.app_key) catch return state.immediateFail(error.OutOfMemory),
            .enabled = d.enabled,
        };
        state.begin();
    }
    pub fn updateDevice(self: *Handler, reply: anytype, args: Devices.DeviceService.updateDevice_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .update) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_eui = if (args.dev_eui) |e| state.arena().dupe(u8, e) catch return state.immediateFail(error.OutOfMemory) else null;
        state.expected_revision = args.expected_revision;
        if (args.device) |d| state.update_input = .{
            .join_eui = state.arena().dupe(u8, d.join_eui) catch return state.immediateFail(error.OutOfMemory),
            .device_profile_id = state.arena().dupe(u8, d.device_profile_id) catch return state.immediateFail(error.OutOfMemory),
            .name = state.arena().dupe(u8, d.name) catch return state.immediateFail(error.OutOfMemory),
            .description = if (d.description) |v| state.arena().dupe(u8, v) catch return state.immediateFail(error.OutOfMemory) else null,
            .enabled = d.enabled,
        };
        state.begin();
    }
    pub fn deleteDevice(self: *Handler, reply: anytype, args: Devices.DeviceService.deleteDevice_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .delete) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_eui = if (args.dev_eui) |e| state.arena().dupe(u8, e) catch return state.immediateFail(error.OutOfMemory) else null;
        state.begin();
    }
    pub fn getDeviceSession(self: *Handler, reply: anytype, args: Devices.DeviceService.getDeviceSession_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .session) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_eui = if (args.dev_eui) |e| state.arena().dupe(u8, e) catch return state.immediateFail(error.OutOfMemory) else null;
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
        stage: Stage = .normal,
        arena_state: std.heap.ArenaAllocator,
        operation: Operation = undefined,
        storage: StoreOperation = undefined,
        request_context: ?*const Common.RequestContext = null,
        page: ?Common.PageRequest = null,
        raw_eui: ?[]const u8 = null,
        dev_eui: ?domain.Eui64 = null,
        expected_revision: ?i64 = null,
        create_input: ?Devices.DeviceCreate = null,
        update_input: ?Devices.DeviceUpdate = null,
        create: ?Create = null,
        update: ?Update = null,
        old_row: ?Store.Management.Devices.Row = null,
        credential_ref: ?[]const u8 = null,
        pending_response: ?Response = null,
        pending_error: ?ApiError = null,
        auth_pending: bool = true,
        store_pending: bool = false,
        join_pending: bool = false,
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
            self.operation.start(self.service.request_env, self, self.arena(), .tenant_scoped, if (self.method == .list or self.method == .get or self.method == .session) .devices_read else .devices_write, Request.connectionLimiter(self.responder.call.connection_context), null, self.request_context, .{ .context = self, .call = authRetired }, runAfterAuth, requestDone) catch self.immediateFail(error.InvalidArgument);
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
                .create => raw.createStart(),
                .update => raw.updateStart(),
                .delete => raw.deleteStart(),
                .session => raw.sessionStart(),
            }
        }
        fn parseEui(self: *Self) Result(domain.Eui64, ApiError) {
            const raw = self.raw_eui orelse return .{ .err = ApiError.invalidArg("dev_eui", "missing") };
            return .{ .ok = domain.Eui64.ofString(raw) catch return .{ .err = ApiError.invalidArg("dev_eui", "malformed") } };
        }
        fn list(self: *Self) void {
            const page = Validate.page(self.page);
            if (page == .err) return self.finishApi(page.err);
            self.startStore(.read, .normal);
        }
        fn get(self: *Self) void {
            const parsed = self.parseEui();
            if (parsed == .err) return self.finishApi(parsed.err);
            self.dev_eui = parsed.ok;
            self.startStore(.read, .normal);
        }
        fn createStart(self: *Self) void {
            self.create = switch (validateCreate(self.arena(), if (self.create_input) |*v| v else null) catch return self.immediateFail(error.OutOfMemory)) {
                .ok => |v| v,
                .err => |err| return self.finishApi(err),
            };
            self.dev_eui = self.create.?.dev_eui;
            self.management_context = StoreCallModule.managementContext(&self.authorized.?, self.service.services.clock.now(), self.service.services.random);
            self.startStore(.read, .create_profile_check);
        }
        fn updateStart(self: *Self) void {
            const parsed = self.parseEui();
            if (parsed == .err) return self.finishApi(parsed.err);
            self.dev_eui = parsed.ok;
            const revision = Validate.revision("expected_revision", self.expected_revision orelse return self.finishApi(ApiError.invalidArg("expected_revision", "missing")));
            if (revision == .err) return self.finishApi(revision.err);
            self.update = switch (validateUpdate(self.arena(), if (self.update_input) |*v| v else null) catch return self.immediateFail(error.OutOfMemory)) {
                .ok => |v| v,
                .err => |err| return self.finishApi(err),
            };
            self.management_context = StoreCallModule.managementContext(&self.authorized.?, self.service.services.clock.now(), self.service.services.random);
            self.startStore(.read, .update_read);
        }
        fn deleteStart(self: *Self) void {
            const parsed = self.parseEui();
            if (parsed == .err) return self.finishApi(parsed.err);
            self.dev_eui = parsed.ok;
            self.management_context = StoreCallModule.managementContext(&self.authorized.?, self.service.services.clock.now(), self.service.services.random);
            self.startStore(.read, .delete_read);
        }
        fn sessionStart(self: *Self) void {
            const parsed = self.parseEui();
            if (parsed == .err) return self.finishApi(parsed.err);
            self.dev_eui = parsed.ok;
            self.startStore(.read, .session_read);
        }
        fn storageRun(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            return switch (self.stage) {
                .normal => switch (self.method) {
                    .list => self.readList(db),
                    .get => self.readOne(db),
                    else => unreachable,
                },
                .create_profile_check => self.checkCreateProfile(db),
                .create_write => self.writeCreate(db),
                .create_rollback, .delete_write => self.writeDelete(db),
                .update_read => self.readUpdate(db),
                .update_write => self.writeUpdate(db),
                .delete_read => self.readDelete(db),
                .session_read => self.readSession(db),
            };
        }
        fn readList(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const page = Validate.page(self.page).ok;
            const rows = Store.Management.Devices.list(db, self.arena(), self.authorized.?.tenant, .{ .limit = @intCast(page.limit), .cursor = page.cursor });
            const result = switch (rows) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device", .id = "", .field = "page.cursor" }, err) } },
            };
            const out = try self.arena().alloc(Devices.Device, result.items.len);
            for (result.items, out) |row, *value| value.* = try toDevice(self.arena(), row);
            return .{ .ok = .{ .ok = .{ .list = .{ .devices = out, .next_cursor = result.next_cursor } } } };
        }
        fn readOne(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const row = Store.Management.Devices.get(db, self.arena(), self.authorized.?.tenant, self.dev_eui.?);
            return switch (row) {
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device", .id = self.raw_eui.?, .field = "dev_eui" }, err) } },
                .ok => |v| .{ .ok = .{ .ok = .{ .device = try toDevice(self.arena(), v) } } },
            };
        }
        fn checkCreateProfile(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const found = Store.Management.DeviceProfiles.get(db, self.arena(), self.authorized.?.tenant, self.create.?.profile_id);
            return switch (found) {
                .ok => .{ .ok = .{ .ok = .{ .deleted = {} } } },
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device_profile", .id = self.create_input.?.device_profile_id, .field = "device.device_profile_id" }, err) } },
            };
        }
        fn readUpdate(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const row = Store.Management.Devices.get(db, self.arena(), self.authorized.?.tenant, self.dev_eui.?);
            self.old_row = switch (row) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device", .id = self.raw_eui.?, .field = "dev_eui" }, err) } },
            };
            const profile = Store.Management.DeviceProfiles.get(db, self.arena(), self.authorized.?.tenant, self.update.?.profile_id);
            if (profile == .err) return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device_profile", .id = self.update_input.?.device_profile_id, .field = "device.device_profile_id" }, profile.err) } };
            return .{ .ok = .{ .ok = .{ .device = try toDevice(self.arena(), self.old_row.?) } } };
        }
        fn readDelete(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const row = Store.Management.Devices.get(db, self.arena(), self.authorized.?.tenant, self.dev_eui.?);
            self.old_row = switch (row) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device", .id = self.raw_eui.?, .field = "dev_eui" }, err) } },
            };
            return .{ .ok = .{ .ok = .{ .device = try toDevice(self.arena(), self.old_row.?) } } };
        }
        fn readSession(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const device = Store.Management.Devices.get(db, self.arena(), self.authorized.?.tenant, self.dev_eui.?);
            if (device == .err) return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device", .id = self.raw_eui.?, .field = "dev_eui" }, device.err) } };
            const session = Store.Management.DeviceSessions.get(db, self.arena(), self.authorized.?.tenant, self.dev_eui.?);
            return switch (session) {
                .ok => |v| .{ .ok = .{ .ok = .{ .session = try toSession(self.arena(), v) } } },
                .err => .{ .ok = .{ .err = .{ .not_found = .{ .resource = "device_session", .id = self.raw_eui.? } } } },
            };
        }
        fn writeCreate(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const req = self.create.?;
            var idem: ?Store.Management.Idempotency = null;
            if (self.request_context) |request_context| if (request_context.idempotency_key) |key| {
                var key_hash: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(req.app_key, &key_hash, .{});
                const canonical = try std.json.Stringify.valueAlloc(self.arena(), .{ req.dev_eui.toString(), req.join_eui.toString(), req.profile_id.toString(), req.name, req.description, key_hash, req.enabled }, .{});
                var fingerprint: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(canonical, &fingerprint, .{});
                idem = .{ .key = key, .fingerprint = &fingerprint };
            };
            const created = Store.Management.Devices.create(db, self.arena(), self.authorized.?.tenant, self.management_context.?, idem, req.dev_eui, .{
                .join_eui = req.join_eui,
                .device_profile_id = req.profile_id,
                .name = req.name,
                .description = req.description,
                .join_credential_ref = self.credential_ref.?,
                .enabled = req.enabled,
            });
            const receipt = switch (created) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device", .id = self.create_input.?.dev_eui, .field = "device" }, err) } },
            };
            const row = Store.Management.Devices.createdRow(self.arena(), receipt);
            return switch (row) {
                .ok => |v| .{ .ok = .{ .ok = .{ .device = try toDevice(self.arena(), v) } } },
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device", .id = self.create_input.?.dev_eui, .field = "" }, err) } },
            };
        }
        fn writeUpdate(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const revision = Validate.revision("expected_revision", self.expected_revision.?).ok;
            const value = self.update.?;
            const result = Store.Management.Devices.update(db, self.arena(), value.join_eui, self.authorized.?.tenant, self.management_context.?, self.dev_eui.?, revision, .{ .device_profile_id = value.profile_id, .name = value.name, .description = value.description, .enabled = value.enabled });
            switch (result) {
                .ok => {},
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device", .id = self.raw_eui.?, .field = "device" }, err) } },
            }
            return self.readOne(db);
        }
        fn writeDelete(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const row = Store.Management.Devices.get(db, self.arena(), self.authorized.?.tenant, self.dev_eui.?);
            const value = switch (row) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device", .id = self.raw_eui.?, .field = "dev_eui" }, err) } },
            };
            return switch (Store.Management.Devices.delete(db, self.arena(), self.authorized.?.tenant, self.management_context.?, self.dev_eui.?, value.revision)) {
                .ok => .{ .ok = .{ .ok = .{ .deleted = {} } } },
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "device", .id = self.raw_eui.?, .field = "dev_eui" }, err) } },
            };
        }

        fn storageDone(raw: *Self, result: anyerror!Result(StoreResult, ApiError)) void {
            const result_value = result catch {
                raw.storageFailed();
                return;
            };
            const inner = switch (result_value) {
                .err => |e| {
                    raw.store_pending = false;
                    if (raw.stage == .update_write and raw.old_row.?.join_eui.eql(raw.update.?.join_eui) == false) {
                        raw.rollbackJoinEui(e);
                    } else raw.finishApi(e);
                    return;
                },
                .ok => |v| v,
            };
            switch (inner) {
                .err => |err| {
                    raw.store_pending = false;
                    raw.finishApi(err);
                },
                .ok => |response| raw.afterStorage(response),
            }
        }
        fn afterStorage(self: *Self, response: Response) void {
            self.store_pending = false;
            switch (self.stage) {
                .create_profile_check => self.prepareCredential(),
                .create_write => {
                    self.pending_response = response;
                    self.activateCredential();
                },
                .update_read => {
                    if (self.old_row.?.join_eui.eql(self.update.?.join_eui)) self.startStore(.write, .update_write) else self.updateCredentialJoinEui();
                },
                .update_write => self.finishOk(response),
                .delete_read => self.deleteCredential(),
                .delete_write => self.finishOk(response),
                .create_rollback => self.cleanupCreatedCredential(),
                .normal, .session_read => self.finishOk(response),
            }
        }
        fn prepareCredential(self: *Self) void {
            const req = self.create.?;
            self.join_pending = true;
            const request_id = if (self.request_context) |context| context.idempotency_key orelse self.authorized.?.request_id else self.authorized.?.request_id;
            self.service.join_client.prepareCredential(self.arena(), self.authorized.?.trace, request_id, self.authorized.?.tenant, req.dev_eui, req.join_eui, req.app_key, self, prepared);
        }
        fn prepared(raw: ?*anyopaque, result: Result(JoinClient.Join.Credential, JoinClient.CommissioningError)) void {
            const self: *Self = @ptrCast(@alignCast(raw.?));
            self.join_pending = false;
            switch (result) {
                .err => |err| {
                    self.finishError(joinError(self.arena(), err, "device_profile", self.create_input.?.device_profile_id));
                    self.maybeDestroy();
                },
                .ok => |credential| {
                    self.credential_ref = self.arena().dupe(u8, credential.credential_ref) catch {
                        self.finishError(.internal);
                        self.maybeDestroy();
                        return;
                    };
                    if (!self.operation.finished) self.startStore(.write, .create_write);
                    self.maybeDestroy();
                },
            }
        }
        fn activateCredential(self: *Self) void {
            self.join_pending = true;
            self.service.join_client.activateCredential(self.arena(), self.authorized.?.trace, self.authorized.?.request_id, self.authorized.?.tenant, self.create.?.dev_eui, self.credential_ref.?, self, activated);
        }
        fn activated(raw: ?*anyopaque, result: Result(JoinClient.Join.Credential, JoinClient.CommissioningError)) void {
            const self: *Self = @ptrCast(@alignCast(raw.?));
            self.join_pending = false;
            switch (result) {
                .ok => self.finishOk(self.pending_response.?),
                .err => |err| {
                    self.pending_error = joinError(self.arena(), err, "device", self.create_input.?.dev_eui);
                    self.stage = .create_rollback;
                    self.startStore(.write, .create_rollback);
                },
            }
            self.maybeDestroy();
        }
        fn cleanupCreatedCredential(self: *Self) void {
            self.join_pending = true;
            self.service.join_client.deleteCredential(self.arena(), self.authorized.?.trace, self.authorized.?.request_id, self.authorized.?.tenant, self.create.?.dev_eui, self.credential_ref.?, self, rollbackCredentialDeleted);
        }
        fn rollbackCredentialDeleted(raw: ?*anyopaque, _: Result(void, JoinClient.CommissioningError)) void {
            const self: *Self = @ptrCast(@alignCast(raw.?));
            self.join_pending = false;
            self.finishError(self.pending_error orelse .internal);
            self.maybeDestroy();
        }
        fn updateCredentialJoinEui(self: *Self) void {
            self.join_pending = true;
            self.service.join_client.updateCredentialJoinEui(self.arena(), self.authorized.?.trace, self.authorized.?.request_id, self.authorized.?.tenant, self.dev_eui.?, self.old_row.?.join_credential_ref, self.update.?.join_eui, self, joinEuiUpdated);
        }
        fn joinEuiUpdated(raw: ?*anyopaque, result: Result(JoinClient.Join.Credential, JoinClient.CommissioningError)) void {
            const self: *Self = @ptrCast(@alignCast(raw.?));
            self.join_pending = false;
            switch (result) {
                .err => self.finishError(joinError(self.arena(), result.err, "device", self.raw_eui.?)),
                .ok => self.startStore(.write, .update_write),
            }
            self.maybeDestroy();
        }
        fn rollbackJoinEui(self: *Self, err: ApiError) void {
            self.pending_error = err;
            self.join_pending = true;
            self.service.join_client.updateCredentialJoinEui(self.arena(), self.authorized.?.trace, self.authorized.?.request_id, self.authorized.?.tenant, self.dev_eui.?, self.old_row.?.join_credential_ref, self.old_row.?.join_eui, self, updateRolledBack);
        }
        fn updateRolledBack(raw: ?*anyopaque, result: Result(JoinClient.Join.Credential, JoinClient.CommissioningError)) void {
            const self: *Self = @ptrCast(@alignCast(raw.?));
            self.join_pending = false;
            // Preserve the storage error even if compensation also fails. The
            // latter is operationally visible through JoinService monitoring.
            _ = result;
            self.finishError(self.pending_error orelse .internal);
            self.maybeDestroy();
        }
        fn deleteCredential(self: *Self) void {
            self.join_pending = true;
            self.service.join_client.deleteCredential(self.arena(), self.authorized.?.trace, self.authorized.?.request_id, self.authorized.?.tenant, self.dev_eui.?, self.old_row.?.join_credential_ref, self, credentialDeleted);
        }
        fn credentialDeleted(raw: ?*anyopaque, result: Result(void, JoinClient.CommissioningError)) void {
            const self: *Self = @ptrCast(@alignCast(raw.?));
            self.join_pending = false;
            switch (result) {
                .err => self.finishError(joinError(self.arena(), result.err, "device", self.raw_eui.?)),
                .ok => self.startStore(.write, .delete_write),
            }
            self.maybeDestroy();
        }
        fn storageFailed(self: *Self) void {
            self.store_pending = false;
            if ((self.stage == .create_write or self.stage == .create_rollback) and self.credential_ref != null) {
                self.pending_error = .{ .unavailable = .storage_unavailable };
                self.join_pending = true;
                self.service.join_client.deleteCredential(self.arena(), self.authorized.?.trace, self.authorized.?.request_id, self.authorized.?.tenant, self.create.?.dev_eui, self.credential_ref.?, self, cleanupCredential);
            } else if (self.stage == .update_write and !self.old_row.?.join_eui.eql(self.update.?.join_eui)) {
                self.rollbackJoinEui(.{ .unavailable = .storage_unavailable });
            } else self.finishError(.{ .unavailable = .storage_unavailable });
            self.maybeDestroy();
        }
        fn cleanupCredential(raw: ?*anyopaque, _: Result(void, JoinClient.CommissioningError)) void {
            const self: *Self = @ptrCast(@alignCast(raw.?));
            self.join_pending = false;
            self.finishError(self.pending_error orelse .internal);
            self.maybeDestroy();
        }
        fn startStore(self: *Self, mode: StoreCall.Mode, stage: Stage) void {
            if (mode == .write and self.management_context == null) self.management_context = StoreCallModule.managementContext(&self.authorized.?, self.service.services.clock.now(), self.service.services.random);
            self.stage = stage;
            self.storage = .{ .context = self, .operation = storageRun, .map_job_error = mapStoreError, .done = storageDone };
            self.store_pending = true;
            if (self.storage.start(&self.service.services.store, mode, self.authorized.?.trace)) |err| {
                self.store_pending = false;
                if (stage == .update_write and !self.old_row.?.join_eui.eql(self.update.?.join_eui)) self.rollbackJoinEui(err) else self.finishError(err);
            }
        }
        fn mapStoreError(err: Store.Management.Error) ApiError {
            return ApiErrors.ofManagement(.{ .resource = "device", .id = "", .field = "" }, err);
        }
        fn finishApi(self: *Self, err: ApiError) void {
            if (!self.operation.finished) self.handler_done.?(&self.operation, .{ .err = err });
        }
        fn finishError(self: *Self, err: ApiError) void {
            self.finishApi(err);
        }
        fn finishOk(self: *Self, response: Response) void {
            if (!self.operation.finished) self.handler_done.?(&self.operation, .{ .ok = response });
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
                    var r: Devices.DeviceService.AsyncDispatcher(Handler, Call).listDevices_reply = .{ .responder = self.responder };
                    r.ok(value.list);
                },
                .get, .create, .update => {
                    const d = value.device;
                    switch (self.method) {
                        .get => {
                            var r: Devices.DeviceService.AsyncDispatcher(Handler, Call).getDevice_reply = .{ .responder = self.responder };
                            r.ok(d);
                        },
                        .create => {
                            var r: Devices.DeviceService.AsyncDispatcher(Handler, Call).createDevice_reply = .{ .responder = self.responder };
                            r.ok(d);
                        },
                        .update => {
                            var r: Devices.DeviceService.AsyncDispatcher(Handler, Call).updateDevice_reply = .{ .responder = self.responder };
                            r.ok(d);
                        },
                        else => unreachable,
                    }
                },
                .delete => {
                    var r: Devices.DeviceService.AsyncDispatcher(Handler, Call).deleteDevice_reply = .{ .responder = self.responder };
                    r.ok();
                },
                .session => {
                    var r: Devices.DeviceService.AsyncDispatcher(Handler, Call).getDeviceSession_reply = .{ .responder = self.responder };
                    r.ok(value.session);
                },
            }
        }
        fn sendDeclared(self: *Self, failure: Declared) void {
            switch (self.method) {
                .list => {
                    const e = translate(Devices.DeviceService.listDevices_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var r: Devices.DeviceService.AsyncDispatcher(Handler, Call).listDevices_reply = .{ .responder = self.responder };
                    r.declared(e);
                },
                .get => {
                    const e = translate(Devices.DeviceService.getDevice_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var r: Devices.DeviceService.AsyncDispatcher(Handler, Call).getDevice_reply = .{ .responder = self.responder };
                    r.declared(e);
                },
                .create => {
                    const e = translate(Devices.DeviceService.createDevice_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var r: Devices.DeviceService.AsyncDispatcher(Handler, Call).createDevice_reply = .{ .responder = self.responder };
                    r.declared(e);
                },
                .update => {
                    const e = translate(Devices.DeviceService.updateDevice_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var r: Devices.DeviceService.AsyncDispatcher(Handler, Call).updateDevice_reply = .{ .responder = self.responder };
                    r.declared(e);
                },
                .delete => {
                    const e = translate(Devices.DeviceService.deleteDevice_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var r: Devices.DeviceService.AsyncDispatcher(Handler, Call).deleteDevice_reply = .{ .responder = self.responder };
                    r.declared(e);
                },
                .session => {
                    const e = translate(Devices.DeviceService.getDeviceSession_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var r: Devices.DeviceService.AsyncDispatcher(Handler, Call).getDeviceSession_reply = .{ .responder = self.responder };
                    r.declared(e);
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

fn toDevice(arena: Allocator, row: Store.Management.Devices.Row) anyerror!Devices.Device {
    const created = Timestamp.ofSql(row.created_at) orelse return error.InvalidTimestamp;
    const updated = Timestamp.ofSql(row.updated_at) orelse return error.InvalidTimestamp;
    const dev = row.dev_eui.toString();
    const join = row.join_eui.toString();
    return .{ .dev_eui = try arena.dupe(u8, &dev), .tenant_id = try arena.dupe(u8, row.tenant_id.toString()), .join_eui = try arena.dupe(u8, &join), .device_profile_id = try arena.dupe(u8, row.device_profile_id.toString()), .name = try arena.dupe(u8, row.name), .description = if (row.description) |v| try arena.dupe(u8, v) else null, .enabled = row.enabled, .app_key_configured = row.join_credential_ref.len != 0, .revision = row.revision.toInt64(), .created_at = created, .updated_at = updated };
}

fn toSession(arena: Allocator, row: Store.Management.DeviceSession) anyerror!Devices.DeviceSession {
    const dev = row.dev_eui.toString();
    const addr = row.dev_addr.toString();
    var activation_buf: [19]u8 = undefined;
    const activation = row.activation_id.toString(&activation_buf);
    const seen = if (row.last_seen_at) |v| Timestamp.ofSql(v) orelse return error.InvalidTimestamp else null;
    return .{ .activation_id = try arena.dupe(u8, activation), .tenant_id = try arena.dupe(u8, row.tenant_id.toString()), .dev_eui = try arena.dupe(u8, &dev), .dev_addr = try arena.dupe(u8, &addr), .fcnt_up = row.fcnt_up, .n_fcnt_down = row.n_fcnt_down, .a_fcnt_down = row.a_fcnt_down, .conf_fcnt = row.conf_fcnt, .last_seen_at = seen, .version = row.version.toInt64(), .class_b_active = row.class_b_active, .ping_slot_periodicity = if (row.ping_slot_periodicity) |v| @intCast(v) else null, .last_class_b_uplink_at = row.last_class_b_uplink_at };
}

fn joinError(arena: Allocator, err: JoinClient.CommissioningError, resource: []const u8, id: []const u8) ApiError {
    return switch (err) {
        .unavailable, .timeout => .{ .unavailable = .join_service_unavailable },
        .invalid_argument => |v| .{ .invalid = .{ .field = v.field, .reason = v.reason } },
        .not_found => .{ .not_found = .{ .resource = resource, .id = id } },
        .conflict => .{ .conflict = .already_exists },
        .overloaded => |v| .{ .overloaded = .{ .retry_after_ms = v.retry_after_ms } },
        .resource_in_use => |refs| blk: {
            const out = arena.alloc(ApiErrors.ResourceRef, refs.len) catch break :blk .internal;
            for (refs, out) |ref, *dest| dest.* = .{ .resource = ref.resource, .id = ref.id };
            break :blk .{ .resource_in_use = out };
        },
    };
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
// source: vendor/tagline-idl/tagline/v1/devices.thrift (DeviceService)
// note: implemented from contract; original OCaml source not present in this checkout.
