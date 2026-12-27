const std = @import("std");
const pipeline_mod = @import("../../lib/http/pipeline.zig");
const router_mod = @import("../../lib/http/router.zig");
const runtime_mod = @import("../../lib/http/runtime.zig");
const api_mod = @import("api_metadata.zig");
const health_mod = @import("impl/health_handler.zig");
const openapi_mod = @import("impl/openapi_handler.zig");
const users_mod = @import("impl/users_handler.zig");
const lns_admin_mod = @import("impl/lns_admin_handler.zig");
const station_certs_mod = @import("impl/station_certificates_handler.zig");
const lns_migrations_mod = @import("impl/lns_migrations_handler.zig");
const lns_migration_worker_mod = @import("../lns/migration_worker.zig");
const frontend_mod = @import("impl/frontend_handler.zig");
const htmx_assets_mod = @import("impl/htmx_assets_handler.zig");
const assets_mod = @import("impl/assets_handler.zig");
const functions_mod = @import("impl/functions_handler.zig");
const deployments_mod = @import("impl/deployments_handler.zig");
const platform_admin_mod = @import("impl/platform_admin_handler.zig");
const auth_handler_mod = @import("impl/auth_handler.zig");
const data_mod = @import("impl/data_handler.zig");
const workers_mod = @import("impl/workers_handler.zig");
const workflows_mod = @import("impl/workflows_handler.zig");
const streams_mod = @import("impl/streams_handler.zig");
const debug_mod = @import("impl/debug_handler.zig");
const secrets_mod = @import("impl/secrets_handler.zig");
const invocations_mod = @import("impl/invocations_handler.zig");
const recover_mod = @import("../../lib/http/middleware/recover.zig");
const logger_mod = @import("../../lib/http/middleware/logger.zig");
const request_id_mod = @import("../../lib/http/middleware/request_id.zig");
const cors_mod = @import("../../lib/http/middleware/cors.zig");
const auth_mod = @import("../../lib/http/middleware/auth.zig");
const default_tenant_admin_mod = @import("../../lib/http/middleware/default_tenant_admin.zig");

const global_middlewares = [_]runtime_mod.Middleware{
    .{ .name = "recover", .func = recover_mod.middleware },
    .{ .name = "logger", .func = logger_mod.middleware },
    .{ .name = "request_id", .func = request_id_mod.middleware },
    .{ .name = "cors", .func = cors_mod.middleware },
};
const authenticated = [_]runtime_mod.Middleware{.{ .name = "auth", .func = auth_mod.middleware }};
const default_tenant_admin = [_]runtime_mod.Middleware{
    .{ .name = "auth", .func = auth_mod.middleware },
    .{ .name = "default_tenant_admin", .func = default_tenant_admin_mod.middleware },
};

