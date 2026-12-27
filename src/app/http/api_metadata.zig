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
pub const auth_login = Endpoint{ .name = "auth_login", .method = .POST, .path = "/api/auth/login", .summary = "Create an admin session from username and password", .success_description = "Authenticated session" };
pub const auth_session = Endpoint{ .name = "auth_session", .method = .GET, .path = "/api/auth/session", .summary = "Check whether the current browser has an admin session", .success_description = "Session status" };
pub const auth_logout = Endpoint{ .name = "auth_logout", .method = .POST, .path = "/api/auth/logout", .summary = "Clear the current admin session", .success_description = "Logged out" };

pub const user_list = api(.GET, "/api/users", "List users", "User page");
pub const user_create = apiWithStatus(.POST, "/api/users", "Create user", "Created", .created);
pub const user_get = api(.GET, "/api/users/:id", "Get user", "User");
pub const user_update = api(.PUT, "/api/users/:id", "Update user", "Updated");
pub const user_delete = api(.DELETE, "/api/users/:id", "Delete user", "Deleted");
pub const scope_list = api(.GET, "/api/scopes", "List scopes", "Scope page");
pub const lns_tenant_list = Endpoint{ .name = "lns_tenant_list", .method = .GET, .path = "/api/lns/tenants", .summary = "List LNS tenants", .requires_auth = true, .success_description = "Tenant page" };
pub const lns_gateway_list = Endpoint{ .name = "lns_gateway_list", .method = .GET, .path = "/api/lns/tenants/:tenant/gateways", .summary = "List gateways for an LNS tenant", .requires_auth = true, .success_description = "Gateway page" };
pub const lns_gateway_transport = Endpoint{ .name = "lns_gateway_transport", .method = .PUT, .path = "/api/lns/tenants/:tenant/transport", .summary = "Set every gateway in an LNS tenant to a transport", .requires_auth = true, .success_description = "Gateway transports updated" };
pub const lns_device_list = Endpoint{ .name = "lns_device_list", .method = .GET, .path = "/api/lns/tenants/:tenant/devices", .summary = "List devices for an LNS tenant", .requires_auth = true, .success_description = "Device page" };
pub const station_cert_status = Endpoint{ .name = "station_cert_status", .method = .GET, .path = "/api/lns/station-certificates", .summary = "Read Basic Station certificate availability", .requires_auth = true, .success_description = "Certificate inventory" };
pub const station_cert_generate = Endpoint{ .name = "station_cert_generate", .method = .POST, .path = "/api/lns/station-certificates", .summary = "Generate or regenerate Basic Station certificates", .requires_auth = true, .success_description = "Certificates generated" };
pub const lns_migration_upload = Endpoint{ .name = "lns_migration_upload", .method = .POST, .path = "/api/lns/migrations", .summary = "Stage Tagline LNS and Join SQLite databases; AppKeys are read from Join; optional station_credentials maps Basic Station gateway EUIs to bearer verifiers", .requires_auth = true, .success_status = .accepted, .success_description = "Migration staged" };
pub const lns_migration_download = Endpoint{ .name = "lns_migration_download", .method = .GET, .path = "/api/lns/migrations/download", .summary = "Download an online backup of the current Tagline LNS or Join database", .requires_auth = true, .success_description = "SQLite backup" };
pub const lns_migration_status = Endpoint{ .name = "lns_migration_status", .method = .GET, .path = "/api/lns/migrations/:id", .summary = "Read staged migration status", .requires_auth = true, .success_description = "Migration status" };
pub const lns_migration_run = Endpoint{ .name = "lns_migration_run", .method = .POST, .path = "/api/lns/migrations/:id/run", .summary = "Start a supported staged LNS migration", .requires_auth = true, .success_status = .accepted, .success_description = "Migration started" };

