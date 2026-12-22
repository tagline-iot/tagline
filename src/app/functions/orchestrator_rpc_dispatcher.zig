//! Host adapter for the reconciler's private OrchestratorService.
//! The private admin key is inserted here and never read from JS arguments.

const std = @import("std");
const bridge = @import("rpc_bridge.zig");
const client = @import("../lns_rpc_client.zig");
const admin = @import("../lns/admin_idl.zig").orchestrator;

pub const Dispatcher = struct {
    connection: *client.Connection,
    api_key: []const u8,

    pub fn dispatch(raw: ?*anyopaque, request: *bridge.Request) void {
        const self: *Dispatcher = @ptrCast(@alignCast(raw.?));
        if (!std.mem.eql(u8, request.service, "OrchestratorService")) return bridge.Bridge.complete(request, error.UnsupportedAdminRpcMethod);
        const service = admin.OrchestratorService;
        const method = request.method;
        if (std.mem.eql(u8, method, "submitIntent")) return self.call(request, service.Client.submitIntent);
        if (std.mem.eql(u8, method, "getStatus")) return self.call(request, service.Client.getStatus);
        if (std.mem.eql(u8, method, "waitReady")) return self.call(request, service.Client.waitReady);
        if (std.mem.eql(u8, method, "listTenants")) return self.call(request, service.Client.listTenants);
        if (std.mem.eql(u8, method, "getEndpoints")) return self.call(request, service.Client.getEndpoints);
        if (std.mem.eql(u8, method, "issueTenantKey")) return self.call(request, service.Client.issueTenantKey);
        if (std.mem.eql(u8, method, "revokeTenantKey")) return self.call(request, service.Client.revokeTenantKey);
        if (std.mem.eql(u8, method, "bootstrapLnsTenant")) return self.call(request, service.Client.bootstrapLnsTenant);
        if (std.mem.eql(u8, method, "createAdminKey")) return self.call(request, service.Client.createAdminKey);
        if (std.mem.eql(u8, method, "listAdminKeys")) return self.call(request, service.Client.listAdminKeys);
        if (std.mem.eql(u8, method, "revokeAdminKey")) return self.call(request, service.Client.revokeAdminKey);
        if (std.mem.eql(u8, method, "getReconcilerInfo")) return self.call(request, service.Client.getReconcilerInfo);
        bridge.Bridge.complete(request, error.UnsupportedAdminRpcMethod);
    }

    fn call(self: *Dispatcher, request: *bridge.Request, comptime method: anytype) void {
        const Function = @typeInfo(@TypeOf(method)).@"fn";
        const Args = Function.param_types[6].?;
        const Return = Function.return_type.?;
        const Output = @typeInfo(Return).error_union.payload;
        const parsed = std.json.parseFromSlice(Args, request.allocator, request.args_json, .{ .ignore_unknown_fields = true }) catch return bridge.Bridge.complete(request, error.InvalidAdminRpcArguments);
        defer parsed.deinit();
        const request_context: admin.RequestContext = .{ .api_key = self.api_key };
        var args = parsed.value;
        args.ctx = &request_context;
        const State = struct {
            fn complete(raw: ?*anyopaque, result: std.mem.Allocator.Error!Output) void {
                const request_: *bridge.Request = @ptrCast(@alignCast(raw.?));
                const response = result catch return bridge.Bridge.complete(request_, error.AdminRpcFailed);
                switch (response) {
                    .ok => |value| bridge.Bridge.complete(request_, std.json.Stringify.valueAlloc(request_.allocator, value, .{})),
                    .err => bridge.Bridge.complete(request_, error.AdminRpcFailed),
                }
            }
        };
        self.connection.invoke(request.allocator, method, args, Output, request, State.complete) catch bridge.Bridge.complete(request, error.AdminRpcUnavailable);
    }
};
