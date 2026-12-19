//! Tenant-scoped user account RPC handlers.
//! OCaml `lib/lns_rpc/user_service.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const domain = @import("../domain.zig");
const Store = @import("../store.zig");
const Rows = @import("../store/rows.zig");
const ApiErrors = @import("api_error.zig");
const ApiError = ApiErrors.ApiError;
const Authenticator = @import("authenticator.zig").Authenticator;
const Common = @import("common.zig").Common;
const Request = @import("request.zig");
const RequestContext = @import("request_context.zig");
const ServiceEnv = @import("service_env.zig").ServiceEnv;
const StoreCallModule = @import("store_call.zig");
const StoreCall = StoreCallModule.StoreCall;
const Tenancy = @import("tenancy.zig").Tenancy;
const Validate = @import("validate.zig");
const StringListJson = @import("string_list_json.zig");
const Timestamp = @import("timestamp.zig");
const Scope = @import("scope.zig").Scope;
const Result = @import("../../../lib/result.zig").Result;
const Thrift = @import("../../../lib/thrift/wire.zig");
const Yojson = @import("../../../lib/compat/yojson.zig");

const Method = enum { list, get, create, update, delete };
const Response = union(enum) { list: Tenancy.UserPage, user: Tenancy.User, deleted: void };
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

const Fields = struct {
    email: []const u8,
    display_name: ?[]const u8,
    roles: []const []const u8,
    enabled: bool,
};

fn validateFields(arena: Allocator, email_value: []const u8, display_name: ?[]const u8, roles: []const []const u8, enabled: bool) Allocator.Error!Result(Fields, ApiError) {
    const email = Validate.email("user.email", email_value);
    if (email == .err) return .{ .err = email.err };
    var display: ?[]const u8 = null;
    if (display_name) |value| {
        const valid = Validate.name("user.display_name", value);
        if (valid == .err) return .{ .err = valid.err };
        display = try arena.dupe(u8, valid.ok);
    }
    const valid_roles = Validate.roles("user.roles", roles);
    if (valid_roles == .err) return .{ .err = valid_roles.err };
    return .{ .ok = .{
        .email = try arena.dupe(u8, email.ok),
        .display_name = display,
        .roles = try copyStrings(arena, valid_roles.ok),
        .enabled = enabled,
    } };
}

fn copyStrings(arena: Allocator, values: []const []const u8) Allocator.Error![]const []const u8 {
    const result = try arena.alloc([]const u8, values.len);
    for (values, result) |value, *copy| copy.* = try arena.dupe(u8, value);
    return result;
}

fn writeValue(arena: Allocator, fields: Fields, password_hash: []const u8) Allocator.Error!Store.Management.Users.Write {
    const roles_json = try StringListJson.encode(arena, fields.roles);
    return .{ .email = fields.email, .display_name = fields.display_name, .password_hash = password_hash, .roles_json = roles_json, .enabled = fields.enabled };
}

fn fingerprint(arena: Allocator, fields: Fields) Allocator.Error![32]u8 {
    const roles = try arena.alloc(Yojson.Value, fields.roles.len);
    for (fields.roles, roles) |role, *value| value.* = .{ .string = role };
    const items = try arena.alloc(Yojson.Value, 4);
    items[0] = .{ .string = fields.email };
    items[1] = if (fields.display_name) |name| .{ .string = name } else .null;
    items[2] = .{ .list = roles };
    items[3] = .{ .bool = fields.enabled };
    const json = Yojson.toString(arena, .{ .list = items }) catch unreachable;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(json, &digest, .{});
    return digest;
}