pub const function_list = Endpoint{ .name = "function_list", .method = .GET, .path = "/api/functions/:tenant", .summary = "List a tenant's active functions", .requires_auth = true, .success_description = "Functions" };
pub const function_deploy = Endpoint{ .name = "function_deploy", .method = .PUT, .path = "/api/functions/:tenant/:name", .summary = "Deploy a function version from {\"manifest\", \"source\"}", .requires_auth = true, .success_status = .created, .success_description = "Deployed" };
/// Every method on a function's URL and its sub-paths. The function's HTTP
/// trigger decides who may call (admin by default, anyone with "auth": "none")
/// and what the event is (the JSON body for POST, or the whole request).
pub const function_invoke = invokeEndpoint("function_invoke", .POST, "Invoke a function: the JSON body is the event, or with \"event\": \"request\" the whole request (any method, sub-path, query, headers, cookies)");
pub const function_invoke_get = invokeEndpoint("function_invoke_get", .GET, "Invoke a function with \"event\": \"request\"");
pub const function_invoke_put = invokeEndpoint("function_invoke_put", .PUT, "Invoke a function with \"event\": \"request\"");
pub const function_invoke_patch = invokeEndpoint("function_invoke_patch", .PATCH, "Invoke a function with \"event\": \"request\"");
pub const function_invoke_delete = invokeEndpoint("function_invoke_delete", .DELETE, "Invoke a function with \"event\": \"request\"");

fn invokeEndpoint(name: []const u8, method: request_mod.Method, summary: []const u8) Endpoint {
    return .{ .name = name, .method = method, .path = "/fn/:tenant/:name/:path?*", .summary = summary, .requires_auth = true, .success_description = "The function's response" };
}
pub const function_invoke_async = Endpoint{ .name = "function_invoke_async", .method = .POST, .path = "/fn/:tenant/:name/async", .summary = "Enqueue an asynchronous invocation", .requires_auth = true, .success_status = .accepted, .success_description = "Enqueued" };

pub const data_get = Endpoint{ .name = "data_get", .method = .GET, .path = "/api/data/:tenant/:collection/:id", .summary = "Read a document; the ETag is its version; ?include=field:collection,... adds the documents it references", .requires_auth = true, .success_description = "Document" };
pub const data_put = Endpoint{ .name = "data_put", .method = .PUT, .path = "/api/data/:tenant/:collection/:id", .summary = "Replace or create a document; If-Match: <version> (0 = must not exist)", .requires_auth = true, .success_description = "Written" };
pub const data_patch = Endpoint{ .name = "data_patch", .method = .PATCH, .path = "/api/data/:tenant/:collection/:id", .summary = "Apply an RFC 7396 merge patch; optional If-Match", .requires_auth = true, .success_description = "Updated" };
pub const data_delete = Endpoint{ .name = "data_delete", .method = .DELETE, .path = "/api/data/:tenant/:collection/:id", .summary = "Delete a document; optional If-Match; 409 referenced while a link with onDelete restrict refers to it", .requires_auth = true, .success_status = .no_content, .success_description = "Deleted" };
pub const data_create = Endpoint{ .name = "data_create", .method = .POST, .path = "/api/data/:tenant/:collection", .summary = "Create a document with a generated id", .requires_auth = true, .success_status = .created, .success_description = "Created" };
pub const data_query = Endpoint{ .name = "data_query", .method = .POST, .path = "/api/query/:tenant/:collection", .summary = "Query a collection: {where, orderBy, limit, cursor, include}", .requires_auth = true, .success_description = "A page of documents" };
pub const data_batch_get = Endpoint{ .name = "data_batch_get", .method = .POST, .path = "/api/batch-get/:tenant/:collection", .summary = "Read documents by id: {ids, include}, at most 100 ids; null for a missing one", .requires_auth = true, .success_description = "The documents, in the order of the ids" };
pub const data_changes = Endpoint{ .name = "data_changes", .method = .GET, .path = "/api/changes/:tenant", .summary = "Read the change feed after a sequence number (?after=&limit=)", .requires_auth = true, .success_description = "A page of changes" };
pub const index_list = Endpoint{ .name = "index_list", .method = .GET, .path = "/api/indexes/:tenant/:collection", .summary = "List a collection's declared indexes", .requires_auth = true, .success_description = "Indexes" };
pub const index_ensure = Endpoint{ .name = "index_ensure", .method = .PUT, .path = "/api/indexes/:tenant/:collection/:field", .summary = "Declare an index on a field", .requires_auth = true, .success_description = "Declared" };
pub const index_drop = Endpoint{ .name = "index_drop", .method = .DELETE, .path = "/api/indexes/:tenant/:collection/:field", .summary = "Drop a declared index", .requires_auth = true, .success_status = .no_content, .success_description = "Dropped" };

