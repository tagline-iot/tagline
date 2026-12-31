const std = @import("std");
const request_mod = @import("../../lib/http/request.zig");

const context_mod = @import("../../lib/http/context.zig");
const repository_mod = @import("../repository/repository.zig");
const response_mod = @import("../../lib/http/response.zig");

const StatusResponse = response_mod.StatusResponse;
const ErrorResponse = response_mod.ErrorResponse;

/// Adapts a read-only, paginated endpoint to a concrete implementation.
pub fn listInterface(comptime Record: type, comptime Repository: type) type {
    _ = Record;

    return struct {
        pub fn bind(comptime Impl: type) type {
            comptime ensureListHandlerImplementation(Impl);

            return struct {
                pub fn list(ctx: *context_mod.Context) !void {
                    const params = try parseListParams(ctx, Impl);
                    const repo: Repository = Impl.repo(ctx);
                    const page = try repo.list(ctx.allocator, params);
                    defer {
                        for (page.entries) |record| deinitRecord(ctx.allocator, record);
                        ctx.allocator.free(page.entries);
                    }

                    try ctx.res.setJson(page);
                }
            };
        }
    };
}

/// Adapts a request handler to a concrete implementation.
pub fn requestInterface(comptime Impl: type) type {
    comptime {
        if (!@hasDecl(Impl, "handle")) {
            @compileError(std.fmt.comptimePrint(
                "{s} must implement `handle` to satisfy IRequestHandler",
                .{@typeName(Impl)},
            ));
        }
    }

    return struct {
        pub fn handle(ctx: *context_mod.Context) !void {
            return Impl.handle(ctx);
        }
    };
}

/// Adapts a specialized list endpoint whose response is not a standard list page.
pub fn specializedListInterface(comptime Impl: type) type {
    comptime ensureSpecializedListHandlerImplementation(Impl);

    return struct {
        pub fn list(ctx: *context_mod.Context) !void {
            return Impl.list(ctx);
        }
    };
}

/// Adapts a read-only endpoint whose list and get responses are specialized.
pub fn readOnlyInterface(comptime Impl: type) type {
    comptime {
        const required = [_][]const u8{ "list", "get" };
        for (required) |decl_name| {
            if (!@hasDecl(Impl, decl_name)) {
                @compileError(std.fmt.comptimePrint(
                    "{s} must implement `{s}` to satisfy IReadOnlyHandler",
                    .{ @typeName(Impl), decl_name },
                ));
            }
        }
    }

    return struct {
        pub fn list(ctx: *context_mod.Context) !void {
            return Impl.list(ctx);
        }

        pub fn get(ctx: *context_mod.Context) !void {
            return Impl.get(ctx);
        }
    };
}

