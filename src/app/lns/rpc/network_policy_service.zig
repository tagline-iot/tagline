//! Network policy management RPC handlers, implemented from the v1 Thrift contract.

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
const Network = @import("network.zig").Network;
const Validate = @import("validate.zig");
const Timestamp = @import("timestamp.zig");
const Result = @import("../../../lib/result.zig").Result;
const Thrift = @import("../../../lib/thrift/wire.zig");

pub const Write = struct { name: []const u8, net_id: []const u8, region: Common.Region, rx1_delay: i64, rx2_delay: i64, rx2_frequency_hz: i64, rx2_data_rate: i64, enabled: bool };

pub fn validateWrite(arena: Allocator, value: ?*const Network.NetworkPolicyWrite) Allocator.Error!Result(Write, ApiError) {
    const input = value orelse return .{ .err = ApiError.invalidArg("network_policy", "missing") };
    const name = Validate.name("network_policy.name", input.name);
    if (name == .err) return .{ .err = name.err };
    if (input.net_id.len != 6) return .{ .err = ApiError.invalidArg("network_policy.net_id", "malformed") };
    for (input.net_id) |ch| if (!((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'))) return .{ .err = ApiError.invalidArg("network_policy.net_id", "malformed") };
    const region = Validate.region("network_policy.region", input.region);
    if (region == .err) return .{ .err = region.err };
    if (input.rx1_delay < 1 or input.rx1_delay > 15) return .{ .err = ApiError.invalidArg("network_policy.rx1_delay", "out_of_range") };
    if (input.rx2_delay < 2 or input.rx2_delay > 16) return .{ .err = ApiError.invalidArg("network_policy.rx2_delay", "out_of_range") };
    if (input.rx2_frequency_hz < 863_000_000 or input.rx2_frequency_hz > 870_000_000) return .{ .err = ApiError.invalidArg("network_policy.rx2_frequency_hz", "out_of_range") };
    if (input.rx2_data_rate < 0 or input.rx2_data_rate > 7) return .{ .err = ApiError.invalidArg("network_policy.rx2_data_rate", "out_of_range") };
    return .{ .ok = .{
        .name = try arena.dupe(u8, name.ok),
        .net_id = try arena.dupe(u8, input.net_id),
        .region = input.region,
        .rx1_delay = input.rx1_delay,
        .rx2_delay = input.rx2_delay,
        .rx2_frequency_hz = input.rx2_frequency_hz,
        .rx2_data_rate = input.rx2_data_rate,
        .enabled = input.enabled,
    } };
}

const Method = enum { list, get, create, update, delete };
const rpc_names = .{ .list = "listNetworkPolicies", .get = "getNetworkPolicy", .create = "createNetworkPolicy", .update = "updateNetworkPolicy", .delete = "deleteNetworkPolicy" };
const Response = union(enum) { list: Network.NetworkPolicyPage, network_policy: Network.NetworkPolicy, deleted: void };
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

    pub fn listNetworkPolicies(self: *Handler, reply: anytype, args: Network.NetworkPolicyService.listNetworkPolicies_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = call_support.allocate(CallState(Call), self.service, reply.responder, .list) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.page = state.copyPage(args.page) catch return state.immediateFail(error.OutOfMemory);
        state.begin();
    }

    pub fn getNetworkPolicy(self: *Handler, reply: anytype, args: Network.NetworkPolicyService.getNetworkPolicy_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = call_support.allocate(CallState(Call), self.service, reply.responder, .get) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = state.dupeOptional(args.network_policy_id) catch return state.immediateFail(error.OutOfMemory);
        state.begin();
    }

    pub fn createNetworkPolicy(self: *Handler, reply: anytype, args: Network.NetworkPolicyService.createNetworkPolicy_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = call_support.allocate(CallState(Call), self.service, reply.responder, .create) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        if (args.network_policy) |value| state.write_value = .{
            .name = state.arena().dupe(u8, value.name) catch return state.immediateFail(error.OutOfMemory),
            .net_id = state.arena().dupe(u8, value.net_id) catch return state.immediateFail(error.OutOfMemory),
            .region = value.region,
            .rx1_delay = value.rx1_delay,
            .rx2_delay = value.rx2_delay,
            .rx2_frequency_hz = value.rx2_frequency_hz,
            .rx2_data_rate = value.rx2_data_rate,
            .enabled = value.enabled,
        };
        state.begin();
    }

    pub fn updateNetworkPolicy(self: *Handler, reply: anytype, args: Network.NetworkPolicyService.updateNetworkPolicy_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = call_support.allocate(CallState(Call), self.service, reply.responder, .update) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = state.dupeOptional(args.network_policy_id) catch return state.immediateFail(error.OutOfMemory);
        state.expected_revision = args.expected_revision;
        if (args.network_policy) |value| state.write_value = .{
            .name = state.arena().dupe(u8, value.name) catch return state.immediateFail(error.OutOfMemory),
            .net_id = state.arena().dupe(u8, value.net_id) catch return state.immediateFail(error.OutOfMemory),
            .region = value.region,
            .rx1_delay = value.rx1_delay,
            .rx2_delay = value.rx2_delay,
            .rx2_frequency_hz = value.rx2_frequency_hz,
            .rx2_data_rate = value.rx2_data_rate,
            .enabled = value.enabled,
        };
        state.begin();
    }

    pub fn deleteNetworkPolicy(self: *Handler, reply: anytype, args: Network.NetworkPolicyService.deleteNetworkPolicy_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = call_support.allocate(CallState(Call), self.service, reply.responder, .delete) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.raw_id = state.dupeOptional(args.network_policy_id) catch return state.immediateFail(error.OutOfMemory);
        state.begin();
    }
};

fn CallState(comptime Call: type) type {
    return struct {
        const Self = @This();
        const Support = call_support.Lifecycle(Self, .{ .Response = Response, .Declared = Declared, .Rpc = Network.NetworkPolicyService, .Dispatcher = Network.NetworkPolicyService.AsyncDispatcher(Handler, Call) }, rpc_names);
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
        write_value: ?Network.NetworkPolicyWrite = null,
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
            self.operation.start(self.service.request_env, self, self.arena(), .tenant_scoped, if (self.method == .list or self.method == .get) .gateways_read else .gateways_write, Request.connectionLimiter(self.responder.call.connection_context), null, self.request_context, .{ .context = self, .call = authRetired }, runAfterAuth, requestDone) catch self.immediateFail(error.InvalidArgument);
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
            const text = self.raw_id orelse return .{ .err = ApiError.invalidArg("network_policy_id", "missing") };
            return .{ .ok = domain.ResourceId.ofString(text) catch return .{ .err = ApiError.invalidArg("network_policy_id", "malformed") } };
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
            const rows = Store.Management.NetworkPolicies.list(db, self.arena(), self.authorized.?.tenant, .{ .limit = @intCast(page.limit), .cursor = page.cursor });
            const result = switch (rows) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "network_policy", .id = "", .field = "page.cursor" }, err) } },
            };
            const out = try self.arena().alloc(Network.NetworkPolicy, result.items.len);
            for (result.items, out) |row, *value| value.* = switch (try toNetworkPolicy(self.arena(), row)) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = err } },
            };
            return .{ .ok = .{ .ok = .{ .list = .{ .network_policies = out, .next_cursor = result.next_cursor } } } };
        }
        fn readOne(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const row = Store.Management.NetworkPolicies.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
            return switch (row) {
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "network_policy", .id = self.raw_id.?, .field = "network_policy_id" }, err) } },
                .ok => |value| switch (try toNetworkPolicy(self.arena(), value)) {
                    .ok => |v| .{ .ok = .{ .ok = .{ .network_policy = v } } },
                    .err => |err| .{ .ok = .{ .err = err } },
                },
            };
        }
        fn writeCreate(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const id = self.service.services.generateId();
            var idem: ?Store.Management.Idempotency = null;
            if (self.request_context.?.idempotency_key) |key| {
                const w = self.write.?;
                const canonical = try std.json.Stringify.valueAlloc(self.arena(), .{ w.name, w.net_id, w.region, w.rx1_delay, w.rx2_delay, w.rx2_frequency_hz, w.rx2_data_rate, w.enabled }, .{});
                var hash: [32]u8 = undefined;
                std.crypto.hash.sha2.Sha256.hash(canonical, &hash, .{});
                idem = .{ .key = key, .fingerprint = &hash };
            }
            const created = Store.Management.NetworkPolicies.create(db, self.arena(), self.authorized.?.tenant, self.management_context.?, idem, id, .{ .name = self.write.?.name, .net_id = self.write.?.net_id, .rx1_delay = self.write.?.rx1_delay, .rx2_delay = self.write.?.rx2_delay, .rx2_frequency_hz = self.write.?.rx2_frequency_hz, .rx2_data_rate = self.write.?.rx2_data_rate, .enabled = self.write.?.enabled });
            const receipt = switch (created) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "network_policy", .id = "", .field = "network_policy" }, err) } },
            };
            const row = Store.Management.NetworkPolicies.createdRow(self.arena(), receipt);
            return switch (row) {
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "network_policy", .id = "", .field = "" }, err) } },
                .ok => |value| switch (try toNetworkPolicy(self.arena(), value)) {
                    .ok => |v| .{ .ok = .{ .ok = .{ .network_policy = v } } },
                    .err => |err| .{ .ok = .{ .err = err } },
                },
            };
        }
        fn writeUpdate(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const revision = Validate.revision("expected_revision", self.expected_revision.?).ok;
            const result = Store.Management.NetworkPolicies.update(db, self.arena(), self.authorized.?.tenant, self.management_context.?, self.id.?, revision, .{ .name = self.write.?.name, .net_id = self.write.?.net_id, .rx1_delay = self.write.?.rx1_delay, .rx2_delay = self.write.?.rx2_delay, .rx2_frequency_hz = self.write.?.rx2_frequency_hz, .rx2_data_rate = self.write.?.rx2_data_rate, .enabled = self.write.?.enabled });
            switch (result) {
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "network_policy", .id = self.raw_id.?, .field = "network_policy" }, err) } },
                .ok => {},
            }
            return self.readOne(db);
        }
        fn writeDelete(self: *Self, db: *Store.T) anyerror!Result(StoreResult, Store.Management.Error) {
            const row = Store.Management.NetworkPolicies.get(db, self.arena(), self.authorized.?.tenant, self.id.?);
            const value = switch (row) {
                .ok => |v| v,
                .err => |err| return .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "network_policy", .id = self.raw_id.?, .field = "network_policy_id" }, err) } },
            };
            return switch (Store.Management.NetworkPolicies.delete(db, self.arena(), self.authorized.?.tenant, self.management_context.?, self.id.?, value.revision)) {
                .ok => .{ .ok = .{ .ok = .{ .deleted = {} } } },
                .err => |err| .{ .ok = .{ .err = ApiErrors.ofManagement(.{ .resource = "network_policy", .id = self.raw_id.?, .field = "network_policy_id" }, err) } },
            };
        }

        pub fn mapStoreError(err: Store.Management.Error) ApiError {
            return ApiErrors.ofManagement(.{ .resource = "network_policy", .id = "", .field = "" }, err);
        }
        pub fn sendResponse(self: *Self, value: Response) void {
            switch (self.method) {
                .list => self.sendOk(.list, value.list),
                inline .get, .create, .update => |method| self.sendOk(method, value.network_policy),
                .delete => self.sendOk(.delete, {}),
            }
        }
    };
}

