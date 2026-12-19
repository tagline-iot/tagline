//! LNS Thrift management API server (OCaml `lib/lns_rpc`). Ported
//! bottom-up; modules are re-exported as they land.

pub const Scope = @import("rpc/scope.zig").Scope;
pub const ApiKey = @import("rpc/api_key.zig");
pub const StringListJson = @import("rpc/string_list_json.zig");
pub const SecretHash = @import("rpc/secret_hash.zig");
pub const Timestamp = @import("rpc/timestamp.zig");
pub const AuthLimit = @import("rpc/auth_limit.zig");
pub const Authenticator = @import("rpc/authenticator.zig").Authenticator;
pub const ApiKeyService = @import("rpc/api_key_service.zig");
pub const SystemService = @import("rpc/system_service.zig");
pub const TenantService = @import("rpc/tenant_service.zig");
pub const ApplicationService = @import("rpc/application_service.zig");
pub const NetworkPolicyService = @import("rpc/network_policy_service.zig");
pub const AreaService = @import("rpc/area_service.zig");
pub const DeviceGroupService = @import("rpc/device_group_service.zig");
pub const DeviceProfileService = @import("rpc/device_profile_service.zig");
pub const DeviceService = @import("rpc/device_service.zig");
pub const DownlinkService = @import("rpc/downlink_service.zig");
pub const EventService = @import("rpc/event_service.zig");
pub const GatewayService = @import("rpc/gateway_service.zig");
pub const UplinkService = @import("rpc/uplink_service.zig");
pub const UserService = @import("rpc/user_service.zig");
pub const HandlerSupport = @import("rpc/handler_support.zig");
pub const Processor = @import("rpc/processor.zig");
pub const Server = @import("rpc/server.zig");
pub const CliListener = @import("rpc/cli_listener.zig");
pub const ServiceOwner = @import("rpc/service_owner.zig");
pub const ServerSet = @import("rpc/server_set.zig").ServerSet;
pub const RuntimeDependencies = @import("rpc/runtime_dependencies.zig");
pub const Request = @import("rpc/request.zig");
pub const KeyCache = @import("rpc/key_cache.zig").KeyCache;
pub const Derivation = @import("rpc/derivation.zig");
pub const Principal = @import("rpc/principal.zig").Principal;
pub const ApiError = @import("rpc/api_error.zig");
pub const Notifier = @import("rpc/notifier.zig");
pub const Validate = @import("rpc/validate.zig");
pub const StoreCall = @import("rpc/store_call.zig").StoreCall;
pub const ServiceEnv = @import("rpc/service_env.zig").ServiceEnv;
pub const TrafficCursor = @import("rpc/traffic_cursor.zig").TrafficCursor;
pub const TrafficRead = @import("rpc/traffic_read.zig");

// The generated v1 contract.
pub const Common = @import("rpc/common.zig").Common;
pub const System = @import("rpc/system.zig").System;
pub const Tenancy = @import("rpc/tenancy.zig").Tenancy;
pub const Network = @import("rpc/network.zig").Network;
pub const Devices = @import("rpc/devices.zig").Devices;
pub const Applications = @import("rpc/applications.zig").Applications;
pub const Payloads = @import("rpc/payloads.zig").Payloads;
pub const Traffic = @import("rpc/traffic.zig").Traffic;

