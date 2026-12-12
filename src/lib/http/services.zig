const app_mod = @import("../../app.zig");
const users_repository_mod = @import("../../app/repository/impl/users_repository.zig");
const authenticator_mod = @import("authenticator.zig");
const functions_service_mod = @import("../../app/functions/service.zig");

pub const Services = struct {
    users_repo: users_repository_mod.Repository,
    authenticator: authenticator_mod.Authenticator,
    /// Absolute directory containing the built single-page application.
    frontend_path: []const u8,
    /// Null until the server starts the functions runtime.
    functions: ?*functions_service_mod.Service,

    pub fn init(app: *app_mod.App, config: *const app_mod.Config) Services {
        return .{
            .users_repo = users_repository_mod.Repository.init(app.db()),
            .authenticator = .{ .admin = config.admin },
            .frontend_path = config.frontend_path,
            .functions = app.functions,
        };
    }
};
