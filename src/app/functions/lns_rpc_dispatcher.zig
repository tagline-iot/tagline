//! Tenant-side JSON adapter for the QuickJS LNS SDK.
//! Credentials and acting tenant are always supplied by this host adapter.

const std = @import("std");
const rpc = @import("../lns/rpc.zig");
const client = @import("../lns_rpc_client.zig");
const bridge = @import("rpc_bridge.zig");
const logger = @import("../../lib/logger.zig");

pub const Dispatcher = struct {
    allocator: std.mem.Allocator,
    connection: *client.Connection,
    api_key: []const u8,

    pub fn dispatch(raw: ?*anyopaque, request: *bridge.Request) void {
        const self: *Dispatcher = @ptrCast(@alignCast(raw.?));
        if (std.mem.eql(u8, request.service, "GatewayService") and std.mem.eql(u8, request.method, "listGateways")) return self.listGateways(request);
        if (std.mem.eql(u8, request.service, "GatewayService") and std.mem.eql(u8, request.method, "getGateway")) return self.getGateway(request);
        if (std.mem.eql(u8, request.service, "DeviceService") and std.mem.eql(u8, request.method, "listDevices")) return self.listDevices(request);
        if (std.mem.eql(u8, request.service, "EventService") and std.mem.eql(u8, request.method, "poll")) return self.pollEvents(request);
        logger.err("lns_rpc", "lambda_method_unsupported", "Lambda requested an unsupported LNS RPC method", .{ .service = request.service, .method = request.method });
        bridge.Bridge.complete(request, error.UnsupportedLnsRpcMethod);
    }

    fn parse(comptime T: type, allocator: std.mem.Allocator, json: []const u8) !std.json.Parsed(T) {
        return std.json.parseFromSlice(T, allocator, json, .{ .ignore_unknown_fields = true });
    }

    fn listGateways(self: *Dispatcher, request: *bridge.Request) void {
        const Input = struct { page: rpc.Common.PageRequest = .{} };
        const input = parse(Input, request.allocator, request.args_json) catch return bridge.Bridge.complete(request, error.InvalidLnsRpcArguments);
        defer input.deinit();
        self.connection.listGateways(request.allocator, self.api_key, request.tenant_id, "lambda-sdk", input.value.page, request, onGatewayPage) catch bridge.Bridge.complete(request, error.LnsRpcUnavailable);
    }

    fn getGateway(self: *Dispatcher, request: *bridge.Request) void {
        const Input = struct { gateway_eui: []const u8 };
        const input = parse(Input, request.allocator, request.args_json) catch return bridge.Bridge.complete(request, error.InvalidLnsRpcArguments);
        defer input.deinit();
        self.connection.getGateway(request.allocator, self.api_key, request.tenant_id, input.value.gateway_eui, "lambda-sdk", request, onGateway) catch bridge.Bridge.complete(request, error.LnsRpcUnavailable);
    }

    fn listDevices(self: *Dispatcher, request: *bridge.Request) void {
        const Input = struct { page: rpc.Common.PageRequest = .{} };
        const input = parse(Input, request.allocator, request.args_json) catch |err| {
            logger.err("lns_rpc", "lambda_device_list_arguments_failed", "could not parse Lambda DeviceService.listDevices arguments", .{ .error_name = @errorName(err), .arguments = request.args_json });
            return bridge.Bridge.complete(request, error.InvalidLnsRpcArguments);
        };
        defer input.deinit();
        self.connection.listDevices(request.allocator, self.api_key, request.tenant_id, "lambda-sdk", input.value.page, request, onDevicePage) catch |err| {
            logger.err("lns_rpc", "lambda_device_list_start_failed", "could not start Lambda DeviceService.listDevices", .{ .error_name = @errorName(err) });
            return bridge.Bridge.complete(request, error.LnsRpcUnavailable);
        };
    }

    fn pollEvents(self: *Dispatcher, request: *bridge.Request) void {
        const Input = struct { after_cursor: []const u8 = "", max_events: i32 = 100, wait_ms: i32 = 20_000 };
        const input = parse(Input, request.allocator, request.args_json) catch return bridge.Bridge.complete(request, error.InvalidLnsRpcArguments);
        defer input.deinit();
        if (input.value.max_events < 1 or input.value.max_events > 100 or input.value.wait_ms < 0 or input.value.wait_ms > 30_000) return bridge.Bridge.complete(request, error.InvalidLnsRpcArguments);
        self.connection.pollEventsLimit(request.allocator, self.api_key, request.tenant_id, input.value.after_cursor, "lambda-sdk", input.value.max_events, input.value.wait_ms, request, onEventBatch) catch bridge.Bridge.complete(request, error.LnsRpcUnavailable);
    }
};