fn toUser(arena: Allocator, row: Rows.Users) Allocator.Error!Result(Tenancy.User, ApiError) {
    const created = Timestamp.ofSql(row.created_at) orelse return .{ .err = .internal };
    const updated = Timestamp.ofSql(row.updated_at) orelse return .{ .err = .internal };
    const roles = (try StringListJson.decode(arena, row.roles_json)) orelse return .{ .err = .internal };
    return .{ .ok = .{
        .id = try arena.dupe(u8, row.id.toString()),
        .tenant_id = try arena.dupe(u8, row.tenant_id.toString()),
        .email = try arena.dupe(u8, row.email),
        .display_name = if (row.display_name) |name| try arena.dupe(u8, name) else null,
        .roles = roles,
        .enabled = row.enabled,
        .revision = row.revision.toInt64(),
        .created_at = created,
        .updated_at = updated,
    } };
}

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

    pub fn listUsers(self: *Handler, reply: anytype, args: Tenancy.UserService.listUsers_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .list) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.page) |page| state.page = .{ .limit = page.limit, .cursor = if (page.cursor) |c| state.arena().dupe(u8, c) catch return state.immediateFail(error.OutOfMemory) else null };
        state.begin();
    }
    pub fn getUser(self: *Handler, reply: anytype, args: Tenancy.UserService.getUser_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .get) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.user_id) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
        state.begin();
    }
    pub fn createUser(self: *Handler, reply: anytype, args: Tenancy.UserService.createUser_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .create) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.user) |input| state.create_input = .{
            .email = state.arena().dupe(u8, input.email) catch return state.immediateFail(error.OutOfMemory),
            .display_name = if (input.display_name) |v| state.arena().dupe(u8, v) catch return state.immediateFail(error.OutOfMemory) else null,
            .password = state.arena().dupe(u8, input.password) catch return state.immediateFail(error.OutOfMemory),
            .roles = copyStrings(state.arena(), input.roles) catch return state.immediateFail(error.OutOfMemory),
            .enabled = input.enabled,
        };
        state.begin();
    }
    pub fn updateUser(self: *Handler, reply: anytype, args: Tenancy.UserService.updateUser_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .update) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.user_id) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
        state.expected_revision = args.expected_revision;
        if (args.user) |input| state.update_input = .{
            .email = state.arena().dupe(u8, input.email) catch return state.immediateFail(error.OutOfMemory),
            .display_name = if (input.display_name) |v| state.arena().dupe(u8, v) catch return state.immediateFail(error.OutOfMemory) else null,
            .password = if (input.password) |v| state.arena().dupe(u8, v) catch return state.immediateFail(error.OutOfMemory) else null,
            .roles = copyStrings(state.arena(), input.roles) catch return state.immediateFail(error.OutOfMemory),
            .enabled = input.enabled,
        };
        state.begin();
    }
    pub fn deleteUser(self: *Handler, reply: anytype, args: Tenancy.UserService.deleteUser_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .delete) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.user_id) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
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
        const Verifier = ServiceEnv.VerifierJob(*Self);

        service: *Service,
        responder: Thrift.Rpc.Responder(Call),
        method: Method,
        arena_state: std.heap.ArenaAllocator,
        operation: Operation = undefined,
        storage: StoreOperation = undefined,
        verifier: Verifier = undefined,
        request_context: ?*const Common.RequestContext = null,
        page: ?Common.PageRequest = null,
        create_input: ?Tenancy.UserCreate = null,
        update_input: ?Tenancy.UserUpdate = null,
        raw_id: ?[]const u8 = null,
        id: ?domain.ResourceId = null,
        expected_revision: ?i64 = null,
        create_fields: ?Fields = null,
        update_fields: ?Fields = null,
        password_input: ?[]const u8 = null,
        password_hash: ?[]const u8 = null,
        idempotency: ?Store.Management.Idempotency = null,
        management_context: ?Store.Management.Context = null,
        auth_pending: bool = true,
        store_pending: bool = false,
        verifier_pending: bool = false,
        completed: bool = false,
        handler_done: ?Operation.HandlerDone = null,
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
            const scope: ?Scope = if (self.method == .list or self.method == .get) .users_read else .users_write;
            self.operation.start(self.service.request_env, self, self.arena(), .tenant_scoped, scope, Request.connectionLimiter(self.responder.call.connection_context), null, self.request_context, .{ .context = self, .call = authRetired }, runAfterAuth, requestDone) catch self.immediateFail(error.InvalidArgument);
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
        fn list(self: *Self) void {
            const parsed = Validate.page(self.page);
            if (parsed == .err) return self.finishApi(parsed.err);
            self.startStore(.read);
        }
        fn parseId(self: *Self) bool {
            const text = self.raw_id orelse {
                self.finishApi(ApiError.invalidArg("user_id", "missing"));
                return false;
            };
            const parsed = Validate.resourceId("user_id", text);
            if (parsed == .err) {
                self.finishApi(parsed.err);
                return false;
            }
            self.id = parsed.ok;
            return true;
        }
        fn get(self: *Self) void {
            if (self.parseId()) self.startStore(.read);
        }
        fn create(self: *Self) void {
            const input = self.create_input orelse return self.finishApi(ApiError.invalidArg("user", "missing"));
            const fields_result = validateFields(self.arena(), input.email, input.display_name, input.roles, input.enabled) catch return self.immediateFail(error.OutOfMemory);
            if (fields_result == .err) return self.finishApi(fields_result.err);
            const password = Validate.password("user.password", input.password);
            if (password == .err) return self.finishApi(password.err);
            self.create_fields = fields_result.ok;
            self.password_input = password.ok;
            self.management_context = StoreCallModule.managementContext(&self.authorized.?, self.service.services.clock.now(), self.service.services.random);
            const digest = fingerprint(self.arena(), fields_result.ok) catch return self.immediateFail(error.OutOfMemory);
            if (self.request_context) |request| if (request.idempotency_key) |key| {
                const owned = self.arena().dupe(u8, &digest) catch return self.immediateFail(error.OutOfMemory);
                self.idempotency = .{ .key = key, .fingerprint = owned };
            };
            self.id = self.service.services.generateId();
            self.startVerifier();
        }
        fn update(self: *Self) void {
            if (!self.parseId()) return;
            const expected = self.expected_revision orelse return self.finishApi(ApiError.invalidArg("expected_revision", "missing"));
            const revision = Validate.revision("expected_revision", expected);
            if (revision == .err) return self.finishApi(revision.err);
            const input = self.update_input orelse return self.finishApi(ApiError.invalidArg("user", "missing"));
            const fields_result = validateFields(self.arena(), input.email, input.display_name, input.roles, input.enabled) catch return self.immediateFail(error.OutOfMemory);
            if (fields_result == .err) return self.finishApi(fields_result.err);
            self.update_fields = fields_result.ok;
            self.expected_revision = revision.ok.toInt64();
            self.management_context = StoreCallModule.managementContext(&self.authorized.?, self.service.services.clock.now(), self.service.services.random);
            if (input.password) |password| {
                const valid = Validate.password("user.password", password);
                if (valid == .err) return self.finishApi(valid.err);
                self.password_input = valid.ok;
                self.startVerifier();
            } else self.startStore(.write);
        }
        fn startVerifier(self: *Self) void {
            self.verifier_pending = true;
            self.verifier.start(self.service.services, self.arena(), .password, self.password_input.?, self, verifierDone);
        }
        fn verifierDone(self: *Self, result: anyerror![]const u8) void {
            self.verifier_pending = false;
            const hash = result catch {
                self.finishApi(.internal);
                self.maybeDestroy();
                return;
            };
            self.password_hash = hash;
            if (!self.operation.finished) self.startStore(if (self.method == .create) .write else .write);
            self.maybeDestroy();
        }
        fn delete(self: *Self) void {
            if (!self.parseId()) return;
            self.management_context = StoreCallModule.managementContext(&self.authorized.?, self.service.services.clock.now(), self.service.services.random);
            self.startStore(.write);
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
                .list => self.readList(db),
                .get => self.readOne(db),
                .create => self.writeCreate(db),
                .update => self.writeUpdate(db),
                .delete => self.writeDelete(db),
            };
        }
        fn readList(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const page = Validate.page(self.page).ok;
            const stored = Store.Management.Users.list(db, self.arena(), self.authorized.?.tenant, .{ .limit = @intCast(page.limit), .cursor = page.cursor });
            const rows = switch (stored) {
                .ok => |value| value,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "user", .id = "", .field = "page.cursor" }, err) } },
            };
            const users = try self.arena().alloc(Tenancy.User, rows.items.len);
            for (rows.items, users) |row, *user| user.* = switch (try toUser(self.arena(), row)) {
                .ok => |value| value,
                .err => |err| return .{ .ok = .{ .err = err } },
            };
            return .{ .ok = .{ .ok = .{ .list = .{ .users = users, .next_cursor = rows.next_cursor } } } };
        }
        fn readOne(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const row = Store.Management.Users.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
            const value = switch (row) {
                .ok => |user| user,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "user", .id = self.raw_id.?, .field = "user_id" }, err) } },
            };
            return switch (try toUser(self.arena(), value)) {
                .ok => |user| .{ .ok = .{ .ok = .{ .user = user } } },
                .err => |err| .{ .ok = .{ .err = err } },
            };
        }
        fn writeCreate(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const write = try writeValue(self.arena(), self.create_fields.?, self.password_hash.?);
            const created = Store.Management.Users.create(db, self.arena(), self.authorized.?.tenant, self.management_context.?, self.idempotency, self.id.?, write);
            const result = switch (created) {
                .ok => |value| value,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "user", .id = "", .field = "user" }, err) } },
            };
            const row = Store.Management.Users.get(db, self.arena(), self.authorized.?.tenant, result.id);
            const user = switch (row) {
                .ok => |value| value,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "user", .id = result.id.toString(), .field = "user" }, err) } },
            };
            return switch (try toUser(self.arena(), user)) {
                .ok => |value| .{ .ok = .{ .ok = .{ .user = value } } },
                .err => |err| .{ .ok = .{ .err = err } },
            };
        }
        fn writeUpdate(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const current_result = Store.Management.Users.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
            const current = switch (current_result) {
                .ok => |value| value,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "user", .id = self.raw_id.?, .field = "user_id" }, err) } },
            };
            const hash = self.password_hash orelse current.password_hash;
            const write = try writeValue(self.arena(), self.update_fields.?, hash);
            const updated = Store.Management.Users.update(db, self.arena(), self.authorized.?.tenant, self.management_context.?, self.id.?, domain.Revision.ofInt64(self.expected_revision.?) catch return .{ .ok = .{ .err = ApiError.invalidArg("expected_revision", "out_of_range") } }, write);
            switch (updated) {
                .ok => {},
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "user", .id = self.raw_id.?, .field = "user_id" }, err) } },
            }
            const row = Store.Management.Users.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
            const user = switch (row) {
                .ok => |value| value,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "user", .id = self.raw_id.?, .field = "user_id" }, err) } },
            };
            return switch (try toUser(self.arena(), user)) {
                .ok => |value| .{ .ok = .{ .ok = .{ .user = value } } },
                .err => |err| .{ .ok = .{ .err = err } },
            };
        }
        fn referencingKeys(self: *Self, db: *Store.T) Allocator.Error![]const ApiErrors.ResourceRef {
            var found: std.ArrayList(ApiErrors.ResourceRef) = .empty;
            var cursor: ?[]const u8 = null;
            var page_index: usize = 0;
            while (page_index < 10 and found.items.len < ApiErrors.max_dependents) : (page_index += 1) {
                const result = Store.Management.ApiKeys.list(db, self.arena(), self.authorized.?.tenant, .{ .limit = 100, .cursor = cursor });
                const page = switch (result) {
                    .ok => |value| value,
                    .err => break,
                };
                for (page.items) |key| if (key.user_id) |user_id| {
                    if (user_id.eql(self.id.?)) {
                        if (found.items.len >= ApiErrors.max_dependents) break;
                        try found.append(self.arena(), .{ .resource = "api_key", .id = try self.arena().dupe(u8, key.id.toString()) });
                    }
                };
                cursor = page.next_cursor orelse break;
            }
            return found.items;
        }
        fn writeDelete(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const current_result = Store.Management.Users.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
            const current = switch (current_result) {
                .ok => |value| value,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "user", .id = self.raw_id.?, .field = "user_id" }, err) } },
            };
            const deleted = Store.Management.Users.delete(db, self.arena(), self.authorized.?.tenant, self.management_context.?, self.id.?, current.revision);
            return switch (deleted) {
                .ok => .{ .ok = .{ .ok = .{ .deleted = {} } } },
                .err => |err| if (err == .resource_in_use) .{ .ok = .{ .err = .{ .resource_in_use = try self.referencingKeys(db) } } } else .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "user", .id = self.raw_id.?, .field = "user_id" }, err) } },
            };
        }
        fn mapStoreError(err: Store.Management.Error) ApiError {
            return ApiErrors.ofManagement(.{ .resource = "user", .id = "", .field = "user" }, err);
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
                    .ok => |value| raw.finishOk(value),
                },
            }
            raw.maybeDestroy();
        }
        fn finishApi(self: *Self, err: ApiError) void {
            if (!self.operation.finished) self.handler_done.?(&self.operation, .{ .err = err });
        }
        fn finishOk(self: *Self, value: Response) void {
            if (!self.operation.finished) self.handler_done.?(&self.operation, .{ .ok = value });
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
                    var reply: Tenancy.UserService.AsyncDispatcher(Handler, Call).listUsers_reply = .{ .responder = self.responder };
                    reply.ok(value.list);
                },
                .get, .create, .update => {
                    const result = value.user;
                    switch (self.method) {
                        .get => {
                            var reply: Tenancy.UserService.AsyncDispatcher(Handler, Call).getUser_reply = .{ .responder = self.responder };
                            reply.ok(result);
                        },
                        .create => {
                            var reply: Tenancy.UserService.AsyncDispatcher(Handler, Call).createUser_reply = .{ .responder = self.responder };
                            reply.ok(result);
                        },
                        .update => {
                            var reply: Tenancy.UserService.AsyncDispatcher(Handler, Call).updateUser_reply = .{ .responder = self.responder };
                            reply.ok(result);
                        },
                        else => unreachable,
                    }
                },
                .delete => {
                    var reply: Tenancy.UserService.AsyncDispatcher(Handler, Call).deleteUser_reply = .{ .responder = self.responder };
                    reply.ok();
                },
            }
        }
        fn sendDeclared(self: *Self, failure: Declared) void {
            switch (self.method) {
                .list => {
                    const mapped = translate(Tenancy.UserService.listUsers_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Tenancy.UserService.AsyncDispatcher(Handler, Call).listUsers_reply = .{ .responder = self.responder };
                    reply.declared(mapped);
                },
                .get => {
                    const mapped = translate(Tenancy.UserService.getUser_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Tenancy.UserService.AsyncDispatcher(Handler, Call).getUser_reply = .{ .responder = self.responder };
                    reply.declared(mapped);
                },
                .create => {
                    const mapped = translate(Tenancy.UserService.createUser_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Tenancy.UserService.AsyncDispatcher(Handler, Call).createUser_reply = .{ .responder = self.responder };
                    reply.declared(mapped);
                },
                .update => {
                    const mapped = translate(Tenancy.UserService.updateUser_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Tenancy.UserService.AsyncDispatcher(Handler, Call).updateUser_reply = .{ .responder = self.responder };
                    reply.declared(mapped);
                },
                .delete => {
                    const mapped = translate(Tenancy.UserService.deleteUser_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Tenancy.UserService.AsyncDispatcher(Handler, Call).deleteUser_reply = .{ .responder = self.responder };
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
            if (!self.completed or self.auth_pending or self.store_pending or self.verifier_pending) return;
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
// source: lib/lns_rpc/user_service.ml (+ .mli)
// status: tenant user CRUD handlers ported; password verifier is asynchronous.
