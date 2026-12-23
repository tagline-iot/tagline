//! Platform-side connection to the LNS framed Thrift RPC socket.
//!
//! The transport is deliberately byte-oriented. Native admin workers build
//! and decode generated LNS Thrift requests; JavaScript functions never get a
//! socket or a raw transport handle.

const std = @import("std");
const uv_c = @import("uv_c");
const core = @import("../lib/async/async_core.zig");
const transport = @import("../lib/thrift/transport.zig");
const wire = @import("../lib/thrift/wire.zig");
const Result = @import("../lib/result.zig").Result;
const rpc_modules = @import("lns/rpc.zig");

const GeneratedTransport = union(enum) { captured, exchange: transport.Error };
const GeneratedOutput = Result([]const u8, GeneratedTransport);

/// Build the concrete result type used by the generated generic Thrift
/// clients. Their reflected function return type is unavailable until the
/// transport type is known, so dispatcher adapters should name it explicitly.
pub fn RpcResult(comptime Response: type, comptime Exception: type) type {
    return wire.Result(Response, wire.Rpc.ClientError(Exception, GeneratedTransport));
}

pub const ServerInfoResult = wire.Result(rpc_modules.System.ServerInfo, wire.Rpc.ClientError(rpc_modules.System.SystemService.getServerInfo_exception, GeneratedTransport));
pub const TenantPageResult = wire.Result(rpc_modules.Tenancy.TenantPage, wire.Rpc.ClientError(rpc_modules.Tenancy.TenantService.listTenants_exception, GeneratedTransport));
pub const GatewayPageResult = wire.Result(rpc_modules.Network.GatewayPage, wire.Rpc.ClientError(rpc_modules.Network.GatewayService.listGateways_exception, GeneratedTransport));
pub const DevicePageResult = wire.Result(rpc_modules.Devices.DevicePage, wire.Rpc.ClientError(rpc_modules.Devices.DeviceService.listDevices_exception, GeneratedTransport));
pub const TenantBootstrapResult = wire.Result(rpc_modules.Tenancy.TenantBootstrapResult, wire.Rpc.ClientError(rpc_modules.Tenancy.TenantService.bootstrap_exception, GeneratedTransport));
pub const GatewayCreateResult = wire.Result(rpc_modules.Network.Gateway, wire.Rpc.ClientError(rpc_modules.Network.GatewayService.createGateway_exception, GeneratedTransport));
pub const GatewayGetResult = wire.Result(rpc_modules.Network.Gateway, wire.Rpc.ClientError(rpc_modules.Network.GatewayService.getGateway_exception, GeneratedTransport));
pub const GatewayUpdateResult = wire.Result(rpc_modules.Network.Gateway, wire.Rpc.ClientError(rpc_modules.Network.GatewayService.updateGateway_exception, GeneratedTransport));
pub const DeviceCreateResult = wire.Result(rpc_modules.Devices.Device, wire.Rpc.ClientError(rpc_modules.Devices.DeviceService.createDevice_exception, GeneratedTransport));
pub const ApplicationPageResult = wire.Result(rpc_modules.Applications.ApplicationPage, wire.Rpc.ClientError(rpc_modules.Applications.ApplicationService.listApplications_exception, GeneratedTransport));
pub const ApplicationCreateResult = wire.Result(rpc_modules.Applications.Application, wire.Rpc.ClientError(rpc_modules.Applications.ApplicationService.createApplication_exception, GeneratedTransport));
pub const DeviceProfilePageResult = wire.Result(rpc_modules.Devices.DeviceProfilePage, wire.Rpc.ClientError(rpc_modules.Devices.DeviceProfileService.listDeviceProfiles_exception, GeneratedTransport));
pub const DeviceProfileCreateResult = wire.Result(rpc_modules.Devices.DeviceProfile, wire.Rpc.ClientError(rpc_modules.Devices.DeviceProfileService.createDeviceProfile_exception, GeneratedTransport));
pub const NetworkPolicyPageResult = wire.Result(rpc_modules.Network.NetworkPolicyPage, wire.Rpc.ClientError(rpc_modules.Network.NetworkPolicyService.listNetworkPolicies_exception, GeneratedTransport));
pub const NetworkPolicyCreateResult = wire.Result(rpc_modules.Network.NetworkPolicy, wire.Rpc.ClientError(rpc_modules.Network.NetworkPolicyService.createNetworkPolicy_exception, GeneratedTransport));
pub const AreaPageResult = wire.Result(rpc_modules.Network.AreaPage, wire.Rpc.ClientError(rpc_modules.Network.AreaService.listAreas_exception, GeneratedTransport));
pub const AreaCreateResult = wire.Result(rpc_modules.Network.Area, wire.Rpc.ClientError(rpc_modules.Network.AreaService.createArea_exception, GeneratedTransport));
pub const DeviceGroupPageResult = wire.Result(rpc_modules.Devices.DeviceGroupPage, wire.Rpc.ClientError(rpc_modules.Devices.DeviceGroupService.listDeviceGroups_exception, GeneratedTransport));
pub const DeviceGroupCreateResult = wire.Result(rpc_modules.Devices.DeviceGroup, wire.Rpc.ClientError(rpc_modules.Devices.DeviceGroupService.createDeviceGroup_exception, GeneratedTransport));
pub const EventBatchResult = wire.Result(rpc_modules.Traffic.EventBatch, wire.Rpc.ClientError(rpc_modules.Traffic.EventService.poll_exception, GeneratedTransport));

