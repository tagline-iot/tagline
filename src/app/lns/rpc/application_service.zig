//! Application management RPC handlers, implemented from the v1 Thrift contract.

const std = @import("std");
const Allocator = std.mem.Allocator;
const domain = @import("../domain.zig");
const Store = @import("../store.zig");
const ApiErrors = @import("api_error.zig");
const ApiError = ApiErrors.ApiError;
const Authenticator = @import("authenticator.zig").Authenticator;
const call_support = @import("call_support.zig");
const Common = @import("common.zig").Common;
const Request = @import("request.zig");
const RequestContext = @import("request_context.zig");
const ServiceEnv = @import("service_env.zig").ServiceEnv;
const StoreCallModule = @import("store_call.zig");
const StoreCall = StoreCallModule.StoreCall;
const Apps = @import("applications.zig").Applications;
const Validate = @import("validate.zig");
const Timestamp = @import("timestamp.zig");
const Result = @import("../../../lib/result.zig").Result;
const Thrift = @import("../../../lib/thrift/wire.zig");

pub const Write = struct { name: []const u8, description: ?[]const u8, enabled: bool };

pub fn validateWrite(arena: Allocator, value: ?*const Apps.ApplicationWrite) Allocator.Error!Result(Write, ApiError) {
    const input = value orelse return .{ .err = ApiError.invalidArg("application", "missing") };
    const name = Validate.name("application.name", input.name);
    if (name == .err) return .{ .err = name.err };
    var description: ?[]const u8 = null;
    if (input.description) |text| {
        const valid = Validate.description("application.description", text);
        if (valid == .err) return .{ .err = valid.err };
        description = try arena.dupe(u8, valid.ok);
    }
    return .{ .ok = .{ .name = try arena.dupe(u8, name.ok), .description = description, .enabled = input.enabled } };
}

const Method = enum { list, get, create, update, delete };
const rpc_names = .{ .list = "listApplications", .get = "getApplication", .create = "createApplication", .update = "updateApplication", .delete = "deleteApplication" };
const Response = union(enum) { list: Apps.ApplicationPage, application: Apps.Application, deleted: void };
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

    pub fn listApplications(self: *Handler, reply: anytype, args: Apps.ApplicationService.listApplications_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = call_support.allocate(CallState(Call), self.service, reply.responder, .list) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.page = state.copyPage(args.page) catch return state.immediateFail(error.OutOfMemory);
        state.begin();
    }

    pub fn getApplication(self: *Handler, reply: anytype, args: Apps.ApplicationService.getApplication_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = call_support.allocate(CallState(Call), self.service, reply.responder, .get) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = state.dupeOptional(args.application_id) catch return state.immediateFail(error.OutOfMemory);
        state.begin();
    }

    pub fn createApplication(self: *Handler, reply: anytype, args: Apps.ApplicationService.createApplication_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = call_support.allocate(CallState(Call), self.service, reply.responder, .create) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.application) |value| state.write_value = .{
            .name = state.arena().dupe(u8, value.name) catch return state.immediateFail(error.OutOfMemory),
            .description = if (value.description) |v| state.arena().dupe(u8, v) catch return state.immediateFail(error.OutOfMemory) else null,
            .enabled = value.enabled,
        };
        state.begin();
    }

    pub fn updateApplication(self: *Handler, reply: anytype, args: Apps.ApplicationService.updateApplication_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = call_support.allocate(CallState(Call), self.service, reply.responder, .update) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = state.dupeOptional(args.application_id) catch return state.immediateFail(error.OutOfMemory);
        state.expected_revision = args.expected_revision;
        if (args.application) |value| state.write_value = .{
            .name = state.arena().dupe(u8, value.name) catch return state.immediateFail(error.OutOfMemory),
            .description = if (value.description) |v| state.arena().dupe(u8, v) catch return state.immediateFail(error.OutOfMemory) else null,
            .enabled = value.enabled,
        };
        state.begin();
    }

    pub fn deleteApplication(self: *Handler, reply: anytype, args: Apps.ApplicationService.deleteApplication_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = call_support.allocate(CallState(Call), self.service, reply.responder, .delete) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = state.dupeOptional(args.application_id) catch return state.immediateFail(error.OutOfMemory);
        state.begin();
    }
};

