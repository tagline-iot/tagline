//! Area management RPC handlers, implemented from the v1 Thrift contract.

const Network = @import("network.zig").Network;
const PolicyScoped = @import("policy_scoped_service.zig").PolicyScoped;
const Store = @import("../store.zig");

const Rpc = Network.AreaService;
const Calls = PolicyScoped(.{
    .resource = "area",
    .Rpc = Rpc,
    .Item = Network.Area,
    .Page = Network.AreaPage,
    .page_items = "areas",
    .WriteInput = Network.AreaWrite,
    .Repository = Store.Management.Areas,
    .Handler = Handler,
    .rpc_names = .{ .list = "listAreas", .get = "getArea", .create = "createArea", .update = "updateArea", .delete = "deleteArea" },
    .read_scope = .gateways_read,
    .write_scope = .gateways_write,
});

pub const Write = Calls.Write;
pub const validateWrite = Calls.validateWrite;
pub const Service = Calls.Service;

pub const Handler = struct {
    service: *Service,

    pub fn listAreas(self: *Handler, reply: anytype, args: Rpc.listAreas_args) void {
        Calls.list(self.service, reply, args.ctx, args.page);
    }

    pub fn getArea(self: *Handler, reply: anytype, args: Rpc.getArea_args) void {
        Calls.get(self.service, reply, args.ctx, args.area_id);
    }

    pub fn createArea(self: *Handler, reply: anytype, args: Rpc.createArea_args) void {
        Calls.create(self.service, reply, args.ctx, args.area);
    }

    pub fn updateArea(self: *Handler, reply: anytype, args: Rpc.updateArea_args) void {
        Calls.update(self.service, reply, args.ctx, args.area_id, args.expected_revision, args.area);
    }

    pub fn deleteArea(self: *Handler, reply: anytype, args: Rpc.deleteArea_args) void {
        Calls.delete(self.service, reply, args.ctx, args.area_id);
    }
};

// PORT STATUS
// source: vendor/tagline-idl/tagline/v1/network.thrift (AreaService)
// note: implemented from contract because original OCaml source is absent from this checkout.
