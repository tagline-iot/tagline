const std = @import("std");

const context_mod = @import("../../../lib/http/context.zig");
const repository_mod = @import("../../repository/repository.zig");
const users_repository_mod = @import("../../repository/impl/users_repository.zig");
const handler_mod = @import("../handler.zig");

pub const IHandler = handler_mod.interface(
    users_repository_mod.Entity,
    users_repository_mod.Payload,
    []const u8,
    users_repository_mod.Repository,
);

const Handler = IHandler.bind(struct {
    pub const entity_name = "user";
    pub const default_page_size: usize = 50;
    pub const max_page_size: usize = 200;
    pub const default_sort_by = "name";
    pub const default_sort_order = repository_mod.SortOrder.asc;

    pub fn repo(ctx: *context_mod.Context) users_repository_mod.Repository {
        return ctx.services.users_repo;
    }

    pub fn parseCreateWriteInput(ctx: *context_mod.Context) !users_repository_mod.Payload {
        return parseWriteInput(ctx, .create);
    }

    pub fn parseUpdateWriteInput(ctx: *context_mod.Context) !users_repository_mod.Payload {
        return parseWriteInput(ctx, .update);
    }

    pub fn getMetadata(_: *context_mod.Context, _: users_repository_mod.Entity) !struct { scopes: []const users_repository_mod.ScopeEntity } {
        return .{
            .scopes = users_repository_mod.scopes(),
        };
    }
});

const ScopeHandler = handler_mod.specializedListInterface(struct {
    pub fn list(ctx: *context_mod.Context) !void {
        const params = try handler_mod.parseListParams(ctx, @This());
        try ctx.res.setJson(users_repository_mod.scopesPage(params));
    }

    pub const default_page_size: usize = 50;
    pub const max_page_size: usize = 200;
    pub const default_sort_by = "scope";
    pub const default_sort_order = repository_mod.SortOrder.asc;
});

pub const list = Handler.list;
pub const get = Handler.get;
pub const create = Handler.create;
pub const update = Handler.update;
pub const delete = Handler.delete;
pub const listScopes = ScopeHandler.list;

const ParseMode = enum { create, update };

const UserWriteBody = struct {
    name: []const u8,
    password: ?[]const u8 = null,
    scopes: []const []const u8 = &.{},
    email: []const u8 = "",
    send_alerts: bool = false,
};

fn parseWriteInput(ctx: *context_mod.Context, mode: ParseMode) !users_repository_mod.Payload {
    const parsed = try ctx.parseJson(UserWriteBody);
    defer parsed.deinit();

    const trimmed_name = std.mem.trim(u8, parsed.value.name, " \t\r\n");
    if (trimmed_name.len == 0) return error.BadRequest;
    if (parsed.value.scopes.len == 0) return error.BadRequest;

    const password = if (parsed.value.password) |value| blk: {
        const trimmed = std.mem.trim(u8, value, " \t\r\n");
        if (trimmed.len == 0 and mode == .create) return error.BadRequest;
        break :blk if (trimmed.len == 0) null else try ctx.allocator.dupe(u8, trimmed);
    } else blk: {
        if (mode == .create) return error.BadRequest;
        break :blk null;
    };
    errdefer if (password) |value| ctx.allocator.free(value);

    var scopes = try ctx.allocator.alloc([]const u8, parsed.value.scopes.len);
    var initialized: usize = 0;
    errdefer {
        for (scopes[0..initialized]) |scope| ctx.allocator.free(scope);
        ctx.allocator.free(scopes);
    }
    for (parsed.value.scopes, 0..) |scope, index| {
        const trimmed = std.mem.trim(u8, scope, " \t\r\n");
        if (trimmed.len == 0) return error.BadRequest;
        scopes[index] = try ctx.allocator.dupe(u8, trimmed);
        initialized += 1;
    }

    return .{
        .name = try ctx.allocator.dupe(u8, trimmed_name),
        .password = password,
        .scopes = scopes,
        .email = try ctx.allocator.dupe(u8, std.mem.trim(u8, parsed.value.email, " \t\r\n")),
        .send_alerts = parsed.value.send_alerts,
    };
}
