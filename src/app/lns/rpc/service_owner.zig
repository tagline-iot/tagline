//! Stable owners for the LNS RPC handlers and their generated dispatchers.
//! Runtime dependencies are borrowed and must outlive this owner; handler,
//! service and dispatcher addresses remain stable for the processor lifetime.

const Allocator = @import("std").mem.Allocator;
const Thrift = @import("../../../lib/thrift/transport.zig");
const Wire = @import("../../../lib/thrift/wire.zig");
const ProcessorMod = @import("processor.zig");
const Request = @import("request.zig");
const Auth = @import("authenticator.zig").Authenticator;
const Env = @import("service_env.zig").ServiceEnv;
const Cursor = @import("traffic_cursor.zig").TrafficCursor;
const Notifier = @import("notifier.zig").Notifier;
const JoinClient = @import("../join_client.zig").Client;
const Pollers = @import("event_service.zig").Pollers;

const ApiKey = @import("api_key_service.zig");
const Application = @import("application_service.zig");
const Area = @import("area_service.zig");
const DeviceGroup = @import("device_group_service.zig");
const DeviceProfile = @import("device_profile_service.zig");
const Device = @import("device_service.zig");
const Downlink = @import("downlink_service.zig");
const Event = @import("event_service.zig");
const Gateway = @import("gateway_service.zig");
const NetworkPolicy = @import("network_policy_service.zig");
const System = @import("system_service.zig");
const Tenant = @import("tenant_service.zig");
const Uplink = @import("uplink_service.zig");
const User = @import("user_service.zig");

const Idl = struct {
    const System = @import("system.zig").System.SystemService;
    const Tenancy = @import("tenancy.zig").Tenancy;
    const Network = @import("network.zig").Network;
    const Devices = @import("devices.zig").Devices;
    const Applications = @import("applications.zig").Applications;
    const Traffic = @import("traffic.zig").Traffic;
};

fn Bound(comptime Service: type, comptime Handler: type, comptime Interface: type) type {
    const Dispatch = Interface.AsyncDispatcher(Handler, Thrift.Call);
    return struct {
        service: Service,
        handler: Handler,
        dispatcher: Dispatch,

        fn init(self: *@This(), service: Service, limits: Wire.Limits) void {
            self.service = service;
            self.handler = self.service.handler();
            self.dispatcher = .{ .limits = limits, .handler = &self.handler };
        }

        fn dispatch(self: *const @This()) Thrift.Dispatch {
            return self.dispatcher.dispatch();
        }
    };
}

const SystemBound = Bound(System.Service, System.Handler, Idl.System);
const TenantBound = Bound(Tenant.Service, Tenant.Handler, Idl.Tenancy.TenantService);
const UserBound = Bound(User.Service, User.Handler, Idl.Tenancy.UserService);
const ApiKeyBound = Bound(ApiKey.Service, ApiKey.Handler, Idl.Tenancy.ApiKeyService);
const NetworkPolicyBound = Bound(NetworkPolicy.Service, NetworkPolicy.Handler, Idl.Network.NetworkPolicyService);
const AreaBound = Bound(Area.Service, Area.Handler, Idl.Network.AreaService);
const GatewayBound = Bound(Gateway.Service, Gateway.Handler, Idl.Network.GatewayService);
const DeviceGroupBound = Bound(DeviceGroup.Service, DeviceGroup.Handler, Idl.Devices.DeviceGroupService);
const DeviceProfileBound = Bound(DeviceProfile.Service, DeviceProfile.Handler, Idl.Devices.DeviceProfileService);
const DeviceBound = Bound(Device.Service, Device.Handler, Idl.Devices.DeviceService);
const ApplicationBound = Bound(Application.Service, Application.Handler, Idl.Applications.ApplicationService);
const UplinkBound = Bound(Uplink.Service, Uplink.Handler, Idl.Traffic.UplinkService);
const DownlinkBound = Bound(Downlink.Service, Downlink.Handler, Idl.Traffic.DownlinkService);
const EventBound = Bound(Event.Service, Event.Handler, Idl.Traffic.EventService);

pub const Dependencies = struct {
    allocator: Allocator,
    request_env: *Request.Env,
    service_env: *Env,
    authenticator: *Auth,
    system_config: *const System.Config,
    join_client: *JoinClient,
    cursor: *Cursor,
    notifier: Notifier,
    event_pollers: *Pollers,
};

pub const Owner = struct {
    limits: Wire.Limits,
    system: SystemBound,
    tenant: TenantBound,
    user: UserBound,
    api_key: ApiKeyBound,
    network_policy: NetworkPolicyBound,
    area: AreaBound,
    gateway: GatewayBound,
    device_group: DeviceGroupBound,
    device_profile: DeviceProfileBound,
    device: DeviceBound,
    application: ApplicationBound,
    uplink: UplinkBound,
    downlink: DownlinkBound,
    event: EventBound,

    /// Build every registered LNS service dispatcher. All dependencies are
    /// borrowed; keep them alive until the RPC servers have drained.
    pub fn init(self: *Owner, deps: Dependencies, limits: Wire.Limits) void {
        const a = deps.allocator;
        const req = deps.request_env;
        const env = deps.service_env;
        const auth = deps.authenticator;
        self.limits = limits;
        self.system.init(System.Service.init(a, req, auth, deps.system_config), limits);
        self.tenant.init(Tenant.Service.init(a, req, env, auth), limits);
        self.user.init(User.Service.init(a, req, env, auth), limits);
        self.api_key.init(ApiKey.Service.init(a, req, env, auth), limits);
        self.network_policy.init(NetworkPolicy.Service.init(a, req, env, auth), limits);
        self.area.init(Area.Service.init(a, req, env, auth), limits);
        self.gateway.init(Gateway.Service.init(a, req, env, auth, deps.notifier, deps.join_client), limits);
        self.device_group.init(DeviceGroup.Service.init(a, req, env, auth), limits);
        self.device_profile.init(DeviceProfile.Service.init(a, req, env, auth), limits);
        self.device.init(Device.Service.init(a, req, env, auth, deps.join_client), limits);
        self.application.init(Application.Service.init(a, req, env, auth), limits);
        self.uplink.init(Uplink.Service.init(a, req, env, auth, deps.cursor), limits);
        self.downlink.init(Downlink.Service.init(a, req, env, auth, deps.cursor, deps.notifier), limits);
        self.event.init(Event.Service.init(a, req, env, auth, deps.cursor, deps.event_pollers), limits);
    }

    pub fn processor(self: *const Owner) ProcessorMod.Processor(Thrift.Call) {
        const handlers: ProcessorMod.Services(Thrift.Call) = .{
            .system = self.system.dispatch(),
            .tenant = self.tenant.dispatch(),
            .user = self.user.dispatch(),
            .api_key = self.api_key.dispatch(),
            .network_policy = self.network_policy.dispatch(),
            .area = self.area.dispatch(),
            .gateway = self.gateway.dispatch(),
            .device_group = self.device_group.dispatch(),
            .device_profile = self.device_profile.dispatch(),
            .device = self.device.dispatch(),
            .application = self.application.dispatch(),
            .uplink = self.uplink.dispatch(),
            .downlink = self.downlink.dispatch(),
            .event = self.event.dispatch(),
        };
        return .init(self.limits, handlers);
    }
};
