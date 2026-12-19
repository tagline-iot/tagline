//! API-key service validation and wire projection helpers.
//! OCaml `lib/lns_rpc/api_key_service.ml`.

const Allocator = @import("std").mem.Allocator;
const std = @import("std");
const domain = @import("../domain.zig");
const Store = @import("../store.zig");
const Rows = Store.Rows;
const ApiErrors = @import("api_error.zig");
const ApiError = ApiErrors.ApiError;
const ApiKeyModule = @import("api_key.zig");
const Principal = @import("principal.zig").Principal;
const Authenticator = @import("authenticator.zig").Authenticator;
const Request = @import("request.zig");
const RequestContext = @import("request_context.zig");
const ServiceEnv = @import("service_env.zig").ServiceEnv;
const StoreCallModule = @import("store_call.zig");
const StoreCall = StoreCallModule.StoreCall;
const Scope = @import("scope.zig").Scope;
const StringListJson = @import("string_list_json.zig");
const Tenancy = @import("tenancy.zig").Tenancy;
const Timestamp = @import("timestamp.zig");
const Validate = @import("validate.zig");
const Result = @import("../../../lib/result.zig").Result;
const Thrift = @import("../../../lib/thrift/wire.zig");
const Common = @import("common.zig").Common;

pub const CreateRequest = struct {
    name: []const u8,
    user_id: ?domain.ResourceId,
    user_id_text: ?[]const u8,
    scopes: []const Scope,
    expires_at_ms: ?i64,
};

fn timestamp(value: ?[]const u8) ?i64 {
    return if (value) |text| Timestamp.ofSql(text) else null;
}

/// Convert metadata only; this deliberately has no verifier-hash field.
pub fn toApiKey(arena: Allocator, row: Rows.ApiKeys.Metadata) Allocator.Error!Result(Tenancy.ApiKey, ApiError) {
    const created_at = Timestamp.ofSql(row.created_at) orelse return .{ .err = .internal };
    if ((row.expires_at != null and timestamp(row.expires_at) == null) or
        (row.last_used_at != null and timestamp(row.last_used_at) == null) or
        (row.revoked_at != null and timestamp(row.revoked_at) == null))
        return .{ .err = .internal };
    const scopes = (try StringListJson.decode(arena, row.scopes_json)) orelse return .{ .err = .internal };
    return .{ .ok = .{
        .id = row.id.toString(),
        .tenant_id = row.tenant_id.toString(),
        .name = row.name,
        .user_id = if (row.user_id) |id| id.toString() else null,
        .scopes = scopes,
        .key_prefix = row.key_prefix,
        .expires_at = timestamp(row.expires_at),
        .last_used_at = timestamp(row.last_used_at),
        .revoked_at = timestamp(row.revoked_at),
        .created_at = created_at,
    } };
}

pub fn keyId(field: []const u8, value: ?[]const u8) Result(struct { id: domain.ResourceId, text: []const u8 }, ApiError) {
    const text = switch (Validate.required([]const u8, field, value)) {
        .ok => |v| v,
        .err => |err| return .{ .err = err },
    };
    return switch (Validate.resourceId(field, text)) {
        .ok => |id| .{ .ok = .{ .id = id, .text = text } },
        .err => |err| .{ .err = err },
    };
}

/// Validate the public create request, preserving the original user ID text
/// for a precise NotFound response if the referenced user is absent.
pub fn validateCreate(arena: Allocator, now_ms: i64, input: ?*const Tenancy.ApiKeyCreate) Allocator.Error!Result(CreateRequest, ApiError) {
    const key = switch (Validate.required(*const Tenancy.ApiKeyCreate, "key", input)) {
        .ok => |v| v.*,
        .err => |err| return .{ .err = err },
    };
    const name = switch (Validate.name("key.name", key.name)) {
        .ok => |v| v,
        .err => |err| return .{ .err = err },
    };
    var user_id: ?domain.ResourceId = null;
    if (key.user_id) |text| user_id = switch (Validate.resourceId("key.user_id", text)) {
        .ok => |id| id,
        .err => |err| return .{ .err = err },
    };
    const scopes = try Validate.scopes(arena, "key.scopes", key.scopes);
    const parsed_scopes = switch (scopes) {
        .ok => |value| value,
        .err => |err| return .{ .err = err },
    };
    var expires_at_ms: ?i64 = null;
    if (key.expires_at) |value| expires_at_ms = switch (Validate.futureTimestamp("key.expires_at", now_ms, value)) {
        .ok => |at| at,
        .err => |err| return .{ .err = err },
    };
    return .{ .ok = .{
        .name = name,
        .user_id = user_id,
        .user_id_text = key.user_id,
        .scopes = parsed_scopes,
        .expires_at_ms = expires_at_ms,
    } };
}