fn toNetworkPolicy(arena: Allocator, row: Store.Management.NetworkPolicies.Row) Allocator.Error!Result(Network.NetworkPolicy, ApiError) {
    const created = Timestamp.ofSql(row.created_at) orelse return .{ .err = .internal };
    const updated = Timestamp.ofSql(row.updated_at) orelse return .{ .err = .internal };
    const region: Common.Region = if (std.mem.eql(u8, row.region, "EU868")) .EU868 else return .{ .err = .internal };
    return .{ .ok = .{
        .id = try arena.dupe(u8, row.id.toString()),
        .tenant_id = try arena.dupe(u8, row.tenant_id.toString()),
        .name = try arena.dupe(u8, row.name),
        .net_id = try arena.dupe(u8, row.net_id),
        .region = region,
        .rx1_delay = @intCast(row.rx1_delay),
        .rx2_delay = @intCast(row.rx2_delay),
        .rx2_frequency_hz = row.rx2_frequency_hz,
        .rx2_data_rate = @intCast(row.rx2_data_rate),
        .enabled = row.enabled,
        .revision = row.revision.toInt64(),
        .created_at = created,
        .updated_at = updated,
    } };
}

// PORT STATUS
// source: vendor/tagline-idl/tagline/v1/network.thrift (NetworkPolicyService)
// note: implemented from contract because original OCaml source is absent from this checkout.
