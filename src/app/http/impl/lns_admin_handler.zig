//! Platform administration views and tenant-wide gateway transport changes.
const std = @import("std");
const context_mod = @import("../../../lib/http/context.zig");
const client_mod = @import("../../lns_rpc_client.zig");
const rpc = @import("../../lns/rpc.zig");
const response_mod = @import("../../../lib/http/response.zig");

const Pending = struct {
    allocator: std.mem.Allocator,
    deferred: ?*context_mod.Deferred = null,
};

const TransportPending = struct {
    allocator: std.mem.Allocator,
    deferred: *context_mod.Deferred,
    client: *client_mod.Connection,
    api_key: []const u8,
    tenant: []const u8,
    request_id: ?[]const u8,
    target: rpc.Common.GatewayTransport,
    cursor: ?[]const u8 = null,
    gateways: []const rpc.Network.Gateway = &.{},
    gateway_index: usize = 0,
    updated: usize = 0,
};

const TransportBody = struct { transport: []const u8 };

pub fn tenants(ctx: *context_mod.Context) !void {
    const client = ctx.services.lns_rpc orelse return unavailable(ctx);
    const key = ctx.services.lns_rpc_api_key orelse return unavailable(ctx);
    const pending = try ctx.allocator.create(Pending);
    pending.* = .{ .allocator = ctx.allocator };
    pending.deferred = ctx.deferResponse() catch |err| {
        ctx.allocator.destroy(pending);
        return err;
    };
    const page: rpc.Common.PageRequest = .{ .limit = 100 };
    client.listTenants(ctx.allocator, key, ctx.request_id, page, pending, onTenants) catch |err| {
        const deferred = pending.deferred.?;
        ctx.allocator.destroy(pending);
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try deferred.response().setJsonStatus(.service_unavailable, .{ .@"error" = "lns_rpc_unavailable", .message = "LNS RPC is not available" });
        return;
    };
}

pub fn gateways(ctx: *context_mod.Context) !void {
    const tenant = (try ctx.paramAlloc("tenant")) orelse return error.BadRequest;
    return listGatewaysOrDevices(ctx, tenant, true);
}

pub fn devices(ctx: *context_mod.Context) !void {
    const tenant = (try ctx.paramAlloc("tenant")) orelse return error.BadRequest;
    return listGatewaysOrDevices(ctx, tenant, false);
}

/// Apply one protocol to every registered gateway in the selected tenant.
/// Gateway transport is configuration state; both listeners still need to be
/// configured on the LNS host for the selected protocol to accept traffic.
pub fn setGatewayTransport(ctx: *context_mod.Context) !void {
    const parsed = try ctx.parseJson(TransportBody);
    defer parsed.deinit();
    const tenant = (try ctx.paramAlloc("tenant")) orelse return error.BadRequest;
    const target: rpc.Common.GatewayTransport = if (std.mem.eql(u8, parsed.value.transport, "BASIC_STATION") or std.mem.eql(u8, parsed.value.transport, "basic_station"))
        .BASIC_STATION
    else if (std.mem.eql(u8, parsed.value.transport, "SEMTECH_UDP") or std.mem.eql(u8, parsed.value.transport, "semtech_udp"))
        .SEMTECH_UDP
    else {
        ctx.allocator.free(tenant);
        try ctx.res.setJsonStatus(.bad_request, .{ .@"error" = "invalid_transport", .message = "transport must be BASIC_STATION or SEMTECH_UDP" });
        return;
    };

    const client = ctx.services.lns_rpc orelse {
        ctx.allocator.free(tenant);
        return unavailable(ctx);
    };
    const key = ctx.services.lns_rpc_api_key orelse {
        ctx.allocator.free(tenant);
        return unavailable(ctx);
    };
    const deferred = ctx.deferResponse() catch |err| {
        ctx.allocator.free(tenant);
        return err;
    };
    const pending = try ctx.allocator.create(TransportPending);
    pending.* = .{
        .allocator = ctx.allocator,
        .deferred = deferred,
        .client = client,
        .api_key = key,
        .tenant = tenant,
        .request_id = ctx.request_id,
        .target = target,
    };
    startTransportPage(pending) catch |err| return transportStartFailed(ctx, pending, err);
}

fn startTransportPage(pending: *TransportPending) error{ OutOfMemory, Uv }!void {
    const page: rpc.Common.PageRequest = .{ .limit = 100, .cursor = pending.cursor };
    try pending.client.listGateways(pending.allocator, pending.api_key, pending.tenant, pending.request_id, page, pending, onTransportPage);
}

fn onTransportPage(raw: ?*anyopaque, result: std.mem.Allocator.Error!client_mod.GatewayPageResult) void {
    const pending: *TransportPending = @ptrCast(@alignCast(raw.?));
    const response = result catch return transportFailed(pending, "LNS gateway request failed");
    switch (response) {
        .err => return transportFailed(pending, "LNS rejected the gateway request"),
        .ok => |page| {
            pending.gateways = page.gateways;
            pending.gateway_index = 0;
            pending.cursor = page.next_cursor;
            advanceTransport(pending);
        },
    }
}