pub const ServerInfoCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!ServerInfoResult) void;
pub const TenantPageCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!TenantPageResult) void;
pub const GatewayPageCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!GatewayPageResult) void;
pub const DevicePageCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!DevicePageResult) void;
pub const TenantBootstrapCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!TenantBootstrapResult) void;
pub const GatewayCreateCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!GatewayCreateResult) void;
pub const GatewayGetCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!GatewayGetResult) void;
pub const GatewayUpdateCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!GatewayUpdateResult) void;
pub const DeviceCreateCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!DeviceCreateResult) void;
pub const ApplicationPageCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!ApplicationPageResult) void;
pub const ApplicationCreateCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!ApplicationCreateResult) void;
pub const DeviceProfilePageCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!DeviceProfilePageResult) void;
pub const DeviceProfileCreateCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!DeviceProfileCreateResult) void;
pub const NetworkPolicyPageCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!NetworkPolicyPageResult) void;
pub const NetworkPolicyCreateCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!NetworkPolicyCreateResult) void;
pub const AreaPageCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!AreaPageResult) void;
pub const AreaCreateCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!AreaCreateResult) void;
pub const DeviceGroupPageCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!DeviceGroupPageResult) void;
pub const DeviceGroupCreateCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!DeviceGroupCreateResult) void;
pub const EventBatchCompletion = *const fn (?*anyopaque, std.mem.Allocator.Error!EventBatchResult) void;

pub const Error = transport.Error;
pub const Completion = *const fn (context: ?*anyopaque, result: Result([]const u8, Error)) void;