const routes = [_]router_mod.Route{
    api_mod.route(api_mod.health, health_mod.handle, &.{}),
    api_mod.route(api_mod.openapi_spec, openapi_mod.spec, &.{}),
    api_mod.route(api_mod.docs, openapi_mod.docs, &.{}),
    api_mod.route(api_mod.auth_login, auth_handler_mod.login, &.{}),
    api_mod.route(api_mod.auth_session, auth_handler_mod.session, &.{}),
    api_mod.route(api_mod.auth_logout, auth_handler_mod.logout, &.{}),
    api_mod.route(api_mod.user_list, users_mod.list, &authenticated),
    api_mod.route(api_mod.user_create, users_mod.create, &authenticated),
    api_mod.route(api_mod.user_get, users_mod.get, &authenticated),
    api_mod.route(api_mod.user_update, users_mod.update, &authenticated),
    api_mod.route(api_mod.user_delete, users_mod.delete, &authenticated),
    api_mod.route(api_mod.scope_list, users_mod.listScopes, &authenticated),
    api_mod.route(api_mod.lns_tenant_list, lns_admin_mod.tenants, &default_tenant_admin),
    api_mod.route(api_mod.lns_gateway_list, lns_admin_mod.gateways, &default_tenant_admin),
    api_mod.route(api_mod.lns_gateway_transport, lns_admin_mod.setGatewayTransport, &default_tenant_admin),
    api_mod.route(api_mod.lns_device_list, lns_admin_mod.devices, &default_tenant_admin),
    api_mod.route(api_mod.station_cert_status, station_certs_mod.status, &default_tenant_admin),
    api_mod.route(api_mod.station_cert_generate, station_certs_mod.generate, &default_tenant_admin),
    api_mod.route(api_mod.lns_migration_upload, lns_migrations_mod.upload, &default_tenant_admin),
    api_mod.route(api_mod.lns_migration_download, lns_migrations_mod.downloadDatabase, &default_tenant_admin),
    api_mod.route(api_mod.lns_migration_status, lns_migrations_mod.status, &default_tenant_admin),
    api_mod.route(api_mod.lns_migration_run, lns_migration_worker_mod.start, &default_tenant_admin),
    router_mod.Route.init(.GET, "/fn/_default", platform_admin_mod.defaultTenant, &.{}),
    router_mod.Route.init(.GET, "/fn/_default/", platform_admin_mod.defaultTenant, &.{}),
    api_mod.route(api_mod.function_list, functions_mod.list, &authenticated),
    api_mod.route(api_mod.function_deploy, functions_mod.deploy, &authenticated),
    api_mod.route(api_mod.deployment_list, deployments_mod.list, &default_tenant_admin),
    api_mod.route(api_mod.function_rollback, functions_mod.rollback, &authenticated),
    api_mod.route(api_mod.function_delete, functions_mod.delete, &authenticated),
    // Before the invoke routes, whose sub-path would also match "async".
    api_mod.route(api_mod.function_invoke_async, functions_mod.invokeAsync, &authenticated),
    // The function's trigger decides who may call, so these authenticate in
    // the handler.
    api_mod.route(api_mod.function_invoke, functions_mod.invoke, &.{}),
    api_mod.route(api_mod.function_invoke_get, functions_mod.invoke, &.{}),
    api_mod.route(api_mod.function_invoke_put, functions_mod.invoke, &.{}),
    api_mod.route(api_mod.function_invoke_patch, functions_mod.invoke, &.{}),
    api_mod.route(api_mod.function_invoke_delete, functions_mod.invoke, &.{}),
    // Only so the global CORS middleware answers preflight requests.
    router_mod.Route.init(.OPTIONS, "/fn/:tenant/:name/:path?*", functions_mod.invoke, &.{}),
    api_mod.route(api_mod.data_get, data_mod.get, &authenticated),
    api_mod.route(api_mod.data_put, data_mod.put, &authenticated),
    api_mod.route(api_mod.data_patch, data_mod.patch, &authenticated),
    api_mod.route(api_mod.data_delete, data_mod.delete, &authenticated),
    api_mod.route(api_mod.data_create, data_mod.create, &authenticated),
    api_mod.route(api_mod.data_query, data_mod.query, &authenticated),
    api_mod.route(api_mod.data_batch_get, data_mod.batchGet, &authenticated),
    api_mod.route(api_mod.data_changes, data_mod.changes, &authenticated),
    api_mod.route(api_mod.index_list, data_mod.listIndexes, &authenticated),
    api_mod.route(api_mod.index_ensure, data_mod.ensureIndex, &authenticated),
    api_mod.route(api_mod.index_drop, data_mod.dropIndex, &authenticated),
    api_mod.route(api_mod.link_list, data_mod.listLinks, &authenticated),
    api_mod.route(api_mod.link_ensure, data_mod.ensureLink, &authenticated),
    api_mod.route(api_mod.link_drop, data_mod.dropLink, &authenticated),
    api_mod.route(api_mod.link_actions_dead, data_mod.listDeadLinkActions, &authenticated),
    api_mod.route(api_mod.link_actions_requeue, data_mod.requeueLinkActions, &authenticated),
    api_mod.route(api_mod.worker_list, workers_mod.list, &authenticated),
    api_mod.route(api_mod.worker_get, workers_mod.get, &authenticated),
    api_mod.route(api_mod.worker_put, workers_mod.put, &authenticated),
    api_mod.route(api_mod.worker_delete, workers_mod.delete, &authenticated),
    api_mod.route(api_mod.worker_rollback, workers_mod.rollback, &authenticated),
    api_mod.route(api_mod.worker_pause, workers_mod.pause, &authenticated),
    api_mod.route(api_mod.worker_resume, workers_mod.@"resume", &authenticated),
    api_mod.route(api_mod.workflow_list, workflows_mod.list, &authenticated),
    api_mod.route(api_mod.workflow_get, workflows_mod.get, &authenticated),
    api_mod.route(api_mod.workflow_put, workflows_mod.put, &authenticated),
    api_mod.route(api_mod.workflow_rollback, workflows_mod.rollback, &authenticated),
    api_mod.route(api_mod.workflow_delete, workflows_mod.delete, &authenticated),
    api_mod.route(api_mod.workflow_version_get, workflows_mod.getVersion, &authenticated),
    api_mod.route(api_mod.workflow_run_start, workflows_mod.startRun, &authenticated),
    api_mod.route(api_mod.workflow_run_list, workflows_mod.listRuns, &authenticated),
    api_mod.route(api_mod.workflow_run_get, workflows_mod.getRun, &authenticated),
    api_mod.route(api_mod.workflow_run_cancel, workflows_mod.cancelRun, &authenticated),
    api_mod.route(api_mod.secret_list, secrets_mod.list, &authenticated),
    api_mod.route(api_mod.secret_put, secrets_mod.put, &authenticated),
    api_mod.route(api_mod.secret_delete, secrets_mod.delete, &authenticated),
    api_mod.route(api_mod.invocation_list, invocations_mod.list, &authenticated),
    api_mod.route(api_mod.invocation_get, invocations_mod.get, &authenticated),
    api_mod.route(api_mod.function_version_get, functions_mod.getVersion, &authenticated),
    // Subscribing authenticates itself: browsers pass a stream token.
    api_mod.route(api_mod.stream_subscribe, streams_mod.subscribe, &.{}),
    api_mod.route(api_mod.stream_token, streams_mod.issueToken, &authenticated),
    api_mod.route(api_mod.stream_list, streams_mod.listChannels, &authenticated),
    api_mod.route(api_mod.stream_dashboard, streams_mod.dashboard, &.{}),
    // Debug sessions (ADR-0013): the WebSocket authenticates with the
    // session's token, as DevTools cannot send credentials.
    api_mod.route(api_mod.debug_create, debug_mod.create, &authenticated),
    api_mod.route(api_mod.debug_connect, debug_mod.connect, &.{}),
    api_mod.route(api_mod.debug_delete, debug_mod.delete, &authenticated),
    // Public: function pages load htmx from here (ADR-0010).
    api_mod.route(api_mod.htmx_asset, htmx_assets_mod.handle, &.{}),
    // Tenant assets (ADR-0011): serving is public, uploads are admin-only.
    api_mod.route(api_mod.asset_serve, assets_mod.serve, &.{}),
    api_mod.route(api_mod.asset_put, assets_mod.put, &authenticated),
    api_mod.route(api_mod.asset_list, assets_mod.list, &authenticated),
    api_mod.route(api_mod.asset_delete, assets_mod.delete, &authenticated),
    // Keep this last: API and operational routes take precedence over the SPA.
    router_mod.Route.init(.GET, "/*", frontend_mod.handle, &.{}),
};