pub fn interface(comptime Record: type, comptime WriteInput: type, comptime Id: type, comptime Repository: type) type {
    _ = Record;
    _ = WriteInput;

    return struct {
        const Self = @This();

        pub fn bind(comptime Impl: type) type {
            comptime ensureHandlerImplementation(Impl);

            return struct {
                pub fn list(ctx: *context_mod.Context) !void {
                    const params = try parseListParams(ctx, Impl);
                    const repo: Repository = Impl.repo(ctx);
                    const page = try repo.list(ctx.allocator, params);
                    defer {
                        for (page.entries) |record| deinitRecord(ctx.allocator, record);
                        ctx.allocator.free(page.entries);
                    }

                    if (@hasDecl(Impl, "normalizeList")) {
                        try Impl.normalizeList(ctx, page.entries);
                    }

                    if (@hasDecl(Impl, "getListMetadata")) {
                        const metadata = try Impl.getListMetadata(ctx);
                        defer if (@hasDecl(Impl, "deinitMetadata")) {
                            Impl.deinitMetadata(ctx, metadata);
                        };
                        const json = try std.json.Stringify.valueAlloc(ctx.allocator, .{
                            .data = page,
                            .metadata = metadata,
                        }, .{});
                        ctx.res.setOwnedBody(.ok, "application/json", json);
                        return;
                    }

                    const json = try std.json.Stringify.valueAlloc(ctx.allocator, page, .{});
                    ctx.res.setOwnedBody(.ok, "application/json", json);
                }

                pub fn get(ctx: *context_mod.Context) !void {
                    const id = try parseRouteId(ctx, Id);
                    const repo: Repository = Impl.repo(ctx);
                    const maybe_record = try repo.get(ctx.allocator, id);
                    if (maybe_record == null) {
                        try ctx.res.setJsonStatus(.not_found, ErrorResponse{ .@"error" = notFoundMessage(Impl.entity_name) });
                        return;
                    }

                    const record = maybe_record.?;
                    defer deinitRecord(ctx.allocator, record);

                    if (@hasDecl(Impl, "getMetadata")) {
                        const metadata = try Impl.getMetadata(ctx, record);
                        defer if (@hasDecl(Impl, "deinitMetadata")) {
                            Impl.deinitMetadata(ctx, metadata);
                        };
                        try ctx.res.setJson(.{
                            .data = record,
                            .metadata = metadata,
                        });
                        return;
                    }

                    try ctx.res.setJson(record);
                }

                pub fn create(ctx: *context_mod.Context) !void {
                    const write_input = if (@hasDecl(Impl, "parseCreateWriteInput"))
                        try Impl.parseCreateWriteInput(ctx)
                    else
                        try Impl.parseWriteInput(ctx);
                    defer deinitWriteInput(ctx.allocator, write_input);

                    const repo: Repository = Impl.repo(ctx);
                    repo.create(write_input) catch {
                        try ctx.res.setJsonStatus(.conflict, ErrorResponse{ .@"error" = createConflictMessage(Impl.entity_name) });
                        return;
                    };

                    try ctx.res.setJsonStatus(.created, StatusResponse{ .status = "created" });
                }

                pub fn update(ctx: *context_mod.Context) !void {
                    const id = try parseRouteId(ctx, Id);
                    const write_input = if (@hasDecl(Impl, "parseUpdateWriteInput"))
                        try Impl.parseUpdateWriteInput(ctx)
                    else
                        try Impl.parseWriteInput(ctx);
                    defer deinitWriteInput(ctx.allocator, write_input);

                    const repo: Repository = Impl.repo(ctx);
                    const updated = try repo.update(id, write_input);
                    if (!updated) {
                        try ctx.res.setJsonStatus(.not_found, ErrorResponse{ .@"error" = notFoundMessage(Impl.entity_name) });
                        return;
                    }

                    try ctx.res.setJson(StatusResponse{ .status = "updated" });
                }

                pub fn delete(ctx: *context_mod.Context) !void {
                    const id = try parseRouteId(ctx, Id);
                    const repo: Repository = Impl.repo(ctx);
                    const deleted = try repo.delete(id);
                    if (!deleted) {
                        try ctx.res.setJsonStatus(.not_found, ErrorResponse{ .@"error" = notFoundMessage(Impl.entity_name) });
                        return;
                    }

                    try ctx.res.setJson(StatusResponse{ .status = "deleted" });
                }
            };
        }
    };
}

fn ensureHandlerImplementation(comptime Impl: type) void {
    const has_write_parser = @hasDecl(Impl, "parseWriteInput") or
        (@hasDecl(Impl, "parseCreateWriteInput") and @hasDecl(Impl, "parseUpdateWriteInput"));
    if (!has_write_parser) {
        @compileError(std.fmt.comptimePrint(
            "{s} must implement `parseWriteInput` or both create/update write parsers to satisfy IHandler",
            .{@typeName(Impl)},
        ));
    }

    const required = [_][]const u8{ "entity_name", "repo" };
    inline for (required) |decl_name| {
        if (!@hasDecl(Impl, decl_name)) {
            @compileError(std.fmt.comptimePrint(
                "{s} must implement `{s}` to satisfy IHandler",
                .{ @typeName(Impl), decl_name },
            ));
        }
    }
}

fn ensureListHandlerImplementation(comptime Impl: type) void {
    if (!@hasDecl(Impl, "repo")) {
        @compileError(std.fmt.comptimePrint(
            "{s} must implement `repo` to satisfy IListHandler",
            .{@typeName(Impl)},
        ));
    }
}