fn completeOk(comptime T: type, raw: ?*anyopaque, result: anyerror!T) void {
    const request: *bridge.Request = @ptrCast(@alignCast(raw.?));
    const value = result catch |err| {
        logger.err("lns_rpc", "lambda_response_failed", "could not decode the LNS RPC response for a Lambda", .{ .service = request.service, .method = request.method, .error_name = @errorName(err) });
        return bridge.Bridge.complete(request, error.LnsRpcFailed);
    };
    const json = std.json.Stringify.valueAlloc(request.allocator, value, .{}) catch |err| {
        logger.err("lns_rpc", "lambda_response_json_failed", "could not encode an LNS RPC response for a Lambda", .{ .service = request.service, .method = request.method, .error_name = @errorName(err) });
        return bridge.Bridge.complete(request, error.LnsRpcFailed);
    };
    bridge.Bridge.complete(request, json);
}

fn onGatewayPage(raw: ?*anyopaque, result: std.mem.Allocator.Error!client.GatewayPageResult) void {
    const response = result catch return bridge.Bridge.complete(@ptrCast(@alignCast(raw.?)), error.LnsRpcFailed);
    switch (response) {
        .ok => |value| completeOk(rpc.Network.GatewayPage, raw, value),
        .err => bridge.Bridge.complete(@ptrCast(@alignCast(raw.?)), error.LnsRpcFailed),
    }
}

fn onGateway(raw: ?*anyopaque, result: std.mem.Allocator.Error!client.GatewayGetResult) void {
    const response = result catch return bridge.Bridge.complete(@ptrCast(@alignCast(raw.?)), error.LnsRpcFailed);
    switch (response) {
        .ok => |value| completeOk(rpc.Network.Gateway, raw, value),
        .err => bridge.Bridge.complete(@ptrCast(@alignCast(raw.?)), error.LnsRpcFailed),
    }
}

fn onDevicePage(raw: ?*anyopaque, result: std.mem.Allocator.Error!client.DevicePageResult) void {
    const request: *bridge.Request = @ptrCast(@alignCast(raw.?));
    const response = result catch |err| {
        logger.err("lns_rpc", "lambda_device_list_transport_failed", "Lambda DeviceService.listDevices transport failed", .{ .error_name = @errorName(err) });
        return bridge.Bridge.complete(request, error.LnsRpcFailed);
    };
    switch (response) {
        .ok => |value| completeOk(rpc.Devices.DevicePage, raw, value),
        .err => |failure| {
            const detail = std.json.Stringify.valueAlloc(request.allocator, failure, .{}) catch null;
            defer if (detail) |json| request.allocator.free(json);
            logger.err("lns_rpc", "lambda_device_list_failed", "Lambda DeviceService.listDevices returned an LNS error", .{ .tenant_id = request.tenant_id, .error_detail = detail orelse "unavailable" });
            bridge.Bridge.complete(request, error.LnsRpcFailed);
        },
    }
}

fn onEventBatch(raw: ?*anyopaque, result: std.mem.Allocator.Error!client.EventBatchResult) void {
    const response = result catch return bridge.Bridge.complete(@ptrCast(@alignCast(raw.?)), error.LnsRpcFailed);
    switch (response) {
        .ok => |value| completeOk(rpc.Traffic.EventBatch, raw, value),
        .err => bridge.Bridge.complete(@ptrCast(@alignCast(raw.?)), error.LnsRpcFailed),
    }
}
