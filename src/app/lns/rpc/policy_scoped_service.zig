//! Management RPC calls for a resource scoped to a network policy: areas and
//! device groups. They share their write shape and store repository
//! (`Store.Management` builds both from its own `PolicyScoped`), and differ
//! only in their generated Thrift types, names and scopes.

const std = @import("std");
const Allocator = std.mem.Allocator;
const domain = @import("../domain.zig");
const Store = @import("../store.zig");
const ApiErrors = @import("api_error.zig");
const ApiError = ApiErrors.ApiError;
const Authenticator = @import("authenticator.zig").Authenticator;
const call_support = @import("call_support.zig");
const Common = @import("common.zig").Common;
const Scope = @import("scope.zig").Scope;
const Request = @import("request.zig");
const RequestContext = @import("request_context.zig");
const ServiceEnv = @import("service_env.zig").ServiceEnv;
const StoreCallModule = @import("store_call.zig");
const StoreCall = StoreCallModule.StoreCall;
const Validate = @import("validate.zig");
const Timestamp = @import("timestamp.zig");
const Result = @import("../../../lib/result.zig").Result;
const Thrift = @import("../../../lib/thrift/wire.zig");

pub const Spec = struct {
    /// Resource name in errors; also the prefix of its field names.
    resource: []const u8,
    /// The generated service and the types it exchanges.
    Rpc: type,
    Item: type,
    Page: type,
    WriteInput: type,
    /// The field of `Page` that holds the items.
    page_items: []const u8,
    /// The `Store.Management` repository.
    Repository: type,
    /// The service's handler, whose methods carry the Thrift names.
    Handler: type,
    rpc_names: RpcNames,
    read_scope: Scope,
    write_scope: Scope,
};

pub const RpcNames = struct { list: []const u8, get: []const u8, create: []const u8, update: []const u8, delete: []const u8 };