fn ensureSpecializedListHandlerImplementation(comptime Impl: type) void {
    if (!@hasDecl(Impl, "list")) {
        @compileError(std.fmt.comptimePrint(
            "{s} must implement `list` to satisfy ISpecializedListHandler",
            .{@typeName(Impl)},
        ));
    }
}

pub fn notFoundMessage(comptime entity_name: []const u8) []const u8 {
    return std.fmt.comptimePrint("{s} not found", .{entity_name});
}

pub fn createConflictMessage(comptime entity_name: []const u8) []const u8 {
    return std.fmt.comptimePrint("{s} already exists or could not be created", .{entity_name});
}

pub fn deinitRecord(allocator: std.mem.Allocator, record: anytype) void {
    if (@hasDecl(@TypeOf(record), "deinit")) {
        var mutable_record = record;
        switch (@typeInfo(@TypeOf(@TypeOf(record).deinit)).@"fn".param_types.len) {
            1 => mutable_record.deinit(),
            2 => mutable_record.deinit(allocator),
            else => @compileError("record deinit must accept either self or self plus allocator"),
        }
    }
}

pub fn deinitWriteInput(allocator: std.mem.Allocator, write_input: anytype) void {
    if (@hasDecl(@TypeOf(write_input), "deinit")) {
        var mutable_write_input = write_input;
        switch (@typeInfo(@TypeOf(@TypeOf(write_input).deinit)).@"fn".param_types.len) {
            1 => mutable_write_input.deinit(),
            2 => mutable_write_input.deinit(allocator),
            else => @compileError("write input deinit must accept either self or self plus allocator"),
        }
    }
}

pub fn parseRouteId(ctx: *context_mod.Context, comptime Id: type) !Id {
    const id_text = ctx.param("id") orelse return error.BadRequest;
    return parseId(Id, id_text);
}

pub fn parseId(comptime T: type, value: []const u8) !T {
    return switch (@typeInfo(T)) {
        .int => std.fmt.parseInt(T, value, 10),
        .pointer => |pointer| switch (pointer.size) {
            .slice => if (pointer.child == u8) value else @compileError(std.fmt.comptimePrint(
                "handler only supports []const u8 slice ids, got {s}",
                .{@typeName(T)},
            )),
            else => @compileError(std.fmt.comptimePrint(
                "handler does not support id type {s}",
                .{@typeName(T)},
            )),
        },
        else => @compileError(std.fmt.comptimePrint(
            "handler does not support id type {s}",
            .{@typeName(T)},
        )),
    };
}

pub fn parseListParams(ctx: *context_mod.Context, comptime Impl: type) !repository_mod.ListParams {
    const default_page_size: usize = if (@hasDecl(Impl, "default_page_size")) Impl.default_page_size else 50;
    const max_page_size: usize = if (@hasDecl(Impl, "max_page_size")) Impl.max_page_size else 100;
    const default_sort_by: []const u8 = if (@hasDecl(Impl, "default_sort_by")) Impl.default_sort_by else "id";
    const default_sort_order: repository_mod.SortOrder = if (@hasDecl(Impl, "default_sort_order")) Impl.default_sort_order else .asc;

    const page = try parsePositiveQueryInt(ctx.req.queryParam("page"), 1);
    const page_size = try parsePositiveQueryInt(ctx.req.queryParam("page_size"), default_page_size);
    if (page_size > max_page_size) return error.BadRequest;

    const requested_sort_by = ctx.req.queryParam("sort_by") orelse default_sort_by;
    const sort_by = if (@hasDecl(Impl, "normalizeSortBy")) try Impl.normalizeSortBy(requested_sort_by) else requested_sort_by;
    const sort_order = try parseSortOrder(ctx.req.queryParam("sort_order"), default_sort_order);

    return .{
        .page = page,
        .page_size = page_size,
        .sort_by = sort_by,
        .sort_order = sort_order,
    };
}

