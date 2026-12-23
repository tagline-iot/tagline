const std = @import("std");

const context_mod = @import("../../../lib/http/context.zig");
const frontend_assets_mod = @import("../frontend_assets.zig");
const handler_mod = @import("../handler.zig");

const FrontendHandler = handler_mod.requestInterface(struct {
    pub fn handle(ctx: *context_mod.Context) !void {
        if (!frontend_assets_mod.shouldHandleSpaPath(ctx.req.path)) {
            ctx.res.setText(.not_found, "not found\n");
            return;
        }

        if (std.mem.eql(u8, ctx.req.path, "/")) {
            try ctx.res.redirect(.found, "/fn/_default");
            return;
        }

        const asset_path = if (std.mem.eql(u8, ctx.req.path, "/login")) "/login.html" else ctx.req.path;
        var result = frontend_assets_mod.lookup(ctx.allocator, ctx.services.frontend_path, asset_path) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.AccessDenied => {
                try setFrontendUnavailable(ctx, err);
                return;
            },
            else => return err,
        };
        defer result.deinit(ctx.allocator);

        switch (result) {
            .file, .index => |asset| {
                const body = frontend_assets_mod.readFileAlloc(ctx.allocator, asset.path) catch |err| {
                    try setReadFailure(ctx, asset.path, err);
                    return;
                };
                ctx.res.setOwnedBody(.ok, asset.content_type, body);
            },
            .missing_index => |path| try setMissingIndex(ctx, path),
        }
    }
});

pub const handle = FrontendHandler.handle;

fn setMissingIndex(ctx: *context_mod.Context, index_path: []const u8) !void {
    const body = try std.fmt.allocPrint(ctx.allocator, "Frontend build missing ({s}). Set TAGLINE_FRONTEND_PATH to the frontend dist directory.\n", .{index_path});
    ctx.res.setOwnedBody(.service_unavailable, "text/plain; charset=utf-8", body);
}

fn setFrontendUnavailable(ctx: *context_mod.Context, err: anyerror) !void {
    const body = try std.fmt.allocPrint(ctx.allocator, "Invalid frontend path ({s}): {s}. Set TAGLINE_FRONTEND_PATH to the frontend dist directory.\n", .{ ctx.services.frontend_path, @errorName(err) });
    ctx.res.setOwnedBody(.service_unavailable, "text/plain; charset=utf-8", body);
}

fn setReadFailure(ctx: *context_mod.Context, path: []const u8, err: anyerror) !void {
    const body = try std.fmt.allocPrint(ctx.allocator, "Failed to read {s}: {s}\n", .{ path, @errorName(err) });
    ctx.res.setOwnedBody(.internal_server_error, "text/plain; charset=utf-8", body);
}
