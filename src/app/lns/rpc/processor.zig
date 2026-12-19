//! Multiplexed RPC processor and service availability table.
//! OCaml `lib/lns_rpc/processor.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Rpc = @import("../../../lib/thrift/wire.zig").Rpc;
const Wire = @import("../../../lib/thrift/wire.zig");

pub const service_names = [_][]const u8{
    "SystemService", "TenantService", "UserService", "ApiKeyService",
    "NetworkPolicyService", "AreaService", "GatewayService", "DeviceGroupService",
    "DeviceProfileService", "DeviceService", "ApplicationService", "UplinkService",
    "DownlinkService", "EventService",
};

/// Service dispatchers remain optional, but every service name is registered;
/// an absent service answers UNKNOWN_METHOD using Thrift argument validation.
pub fn Services(comptime Call: type) type {
    const Dispatch = Rpc.AsyncDispatch(Call);
    return struct {
        const Self = @This();
        pub const Configuration = struct {
            tenant: ?Dispatch = null,
            network_policy: ?Dispatch = null,
            area: ?Dispatch = null,
            gateway: ?Dispatch = null,
            device_group: ?Dispatch = null,
            device_profile: ?Dispatch = null,
            application: ?Dispatch = null,
        };
        system: ?Dispatch = null,
        tenant: ?Dispatch = null,
        user: ?Dispatch = null,
        api_key: ?Dispatch = null,
        network_policy: ?Dispatch = null,
        area: ?Dispatch = null,
        gateway: ?Dispatch = null,
        device_group: ?Dispatch = null,
        device_profile: ?Dispatch = null,
        device: ?Dispatch = null,
        application: ?Dispatch = null,
        uplink: ?Dispatch = null,
        downlink: ?Dispatch = null,
        event: ?Dispatch = null,

        pub fn noServices() Self { return .{}; }
        pub fn with(self: Self, comptime name: []const u8, dispatcher: Dispatch) Self {
            var result = self;
            if (comptime std.mem.eql(u8, name, "SystemService")) result.system = dispatcher else
            if (comptime std.mem.eql(u8, name, "TenantService")) result.tenant = dispatcher else
            if (comptime std.mem.eql(u8, name, "UserService")) result.user = dispatcher else
            if (comptime std.mem.eql(u8, name, "ApiKeyService")) result.api_key = dispatcher else
            if (comptime std.mem.eql(u8, name, "NetworkPolicyService")) result.network_policy = dispatcher else
            if (comptime std.mem.eql(u8, name, "AreaService")) result.area = dispatcher else
            if (comptime std.mem.eql(u8, name, "GatewayService")) result.gateway = dispatcher else
            if (comptime std.mem.eql(u8, name, "DeviceGroupService")) result.device_group = dispatcher else
            if (comptime std.mem.eql(u8, name, "DeviceProfileService")) result.device_profile = dispatcher else
            if (comptime std.mem.eql(u8, name, "DeviceService")) result.device = dispatcher else
            if (comptime std.mem.eql(u8, name, "ApplicationService")) result.application = dispatcher else
            if (comptime std.mem.eql(u8, name, "UplinkService")) result.uplink = dispatcher else
            if (comptime std.mem.eql(u8, name, "DownlinkService")) result.downlink = dispatcher else
            if (comptime std.mem.eql(u8, name, "EventService")) result.event = dispatcher;
            return result;
        }
        /// Install the configuration handlers after their services have been
        /// constructed with the desired environment and storage dependencies.
        pub fn withConfiguration(self: Self, handlers: Configuration) Self {
            var result = self;
            if (handlers.tenant) |d| result.tenant = d;
            if (handlers.network_policy) |d| result.network_policy = d;
            if (handlers.area) |d| result.area = d;
            if (handlers.gateway) |d| result.gateway = d;
            if (handlers.device_group) |d| result.device_group = d;
            if (handlers.device_profile) |d| result.device_profile = d;
            if (handlers.application) |d| result.application = d;
            return result;
        }
        pub fn withDevices(self: Self, device: ?Dispatch) Self {
            var result = self;
            if (device) |d| result.device = d;
            return result;
        }
        pub fn withTrafficReads(self: Self, uplink: ?Dispatch, event: ?Dispatch) Self {
            var result = self;
            if (uplink) |d| result.uplink = d;
            if (event) |d| result.event = d;
            return result;
        }
        pub fn withTraffic(self: Self, downlink: ?Dispatch) Self {
            var result = self;
            if (downlink) |d| result.downlink = d;
            return result;
        }
    };
}

pub fn Processor(comptime Call: type) type {
    const Dispatch = Rpc.AsyncDispatch(Call);
    return struct {
        const Self = @This();
        limits: Wire.Limits,
        services: Services(Call),

        pub fn init(limits: Wire.Limits, services: Services(Call)) Self { return .{ .limits = limits, .services = services }; }
        pub fn noServices(limits: Wire.Limits) Self { return init(limits, Services(Call).noServices()); }
        pub fn dispatch(self: *const Self, call: *Call) void {
            const parts = Rpc.nameParts(call.name);
            const selected: ?Dispatch = if (parts.service) |name| self.lookup(name) else null;
            if (selected) |service| return service.run(call);
            const bytes = Rpc.dispatch(call.arena, self.limits, call.request, unknownHandler) catch |err| return call.fail(err);
            call.reply(bytes);
        }
        pub fn asDispatch(self: *const Self) Dispatch {
            return .{ .ctx = self, .start = struct {
                fn start(ctx: *const anyopaque, call: *Call) void {
                    const processor: *const Self = @ptrCast(@alignCast(ctx));
                    processor.dispatch(call);
                }
            }.start };
        }
        fn lookup(self: *const Self, name: []const u8) ?Dispatch {
            inline for (.{
                .{ "SystemService", "system" }, .{ "TenantService", "tenant" }, .{ "UserService", "user" },
                .{ "ApiKeyService", "api_key" }, .{ "NetworkPolicyService", "network_policy" }, .{ "AreaService", "area" },
                .{ "GatewayService", "gateway" }, .{ "DeviceGroupService", "device_group" }, .{ "DeviceProfileService", "device_profile" },
                .{ "DeviceService", "device" }, .{ "ApplicationService", "application" }, .{ "UplinkService", "uplink" },
                .{ "DownlinkService", "downlink" }, .{ "EventService", "event" },
            }) |entry| {
                if (std.mem.eql(u8, name, entry[0])) return @field(self.services, entry[1]);
            }
            return null;
        }
    };
}

const unknownHandler: Rpc.Handler = .{ .ctx = undefined, .handle = struct {
    fn handle(_: *const anyopaque, _: Allocator, _: []const u8, reader: *Wire.Reader, _: *Wire.Buffer) anyerror!@import("../../../lib/result.zig").Result(void, Wire.ApplicationException.Code) {
        return .{ .err = Rpc.unknown(reader) };
    }
}.handle };

/// Detail-free INTERNAL_ERROR carrying only the generated request ID.
pub fn internalError(allocator: Allocator, limits: Wire.Limits, request: []const u8, request_id: []const u8) Allocator.Error![]u8 {
    const envelope = Rpc.envelope(limits, request);
    if (envelope == .err) return Rpc.errorReply(allocator, limits, request, .internal_error);
    const name = Rpc.nameParts(envelope.ok.header.name).method;
    return Rpc.internalError(allocator, name, envelope.ok.header.seqid, request_id);
}

// PORT STATUS
// source: lib/lns_rpc/processor.ml (+ .mli)
// status: multiplexed async routing and unavailable-service behavior ported;
//         service construction remains owned by each service module.