fn parsePositiveQueryInt(value: ?[]const u8, default_value: usize) !usize {
    const text_value = value orelse return default_value;
    const parsed = std.fmt.parseInt(usize, text_value, 10) catch return error.BadRequest;
    if (parsed == 0) return error.BadRequest;
    return parsed;
}

fn parseSortOrder(value: ?[]const u8, default_value: repository_mod.SortOrder) !repository_mod.SortOrder {
    const text_value = value orelse return default_value;
    if (std.ascii.eqlIgnoreCase(text_value, "asc")) return .asc;
    if (std.ascii.eqlIgnoreCase(text_value, "desc")) return .desc;
    return error.BadRequest;
}

test "IHandler forwards operations to implementation" {
    const testing = std.testing;

    const Record = struct {
        id: i64,
        name: []const u8,
    };

    const WriteInput = struct {
        name: []const u8,
    };

    const State = struct {
        var last_list_page: ?usize = null;
        var last_list_page_size: ?usize = null;
        var last_list_sort_by: ?[]const u8 = null;
        var last_list_sort_order: ?repository_mod.SortOrder = null;
        var last_created_name: ?[]const u8 = null;
        var last_updated_id: ?i64 = null;
        var last_updated_name: ?[]const u8 = null;
        var last_deleted_id: ?i64 = null;
    };

    const Repo = struct {
        pub fn list(_: @This(), allocator: std.mem.Allocator, params: repository_mod.ListParams) !repository_mod.ListPage(Record) {
            State.last_list_page = params.page;
            State.last_list_page_size = params.page_size;
            State.last_list_sort_by = params.sort_by;
            State.last_list_sort_order = params.sort_order;

            var out = try allocator.alloc(Record, 1);
            out[0] = .{ .id = 1, .name = "one" };
            return repository_mod.ListPage(Record).init(out, params, 3);
        }

        pub fn get(_: @This(), _: std.mem.Allocator, id: i64) !?Record {
            return .{ .id = id, .name = "picked" };
        }

        pub fn create(_: @This(), write_input: WriteInput) !void {
            State.last_created_name = write_input.name;
        }

        pub fn update(_: @This(), id: i64, write_input: WriteInput) !bool {
            State.last_updated_id = id;
            State.last_updated_name = write_input.name;
            return true;
        }

        pub fn delete(_: @This(), id: i64) !bool {
            State.last_deleted_id = id;
            return true;
        }
    };

    const FakeHandler = struct {
        pub const entity_name = "device";
        pub const default_sort_by = "id";
        pub const default_sort_order = repository_mod.SortOrder.asc;

        pub fn repo(_: *context_mod.Context) Repo {
            return .{};
        }

        pub fn parseWriteInput(ctx: *context_mod.Context) !WriteInput {
            return .{ .name = ctx.req.body };
        }
    };

    const IHandler = interface(Record, WriteInput, i64, Repo);
    const Handler = IHandler.bind(FakeHandler);

    State.last_created_name = null;
    State.last_list_page = null;
    State.last_list_page_size = null;
    State.last_list_sort_by = null;
    State.last_list_sort_order = null;
    State.last_updated_id = null;
    State.last_updated_name = null;
    State.last_deleted_id = null;

    var ctx = testContext(testing.allocator, .GET, "/devices?page=2&page_size=1&sort_by=name&sort_order=desc", "", null);
    defer ctx.deinit();
    try Handler.list(&ctx);
    try testing.expectEqual(@as(?usize, 2), State.last_list_page);
    try testing.expectEqual(@as(?usize, 1), State.last_list_page_size);
    try testing.expectEqualStrings("name", State.last_list_sort_by.?);
    try testing.expectEqual(@as(?repository_mod.SortOrder, .desc), State.last_list_sort_order);
    try testing.expectEqualStrings("{\"entries\":[{\"id\":1,\"name\":\"one\"}],\"page_number\":2,\"page_size\":1,\"total_entries\":3,\"total_pages\":3,\"sort_by\":\"name\",\"sort_order\":\"desc\"}", ctx.res.body);

    var get_ctx = testContext(testing.allocator, .GET, "/devices/42", "", "42");
    defer get_ctx.deinit();
    try Handler.get(&get_ctx);
    try testing.expectEqualStrings("{\"id\":42,\"name\":\"picked\"}", get_ctx.res.body);

    var create_ctx = testContext(testing.allocator, .POST, "/devices", "created", null);
    defer create_ctx.deinit();
    try Handler.create(&create_ctx);
    try testing.expectEqualStrings("created", State.last_created_name.?);
    try testing.expectEqual(@as(u16, 201), create_ctx.res.status.code());

    var update_ctx = testContext(testing.allocator, .PUT, "/devices/7", "updated", "7");
    defer update_ctx.deinit();
    try Handler.update(&update_ctx);
    try testing.expectEqual(@as(?i64, 7), State.last_updated_id);
    try testing.expectEqualStrings("updated", State.last_updated_name.?);

    var delete_ctx = testContext(testing.allocator, .DELETE, "/devices/9", "", "9");
    defer delete_ctx.deinit();
    try Handler.delete(&delete_ctx);
    try testing.expectEqual(@as(?i64, 9), State.last_deleted_id);
}