pub const Connection = struct {
    gpa: std.mem.Allocator,
    loop: *uv_c.uv_loop_t,
    clock: core.Clock,
    socket_path: []u8,
    timeout_ns: u64,
    multiplexed: bool = true,
    pending: std.DoublyLinkedList = .{},

    /// Generated LNS clients use this bridge to encode one typed call, send
    /// it over the Unix transport, then decode its typed reply on the loop.
    pub fn invoke(self: *Connection, allocator: std.mem.Allocator, comptime method: anytype, args: anytype, comptime Output: type, context: ?*anyopaque, completion: anytype) error{ OutOfMemory, Uv }!void {
        const Args = @TypeOf(args);
        var call_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer call_arena.deinit();
        var request: []const u8 = "";
        _ = try method(GeneratedTransport, call_arena.allocator(), wire.default_limits, Capture{ .out = &request, .arena = call_arena.allocator() }, self.multiplexed, 1, args);
        defer std.crypto.secureZero(u8, @constCast(request));

        const State = Invocation(method, Args, Output, @TypeOf(completion));
        const state = try self.gpa.create(State);
        state.* = .{ .gpa = self.gpa, .allocator = allocator, .context = context, .completion = completion };
        self.exchange(request, state, State.onReply) catch |err| {
            self.gpa.destroy(state);
            return err;
        };
    }

    pub fn getServerInfo(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, request_id: ?[]const u8, context: ?*anyopaque, completion: ServerInfoCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id };
        const args: rpc_modules.System.SystemService.getServerInfo_args = .{ .ctx = &request_context };
        return self.invoke(allocator, rpc_modules.System.SystemService.Client.getServerInfo, args, ServerInfoResult, context, completion);
    }

    pub fn listTenants(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, request_id: ?[]const u8, page: rpc_modules.Common.PageRequest, context: ?*anyopaque, completion: TenantPageCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id };
        const args: rpc_modules.Tenancy.TenantService.listTenants_args = .{ .ctx = &request_context, .page = &page };
        return self.invoke(allocator, rpc_modules.Tenancy.TenantService.Client.listTenants, args, TenantPageResult, context, completion);
    }

    pub fn listGateways(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, request_id: ?[]const u8, page: rpc_modules.Common.PageRequest, context: ?*anyopaque, completion: GatewayPageCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .acting_tenant_id = tenant_id };
        const args: rpc_modules.Network.GatewayService.listGateways_args = .{ .ctx = &request_context, .page = &page };
        return self.invoke(allocator, rpc_modules.Network.GatewayService.Client.listGateways, args, GatewayPageResult, context, completion);
    }

    pub fn listDevices(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, request_id: ?[]const u8, page: rpc_modules.Common.PageRequest, context: ?*anyopaque, completion: DevicePageCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .acting_tenant_id = tenant_id };
        const args: rpc_modules.Devices.DeviceService.listDevices_args = .{ .ctx = &request_context, .page = &page };
        return self.invoke(allocator, rpc_modules.Devices.DeviceService.Client.listDevices, args, DevicePageResult, context, completion);
    }

    /// Long-poll one tenant's application event stream. Callers advance the
    /// opaque cursor only after dispatching the returned events.
    pub fn pollEvents(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, after_cursor: []const u8, request_id: ?[]const u8, wait_ms: i32, context: ?*anyopaque, completion: EventBatchCompletion) error{ OutOfMemory, Uv }!void {
        return self.pollEventsLimit(allocator, api_key, tenant_id, after_cursor, request_id, 1, wait_ms, context, completion);
    }

    pub fn pollEventsLimit(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, after_cursor: []const u8, request_id: ?[]const u8, max_events: i32, wait_ms: i32, context: ?*anyopaque, completion: EventBatchCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .acting_tenant_id = tenant_id };
        const args: rpc_modules.Traffic.EventService.poll_args = .{ .ctx = &request_context, .after_cursor = after_cursor, .max_events = max_events, .wait_ms = wait_ms };
        return self.invoke(allocator, rpc_modules.Traffic.EventService.Client.poll, args, EventBatchResult, context, completion);
    }

    pub fn bootstrapTenant(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, request_id: ?[]const u8, idempotency_key: []const u8, request: rpc_modules.Tenancy.TenantBootstrap, context: ?*anyopaque, completion: TenantBootstrapCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .idempotency_key = idempotency_key };
        const args: rpc_modules.Tenancy.TenantService.bootstrap_args = .{ .ctx = &request_context, .request = &request };
        return self.invoke(allocator, rpc_modules.Tenancy.TenantService.Client.bootstrap, args, TenantBootstrapResult, context, completion);
    }

    pub fn createGateway(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, request_id: ?[]const u8, idempotency_key: []const u8, gateway: rpc_modules.Network.GatewayCreate, context: ?*anyopaque, completion: GatewayCreateCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .idempotency_key = idempotency_key, .acting_tenant_id = tenant_id };
        const args: rpc_modules.Network.GatewayService.createGateway_args = .{ .ctx = &request_context, .gateway = &gateway };
        return self.invoke(allocator, rpc_modules.Network.GatewayService.Client.createGateway, args, GatewayCreateResult, context, completion);
    }

    pub fn getGateway(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, gateway_eui: []const u8, request_id: ?[]const u8, context: ?*anyopaque, completion: GatewayGetCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .acting_tenant_id = tenant_id };
        const args: rpc_modules.Network.GatewayService.getGateway_args = .{ .ctx = &request_context, .gateway_eui = gateway_eui };
        return self.invoke(allocator, rpc_modules.Network.GatewayService.Client.getGateway, args, GatewayGetResult, context, completion);
    }

    pub fn updateGateway(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, gateway_eui: []const u8, expected_revision: i64, request_id: ?[]const u8, gateway: rpc_modules.Network.GatewayUpdate, context: ?*anyopaque, completion: GatewayUpdateCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .acting_tenant_id = tenant_id };
        const args: rpc_modules.Network.GatewayService.updateGateway_args = .{ .ctx = &request_context, .gateway_eui = gateway_eui, .expected_revision = expected_revision, .gateway = &gateway };
        return self.invoke(allocator, rpc_modules.Network.GatewayService.Client.updateGateway, args, GatewayUpdateResult, context, completion);
    }

    pub fn createDevice(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, request_id: ?[]const u8, idempotency_key: []const u8, device: rpc_modules.Devices.DeviceCreate, context: ?*anyopaque, completion: DeviceCreateCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .idempotency_key = idempotency_key, .acting_tenant_id = tenant_id };
        const args: rpc_modules.Devices.DeviceService.createDevice_args = .{ .ctx = &request_context, .device = &device };
        return self.invoke(allocator, rpc_modules.Devices.DeviceService.Client.createDevice, args, DeviceCreateResult, context, completion);
    }

    pub fn listApplications(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, request_id: ?[]const u8, page: rpc_modules.Common.PageRequest, context: ?*anyopaque, completion: ApplicationPageCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .acting_tenant_id = tenant_id };
        const args: rpc_modules.Applications.ApplicationService.listApplications_args = .{ .ctx = &request_context, .page = &page };
        return self.invoke(allocator, rpc_modules.Applications.ApplicationService.Client.listApplications, args, ApplicationPageResult, context, completion);
    }

    pub fn createApplication(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, request_id: ?[]const u8, idempotency_key: []const u8, application: rpc_modules.Applications.ApplicationWrite, context: ?*anyopaque, completion: ApplicationCreateCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .idempotency_key = idempotency_key, .acting_tenant_id = tenant_id };
        const args: rpc_modules.Applications.ApplicationService.createApplication_args = .{ .ctx = &request_context, .application = &application };
        return self.invoke(allocator, rpc_modules.Applications.ApplicationService.Client.createApplication, args, ApplicationCreateResult, context, completion);
    }

    pub fn listDeviceProfiles(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, request_id: ?[]const u8, page: rpc_modules.Common.PageRequest, context: ?*anyopaque, completion: DeviceProfilePageCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .acting_tenant_id = tenant_id };
        const args: rpc_modules.Devices.DeviceProfileService.listDeviceProfiles_args = .{ .ctx = &request_context, .page = &page };
        return self.invoke(allocator, rpc_modules.Devices.DeviceProfileService.Client.listDeviceProfiles, args, DeviceProfilePageResult, context, completion);
    }

    pub fn createDeviceProfile(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, request_id: ?[]const u8, idempotency_key: []const u8, profile: rpc_modules.Devices.DeviceProfileCreate, context: ?*anyopaque, completion: DeviceProfileCreateCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .idempotency_key = idempotency_key, .acting_tenant_id = tenant_id };
        const args: rpc_modules.Devices.DeviceProfileService.createDeviceProfile_args = .{ .ctx = &request_context, .device_profile = &profile };
        return self.invoke(allocator, rpc_modules.Devices.DeviceProfileService.Client.createDeviceProfile, args, DeviceProfileCreateResult, context, completion);
    }

    pub fn listNetworkPolicies(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, request_id: ?[]const u8, page: rpc_modules.Common.PageRequest, context: ?*anyopaque, completion: NetworkPolicyPageCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .acting_tenant_id = tenant_id };
        const args: rpc_modules.Network.NetworkPolicyService.listNetworkPolicies_args = .{ .ctx = &request_context, .page = &page };
        return self.invoke(allocator, rpc_modules.Network.NetworkPolicyService.Client.listNetworkPolicies, args, NetworkPolicyPageResult, context, completion);
    }

    pub fn createNetworkPolicy(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, request_id: ?[]const u8, idempotency_key: []const u8, policy: rpc_modules.Network.NetworkPolicyWrite, context: ?*anyopaque, completion: NetworkPolicyCreateCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .idempotency_key = idempotency_key, .acting_tenant_id = tenant_id };
        const args: rpc_modules.Network.NetworkPolicyService.createNetworkPolicy_args = .{ .ctx = &request_context, .network_policy = &policy };
        return self.invoke(allocator, rpc_modules.Network.NetworkPolicyService.Client.createNetworkPolicy, args, NetworkPolicyCreateResult, context, completion);
    }

    pub fn listAreas(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, request_id: ?[]const u8, page: rpc_modules.Common.PageRequest, context: ?*anyopaque, completion: AreaPageCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .acting_tenant_id = tenant_id };
        const args: rpc_modules.Network.AreaService.listAreas_args = .{ .ctx = &request_context, .page = &page };
        return self.invoke(allocator, rpc_modules.Network.AreaService.Client.listAreas, args, AreaPageResult, context, completion);
    }

    pub fn createArea(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, request_id: ?[]const u8, idempotency_key: []const u8, area: rpc_modules.Network.AreaWrite, context: ?*anyopaque, completion: AreaCreateCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .idempotency_key = idempotency_key, .acting_tenant_id = tenant_id };
        const args: rpc_modules.Network.AreaService.createArea_args = .{ .ctx = &request_context, .area = &area };
        return self.invoke(allocator, rpc_modules.Network.AreaService.Client.createArea, args, AreaCreateResult, context, completion);
    }

    pub fn listDeviceGroups(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, request_id: ?[]const u8, page: rpc_modules.Common.PageRequest, context: ?*anyopaque, completion: DeviceGroupPageCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .acting_tenant_id = tenant_id };
        const args: rpc_modules.Devices.DeviceGroupService.listDeviceGroups_args = .{ .ctx = &request_context, .page = &page };
        return self.invoke(allocator, rpc_modules.Devices.DeviceGroupService.Client.listDeviceGroups, args, DeviceGroupPageResult, context, completion);
    }

    pub fn createDeviceGroup(self: *Connection, allocator: std.mem.Allocator, api_key: []const u8, tenant_id: []const u8, request_id: ?[]const u8, idempotency_key: []const u8, group: rpc_modules.Devices.DeviceGroupWrite, context: ?*anyopaque, completion: DeviceGroupCreateCompletion) error{ OutOfMemory, Uv }!void {
        const request_context: rpc_modules.Common.RequestContext = .{ .api_key = api_key, .request_id = request_id, .idempotency_key = idempotency_key, .acting_tenant_id = tenant_id };
        const args: rpc_modules.Devices.DeviceGroupService.createDeviceGroup_args = .{ .ctx = &request_context, .device_group = &group };
        return self.invoke(allocator, rpc_modules.Devices.DeviceGroupService.Client.createDeviceGroup, args, DeviceGroupCreateResult, context, completion);
    }

    /// Configure calls to a local LNS RPC socket. A fresh socket connection
    /// is opened for each exchange, so LNS restarts do not strand the client.
    pub fn connect(
        gpa: std.mem.Allocator,
        loop: *uv_c.uv_loop_t,
        clock: core.Clock,
        socket_path: []const u8,
        timeout_ns: u64,
        multiplexed: bool,
    ) error{ OutOfMemory, Uv, InvalidArgument }!*Connection {
        if (socket_path.len == 0 or socket_path.len >= 108 or std.mem.indexOfScalar(u8, socket_path, 0) != null) return error.InvalidArgument;
        const path = try gpa.dupe(u8, socket_path);
        errdefer gpa.free(path);
        const self = try gpa.create(Connection);
        self.* = .{ .gpa = gpa, .loop = loop, .clock = clock, .socket_path = path, .timeout_ns = timeout_ns, .multiplexed = multiplexed };
        return self;
    }

    /// Submit one unframed Thrift request. `request` is copied and may be
    /// released on return. The reply slice is borrowed for the callback only.
    pub fn exchange(self: *Connection, request: []const u8, context: ?*anyopaque, completion: Completion) error{ OutOfMemory, Uv }!void {
        const exchange_state = try self.gpa.create(ExchangeState);
        errdefer self.gpa.destroy(exchange_state);
        const owned_request = try self.gpa.dupe(u8, request);
        errdefer self.gpa.free(owned_request);
        const client = try transport.Client.connect(self.gpa, self.loop, self.clock, self.socket_path, .{ .timeout_ns = self.timeout_ns });
        errdefer client.destroy();
        exchange_state.* = .{
            .connection = self,
            .gpa = self.gpa,
            .request = owned_request,
            .client = client,
            .context = context,
            .completion = completion,
            .exchange = .{ .request = owned_request, .on_done = onExchangeDone },
        };
        self.pending.append(&exchange_state.node);
        exchange_state.in_pending = true;
        client.call(&exchange_state.exchange);
    }

    /// Call only after all exchange callbacks have completed.
    pub fn destroy(self: *Connection) void {
        while (self.pending.popFirst()) |node| {
            const state: *ExchangeState = @fieldParentPtr("node", node);
            state.in_pending = false;
            state.client.destroy();
        }
        self.gpa.free(self.socket_path);
        self.gpa.destroy(self);
    }
};