fn CallState(comptime Call: type) type {
    return struct {
        const Self = @This();
        const Support = call_support.Lifecycle(Self, .{ .Response = Response, .Declared = Declared, .Rpc = Apps.ApplicationService, .Dispatcher = Apps.ApplicationService.AsyncDispatcher(Handler, Call) }, rpc_names);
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
        write_value: ?Apps.ApplicationWrite = null,
        auth_pending: bool = true,
        store_pending: bool = false,
        completed: bool = false,
        handler_done: ?*const fn (*Operation, anyerror!Result(Response, ApiError)) void = null,
        authorized: ?RequestContext.Authorized = null,
        write: ?Write = null,
        management_context: ?Store.Management.Context = null,

        const arena = Support.arena;
        const dupeOptional = Support.dupeOptional;
        const copyPage = Support.copyPage;
        const copyRequest = Support.copyRequest;
        const authRetired = Support.authRetired;
        const startStore = Support.startManagementStore;
        const finishApi = Support.finishApi;
        const requestDone = Support.requestDone;
        const sendOk = Support.sendOk;
        const immediateFail = Support.immediateFail;
        pub const storageDone = Support.finishStore;

        fn begin(self: *Self) void {
            self.operation.start(self.service.request_env, self, self.arena(), .tenant_scoped, if (self.method == .list or self.method == .get) .applications_read else .applications_write, Request.connectionLimiter(self.responder.call.connection_context), null, self.request_context, .{ .context = self, .call = authRetired }, runAfterAuth, requestDone) catch self.immediateFail(error.InvalidArgument);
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
            const text = self.raw_id orelse return .{ .err = ApiError.invalidArg("application_id", "missing") };
            return .{ .ok = domain.ResourceId.ofString(text) catch return .{ .err = ApiError.invalidArg("application_id", "malformed") } };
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

        pub fn storageRun(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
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
            const rows = Store.Management.Applications.list(db, self.arena(), self.authorized.?.tenant, .{ .limit = @intCast(page.limit), .cursor = page.cursor });
            const result = switch (rows) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "application", .id = "", .field = "page.cursor" }, err) } },
            };
            const out = try self.arena().alloc(Apps.Application, result.items.len);
            for (result.items, out) |row, *value| value.* = switch (try toApplication(self.arena(), row)) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = err } },
            };
            return .{ .ok = .{ .ok = .{ .list = .{ .applications = out, .next_cursor = result.next_cursor } } } };
        }
        fn readOne(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const row = Store.Management.Applications.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
            return switch (row) {
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "application", .id = self.raw_id.?, .field = "application_id" }, err) } },
                .ok => |value| switch (try toApplication(self.arena(), value)) {
                    .ok => |v| .{ .ok = .{ .ok = .{ .application = v } } },
                    .err => |err| .{ .ok = .{ .err = err } },
                },
            };
        }
        fn writeCreate(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const id = self.service.services.generateId();
            var idem: ?Store.Management.Idempotency = null;
            if (self.request_context.?.idempotency_key) |key| {
                const w = self.write.?;
                const canonical = try std.json.Stringify.valueAlloc(self.arena(), .{ w.name, w.description, w.enabled }, .{});
                var hash: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(canonical, &hash, .{});
                idem = .{ .key = key, .fingerprint = &hash };
            }
            const created = Store.Management.Applications.create(db, self.arena(), self.authorized.?.tenant, self.management_context.?, idem, id, .{ .name = self.write.?.name, .description = self.write.?.description, .enabled = self.write.?.enabled });
            const receipt = switch (created) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "application", .id = "", .field = "application" }, err) } },
            };
            const row = Store.Management.Applications.createdRow(self.arena(), receipt);
            return switch (row) {
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "application", .id = "", .field = "" }, err) } },
                .ok => |value| switch (try toApplication(self.arena(), value)) {
                    .ok => |v| .{ .ok = .{ .ok = .{ .application = v } } },
                    .err => |err| .{ .ok = .{ .err = err } },
                },
            };
        }
        fn writeUpdate(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const revision = Validate.revision("expected_revision", self.expected_revision.?).ok;
            const result = Store.Management.Applications.update(db, self.arena(), self.authorized.?.tenant, self.management_context.?, self.id.?, revision, .{ .name = self.write.?.name, .description = self.write.?.description, .enabled = self.write.?.enabled });
            switch (result) {
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "application", .id = self.raw_id.?, .field = "application" }, err) } },
                .ok => {},
            }
            return self.readOne(db);
        }
        fn writeDelete(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const row = Store.Management.Applications.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
            const value = switch (row) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "application", .id = self.raw_id.?, .field = "application_id" }, err) } },
            };
            return switch (Store.Management.Applications.delete(db, self.arena(), self.authorized.?.tenant, self.management_context.?, self.id.?, value.revision)) {
                .ok => .{ .ok = .{ .ok = .{ .deleted = {} } } },
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "application", .id = self.raw_id.?, .field = "application_id" }, err) } },
            };
        }

        pub fn mapStoreError(err: Store.Management.Error) ApiError {
            return ApiErrors.ofManagement(.{ .resource = "application", .id = "", .field = "" }, err);
        }
        pub fn sendResponse(self: *Self, value: Response) void {
            switch (self.method) {
                .list => self.sendOk(.list, value.list),
                inline .get, .create, .update => |method| self.sendOk(method, value.application),
                .delete => self.sendOk(.delete, {}),
            }
        }
    };
}

fn toApplication(arena: Allocator, row: Store.Management.Applications.Row) Allocator.Error!Result(Apps.Application, ApiError) {
    const created = Timestamp.ofSql(row.created_at) orelse return .{ .err = .internal };
    const updated = Timestamp.ofSql(row.updated_at) orelse return .{ .err = .internal };
    return .{ .ok = .{
        .id = try arena.dupe(u8, row.id.toString()),
        .tenant_id = try arena.dupe(u8, row.tenant_id.toString()),
        .name = try arena.dupe(u8, row.name),
        .description = if (row.description) |value| try arena.dupe(u8, value) else null,
        .enabled = row.enabled,
        .revision = row.revision.toInt64(),
        .created_at = created,
        .updated_at = updated,
    } };
}

// PORT STATUS
// source: vendor/tagline-idl/tagline/v1/applications.thrift (ApplicationService)
// note: implemented from contract because original OCaml source is absent from this checkout.