test "lns_rpc TEMP refall" {
    const std = @import("std");
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Scope);
    std.testing.refAllDecls(SecretHash.Verifier);
    std.testing.refAllDecls(AuthLimit.Limiter);
    std.testing.refAllDecls(Authenticator);
    std.testing.refAllDecls(Authenticator.Operation(void));
    std.testing.refAllDecls(Request);
    std.testing.refAllDecls(Request.Operation(void, void, union(enum) { none: void }));
    std.testing.refAllDecls(ApiKeyService);
    std.testing.refAllDecls(ApiKeyService.Service);
    std.testing.refAllDecls(ApiKeyService.Handler);
    std.testing.refAllDecls(Tenancy.ApiKeyService.AsyncDispatcher(ApiKeyService.Handler, @import("../../lib/thrift/transport.zig").Call));
    std.testing.refAllDecls(SystemService);
    std.testing.refAllDecls(SystemService.Config);
    std.testing.refAllDecls(SystemService.Service);
    std.testing.refAllDecls(SystemService.Handler);
    std.testing.refAllDecls(System.SystemService.AsyncDispatcher(SystemService.Handler, @import("../../lib/thrift/transport.zig").Call));
    std.testing.refAllDecls(TenantService);
    std.testing.refAllDecls(TenantService.Service);
    std.testing.refAllDecls(TenantService.Handler);
    std.testing.refAllDecls(Tenancy.TenantService.AsyncDispatcher(TenantService.Handler, @import("../../lib/thrift/transport.zig").Call));
    std.testing.refAllDecls(ApplicationService);
    std.testing.refAllDecls(ApplicationService.Service);
    std.testing.refAllDecls(ApplicationService.Handler);
    std.testing.refAllDecls(Applications.ApplicationService.AsyncDispatcher(ApplicationService.Handler, @import("../../lib/thrift/transport.zig").Call));
    std.testing.refAllDecls(NetworkPolicyService);
    std.testing.refAllDecls(NetworkPolicyService.Service);
    std.testing.refAllDecls(NetworkPolicyService.Handler);
    std.testing.refAllDecls(Network.NetworkPolicyService.AsyncDispatcher(NetworkPolicyService.Handler, @import("../../lib/thrift/transport.zig").Call));
    std.testing.refAllDecls(AreaService);
    std.testing.refAllDecls(AreaService.Service);
    std.testing.refAllDecls(AreaService.Handler);
    std.testing.refAllDecls(Network.AreaService.AsyncDispatcher(AreaService.Handler, @import("../../lib/thrift/transport.zig").Call));
    std.testing.refAllDecls(DeviceGroupService);
    std.testing.refAllDecls(DeviceGroupService.Service);
    std.testing.refAllDecls(DeviceGroupService.Handler);
    std.testing.refAllDecls(Devices.DeviceGroupService.AsyncDispatcher(DeviceGroupService.Handler, @import("../../lib/thrift/transport.zig").Call));
    std.testing.refAllDecls(DeviceProfileService);
    std.testing.refAllDecls(DeviceProfileService.Service);
    std.testing.refAllDecls(DeviceProfileService.Handler);
    std.testing.refAllDecls(Devices.DeviceProfileService.AsyncDispatcher(DeviceProfileService.Handler, @import("../../lib/thrift/transport.zig").Call));
    std.testing.refAllDecls(DeviceService);
    std.testing.refAllDecls(DeviceService.Service);
    std.testing.refAllDecls(DeviceService.Handler);
    std.testing.refAllDecls(Devices.DeviceService.AsyncDispatcher(DeviceService.Handler, @import("../../lib/thrift/transport.zig").Call));
    std.testing.refAllDecls(DownlinkService);
    std.testing.refAllDecls(DownlinkService.Service);
    std.testing.refAllDecls(DownlinkService.Handler);
    std.testing.refAllDecls(Traffic.DownlinkService.AsyncDispatcher(DownlinkService.Handler, @import("../../lib/thrift/transport.zig").Call));
    std.testing.refAllDecls(EventService);
    std.testing.refAllDecls(GatewayService);
    std.testing.refAllDecls(GatewayService.Service);
    std.testing.refAllDecls(GatewayService.Handler);
    std.testing.refAllDecls(Network.GatewayService.AsyncDispatcher(GatewayService.Handler, @import("../../lib/thrift/transport.zig").Call));
    std.testing.refAllDecls(UplinkService);
    std.testing.refAllDecls(UplinkService.Read);
    std.testing.refAllDecls(UplinkService.Service);
    std.testing.refAllDecls(UplinkService.Handler);
    std.testing.refAllDecls(Traffic.UplinkService.AsyncDispatcher(UplinkService.Handler, @import("../../lib/thrift/transport.zig").Call));
    std.testing.refAllDecls(UserService);
    std.testing.refAllDecls(UserService.Service);
    std.testing.refAllDecls(UserService.Handler);
    std.testing.refAllDecls(Tenancy.UserService.AsyncDispatcher(UserService.Handler, @import("../../lib/thrift/transport.zig").Call));
    std.testing.refAllDecls(HandlerSupport);
    std.testing.refAllDecls(Processor);
    std.testing.refAllDecls(Processor.Services(@import("../../lib/thrift/transport.zig").Call));
    std.testing.refAllDecls(Processor.Processor(@import("../../lib/thrift/transport.zig").Call));
    std.testing.refAllDecls(Server);
    std.testing.refAllDecls(Server.Limits);
    std.testing.refAllDecls(@import("../../lib/thrift/transport.zig").ConnectionSemaphore);
    const RpcCall = @import("../../lib/thrift/transport.zig").Call;
    const processor = Processor.Processor(RpcCall).noServices(@import("../../lib/thrift/wire.zig").default_limits);
    if (false) {
        processor.dispatch(@ptrFromInt(0));
        _ = processor.asDispatch();
        const services = Processor.Services(RpcCall).noServices().with("SystemService", undefined);
        _ = services.withConfiguration(.{}).withDevices(null).withTrafficReads(null, null).withTraffic(null);
    }
    std.testing.refAllDecls(EventService.Pollers);
    std.testing.refAllDecls(EventService.Service);
    std.testing.refAllDecls(EventService.Handler);
    std.testing.refAllDecls(Traffic.EventService.AsyncDispatcher(EventService.Handler, @import("../../lib/thrift/transport.zig").Call));
    std.testing.refAllDecls(Derivation.Pool);
    std.testing.refAllDecls(Principal);
    std.testing.refAllDecls(ApiError);
    std.testing.refAllDecls(Notifier);
    std.testing.refAllDecls(Notifier.Notifier);
    std.testing.refAllDecls(Validate);
}

// PORT STATUS
// source: lib/lns_rpc (library root)
// todos: rest of the library    confidence: medium