const Capture = struct {
    out: *[]const u8,
    arena: std.mem.Allocator,

    pub fn call(self: Capture, _: std.mem.Allocator, request: []const u8) std.mem.Allocator.Error!wire.Result([]const u8, GeneratedTransport) {
        self.out.* = try self.arena.dupe(u8, request);
        return .{ .err = .captured };
    }
};

const Replay = struct {
    reply: []const u8,

    pub fn call(self: Replay, _: std.mem.Allocator, _: []const u8) std.mem.Allocator.Error!wire.Result([]const u8, GeneratedTransport) {
        return .{ .ok = self.reply };
    }
};

fn Invocation(comptime method: anytype, comptime Args: type, comptime Output: type, comptime CompletionFn: type) type {
    return struct {
        gpa: std.mem.Allocator,
        allocator: std.mem.Allocator,
        context: ?*anyopaque,
        completion: CompletionFn,

        fn onReply(context: ?*anyopaque, result: Result([]const u8, transport.Error)) void {
            const state: *@This() = @ptrCast(@alignCast(context.?));
            const output: Output = switch (result) {
                .err => |err| .{ .err = .{ .transport = .{ .exchange = err } } },
                .ok => |reply| method(GeneratedTransport, state.allocator, wire.default_limits, Replay{ .reply = reply }, true, 1, Args{}) catch |err| {
                    state.completion(state.context, err);
                    state.gpa.destroy(state);
                    return;
                },
            };
            state.completion(state.context, output);
            state.gpa.destroy(state);
        }
    };
}

const ExchangeState = struct {
    node: std.DoublyLinkedList.Node = .{},
    connection: *Connection,
    gpa: std.mem.Allocator,
    request: []u8,
    client: *transport.Client,
    context: ?*anyopaque,
    completion: Completion,
    exchange: transport.Client.Exchange,
    in_pending: bool = false,
};

fn onExchangeDone(raw: *transport.Client.Exchange, result: Result([]const u8, Error)) void {
    const state: *ExchangeState = @fieldParentPtr("exchange", raw);
    state.completion(state.context, result);
    if (state.in_pending) {
        state.connection.pending.remove(&state.node);
        state.in_pending = false;
    }
    state.client.destroy();
    std.crypto.secureZero(u8, state.request);
    state.gpa.free(state.request);
    state.gpa.destroy(state);
}
