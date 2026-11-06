const std = @import("std");

const Context = @import("context.zig").Context;
const Router = @import("router.zig").Router;

const runtime_mod = @import("runtime.zig");

pub const Dispatcher = struct {
    middlewares: []const runtime_mod.Middleware,
    router: Router,

    pub fn init(middlewares: []const runtime_mod.Middleware, router: Router) Dispatcher {
        return .{
            .middlewares = middlewares,
            .router = router,
        };
    }

    pub fn handle(self: *const Dispatcher, ctx: *Context) runtime_mod.AppError!void {
        const matched = try self.router.match(ctx.req);
        switch (matched) {
            .not_found => {
                ctx.res.setText(.not_found, "not found\n");
                return;
            },
            .method_not_allowed => {
                ctx.res.setText(.method_not_allowed, "method not allowed\n");
                return;
            },
            .matched => |result| {
                try ctx.setParams(result.params.constSlice());

                var route_middlewares: [32]runtime_mod.Middleware = undefined;
                var route_middleware_count: usize = 0;
                for (result.route.group_middlewares) |middleware| {
                    if (route_middleware_count == route_middlewares.len) return error.TooManyMiddlewares;
                    route_middlewares[route_middleware_count] = middleware;
                    route_middleware_count += 1;
                }
                for (result.route.middlewares) |middleware| {
                    if (route_middleware_count == route_middlewares.len) return error.TooManyMiddlewares;
                    route_middlewares[route_middleware_count] = middleware;
                    route_middleware_count += 1;
                }
                var exec = runtime_mod.Executor.init(self.middlewares, route_middlewares[0..route_middleware_count], result.route.handler);
                try exec.next(ctx);
            },
        }
    }
};
