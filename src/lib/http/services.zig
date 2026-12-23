const app_mod = @import("../../app.zig");
const users_repository_mod = @import("../../app/repository/impl/users_repository.zig");
const authenticator_mod = @import("authenticator.zig");
const functions_service_mod = @import("../../app/functions/service.zig");
const lns_rpc_client_mod = @import("../../app/lns_rpc_client.zig");

pub const Services = struct {
    users_repo: users_repository_mod.Repository,
    authenticator: authenticator_mod.Authenticator,
    /// Absolute directory containing the built single-page application.
    frontend_path: []const u8,
    /// Null until the server starts the functions runtime.
    functions: ?*functions_service_mod.Service,
    /// Null when `TAGLINE_LNS_RPC_UNIX` is unset.
    lns_rpc: ?*lns_rpc_client_mod.Connection,
    /// Privileged LNS key from server configuration; never included in logs
    /// or passed to browser handlers as a response field.
    lns_rpc_api_key: ?[]const u8,
    lns_station_cert_dir: ?[]const u8,
    lns_station_cert_script: ?[]const u8,
    /// Path to the control database; migration uploads are staged beside it.
    control_db_path: []const u8,

    pub fn init(app: *app_mod.App, config: *const app_mod.Config) Services {
        return .{
            .users_repo = users_repository_mod.Repository.init(app.db()),
            .authenticator = .{ .admin = config.admin },
            .frontend_path = config.frontend_path,
            .functions = app.functions,
            .lns_rpc = app.lns_rpc,
            .lns_rpc_api_key = config.lns_rpc_api_key,
            .lns_station_cert_dir = config.lns_station_cert_dir,
            .lns_station_cert_script = config.lns_station_cert_script,
            .control_db_path = config.db_path,
        };
    }
};