test "IHandler emits not found and conflict responses" {
    const testing = std.testing;

    const Record = struct {
        id: i64,
    };

    const WriteInput = struct {
        name: []const u8,
    };

    const Repo = struct {
        pub fn list(_: @This(), allocator: std.mem.Allocator, params: repository_mod.ListParams) !repository_mod.ListPage(Record) {
            return repository_mod.ListPage(Record).init(try allocator.alloc(Record, 0), params, 0);
        }

        pub fn get(_: @This(), _: std.mem.Allocator, _: i64) !?Record {
            return null;
        }

        pub fn create(_: @This(), _: WriteInput) !void {
            return error.AlreadyExists;
        }

        pub fn update(_: @This(), _: i64, _: WriteInput) !bool {
            return false;
        }

        pub fn delete(_: @This(), _: i64) !bool {
            return false;
        }
    };

    const FakeHandler = struct {
        pub const entity_name = "device";
        pub const default_sort_by = "id";
        pub const default_sort_order = repository_mod.SortOrder.asc;

        pub fn repo(_: *context_mod.Context) Repo {
            return .{};
        }

        pub fn parseWriteInput(ctx: *context_mod.Context) !WriteInput {
            return .{ .name = ctx.req.body };
        }
    };

    const IHandler = interface(Record, WriteInput, i64, Repo);
    const Handler = IHandler.bind(FakeHandler);

    var get_ctx = testContext(testing.allocator, .GET, "/devices/1", "", "1");
    defer get_ctx.deinit();
    try Handler.get(&get_ctx);
    try testing.expectEqual(@as(u16, 404), get_ctx.res.status.code());
    try testing.expectEqualStrings("{\"error\":\"device not found\"}", get_ctx.res.body);

    var create_ctx = testContext(testing.allocator, .POST, "/devices", "dupe", null);
    defer create_ctx.deinit();
    try Handler.create(&create_ctx);
    try testing.expectEqual(@as(u16, 409), create_ctx.res.status.code());
    try testing.expectEqualStrings("{\"error\":\"device already exists or could not be created\"}", create_ctx.res.body);

    var update_ctx = testContext(testing.allocator, .PUT, "/devices/1", "body", "1");
    defer update_ctx.deinit();
    try Handler.update(&update_ctx);
    try testing.expectEqual(@as(u16, 404), update_ctx.res.status.code());

    var delete_ctx = testContext(testing.allocator, .DELETE, "/devices/1", "", "1");
    defer delete_ctx.deinit();
    try Handler.delete(&delete_ctx);
    try testing.expectEqual(@as(u16, 404), delete_ctx.res.status.code());
}

