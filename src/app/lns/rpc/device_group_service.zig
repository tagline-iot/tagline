//! Device group management RPC handlers, implemented from the v1 Thrift contract.

const Devices = @import("devices.zig").Devices;
const PolicyScoped = @import("policy_scoped_service.zig").PolicyScoped;
const Store = @import("../store.zig");

const Rpc = Devices.DeviceGroupService;
const Calls = PolicyScoped(.{
    .resource = "device_group",
    .Rpc = Rpc,
    .Item = Devices.DeviceGroup,
    .Page = Devices.DeviceGroupPage,
    .page_items = "device_groups",
    .WriteInput = Devices.DeviceGroupWrite,
    .Repository = Store.Management.DeviceGroups,
    .Handler = Handler,
    .rpc_names = .{ .list = "listDeviceGroups", .get = "getDeviceGroup", .create = "createDeviceGroup", .update = "updateDeviceGroup", .delete = "deleteDeviceGroup" },
    .read_scope = .profiles_read,
    .write_scope = .profiles_write,
});

pub const Write = Calls.Write;
pub const validateWrite = Calls.validateWrite;
pub const Service = Calls.Service;

pub const Handler = struct {
    service: *Service,

    pub fn listDeviceGroups(self: *Handler, reply: anytype, args: Rpc.listDeviceGroups_args) void {
        Calls.list(self.service, reply, args.ctx, args.page);
    }

    pub fn getDeviceGroup(self: *Handler, reply: anytype, args: Rpc.getDeviceGroup_args) void {
        Calls.get(self.service, reply, args.ctx, args.device_group_id);
    }

    pub fn createDeviceGroup(self: *Handler, reply: anytype, args: Rpc.createDeviceGroup_args) void {
        Calls.create(self.service, reply, args.ctx, args.device_group);
    }

    pub fn updateDeviceGroup(self: *Handler, reply: anytype, args: Rpc.updateDeviceGroup_args) void {
        Calls.update(self.service, reply, args.ctx, args.device_group_id, args.expected_revision, args.device_group);
    }

    pub fn deleteDeviceGroup(self: *Handler, reply: anytype, args: Rpc.deleteDeviceGroup_args) void {
        Calls.delete(self.service, reply, args.ctx, args.device_group_id);
    }
};

// PORT STATUS
// source: vendor/tagline-idl/tagline/v1/devices.thrift (DeviceGroupService)
// note: implemented from contract because original OCaml source is absent from this checkout.
