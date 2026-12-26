//! Host adapter for the reconciler's private OrchestratorService.
//! The private admin key is inserted here and never read from JS arguments.

const std = @import("std");
const bridge = @import("rpc_bridge.zig");
const client = @import("../lns_rpc_client.zig");
const admin = @import("../lns/admin_idl.zig").orchestrator;
const lns_rpc = @import("../lns/rpc.zig");

pub const Dispatcher = struct {
    connection: ?*client.Connection = null,
    api_key: ?[]const u8 = null,
    lns_connection: ?*client.Connection = null,
    lns_api_key: ?[]const u8 = null,

    pub fn dispatch(raw: ?*anyopaque, request: *bridge.Request) void {
        const self: *Dispatcher = @ptrCast(@alignCast(raw.?));
        if (std.mem.eql(u8, request.service, "LnsAdminService")) return self.dispatchLns(request);
        if (!std.mem.eql(u8, request.service, "OrchestratorService")) return bridge.Bridge.complete(request, error.UnsupportedAdminRpcMethod);
        if (self.connection == null or self.api_key == null) return bridge.Bridge.complete(request, error.AdminRpcUnavailable);
        const service = admin.OrchestratorService;
        const method = request.method;
        if (std.mem.eql(u8, method, "submitIntent")) return self.call(request, service.Client.submitIntent, client.RpcResult(admin.Accepted, service.submitIntent_exception));
        if (std.mem.eql(u8, method, "getStatus")) return self.call(request, service.Client.getStatus, client.RpcResult(admin.TenantStatus, service.getStatus_exception));
        if (std.mem.eql(u8, method, "waitReady")) return self.call(request, service.Client.waitReady, client.RpcResult(admin.TenantStatus, service.waitReady_exception));
        if (std.mem.eql(u8, method, "listTenants")) return self.call(request, service.Client.listTenants, client.RpcResult(admin.TenantPage, service.listTenants_exception));
        if (std.mem.eql(u8, method, "getEndpoints")) return self.call(request, service.Client.getEndpoints, client.RpcResult(admin.Endpoints, service.getEndpoints_exception));
        if (std.mem.eql(u8, method, "issueTenantKey")) return self.call(request, service.Client.issueTenantKey, client.RpcResult(admin.IssuedTenantKey, service.issueTenantKey_exception));
        if (std.mem.eql(u8, method, "revokeTenantKey")) return self.call(request, service.Client.revokeTenantKey, client.RpcResult(void, service.revokeTenantKey_exception));
        if (std.mem.eql(u8, method, "bootstrapLnsTenant")) return self.call(request, service.Client.bootstrapLnsTenant, client.RpcResult(void, service.bootstrapLnsTenant_exception));
        if (std.mem.eql(u8, method, "createAdminKey")) return self.call(request, service.Client.createAdminKey, client.RpcResult(admin.CreatedAdminKey, service.createAdminKey_exception));
        if (std.mem.eql(u8, method, "listAdminKeys")) return self.call(request, service.Client.listAdminKeys, client.RpcResult([]const admin.AdminKey, service.listAdminKeys_exception));
        if (std.mem.eql(u8, method, "revokeAdminKey")) return self.call(request, service.Client.revokeAdminKey, client.RpcResult(void, service.revokeAdminKey_exception));
        if (std.mem.eql(u8, method, "getReconcilerInfo")) return self.call(request, service.Client.getReconcilerInfo, client.RpcResult(admin.ReconcilerInfo, service.getReconcilerInfo_exception));
        bridge.Bridge.complete(request, error.UnsupportedAdminRpcMethod);
    }

    fn dispatchLns(self: *Dispatcher, request: *bridge.Request) void {
        if (!std.mem.eql(u8, request.tenant_id, "_default")) return bridge.Bridge.complete(request, error.AdminTenantRequired);
        if (self.lns_connection == null or self.lns_api_key == null) return bridge.Bridge.complete(request, error.AdminLnsUnavailable);
        if (std.mem.eql(u8, request.method, "TenantService.listTenants")) return self.callLns(request, lns_rpc.Tenancy.TenantService.Client.listTenants, client.TenantPageResult);
        if (std.mem.eql(u8, request.method, "TenantService.bootstrap")) return self.callLns(request, lns_rpc.Tenancy.TenantService.Client.bootstrap, client.TenantBootstrapResult);
        if (std.mem.eql(u8, request.method, "TenantService.deleteTenant")) return self.callLns(request, lns_rpc.Tenancy.TenantService.Client.deleteTenant, client.RpcResult(void, lns_rpc.Tenancy.TenantService.deleteTenant_exception));
        if (std.mem.eql(u8, request.method, "GatewayService.listGateways")) return self.callLns(request, lns_rpc.Network.GatewayService.Client.listGateways, client.GatewayPageResult);
        if (std.mem.eql(u8, request.method, "GatewayService.getGateway")) return self.callLns(request, lns_rpc.Network.GatewayService.Client.getGateway, client.GatewayGetResult);
        if (std.mem.eql(u8, request.method, "GatewayService.createGateway")) return self.callLns(request, lns_rpc.Network.GatewayService.Client.createGateway, client.GatewayCreateResult);
        if (std.mem.eql(u8, request.method, "GatewayService.updateGateway")) return self.callLns(request, lns_rpc.Network.GatewayService.Client.updateGateway, client.GatewayUpdateResult);
        if (std.mem.eql(u8, request.method, "GatewayService.deleteGateway")) return self.callLns(request, lns_rpc.Network.GatewayService.Client.deleteGateway, client.RpcResult(void, lns_rpc.Network.GatewayService.deleteGateway_exception));
        if (std.mem.eql(u8, request.method, "NetworkPolicyService.listNetworkPolicies")) return self.callLns(request, lns_rpc.Network.NetworkPolicyService.Client.listNetworkPolicies, client.NetworkPolicyPageResult);
        if (std.mem.eql(u8, request.method, "NetworkPolicyService.deleteNetworkPolicy")) return self.callLns(request, lns_rpc.Network.NetworkPolicyService.Client.deleteNetworkPolicy, client.RpcResult(void, lns_rpc.Network.NetworkPolicyService.deleteNetworkPolicy_exception));
        if (std.mem.eql(u8, request.method, "AreaService.listAreas")) return self.callLns(request, lns_rpc.Network.AreaService.Client.listAreas, client.AreaPageResult);
        if (std.mem.eql(u8, request.method, "AreaService.deleteArea")) return self.callLns(request, lns_rpc.Network.AreaService.Client.deleteArea, client.RpcResult(void, lns_rpc.Network.AreaService.deleteArea_exception));
        if (std.mem.eql(u8, request.method, "DeviceService.listDevices")) return self.callLns(request, lns_rpc.Devices.DeviceService.Client.listDevices, client.DevicePageResult);
        if (std.mem.eql(u8, request.method, "DeviceService.createDevice")) return self.createDevice(request);
        if (std.mem.eql(u8, request.method, "DeviceService.deleteDevice")) return self.callLns(request, lns_rpc.Devices.DeviceService.Client.deleteDevice, client.RpcResult(void, lns_rpc.Devices.DeviceService.deleteDevice_exception));
        if (std.mem.eql(u8, request.method, "DeviceProfileService.listDeviceProfiles")) return self.callLns(request, lns_rpc.Devices.DeviceProfileService.Client.listDeviceProfiles, client.DeviceProfilePageResult);
        if (std.mem.eql(u8, request.method, "DeviceProfileService.deleteDeviceProfile")) return self.callLns(request, lns_rpc.Devices.DeviceProfileService.Client.deleteDeviceProfile, client.RpcResult(void, lns_rpc.Devices.DeviceProfileService.deleteDeviceProfile_exception));
        if (std.mem.eql(u8, request.method, "DeviceGroupService.listDeviceGroups")) return self.callLns(request, lns_rpc.Devices.DeviceGroupService.Client.listDeviceGroups, client.DeviceGroupPageResult);
        if (std.mem.eql(u8, request.method, "DeviceGroupService.deleteDeviceGroup")) return self.callLns(request, lns_rpc.Devices.DeviceGroupService.Client.deleteDeviceGroup, client.RpcResult(void, lns_rpc.Devices.DeviceGroupService.deleteDeviceGroup_exception));
        if (std.mem.eql(u8, request.method, "ApplicationService.listApplications")) return self.callLns(request, lns_rpc.Applications.ApplicationService.Client.listApplications, client.ApplicationPageResult);
        if (std.mem.eql(u8, request.method, "ApplicationService.deleteApplication")) return self.callLns(request, lns_rpc.Applications.ApplicationService.Client.deleteApplication, client.RpcResult(void, lns_rpc.Applications.ApplicationService.deleteApplication_exception));
        bridge.Bridge.complete(request, error.UnsupportedAdminLnsMethod);
    }

    fn createDevice(self: *Dispatcher, request: *bridge.Request) void {
        defer std.crypto.secureZero(u8, @constCast(request.args_json));
        const DeviceInput = struct {
            dev_eui: []const u8,
            join_eui: []const u8,
            device_profile_id: []const u8,
            name: []const u8,
            description: ?[]const u8 = null,
            app_key_hex: []const u8,
            enabled: bool = true,
        };
        const Envelope = struct {
            tenant_id: []const u8,
            idempotency_key: ?[]const u8 = null,
            args: struct { device: DeviceInput },
        };
        const parsed = std.json.parseFromSlice(Envelope, request.allocator, request.args_json, .{ .ignore_unknown_fields = true }) catch return bridge.Bridge.complete(request, error.InvalidAdminRpcArguments);
        defer parsed.deinit();
        const input = parsed.value;
        if (input.args.device.app_key_hex.len != 32) return bridge.Bridge.complete(request, error.InvalidAdminRpcArguments);
        var app_key: [16]u8 = undefined;
        defer std.crypto.secureZero(u8, &app_key);
        for (0..app_key.len) |index| {
            const high = std.fmt.charToDigit(input.args.device.app_key_hex[index * 2], 16) catch return bridge.Bridge.complete(request, error.InvalidAdminRpcArguments);
            const low = std.fmt.charToDigit(input.args.device.app_key_hex[index * 2 + 1], 16) catch return bridge.Bridge.complete(request, error.InvalidAdminRpcArguments);
            app_key[index] = (high << 4) | low;
        }
        self.lns_connection.?.createDevice(request.allocator, self.lns_api_key.?, input.tenant_id, "lambda-admin", input.idempotency_key orelse "lambda-admin", .{
            .dev_eui = input.args.device.dev_eui,
            .join_eui = input.args.device.join_eui,
            .device_profile_id = input.args.device.device_profile_id,
            .name = input.args.device.name,
            .description = input.args.device.description,
            .app_key = &app_key,
            .enabled = input.args.device.enabled,
        }, request, onAdminDeviceCreated) catch bridge.Bridge.complete(request, error.AdminLnsRpcUnavailable);
    }

    fn callLns(self: *Dispatcher, request: *bridge.Request, comptime method: anytype, comptime Output: type) void {
        const Function = @typeInfo(@TypeOf(method)).@"fn";
        const Args = Function.param_types[6].?;
        const Envelope = struct { tenant_id: ?[]const u8 = null, idempotency_key: ?[]const u8 = null, args: Args };
        const parsed = std.json.parseFromSlice(Envelope, request.allocator, request.args_json, .{ .ignore_unknown_fields = true }) catch return bridge.Bridge.complete(request, error.InvalidAdminRpcArguments);
        defer parsed.deinit();
        const input = parsed.value;
        var context: lns_rpc.Common.RequestContext = .{ .api_key = self.lns_api_key.?, .request_id = "lambda-admin", .idempotency_key = input.idempotency_key, .acting_tenant_id = input.tenant_id };
        var args = input.args;
        args.ctx = &context;
        const State = struct {
            fn complete(raw: ?*anyopaque, result: std.mem.Allocator.Error!Output) void {
                const request_: *bridge.Request = @ptrCast(@alignCast(raw.?));
                const response = result catch return bridge.Bridge.complete(request_, error.AdminLnsRpcFailed);
                switch (response) {
                    .ok => |value| if (comptime @TypeOf(value) == void)
                        bridge.Bridge.complete(request_, request_.allocator.dupe(u8, "null"))
                    else
                        bridge.Bridge.complete(request_, std.json.Stringify.valueAlloc(request_.allocator, value, .{})),
                    .err => bridge.Bridge.complete(request_, error.AdminLnsRpcFailed),
                }
            }
        };
        self.lns_connection.?.invoke(request.allocator, method, args, Output, request, &State.complete) catch bridge.Bridge.complete(request, error.AdminLnsRpcUnavailable);
    }

    fn call(self: *Dispatcher, request: *bridge.Request, comptime method: anytype, comptime Output: type) void {
        const Function = @typeInfo(@TypeOf(method)).@"fn";
        const Args = Function.param_types[6].?;
        const parsed = std.json.parseFromSlice(Args, request.allocator, request.args_json, .{ .ignore_unknown_fields = true }) catch return bridge.Bridge.complete(request, error.InvalidAdminRpcArguments);
        defer parsed.deinit();
        const request_context: admin.RequestContext = .{ .api_key = self.api_key.? };
        var args = parsed.value;
        args.ctx = &request_context;
        const State = struct {
            fn complete(raw: ?*anyopaque, result: std.mem.Allocator.Error!Output) void {
                const request_: *bridge.Request = @ptrCast(@alignCast(raw.?));
                const response = result catch return bridge.Bridge.complete(request_, error.AdminRpcFailed);
                switch (response) {
                    .ok => |value| if (comptime @TypeOf(value) == void)
                        bridge.Bridge.complete(request_, request_.allocator.dupe(u8, "null"))
                    else
                        bridge.Bridge.complete(request_, std.json.Stringify.valueAlloc(request_.allocator, value, .{})),
                    .err => bridge.Bridge.complete(request_, error.AdminRpcFailed),
                }
            }
        };
        self.connection.?.invoke(request.allocator, method, args, Output, request, &State.complete) catch bridge.Bridge.complete(request, error.AdminRpcUnavailable);
    }
};

fn onAdminDeviceCreated(raw: ?*anyopaque, result: std.mem.Allocator.Error!client.DeviceCreateResult) void {
    const request: *bridge.Request = @ptrCast(@alignCast(raw.?));
    const response = result catch return bridge.Bridge.complete(request, error.AdminLnsRpcFailed);
    switch (response) {
        .ok => |value| bridge.Bridge.complete(request, std.json.Stringify.valueAlloc(request.allocator, value, .{})),
        .err => bridge.Bridge.complete(request, error.AdminLnsRpcFailed),
    }
}
