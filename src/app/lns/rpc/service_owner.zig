//! Stable owners for the LNS RPC services and the router over them.
//! Runtime dependencies are borrowed and must outlive this owner.

const Allocator = @import("std").mem.Allocator;
const Thrift = @import("thrift_uv");
const Wire = @import("thrift").wire;
const Request = @import("request.zig");
const Authenticator = @import("authenticator.zig").Authenticator;
const ServiceEnv = @import("service_env.zig").ServiceEnv;
const Cursor = @import("traffic_cursor.zig").TrafficCursor;
const Notifier = @import("notifier.zig").Notifier;
const JoinClient = @import("../join_client.zig").Client;
const Pollers = @import("event_service.zig").Pollers;
const SystemConfig = @import("system_service.zig").Config;

const Applications = @import("applications.zig").Applications;
const Devices = @import("devices.zig").Devices;
const Network = @import("network.zig").Network;
const Payloads = @import("payloads.zig").Payloads;
const System = @import("system.zig").System;
const Tenancy = @import("tenancy.zig").Tenancy;
const Traffic = @import("traffic.zig").Traffic;

/// The services this server answers: the name in the contract, the file of
/// the contract and the module that implements it. Any other service answers
/// UNKNOWN_METHOD.
const contract = .{
    .{ "SystemService", System, @import("system_service.zig") },
    .{ "TenantService", Tenancy, @import("tenant_service.zig") },
    .{ "UserService", Tenancy, @import("user_service.zig") },
    .{ "ApiKeyService", Tenancy, @import("api_key_service.zig") },
    .{ "NetworkPolicyService", Network, @import("network_policy_service.zig") },
    .{ "AreaService", Network, @import("area_service.zig") },
    .{ "GatewayService", Network, @import("gateway_service.zig") },
    .{ "DeviceGroupService", Devices, @import("device_group_service.zig") },
    .{ "DeviceProfileService", Devices, @import("device_profile_service.zig") },
    .{ "DeviceService", Devices, @import("device_service.zig") },
    .{ "ApplicationService", Applications, @import("application_service.zig") },
    .{ "PayloadSchemaService", Payloads, @import("payload_schema_service.zig") },
    .{ "UplinkService", Traffic, @import("uplink_service.zig") },
    .{ "DownlinkService", Traffic, @import("downlink_service.zig") },
    .{ "EventService", Traffic, @import("event_service.zig") },
};

/// What services borrow. A `Service` gets those it has a field for.
pub const Dependencies = struct {
    allocator: Allocator,
    request_env: *Request.Env,
    services: *ServiceEnv,
    authenticator: *Authenticator,
    config: *const SystemConfig,
    join_client: *JoinClient,
    cursors: *Cursor,
    notifier: Notifier,
    pollers: *Pollers,
};

/// A service with its handler and dispatcher, which point into each other.
fn Bound(comptime Rpc: type, comptime Module: type) type {
    return struct {
        service: Module.Service,
        handler: Module.Handler,
        dispatcher: Rpc.AsyncDispatcher(Module.Handler, Thrift.Call),

        fn init(self: *@This(), deps: Dependencies, limits: Wire.Limits) Thrift.Dispatch {
            inline for (@typeInfo(Module.Service).@"struct".field_names) |name| @field(self.service, name) = @field(deps, name);
            self.handler = .{ .service = &self.service };
            self.dispatcher = .{ .limits = limits, .handler = &self.handler };
            return self.dispatcher.dispatch();
        }
    };
}

const Services = blk: {
    var types: [contract.len]type = undefined;
    for (contract, &types) |entry, *T| {
        const name, const Idl, const Module = entry;
        T.* = Bound(@field(Idl, name), Module);
    }
    break :blk @Tuple(&types);
};

pub const Owner = struct {
    const Router = Wire.Rpc.AsyncRouter(Thrift.Call);

    services: Services,
    routes: [contract.len]Router.Route,
    router: Router,

    /// Build every service. `self` must stay at its address, and the
    /// dependencies alive, until the RPC servers have drained.
    pub fn init(self: *Owner, deps: Dependencies, limits: Wire.Limits) void {
        inline for (contract, &self.services, &self.routes) |entry, *service, *route| {
            route.* = .{ .name = entry[0], .dispatch = service.init(deps, limits) };
        }
        self.router = .{ .limits = limits, .services = &self.routes };
    }

    pub fn dispatch(self: *const Owner) Thrift.Dispatch {
        return self.router.asDispatch();
    }
};
