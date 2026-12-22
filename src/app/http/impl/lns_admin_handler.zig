//! Read-only platform administration views backed by the local LNS RPC API.
const std = @import("std");
const context_mod = @import("../../../lib/http/context.zig");
const client_mod = @import("../../lns_rpc_client.zig");
const rpc = @import("../../lns/rpc.zig");

const Pending = struct {
    allocator: std.mem.Allocator,
    deferred: ?*context_mod.Deferred = null,
};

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

fn setFallback(response: *@import("../../../lib/http/response.zig").Response) void {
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