pub const dispatcher = pipeline_mod.Dispatcher.init(&global_middlewares, router_mod.Router.init(&routes));
pub const url_generator = router_mod.UrlGenerator.init(&routes);

test "htmx assets route is public and does not shadow the frontend's /assets" {
    const request_mod = @import("../../lib/http/request.zig");
    const htmx = try dispatcher.router.match(request_mod.Request.init(.GET, "/_tagline/htmx/2.0.11/htmx.min.js", "/_tagline/htmx/2.0.11/htmx.min.js", "", &.{}));
    try std.testing.expectEqualStrings("htmx_asset", htmx.matched.route.name.?);
    try std.testing.expectEqual(@as(usize, 0), htmx.matched.route.middlewares.len);

    const spa = try dispatcher.router.match(request_mod.Request.init(.GET, "/assets/index.js", "/assets/index.js", "", &.{}));
    try std.testing.expect(spa.matched.route.handler == frontend_mod.handle);
}

test "tenant assets are served publicly and managed with admin credentials" {
    const request_mod = @import("../../lib/http/request.zig");
    const serve = try dispatcher.router.match(request_mod.Request.init(.GET, "/static/acme/css/app.css", "/static/acme/css/app.css", "", &.{}));
    try std.testing.expectEqualStrings("asset_serve", serve.matched.route.name.?);
    try std.testing.expectEqual(@as(usize, 0), serve.matched.route.middlewares.len);
    const upload = try dispatcher.router.match(request_mod.Request.init(.PUT, "/api/assets/acme/css/app.css", "/api/assets/acme/css/app.css", "", &.{}));
    try std.testing.expectEqualStrings("asset_put", upload.matched.route.name.?);
    try std.testing.expectEqualStrings("auth", upload.matched.route.middlewares[0].name);
    const listing = try dispatcher.router.match(request_mod.Request.init(.GET, "/api/assets/acme", "/api/assets/acme", "", &.{}));
    try std.testing.expectEqualStrings("asset_list", listing.matched.route.name.?);
}