/// The first requested scope the caller is not allowed to grant.
pub fn ungrantable(principal: Principal, requested: []const Scope) ?Scope {
    for (requested) |scope| {
        if (scope == .operator) {
            if (!principal.isOperator()) return scope;
        } else if (!principal.hasScope(scope)) return scope;
    }
    return null;
}

const Method = enum { list, get, create, revoke };
const Response = union(enum) {
    list: Tenancy.ApiKeyPage,
    get: Tenancy.ApiKey,
    create: Tenancy.CreatedApiKey,
    revoke: void,
};
const Declared = union(enum) {
    unauthenticated: Common.Unauthenticated,
    denied: Common.PermissionDenied,
    invalid: Common.InvalidArgument,
    not_found: Common.NotFound,
    conflict: Common.Conflict,
    overloaded: Common.Overloaded,
    unavailable: Common.Unavailable,
};

/// Service dependencies are shared by all requests; each request owns a
/// detached arena and operation state until its async callbacks retire.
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

    pub fn listApiKeys(self: *Handler, reply: anytype, args: Tenancy.ApiKeyService.listApiKeys_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .list) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.page) |page| state.page = .{ .limit = page.limit, .cursor = if (page.cursor) |c| state.arena().dupe(u8, c) catch return state.immediateFail(error.OutOfMemory) else null };
        state.begin();
    }

    pub fn getApiKey(self: *Handler, reply: anytype, args: Tenancy.ApiKeyService.getApiKey_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .get) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.key_id) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
        state.begin();
    }

    pub fn createApiKey(self: *Handler, reply: anytype, args: Tenancy.ApiKeyService.createApiKey_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .create) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.key) |key| {
            const scopes = state.arena().alloc([]const u8, key.scopes.len) catch return state.immediateFail(error.OutOfMemory);
            for (key.scopes, scopes) |scope, *copy| copy.* = state.arena().dupe(u8, scope) catch return state.immediateFail(error.OutOfMemory);
            state.create_key = .{
                .name = state.arena().dupe(u8, key.name) catch return state.immediateFail(error.OutOfMemory),
                .user_id = if (key.user_id) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null,
                .scopes = scopes,
                .expires_at = key.expires_at,
            };
        }
        state.begin();
    }

    pub fn revokeApiKey(self: *Handler, reply: anytype, args: Tenancy.ApiKeyService.revokeApiKey_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .revoke) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = if (args.key_id) |id| state.arena().dupe(u8, id) catch return state.immediateFail(error.OutOfMemory) else null;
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
        create_key: ?Tenancy.ApiKeyCreate = null,
        raw_id: ?[]const u8 = null,
        id: ?domain.ResourceId = null,
        auth_pending: bool = true,
        store_pending: bool = false,
        verifier_pending: bool = false,
        completed: bool = false,
        handler_done: ?*const fn (*Operation, anyerror!Result(Response, ApiError)) void = null,
        authorized: ?RequestContext.Authorized = null,
        create_request: ?CreateRequest = null,
        management_context: ?Store.Management.Context = null,
        token: ?ApiKeyModule.ApiKey = null,
        secret_hash: ?[]const u8 = null,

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
                .tenant_scoped,
                switch (self.method) {
                    .list, .get => .keys_read,
                    .create, .revoke => .keys_write,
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
                .create => raw.create(),
                .revoke => raw.revoke(),
            }
        }

        fn list(self: *Self) void {
            const validated = Validate.page(self.page);
            _ = switch (validated) {
                .ok => |p| p,
                .err => |err| return self.finishApi(err),
            };
            self.startStore(.read);
        }

        fn get(self: *Self) void {
            const parsed = keyId("key_id", self.raw_id);
            switch (parsed) {
                .err => |err| return self.finishApi(err),
                .ok => |value| self.id = value.id,
            }
            self.startStore(.read);
        }

        fn create(self: *Self) void {
            if (self.request_context.?.idempotency_key != null) return self.finishApi(ApiError.invalidArg("ctx.idempotency_key", "not_supported"));
            const now_ms = self.service.services.clock.now();
            const validated = validateCreate(self.arena(), now_ms, if (self.create_key) |*k| k else null) catch return self.immediateFail(error.OutOfMemory);
            const create_request = switch (validated) {
                .ok => |v| v,
                .err => |err| return self.finishApi(err),
            };
            if (ungrantable(self.authorized.?.principal, create_request.scopes)) |scope|
                return self.finishApi(.{ .permission_denied = scope });
            self.create_request = create_request;
            self.management_context = StoreCallModule.managementContext(&self.authorized.?, now_ms, self.service.services.random);
            const id = self.service.services.generateId();
            self.id = id;
            var raw_secret: [ApiKeyModule.secret_bytes]u8 = undefined;
            self.service.services.random.fill(self.service.services.random.context, &raw_secret);
            const secret_hex = std.fmt.bytesToHex(raw_secret, .lower);
            const key_prefix = ApiKeyModule.keyPrefix(self.arena(), id) catch return self.immediateFail(error.OutOfMemory);
            const token_text = std.mem.concat(self.arena(), u8, &.{ key_prefix, "_", &secret_hex }) catch return self.immediateFail(error.OutOfMemory);
            self.token = .{ .id = id, .token = token_text };
            self.verifier_pending = true;
            self.verifier.start(self.service.services, self.arena(), .api_key, self.token.?.token, self, verifierDone);
        }

        fn revoke(self: *Self) void {
            const parsed = keyId("key_id", self.raw_id);
            switch (parsed) {
                .err => |err| return self.finishApi(err),
                .ok => |value| self.id = value.id,
            }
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
                .revoke => self.writeRevoke(db),
            };
        }

        fn readList(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const page = switch (Validate.page(self.page)) {
                .ok => |p| p,
                .err => |err| return .{ .ok = .{ .err = err } },
            };
            const stored = Store.Management.ApiKeys.list(db, self.arena(), self.authorized.?.tenant, .{ .limit = @intCast(page.limit), .cursor = page.cursor });
            const rows = switch (stored) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "api_key", .id = "", .field = "page.cursor" }, err) } },
            };
            const items = try self.arena().alloc(Tenancy.ApiKey, rows.items.len);
            for (rows.items, items) |row, *item| item.* = switch (try toApiKey(self.arena(), row)) {
                .ok => |key| key,
                .err => |err| return .{ .ok = .{ .err = err } },
            };
            return .{ .ok = .{ .ok = .{ .list = .{ .keys = items, .next_cursor = rows.next_cursor } } } };
        }

        fn readOne(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const row = Store.Management.ApiKeys.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
            const metadata = switch (row) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "api_key", .id = self.raw_id.?, .field = "key_id" }, err) } },
            };
            return switch (try toApiKey(self.arena(), metadata)) {
                .ok => |key| .{ .ok = .{ .ok = .{ .get = key } } },
                .err => |err| .{ .ok = .{ .err = err } },
            };
        }

        fn writeCreate(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const request = self.create_request.?;
            const context = self.management_context.?;
            if (request.user_id) |user| switch (Store.Management.Users.get(db, self.arena(), self.authorized.?.tenant, user)) {
                .ok => {},
                .err => |err| switch (err) {
                    .not_found => return .{ .ok = .{ .err = ApiError.invalidArg("key.user_id", "invalid_reference") } },
                    else => return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "user", .id = request.user_id_text.?, .field = "key.user_id" }, err) } },
                },
            };
            var expires_buf: [23]u8 = undefined;
            const expires_text = if (request.expires_at_ms) |ms| try self.arena().dupe(u8, try Timestamp.toSql(ms, &expires_buf)) else null;
            const scope_texts = try self.arena().alloc([]const u8, request.scopes.len);
            for (request.scopes, scope_texts) |scope, *text| text.* = scope.toString();
            const write: Store.Management.ApiKeys.Write = .{
                .user_id = request.user_id,
                .name = request.name,
                .key_prefix = try ApiKeyModule.keyPrefix(self.arena(), self.id.?),
                .secret_hash = self.secret_hash.?,
                .scopes_json = try StringListJson.encode(self.arena(), scope_texts),
                .expires_at = expires_text,
            };
            const created = Store.Management.ApiKeys.create(db, self.arena(), self.authorized.?.tenant, context, null, self.id.?, write);
            switch (created) {
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "api_key", .id = "", .field = "key" }, err) } },
                .ok => {},
            }
            const row = Store.Management.ApiKeys.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
            return switch (row) {
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "api_key", .id = "", .field = "key" }, err) } },
                .ok => |metadata| switch (try toApiKey(self.arena(), metadata)) {
                    .err => |err| .{ .ok = .{ .err = err } },
                    .ok => |key| .{ .ok = .{ .ok = .{ .create = .{ .key = key, .secret = self.token.?.token } } } },
                },
            };
        }

        fn writeRevoke(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const row = Store.Management.ApiKeys.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
            const key = switch (row) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "api_key", .id = self.raw_id.?, .field = "key_id" }, err) } },
            };
            const context = self.management_context.?;
            const revoked = Store.Management.ApiKeys.revokeKey(db, self.arena(), self.authorized.?.tenant, context, self.id.?, key.revision);
            return switch (revoked) {
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "api_key", .id = self.raw_id.?, .field = "key_id" }, err) } },
                .ok => .{ .ok = .{ .ok = .{ .revoke = {} } } },
            };
        }

        fn verifierDone(self: *Self, result: anyerror![]const u8) void {
            const hash = result catch {
                self.finishApi(.internal);
                self.verifier_pending = false;
                self.maybeDestroy();
                return;
            };
            self.secret_hash = hash;
            if (!self.operation.finished) self.startStore(.write);
            self.verifier_pending = false;
            self.maybeDestroy();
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
                .ok => |inner| {
                    if (self.method == .revoke and inner == .ok) self.service.authenticator.evict(self.id.?);
                    switch (inner) {
                        .ok => |value| self.handler_done.?(&self.operation, .{ .ok = value }),
                        .err => |err| self.handler_done.?(&self.operation, .{ .err = err }),
                    }
                },
            }
            self.store_pending = false;
            self.maybeDestroy();
        }

        fn mapStoreError(err: Store.Management.Error) ApiError {
            return ApiErrors.ofManagement(.{ .resource = "api_key", .id = "", .field = "" }, err);
        }

        fn finishApi(self: *Self, err: ApiError) void {
            if (self.operation.finished) return;
            self.handler_done.?(&self.operation, .{ .err = err });
        }

        fn requestDone(self: *Self, outcome: Request.Outcome(Response, Declared)) void {
            if (self.completed) return;
            self.completed = true;
            if (self.isActive()) switch (outcome) {
                .ok => |response| self.sendResponse(response),
                .declared => |failure| self.sendDeclared(failure),
                .failed => |request_id| self.responder.internalError(request_id),
            };
            self.maybeDestroy();
        }

        fn sendResponse(self: *Self, response: Response) void {
            switch (self.method) {
                .list => {
                    var reply: Tenancy.ApiKeyService.AsyncDispatcher(Handler, Call).listApiKeys_reply = .{ .responder = self.responder };
                    reply.ok(response.list);
                },
                .get => {
                    var reply: Tenancy.ApiKeyService.AsyncDispatcher(Handler, Call).getApiKey_reply = .{ .responder = self.responder };
                    reply.ok(response.get);
                },
                .create => {
                    var reply: Tenancy.ApiKeyService.AsyncDispatcher(Handler, Call).createApiKey_reply = .{ .responder = self.responder };
                    reply.ok(response.create);
                },
                .revoke => {
                    var reply: Tenancy.ApiKeyService.AsyncDispatcher(Handler, Call).revokeApiKey_reply = .{ .responder = self.responder };
                    reply.ok();
                },
            }
        }

        fn sendDeclared(self: *Self, failure: Declared) void {
            switch (self.method) {
                .list => {
                    const mapped = translate(Tenancy.ApiKeyService.listApiKeys_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Tenancy.ApiKeyService.AsyncDispatcher(Handler, Call).listApiKeys_reply = .{ .responder = self.responder };
                    reply.declared(mapped);
                },
                .get => {
                    const mapped = translate(Tenancy.ApiKeyService.getApiKey_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Tenancy.ApiKeyService.AsyncDispatcher(Handler, Call).getApiKey_reply = .{ .responder = self.responder };
                    reply.declared(mapped);
                },
                .create => {
                    const mapped = translate(Tenancy.ApiKeyService.createApiKey_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Tenancy.ApiKeyService.AsyncDispatcher(Handler, Call).createApiKey_reply = .{ .responder = self.responder };
                    reply.declared(mapped);
                },
                .revoke => {
                    const mapped = translate(Tenancy.ApiKeyService.revokeApiKey_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: Tenancy.ApiKeyService.AsyncDispatcher(Handler, Call).revokeApiKey_reply = .{ .responder = self.responder };
                    reply.declared(mapped);
                },
            }
        }

        fn maybeDestroy(self: *Self) void {
            if (!self.completed or self.auth_pending or self.store_pending or self.verifier_pending) return;
            self.arena_state.deinit();
            self.service.allocator.destroy(self);
        }

        fn immediateFail(self: *Self, err: anyerror) void {
            self.auth_pending = false;
            if (!self.completed) {
                self.completed = true;
                if (self.isActive()) self.responder.fail(err);
            }
            self.maybeDestroy();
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

// PORT STATUS
// source: lib/lns_rpc/api_key_service.ml (+ .mli)
// todos: 0    confidence: medium
// note: handlers use the generated async dispatcher and keep request data in a detached arena