pub const link_list = Endpoint{ .name = "link_list", .method = .GET, .path = "/api/links/:tenant/:collection", .summary = "List a collection's declared links", .requires_auth = true, .success_description = "Links" };
pub const link_ensure = Endpoint{ .name = "link_ensure", .method = .PUT, .path = "/api/links/:tenant/:collection/:field", .summary = "Declare that a field holds ids of another collection: {target, onDelete: ignore | restrict | nullify | cascade}; also declares the field's index; nullify and cascade run after a delete, in batches; 409 link_conflict when a cascade could reach a restrict target", .requires_auth = true, .success_description = "Declared" };
pub const link_drop = Endpoint{ .name = "link_drop", .method = .DELETE, .path = "/api/links/:tenant/:collection/:field", .summary = "Remove a declared link; its index stays", .requires_auth = true, .success_status = .no_content, .success_description = "Removed" };
pub const link_actions_dead = Endpoint{ .name = "link_actions_dead", .method = .GET, .path = "/api/link-actions/:tenant", .summary = "List dead nullify and cascade batches (ADR-0015): eventId, collection, id, part, attempts, lastError; at most 100, oldest first", .requires_auth = true, .success_description = "Dead batches" };
pub const link_actions_requeue = Endpoint{ .name = "link_actions_requeue", .method = .POST, .path = "/api/link-actions/:tenant/requeue", .summary = "Queue dead nullify and cascade batches again: {eventIds} or an empty body for the oldest 100; answers {requeued}", .requires_auth = true, .success_description = "Requeued" };
pub const deployment_list = Endpoint{ .name = "deployment_list", .method = .GET, .path = "/api/deployments", .summary = "Every tenant's functions, jobs (workers) and workflows with their current, previous and latest versions", .requires_auth = true, .success_description = "Deployments" };
pub const function_rollback = Endpoint{ .name = "function_rollback", .method = .POST, .path = "/api/functions/:tenant/:name/rollback", .summary = "Activate a stored version {version?}; without one, the previous version. 409 no_previous_version", .requires_auth = true, .success_description = "Rolled back" };
pub const function_delete = Endpoint{ .name = "function_delete", .method = .DELETE, .path = "/api/functions/:tenant/:name", .summary = "Remove a function and its versions; 409 function_in_use while a worker or workflow runs it", .requires_auth = true, .success_status = .no_content, .success_description = "Deleted" };
pub const worker_rollback = Endpoint{ .name = "worker_rollback", .method = .POST, .path = "/api/workers/:tenant/:name/rollback", .summary = "Return a worker to a stored revision {version?}; without one, the previous revision", .requires_auth = true, .success_description = "Rolled back" };
pub const workflow_rollback = Endpoint{ .name = "workflow_rollback", .method = .POST, .path = "/api/workflows/:tenant/:name/rollback", .summary = "Make a stored version {version?} current; without one, the previous version. Runs keep the version they started with", .requires_auth = true, .success_description = "Rolled back" };
pub const worker_list = Endpoint{ .name = "worker_list", .method = .GET, .path = "/api/workers/:tenant", .summary = "List a tenant's workers with live status", .requires_auth = true, .success_description = "Workers" };
pub const worker_get = Endpoint{ .name = "worker_get", .method = .GET, .path = "/api/workers/:tenant/:name", .summary = "A worker's spec and live status", .requires_auth = true, .success_description = "Worker" };
pub const worker_put = Endpoint{ .name = "worker_put", .method = .PUT, .path = "/api/workers/:tenant/:name", .summary = "Create or replace a worker; the body is its spec {function, source, batch, max_pending_batches}", .requires_auth = true, .success_status = .created, .success_description = "Saved" };
pub const worker_delete = Endpoint{ .name = "worker_delete", .method = .DELETE, .path = "/api/workers/:tenant/:name", .summary = "Stop and remove a worker", .requires_auth = true, .success_status = .no_content, .success_description = "Deleted" };
pub const worker_pause = Endpoint{ .name = "worker_pause", .method = .POST, .path = "/api/workers/:tenant/:name/pause", .summary = "Stop a worker and keep it registered", .requires_auth = true, .success_description = "Paused" };
pub const worker_resume = Endpoint{ .name = "worker_resume", .method = .POST, .path = "/api/workers/:tenant/:name/resume", .summary = "Start a paused worker", .requires_auth = true, .success_description = "Resumed" };
pub const workflow_list = Endpoint{ .name = "workflow_list", .method = .GET, .path = "/api/workflows/:tenant", .summary = "List a tenant's workflows with their current versions", .requires_auth = true, .success_description = "Workflows" };
pub const workflow_get = Endpoint{ .name = "workflow_get", .method = .GET, .path = "/api/workflows/:tenant/:name", .summary = "A workflow's current definition and its versions", .requires_auth = true, .success_description = "Workflow" };
pub const workflow_put = Endpoint{ .name = "workflow_put", .method = .PUT, .path = "/api/workflows/:tenant/:name", .summary = "Store a new version of a workflow; the body is its definition {start, states}. 200 when it equals the current version", .requires_auth = true, .success_status = .created, .success_description = "Saved" };
pub const workflow_delete = Endpoint{ .name = "workflow_delete", .method = .DELETE, .path = "/api/workflows/:tenant/:name", .summary = "Remove a workflow and all its versions", .requires_auth = true, .success_status = .no_content, .success_description = "Deleted" };
pub const workflow_version_get = Endpoint{ .name = "workflow_version_get", .method = .GET, .path = "/api/workflows/:tenant/:name/versions/:version", .summary = "One version of a workflow's definition", .requires_auth = true, .success_description = "Workflow version" };
pub const workflow_run_start = Endpoint{ .name = "workflow_run_start", .method = .POST, .path = "/api/workflows/:tenant/:name/runs", .summary = "Start a run of the workflow's current version from {\"input\"?, \"runId\"?}; a known runId starts nothing", .requires_auth = true, .success_status = .accepted, .success_description = "Started" };
pub const workflow_run_list = Endpoint{ .name = "workflow_run_list", .method = .GET, .path = "/api/workflows/:tenant/:name/runs", .summary = "A workflow's runs, newest first: ?status=running|succeeded|failed|cancelled, ?limit=, ?before=<next>", .requires_auth = true, .success_description = "Runs" };
pub const workflow_run_get = Endpoint{ .name = "workflow_run_get", .method = .GET, .path = "/api/workflows/:tenant/:name/runs/:runId", .summary = "A run: status, current state, input, output or error, the history of its last 100 transitions, and the branch runs of its latest parallel state (each readable by its runId)", .requires_auth = true, .success_description = "Run" };
pub const workflow_run_cancel = Endpoint{ .name = "workflow_run_cancel", .method = .POST, .path = "/api/workflows/:tenant/:name/runs/:runId/cancel", .summary = "Cancel a running run and its branch runs: it ends as cancelled, and a step in flight commits nothing. 409 run_ended once it has ended", .requires_auth = true, .success_description = "Cancelled" };
pub const secret_list = Endpoint{ .name = "secret_list", .method = .GET, .path = "/api/secrets/:tenant", .summary = "A tenant's secret names and update times (never values)", .requires_auth = true, .success_description = "Secrets" };
pub const secret_put = Endpoint{ .name = "secret_put", .method = .PUT, .path = "/api/secrets/:tenant/:name", .summary = "Create or replace a tenant secret {value}, read by functions granted it with tagline:secrets", .requires_auth = true, .success_status = .created, .success_description = "Saved" };
pub const secret_delete = Endpoint{ .name = "secret_delete", .method = .DELETE, .path = "/api/secrets/:tenant/:name", .summary = "Delete a tenant secret", .requires_auth = true, .success_status = .no_content, .success_description = "Deleted" };
pub const invocation_list = Endpoint{ .name = "invocation_list", .method = .GET, .path = "/api/invocations/:tenant", .summary = "A tenant's invocation records, newest first: ?function, ?status (ok, failed or a failure kind), ?trigger, ?before or ?after (a seq), ?limit", .requires_auth = true, .success_description = "Invocation records" };
pub const function_version_get = Endpoint{ .name = "function_version_get", .method = .GET, .path = "/api/functions/:tenant/:name/versions/:version", .summary = "One deployed version of a function, with its manifest and source", .requires_auth = true, .success_description = "Function version" };
pub const invocation_get = Endpoint{ .name = "invocation_get", .method = .GET, .path = "/api/invocations/:tenant/:id", .summary = "The latest attempt of an invocation, with its error stack and log lines", .requires_auth = true, .success_description = "Invocation record" };
pub const stream_subscribe = Endpoint{ .name = "stream_subscribe", .method = .GET, .path = "/stream/:tenant/:channel", .summary = "Subscribe to a channel: Server-Sent Events, or WebSocket with an Upgrade. Pass ?token= (or admin credentials), and Last-Event-ID or ?replay=N", .success_description = "An event stream" };
pub const stream_token = Endpoint{ .name = "stream_token", .method = .POST, .path = "/api/stream-tokens/:tenant", .summary = "Issue a stream token {channels, ttlSeconds?, send?}; send lets WebSocket clients send messages", .requires_auth = true, .success_status = .created, .success_description = "Token" };
pub const stream_list = Endpoint{ .name = "stream_list", .method = .GET, .path = "/api/streams/:tenant", .summary = "A tenant's stream channels with subscriber counts", .requires_auth = true, .success_description = "Channels" };
pub const debug_create = Endpoint{ .name = "debug_create", .method = .POST, .path = "/api/debug/:tenant", .summary = "Create a debug session {function | worker, version?, event? | invocationId?, sourceUrl?}; returns the WebSocket and DevTools URLs with a one-connection token", .requires_auth = true, .success_status = .created, .success_description = "Session" };
pub const debug_connect = Endpoint{ .name = "debug_connect", .method = .GET, .path = "/debug/:tenant/:session", .summary = "A debug session's WebSocket (Chrome DevTools Protocol). Pass the session's ?token=; it admits one connection", .success_status = .switching_protocols, .success_description = "WebSocket upgrade" };
pub const debug_delete = Endpoint{ .name = "debug_delete", .method = .DELETE, .path = "/api/debug/:tenant/:session", .summary = "Close a debug session and abort its run", .requires_auth = true, .success_status = .no_content, .success_description = "Closed" };
pub const stream_dashboard = Endpoint{ .name = "stream_dashboard", .method = .GET, .path = "/streams/dashboard", .summary = "A demo page that charts a stream channel", .success_description = "HTML page" };