test "IHandler wraps GET response with metadata when implementation provides it" {
    const testing = std.testing;

    const Record = struct {
        id: i64,
    };

    const WriteInput = struct {};

    const Repo = struct {
        pub fn list(_: @This(), allocator: std.mem.Allocator, params: repository_mod.ListParams) !repository_mod.ListPage(Record) {
            return repository_mod.ListPage(Record).init(try allocator.alloc(Record, 0), params, 0);
        }

        pub fn get(_: @This(), _: std.mem.Allocator, id: i64) !?Record {
            return .{ .id = id };
        }

        pub fn create(_: @This(), _: WriteInput) !void {}

        pub fn update(_: @This(), _: i64, _: WriteInput) !bool {
            return true;
        }

        pub fn delete(_: @This(), _: i64) !bool {
            return true;
        }
    };

    const FakeHandler = struct {
        pub const entity_name = "device";
        pub const default_sort_by = "id";

        pub fn repo(_: *context_mod.Context) Repo {
            return .{};
        }

        pub fn parseWriteInput(_: *context_mod.Context) !WriteInput {
            return .{};
        }

        pub fn getMetadata(_: *context_mod.Context, _: Record) !struct { regions: []const []const u8 } {
            return .{ .regions = &.{ "EU868", "US902" } };
        }
    };

    const IHandler = interface(Record, WriteInput, i64, Repo);
    const Handler = IHandler.bind(FakeHandler);

    var get_ctx = testContext(testing.allocator, .GET, "/devices/42", "", "42");
    defer get_ctx.deinit();
    try Handler.get(&get_ctx);
    try testing.expectEqualStrings("{\"data\":{\"id\":42},\"metadata\":{\"regions\":[\"EU868\",\"US902\"]}}", get_ctx.res.body);
}

test "IHandler rejects invalid paging and sorting query params" {
    const testing = std.testing;

    const Record = struct {
        id: i64,
    };

    const WriteInput = struct {};

    const Repo = struct {
        pub fn list(_: @This(), allocator: std.mem.Allocator, params: repository_mod.ListParams) !repository_mod.ListPage(Record) {
            return repository_mod.ListPage(Record).init(try allocator.alloc(Record, 0), params, 0);
        }

        pub fn get(_: @This(), _: std.mem.Allocator, _: i64) !?Record {
            return null;
        }

        pub fn create(_: @This(), _: WriteInput) !void {}

        pub fn update(_: @This(), _: i64, _: WriteInput) !bool {
            return false;
        }

        pub fn delete(_: @This(), _: i64) !bool {
            return false;
        }
    };

    const FakeHandler = struct {
        pub const entity_name = "device";
        pub const default_sort_by = "id";

        pub fn repo(_: *context_mod.Context) Repo {
            return .{};
        }

        pub fn parseWriteInput(_: *context_mod.Context) !WriteInput {
            return .{};
        }

        pub fn normalizeSortBy(sort_by: []const u8) ![]const u8 {
            if (std.mem.eql(u8, sort_by, "id")) return sort_by;
            return error.BadRequest;
        }
    };

    const IHandler = interface(Record, WriteInput, i64, Repo);
    const Handler = IHandler.bind(FakeHandler);

    var bad_page_ctx = testContext(testing.allocator, .GET, "/devices?page=0", "", null);
    defer bad_page_ctx.deinit();
    try testing.expectError(error.BadRequest, Handler.list(&bad_page_ctx));

    var bad_sort_ctx = testContext(testing.allocator, .GET, "/devices?sort_order=sideways", "", null);
    defer bad_sort_ctx.deinit();
    try testing.expectError(error.BadRequest, Handler.list(&bad_sort_ctx));

    var bad_field_ctx = testContext(testing.allocator, .GET, "/devices?sort_by=name", "", null);
    defer bad_field_ctx.deinit();
    try testing.expectError(error.BadRequest, Handler.list(&bad_field_ctx));
}

fn testContext(
    allocator: std.mem.Allocator,
    method: request_mod.Method,
    path: []const u8,
    body: []const u8,
    id_param: ?[]const u8,
) context_mod.Context {
    var ctx = context_mod.Context.init(
        allocator,
        undefined,
        request_mod.Request.init(method, path, path, body, &.{}),
    );
    if (id_param) |id| {
        ctx.params.append(allocator, .{ .name = "id", .value = id }) catch unreachable;
    }
    return ctx;
}
