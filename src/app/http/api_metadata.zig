const std = @import("std");

const request_mod = @import("../../lib/http/request.zig");
const response_mod = @import("../../lib/http/response.zig");
const router_mod = @import("../../lib/http/router.zig");
const runtime_mod = @import("../../lib/http/runtime.zig");

pub const Endpoint = struct {
    name: []const u8,
    method: request_mod.Method,
    path: []const u8,
    summary: []const u8,
    requires_auth: bool = false,
    success_status: response_mod.Status = .ok,
    success_description: []const u8 = "OK",
};

pub const health = Endpoint{ .path = "/healthz", .name = "health", .method = .GET, .summary = "Health check", .success_description = "Healthy" };
pub const openapi_spec = Endpoint{ .path = "/openapi.json", .name = "openapi", .method = .GET, .summary = "OpenAPI document" };
pub const docs = Endpoint{ .path = "/docs", .name = "docs", .method = .GET, .summary = "Swagger UI" };

pub const user_list = api(.GET, "/api/users", "List users", "User page");
pub const user_create = apiWithStatus(.POST, "/api/users", "Create user", "Created", .created);
pub const user_get = api(.GET, "/api/users/:id", "Get user", "User");
pub const user_update = api(.PUT, "/api/users/:id", "Update user", "Updated");
pub const user_delete = api(.DELETE, "/api/users/:id", "Delete user", "Deleted");
pub const scope_list = api(.GET, "/api/scopes", "List scopes", "Scope page");

pub const documented_endpoints = [_]Endpoint{ health, user_list, user_create, user_get, user_update, user_delete, scope_list };

pub fn route(endpoint: Endpoint, handler: runtime_mod.HandlerFn, middlewares: []const runtime_mod.Middleware) router_mod.Route {
    return router_mod.Route.initNamed(endpoint.name, endpoint.method, endpoint.path, handler, middlewares);
}

pub fn documentAlloc(allocator: std.mem.Allocator) ![]u8 {
    var output: std.Io.Writer.Allocating = .init(allocator);
    errdefer output.deinit();
    const writer = &output.writer;

    try writer.writeAll("{\"openapi\":\"3.0.3\",\"info\":{\"title\":\"Tenant Management API\",\"version\":\"1.0.0\"},\"paths\":{");
    var first_path = true;
    var endpoint_index: usize = 0;
    while (endpoint_index < documented_endpoints.len) {
        const endpoint = documented_endpoints[endpoint_index];
        if (firstEndpointForPath(endpoint_index)) {
            if (!first_path) try writer.writeByte(',');
            first_path = false;
            try writeOpenApiPath(writer, endpoint.path);
            try writer.writeByte(':');
            try writer.writeByte('{');
        }

        if (!firstEndpointForPath(endpoint_index)) try writer.writeByte(',');
        try writeOperation(writer, endpoint);

        if (lastEndpointForPath(endpoint_index)) try writer.writeByte('}');
        endpoint_index += 1;
    }
    try writer.writeAll("},\"components\":{\"parameters\":{\"id\":{\"name\":\"id\",\"in\":\"path\",\"required\":true,\"schema\":{\"type\":\"string\"}}},\"securitySchemes\":{\"basicAuth\":{\"type\":\"http\",\"scheme\":\"basic\"}}}}");
    return output.toOwnedSlice();
}

fn api(method: request_mod.Method, path: []const u8, summary: []const u8, success_description: []const u8) Endpoint {
    return apiWithStatus(method, path, summary, success_description, .ok);
}

fn apiWithStatus(method: request_mod.Method, path: []const u8, summary: []const u8, success_description: []const u8, success_status: response_mod.Status) Endpoint {
    const name = if (std.mem.eql(u8, path, "/api/users")) switch (method) {
        .GET => "user_list",
        .POST => "user_create",
        else => "api_users",
    } else if (std.mem.eql(u8, path, "/api/users/:id")) switch (method) {
        .GET => "user_get",
        .PUT => "user_update",
        .DELETE => "user_delete",
        else => "user",
    } else if (std.mem.eql(u8, path, "/api/scopes")) "scope_list" else "api_route";
    return .{ .name = name, .method = method, .path = path, .summary = summary, .requires_auth = true, .success_status = success_status, .success_description = success_description };
}

fn firstEndpointForPath(index: usize) bool {
    return index == 0 or !std.mem.eql(u8, documented_endpoints[index - 1].path, documented_endpoints[index].path);
}

fn lastEndpointForPath(index: usize) bool {
    return index + 1 == documented_endpoints.len or !std.mem.eql(u8, documented_endpoints[index + 1].path, documented_endpoints[index].path);
}

fn writeOperation(writer: anytype, endpoint: Endpoint) !void {
    try writeJsonString(writer, methodName(endpoint.method));
    try writer.writeAll(":{\"summary\":");
    try writeJsonString(writer, endpoint.summary);
    if (std.mem.indexOf(u8, endpoint.path, ":id") != null) {
        try writer.writeAll(",\"parameters\":[{\"$ref\":\"#/components/parameters/id\"}]");
    }
    if (endpoint.requires_auth) try writer.writeAll(",\"security\":[{\"basicAuth\":[]}]");
    try writer.writeAll(",\"responses\":{");
    var status_buf: [3]u8 = undefined;
    const status = std.fmt.bufPrint(&status_buf, "{d}", .{endpoint.success_status.code()}) catch unreachable;
    try writeJsonString(writer, status);
    try writer.writeAll(":{\"description\":");
    try writeJsonString(writer, endpoint.success_description);
    try writer.writeAll("}}}");
}

fn writeJsonString(writer: anytype, value: []const u8) !void {
    try std.json.Stringify.value(value, .{}, writer);
}

fn writeOpenApiPath(writer: anytype, path: []const u8) !void {
    try writer.writeByte('"');
    var parts = std.mem.splitSequence(u8, path, ":id");
    while (parts.next()) |part| {
        try writer.writeAll(part);
        if (parts.peek() != null) try writer.writeAll("{id}");
    }
    try writer.writeByte('"');
}

fn methodName(method: request_mod.Method) []const u8 {
    return switch (method) {
        .GET => "get",
        .POST => "post",
        .PUT => "put",
        .DELETE => "delete",
        .HEAD => "head",
        else => "other",
    };
}