pub const asset_serve = Endpoint{ .name = "asset_serve", .method = .GET, .path = "/static/:tenant/:path*", .summary = "A tenant's static asset, with an ETag; the type comes from the extension", .success_description = "The file" };
pub const asset_put = Endpoint{ .name = "asset_put", .method = .PUT, .path = "/api/assets/:tenant/:path*", .summary = "Create or replace a tenant asset; the body is the file (at most 8 MiB)", .requires_auth = true, .success_status = .created, .success_description = "Saved" };
pub const asset_list = Endpoint{ .name = "asset_list", .method = .GET, .path = "/api/assets/:tenant", .summary = "List a tenant's assets: paths, types, sizes and hashes", .requires_auth = true, .success_description = "Assets" };
pub const asset_delete = Endpoint{ .name = "asset_delete", .method = .DELETE, .path = "/api/assets/:tenant/:path*", .summary = "Delete a tenant asset", .requires_auth = true, .success_status = .no_content, .success_description = "Deleted" };

pub const htmx_asset = Endpoint{ .name = "htmx_asset", .method = .GET, .path = "/_tagline/htmx/:version/:file", .summary = "An embedded htmx file (htmx.min.js, sse.min.js, ws.min.js), cached as immutable", .success_description = "JavaScript" };

pub const documented_endpoints = [_]Endpoint{ health, auth_login, auth_session, auth_logout, user_list, user_create, user_get, user_update, user_delete, scope_list, lns_tenant_list, lns_gateway_list, lns_gateway_transport, lns_device_list, station_cert_status, station_cert_generate, lns_migration_upload, lns_migration_download, lns_migration_status, lns_migration_run, function_list, function_deploy, function_invoke_async, function_invoke, function_invoke_get, function_invoke_put, function_invoke_patch, function_invoke_delete, data_get, data_put, data_patch, data_delete, data_create, data_query, data_batch_get, data_changes, index_list, index_ensure, index_drop, link_list, link_ensure, link_actions_dead, link_actions_requeue, deployment_list, function_rollback, function_delete, worker_rollback, workflow_rollback, worker_list, worker_get, worker_put, worker_delete, worker_pause, worker_resume, workflow_list, workflow_get, workflow_put, workflow_delete, workflow_version_get, workflow_run_start, workflow_run_list, workflow_run_get, workflow_run_cancel, secret_list, secret_put, secret_delete, invocation_list, invocation_get, function_version_get, stream_subscribe, stream_token, stream_list, stream_dashboard, debug_create, debug_connect, debug_delete, htmx_asset, asset_serve, asset_put, asset_list, asset_delete };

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
    var first_parameter = true;
    var segments = std.mem.splitScalar(u8, endpoint.path, '/');
    while (segments.next()) |segment| {
        if (segment.len < 2 or segment[0] != ':') continue;
        try writer.writeAll(if (first_parameter) ",\"parameters\":[" else ",");
        first_parameter = false;
        if (std.mem.eql(u8, segment, ":id")) {
            try writer.writeAll("{\"$ref\":\"#/components/parameters/id\"}");
        } else {
            try writer.writeAll("{\"name\":");
            try writeJsonString(writer, segment[1..]);
            try writer.writeAll(",\"in\":\"path\",\"required\":true,\"schema\":{\"type\":\"string\"}}");
        }
    }
    if (!first_parameter) try writer.writeByte(']');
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
    var segments = std.mem.splitScalar(u8, path, '/');
    var first = true;
    while (segments.next()) |segment| {
        if (!first) try writer.writeByte('/');
        first = false;
        if (segment.len >= 2 and segment[0] == ':') {
            try writer.print("{{{s}}}", .{std.mem.trimEnd(u8, segment[1..], "?*")});
        } else try writer.writeAll(segment);
    }
    try writer.writeByte('"');
}

fn methodName(method: request_mod.Method) []const u8 {
    return switch (method) {
        .GET => "get",
        .POST => "post",
        .PUT => "put",
        .DELETE => "delete",
        .PATCH => "patch",
        .HEAD => "head",
        else => "other",
    };
}