fn advanceTransport(pending: *TransportPending) void {
    while (pending.gateway_index < pending.gateways.len) {
        const gateway = pending.gateways[pending.gateway_index];
        pending.gateway_index += 1;
        if (gateway.transport == pending.target) continue;
        const update: rpc.Network.GatewayUpdate = .{
            .area_id = gateway.area_id,
            .name = gateway.name,
            .description = gateway.description,
            .transport = pending.target,
            .tx_rf_chain = gateway.tx_rf_chain,
            .antenna_gain_db = gateway.antenna_gain_db,
            .latitude = gateway.latitude,
            .longitude = gateway.longitude,
            .altitude_m = gateway.altitude_m,
            .enabled = gateway.enabled,
            .beacon_enabled = gateway.beacon_enabled,
            .class_b_downlink = gateway.class_b_downlink,
        };
        pending.client.updateGateway(pending.allocator, pending.api_key, pending.tenant, gateway.gateway_eui, gateway.revision, pending.request_id, update, pending, onTransportUpdated) catch |err| return transportFailed(pending, if (err == error.OutOfMemory) "not enough memory to update gateway transport" else "could not start gateway transport update");
        return;
    }
    if (pending.cursor != null) {
        startTransportPage(pending) catch |err| return transportFailed(pending, if (err == error.OutOfMemory) "not enough memory to read gateway page" else "could not read the next gateway page");
        return;
    }
    transportComplete(pending);
}

fn onTransportUpdated(raw: ?*anyopaque, result: std.mem.Allocator.Error!client_mod.GatewayUpdateResult) void {
    const pending: *TransportPending = @ptrCast(@alignCast(raw.?));
    const response = result catch return transportFailed(pending, "LNS gateway update failed");
    switch (response) {
        .err => return transportFailed(pending, "LNS rejected a gateway transport update"),
        .ok => {
            pending.updated += 1;
            advanceTransport(pending);
        },
    }
}

fn transportComplete(pending: *TransportPending) void {
    const deferred = pending.deferred;
    const response = deferred.response();
    response.setJson(.{ .tenant = pending.tenant, .transport = @tagName(pending.target), .gateways_updated = pending.updated }) catch setFallback(response);
    pending.allocator.free(pending.tenant);
    pending.allocator.destroy(pending);
    deferred.finish();
}

fn transportFailed(pending: *TransportPending, message: []const u8) void {
    const deferred = pending.deferred;
    const response = deferred.response();
    response.setJsonStatus(.bad_gateway, .{ .@"error" = "gateway_transport_update_failed", .message = message, .gateways_updated = pending.updated }) catch setFallback(response);
    pending.allocator.free(pending.tenant);
    pending.allocator.destroy(pending);
    deferred.finish();
}

fn transportStartFailed(_: *context_mod.Context, pending: *TransportPending, err: anyerror) !void {
    const deferred = pending.deferred;
    pending.allocator.free(pending.tenant);
    pending.allocator.destroy(pending);
    if (err == error.OutOfMemory) return error.OutOfMemory;
    try deferred.response().setJsonStatus(.service_unavailable, .{ .@"error" = "lns_rpc_unavailable", .message = "LNS RPC is not available" });
}

fn listGatewaysOrDevices(ctx: *context_mod.Context, tenant: []const u8, comptime is_gateway: bool) !void {
    defer ctx.allocator.free(tenant);
    const client = ctx.services.lns_rpc orelse return unavailable(ctx);
    const key = ctx.services.lns_rpc_api_key orelse return unavailable(ctx);
    const pending = try ctx.allocator.create(Pending);
    pending.* = .{ .allocator = ctx.allocator };
    pending.deferred = ctx.deferResponse() catch |err| {
        ctx.allocator.destroy(pending);
        return err;
    };
    const page: rpc.Common.PageRequest = .{ .limit = 100 };
    if (is_gateway) {
        client.listGateways(ctx.allocator, key, tenant, ctx.request_id, page, pending, onGateways) catch |err| return startFailed(ctx, pending, err);
    } else {
        client.listDevices(ctx.allocator, key, tenant, ctx.request_id, page, pending, onDevices) catch |err| return startFailed(ctx, pending, err);
    }
}

fn onTenants(raw: ?*anyopaque, result: std.mem.Allocator.Error!client_mod.TenantPageResult) void {
    const pending: *Pending = @ptrCast(@alignCast(raw.?));
    defer pending.allocator.destroy(pending);
    complete(pending, result);
}
fn onGateways(raw: ?*anyopaque, result: std.mem.Allocator.Error!client_mod.GatewayPageResult) void {
    const pending: *Pending = @ptrCast(@alignCast(raw.?));
    defer pending.allocator.destroy(pending);
    complete(pending, result);
}
fn onDevices(raw: ?*anyopaque, result: std.mem.Allocator.Error!client_mod.DevicePageResult) void {
    const pending: *Pending = @ptrCast(@alignCast(raw.?));
    defer pending.allocator.destroy(pending);
    complete(pending, result);
}

fn complete(pending: *Pending, result: anytype) void {
    const deferred = pending.deferred.?;
    const response = deferred.response();
    if (result) |value| {
        switch (value) {
            .ok => |page| response.setJson(page) catch setFallback(response),
            .err => response.setJsonStatus(.bad_gateway, .{ .@"error" = "lns_rpc_failed", .message = "the LNS RPC request failed" }) catch setFallback(response),
        }
    } else |_| {
        response.setJsonStatus(.bad_gateway, .{ .@"error" = "lns_rpc_failed", .message = "the LNS RPC request failed" }) catch setFallback(response);
    }
    deferred.finish();
}

fn setFallback(response: *response_mod.Response) void {
    response.status = .internal_server_error;
}

fn startFailed(ctx: *context_mod.Context, pending: *Pending, err: anyerror) !void {
    const deferred = pending.deferred.?;
    ctx.allocator.destroy(pending);
    if (err == error.OutOfMemory) return error.OutOfMemory;
    try deferred.response().setJsonStatus(.service_unavailable, .{ .@"error" = "lns_rpc_unavailable", .message = "LNS RPC is not available" });
}

fn unavailable(ctx: *context_mod.Context) !void {
    try ctx.res.setJsonStatus(.service_unavailable, .{ .@"error" = "lns_rpc_unavailable", .message = "LNS RPC is not configured" });
}