pub fn PolicyScoped(comptime spec: Spec) type {
    return struct {
        pub const Write = struct { network_policy_id: domain.ResourceId, name: []const u8, description: ?[]const u8, enabled: bool };

        pub fn validateWrite(arena: Allocator, value: ?*const spec.WriteInput) Allocator.Error!Result(Write, ApiError) {
            const input = value orelse return .{ .err = ApiError.invalidArg(spec.resource, "missing") };
            const policy_id = Validate.resourceId(spec.resource ++ ".network_policy_id", input.network_policy_id);
            if (policy_id == .err) return .{ .err = policy_id.err };
            const name = Validate.name(spec.resource ++ ".name", input.name);
            if (name == .err) return .{ .err = name.err };
            var description: ?[]const u8 = null;
            if (input.description) |text| {
                const valid = Validate.description(spec.resource ++ ".description", text);
                if (valid == .err) return .{ .err = valid.err };
                description = try arena.dupe(u8, valid.ok);
            }
            return .{ .ok = .{ .network_policy_id = policy_id.ok, .name = try arena.dupe(u8, name.ok), .description = description, .enabled = input.enabled } };
        }

        const Method = enum { list, get, create, update, delete };
        const Response = union(enum) { list: spec.Page, item: spec.Item, deleted: void };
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
            pub fn handler(self: *Service) spec.Handler {
                return .{ .service = self };
            }
        };

        /// Reply to the generated `list` method; the other operations match.
        pub fn list(service: *Service, reply: anytype, context: ?*const Common.RequestContext, page: ?*const Common.PageRequest) void {
            const state = start(service, reply, context, .list) orelse return;
            state.page = state.copyPage(page) catch return state.immediateFail(error.OutOfMemory);
            state.begin();
        }

        pub fn get(service: *Service, reply: anytype, context: ?*const Common.RequestContext, id: ?[]const u8) void {
            const state = start(service, reply, context, .get) orelse return;
            state.raw_id = state.dupeOptional(id) catch return state.immediateFail(error.OutOfMemory);
            state.begin();
        }

        pub fn create(service: *Service, reply: anytype, context: ?*const Common.RequestContext, value: ?*const spec.WriteInput) void {
            const state = start(service, reply, context, .create) orelse return;
            state.copyWrite(value) catch return state.immediateFail(error.OutOfMemory);
            state.begin();
        }

        pub fn update(service: *Service, reply: anytype, context: ?*const Common.RequestContext, id: ?[]const u8, expected_revision: ?i64, value: ?*const spec.WriteInput) void {
            const state = start(service, reply, context, .update) orelse return;
            state.raw_id = state.dupeOptional(id) catch return state.immediateFail(error.OutOfMemory);
            state.expected_revision = expected_revision;
            state.copyWrite(value) catch return state.immediateFail(error.OutOfMemory);
            state.begin();
        }

        pub fn delete(service: *Service, reply: anytype, context: ?*const Common.RequestContext, id: ?[]const u8) void {
            const state = start(service, reply, context, .delete) orelse return;
            state.raw_id = state.dupeOptional(id) catch return state.immediateFail(error.OutOfMemory);
            state.begin();
        }

        /// Allocate the call and copy its context; null when it already failed.
        fn start(service: *Service, reply: anytype, context: ?*const Common.RequestContext, method: Method) ?*CallState(@TypeOf(reply.responder.call.*)) {
            const State = CallState(@TypeOf(reply.responder.call.*));
            const state = call_support.allocate(State, service, reply.responder, method) catch |err| {
                reply.fail(err);
                return null;
            };
            state.copyRequest(context) catch {
                state.immediateFail(error.OutOfMemory);
                return null;
            };
            return state;
        }

        fn CallState(comptime Call: type) type {
            return struct {
                const Self = @This();
                const Support = call_support.Lifecycle(Self, .{ .Response = Response, .Declared = Declared, .Rpc = spec.Rpc, .Dispatcher = spec.Rpc.AsyncDispatcher(spec.Handler, Call) }, spec.rpc_names);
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
                write_value: ?spec.WriteInput = null,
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

                fn copyWrite(self: *Self, value: ?*const spec.WriteInput) Allocator.Error!void {
                    const source = value orelse return;
                    self.write_value = .{
                        .network_policy_id = try self.arena().dupe(u8, source.network_policy_id),
                        .name = try self.arena().dupe(u8, source.name),
                        .description = try self.dupeOptional(source.description),
                        .enabled = source.enabled,
                    };
                }

                fn begin(self: *Self) void {
                    self.operation.start(self.service.request_env, self, self.arena(), .tenant_scoped, if (self.method == .list or self.method == .get) spec.read_scope else spec.write_scope, Request.connectionLimiter(self.responder.call.connection_context), null, self.request_context, .{ .context = self, .call = authRetired }, runAfterAuth, requestDone) catch self.immediateFail(error.InvalidArgument);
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
                    const text = self.raw_id orelse return .{ .err = ApiError.invalidArg(spec.resource ++ "_id", "missing") };
                    return .{ .ok = domain.ResourceId.ofString(text) catch return .{ .err = ApiError.invalidArg(spec.resource ++ "_id", "malformed") } };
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
                    const rows = spec.Repository.list(db, self.arena(), self.authorized.?.tenant, .{ .limit = @intCast(page.limit), .cursor = page.cursor });
                    const result = switch (rows) {
                        .ok => |v| v,
                        .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = spec.resource, .id = "", .field = "page.cursor" }, err) } },
                    };
                    const out = try self.arena().alloc(spec.Item, result.items.len);
                    for (result.items, out) |row, *value| value.* = switch (try toItem(self.arena(), row)) {
                        .ok => |v| v,
                        .err => |err| return .{ .ok = .{ .err = err } },
                    };
                    var page_out: spec.Page = undefined;
                    page_out.next_cursor = result.next_cursor;
                    @field(page_out, spec.page_items) = out;
                    return .{ .ok = .{ .ok = .{ .list = page_out } } };
                }
                fn readOne(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
                    const row = spec.Repository.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
                    return switch (row) {
                        .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = spec.resource, .id = self.raw_id.?, .field = spec.resource ++ "_id" }, err) } },
                        .ok => |value| switch (try toItem(self.arena(), value)) {
                            .ok => |v| .{ .ok = .{ .ok = .{ .item = v } } },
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
                    const created = spec.Repository.create(db, self.arena(), self.authorized.?.tenant, self.management_context.?, idem, id, .{ .network_policy_id = self.write.?.network_policy_id, .name = self.write.?.name, .description = self.write.?.description, .enabled = self.write.?.enabled });
                    const receipt = switch (created) {
                        .ok => |v| v,
                        .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = spec.resource, .id = "", .field = spec.resource }, err) } },
                    };
                    const row = spec.Repository.createdRow(self.arena(), receipt);
                    return switch (row) {
                        .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = spec.resource, .id = "", .field = "" }, err) } },
                        .ok => |value| switch (try toItem(self.arena(), value)) {
                            .ok => |v| .{ .ok = .{ .ok = .{ .item = v } } },
                            .err => |err| .{ .ok = .{ .err = err } },
                        },
                    };
                }
                fn writeUpdate(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
                    if (self.policyError(db)) |err| return .{ .ok = .{ .err = err } };
                    const revision = Validate.revision("expected_revision", self.expected_revision.?).ok;
                    const result = spec.Repository.update(db, self.arena(), self.authorized.?.tenant, self.management_context.?, self.id.?, revision, .{ .network_policy_id = self.write.?.network_policy_id, .name = self.write.?.name, .description = self.write.?.description, .enabled = self.write.?.enabled });
                    switch (result) {
                        .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = spec.resource, .id = self.raw_id.?, .field = spec.resource }, err) } },
                        .ok => {},
                    }
                    return self.readOne(db);
                }
                fn policyError(self: *Self, db: *Store.T) ?ApiError {
                    const policy = self.write.?.network_policy_id;
                    return switch (Store.Management.NetworkPolicies.get(db, self.arena(), self.authorized.?.tenant, policy)) {
                        .ok => null,
                        .err => |err| ApiErrors.ofManagement(.{ .resource = "network_policy", .id = self.write_value.?.network_policy_id, .field = spec.resource ++ ".network_policy_id" }, err),
                    };
                }
                fn writeDelete(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
                    const row = spec.Repository.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
                    const value = switch (row) {
                        .ok => |v| v,
                        .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = spec.resource, .id = self.raw_id.?, .field = spec.resource ++ "_id" }, err) } },
                    };
                    return switch (spec.Repository.delete(db, self.arena(), self.authorized.?.tenant, self.management_context.?, self.id.?, value.revision)) {
                        .ok => .{ .ok = .{ .ok = .{ .deleted = {} } } },
                        .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = spec.resource, .id = self.raw_id.?, .field = spec.resource ++ "_id" }, err) } },
                    };
                }

                pub fn mapStoreError(err: Store.Management.Error) ApiError {
                    return ApiErrors.ofManagement(.{ .resource = spec.resource, .id = "", .field = "" }, err);
                }
                pub fn sendResponse(self: *Self, value: Response) void {
                    switch (self.method) {
                        .list => self.sendOk(.list, value.list),
                        inline .get, .create, .update => |method| self.sendOk(method, value.item),
                        .delete => self.sendOk(.delete, {}),
                    }
                }
            };
        }

        fn toItem(arena: Allocator, row: spec.Repository.Row) Allocator.Error!Result(spec.Item, ApiError) {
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
    };
}
