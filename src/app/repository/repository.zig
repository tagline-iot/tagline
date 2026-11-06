const std = @import("std");

const db_mod = @import("../../lib/db.zig");
const Db = db_mod.Db;
const memory_storage = @import("../../lib/db/memory.zig");

const paging_mod = @import("paging.zig");
pub const SortOrder = paging_mod.SortOrder;
pub const ListParams = paging_mod.ListParams;
pub const ListPage = paging_mod.ListPage;
const totalPages = paging_mod.totalPages;

pub fn interface(comptime Entity: type, comptime Payload: type, comptime Id: type) type {
    return struct {
        const Self = @This();
        pub const Page = ListPage(Entity);

        storage: *Db,
        listFn: *const fn (*Db, std.mem.Allocator, ListParams) anyerror!Page,
        getFn: *const fn (*Db, std.mem.Allocator, Id) anyerror!?Entity,
        createFn: *const fn (*Db, Payload) anyerror!void,
        updateFn: *const fn (*Db, Id, Payload) anyerror!bool,
        deleteFn: *const fn (*Db, Id) anyerror!bool,

        pub fn bind(comptime Impl: type, storage: *Db) Self {
            comptime ensureImplementation(Impl);

            return .{
                .storage = storage,
                .listFn = if (@hasDecl(Impl, "list")) struct {
                    fn call(repo_db: *Db, allocator: std.mem.Allocator, params: ListParams) !Page {
                        return Impl.init(repo_db).list(allocator, params);
                    }
                }.call else struct {
                    fn call(_: *Db, allocator: std.mem.Allocator, params: ListParams) !Page {
                        return Page.init(try allocator.alloc(Entity, 0), params, 0);
                    }
                }.call,
                .getFn = if (@hasDecl(Impl, "get")) struct {
                    fn call(repo_db: *Db, allocator: std.mem.Allocator, id: Id) !?Entity {
                        return Impl.init(repo_db).get(allocator, id);
                    }
                }.call else struct {
                    fn call(_: *Db, _: std.mem.Allocator, _: Id) !?Entity {
                        return null;
                    }
                }.call,
                .createFn = if (@hasDecl(Impl, "create")) struct {
                    fn call(repo_db: *Db, write_input: Payload) !void {
                        return Impl.init(repo_db).create(write_input);
                    }
                }.call else struct {
                    fn call(_: *Db, _: Payload) !void {
                        return error.UnsupportedRepositoryOperation;
                    }
                }.call,
                .updateFn = if (@hasDecl(Impl, "update")) struct {
                    fn call(repo_db: *Db, id: Id, write_input: Payload) !bool {
                        return Impl.init(repo_db).update(id, write_input);
                    }
                }.call else struct {
                    fn call(_: *Db, _: Id, _: Payload) !bool {
                        return false;
                    }
                }.call,
                .deleteFn = if (@hasDecl(Impl, "delete")) struct {
                    fn call(repo_db: *Db, id: Id) !bool {
                        return Impl.init(repo_db).delete(id);
                    }
                }.call else struct {
                    fn call(_: *Db, _: Id) !bool {
                        return false;
                    }
                }.call,
            };
        }

        pub fn list(self: Self, allocator: std.mem.Allocator, params: ListParams) !Page {
            return self.listFn(self.storage, allocator, params);
        }

        pub fn get(self: Self, allocator: std.mem.Allocator, id: Id) !?Entity {
            return self.getFn(self.storage, allocator, id);
        }

        pub fn create(self: Self, write_input: Payload) !void {
            return self.createFn(self.storage, write_input);
        }

        pub fn update(self: Self, id: Id, write_input: Payload) !bool {
            return self.updateFn(self.storage, id, write_input);
        }

        pub fn delete(self: Self, id: Id) !bool {
            return self.deleteFn(self.storage, id);
        }
    };
}

fn ensureImplementation(comptime Impl: type) void {
    const required = [_][]const u8{"init"};
    inline for (required) |decl_name| {
        if (!@hasDecl(Impl, decl_name)) {
            @compileError(std.fmt.comptimePrint(
                "{s} must implement `{s}` to satisfy CRUDRepository",
                .{ @typeName(Impl), decl_name },
            ));
        }
    }
}

test "CRUDRepository forwards operations to implementation" {
    const testing = std.testing;

    const Entity = struct {
        id: i64,
        name: []const u8,
    };

    const Payload = struct {
        name: []const u8,
    };

    const FakeRepository = struct {
        storage: *Db,

        var init_count: usize = 0;
        var last_storage: ?*Db = null;
        var last_get_id: ?i64 = null;
        var last_create_name: ?[]const u8 = null;
        var last_update_id: ?i64 = null;
        var last_update_name: ?[]const u8 = null;
        var last_delete_id: ?i64 = null;

        pub fn init(storage: *Db) @This() {
            init_count += 1;
            last_storage = storage;
            return .{ .storage = storage };
        }

        pub fn list(self: @This(), allocator: std.mem.Allocator, params: ListParams) !interface(Entity, Payload, i64).Page {
            _ = self;
            try testing.expectEqual(@as(usize, 2), params.page);
            try testing.expectEqual(@as(usize, 10), params.page_size);
            try testing.expectEqualStrings("name", params.sort_by);
            try testing.expectEqual(SortOrder.desc, params.sort_order);

            var records = try allocator.alloc(Entity, 1);
            records[0] = .{ .id = 1, .name = "device-a" };
            return interface(Entity, Payload, i64).Page.init(records, params, 31);
        }

        pub fn get(self: @This(), allocator: std.mem.Allocator, id: i64) !?Entity {
            _ = self;
            _ = allocator;

            last_get_id = id;
            return .{ .id = id, .name = "device-b" };
        }

        pub fn create(self: @This(), write_input: Payload) !void {
            _ = self;
            last_create_name = write_input.name;
        }

        pub fn update(self: @This(), id: i64, write_input: Payload) !bool {
            _ = self;

            last_update_id = id;
            last_update_name = write_input.name;
            return true;
        }

        pub fn delete(self: @This(), id: i64) !bool {
            _ = self;
            last_delete_id = id;
            return false;
        }
    };

    FakeRepository.init_count = 0;
    FakeRepository.last_storage = null;
    FakeRepository.last_get_id = null;
    FakeRepository.last_create_name = null;
    FakeRepository.last_update_id = null;
    FakeRepository.last_update_name = null;
    FakeRepository.last_delete_id = null;

    const db = try memory_storage.create(testing.allocator);
    defer db.destroy();

    const CrudRepository = interface(Entity, Payload, i64);
    const repo = CrudRepository.bind(FakeRepository, db);

    const page = try repo.list(testing.allocator, .{
        .page = 2,
        .page_size = 10,
        .sort_by = "name",
        .sort_order = .desc,
    });
    defer testing.allocator.free(page.entries);
    try testing.expectEqual(@as(usize, 1), page.entries.len);
    try testing.expectEqual(@as(i64, 1), page.entries[0].id);
    try testing.expectEqualStrings("device-a", page.entries[0].name);
    try testing.expectEqual(@as(usize, 2), page.page_number);
    try testing.expectEqual(@as(usize, 10), page.page_size);
    try testing.expectEqual(@as(usize, 31), page.total_entries);
    try testing.expectEqual(@as(usize, 4), page.total_pages);
    try testing.expectEqualStrings("name", page.sort_by);
    try testing.expectEqual(SortOrder.desc, page.sort_order);

    const record = (try repo.get(testing.allocator, 42)).?;
    try testing.expectEqual(@as(i64, 42), record.id);
    try testing.expectEqualStrings("device-b", record.name);

    try repo.create(.{ .name = "created" });

    const updated = try repo.update(7, .{ .name = "updated" });
    try testing.expect(updated);

    const deleted = try repo.delete(9);
    try testing.expect(!deleted);

    try testing.expectEqual(@as(usize, 5), FakeRepository.init_count);
    try testing.expect(FakeRepository.last_storage == db);
    try testing.expectEqual(@as(?i64, 42), FakeRepository.last_get_id);
    try testing.expectEqualStrings("created", FakeRepository.last_create_name.?);
    try testing.expectEqual(@as(?i64, 7), FakeRepository.last_update_id);
    try testing.expectEqualStrings("updated", FakeRepository.last_update_name.?);
    try testing.expectEqual(@as(?i64, 9), FakeRepository.last_delete_id);
}

test "CRUDRepository propagates implementation errors" {
    const testing = std.testing;

    const Entity = struct { id: i64 };
    const Payload = struct {};

    const FakeRepository = struct {
        storage: *Db,

        pub fn init(storage: *Db) @This() {
            return .{ .storage = storage };
        }

        pub fn list(self: @This(), allocator: std.mem.Allocator, params: ListParams) !interface(Entity, Payload, i64).Page {
            _ = self;
            _ = allocator;
            _ = params;
            return error.ListFailed;
        }

        pub fn get(self: @This(), allocator: std.mem.Allocator, id: i64) !?Entity {
            _ = self;
            _ = allocator;
            _ = id;
            return error.GetFailed;
        }

        pub fn create(self: @This(), write_input: Payload) !void {
            _ = self;
            _ = write_input;
            return error.CreateFailed;
        }

        pub fn update(self: @This(), id: i64, write_input: Payload) !bool {
            _ = self;
            _ = id;
            _ = write_input;
            return error.UpdateFailed;
        }

        pub fn delete(self: @This(), id: i64) !bool {
            _ = self;
            _ = id;
            return error.DeleteFailed;
        }
    };

    const db = try memory_storage.create(testing.allocator);
    defer db.destroy();

    const CrudRepository = interface(Entity, Payload, i64);
    const repo = CrudRepository.bind(FakeRepository, db);

    try testing.expectError(error.ListFailed, repo.list(testing.allocator, .{
        .sort_by = "id",
        .sort_order = .asc,
    }));
    try testing.expectError(error.GetFailed, repo.get(testing.allocator, 1));
    try testing.expectError(error.CreateFailed, repo.create(.{}));
    try testing.expectError(error.UpdateFailed, repo.update(1, .{}));
    try testing.expectError(error.DeleteFailed, repo.delete(1));
}

test "CRUDRepository totalPages rounds up and handles empty totals" {
    try std.testing.expectEqual(@as(usize, 0), totalPages(0, 25));
    try std.testing.expectEqual(@as(usize, 1), totalPages(1, 25));
    try std.testing.expectEqual(@as(usize, 2), totalPages(26, 25));
}

test "CRUDRepository provides empty and not-found defaults for missing operations" {
    const Entity = struct { id: i64 };
    const Payload = void;
    const DefaultOnlyRepository = struct {
        pub fn init(_: *Db) @This() {
            return .{};
        }
    };

    const IRepository = interface(Entity, Payload, i64);
    const db = try memory_storage.create(std.testing.allocator);
    defer db.destroy();
    const repo = IRepository.bind(DefaultOnlyRepository, db);
    const page = try repo.list(std.testing.allocator, .{
        .page = 2,
        .page_size = 10,
        .sort_by = "id",
        .sort_order = .asc,
    });
    defer std.testing.allocator.free(page.entries);

    try std.testing.expectEqual(@as(usize, 0), page.entries.len);
    try std.testing.expectEqual(@as(usize, 0), page.total_entries);
    try std.testing.expect((try repo.get(std.testing.allocator, 1)) == null);
    try std.testing.expectError(error.UnsupportedRepositoryOperation, repo.create({}));
    try std.testing.expect(!(try repo.update(1, {})));
    try std.testing.expect(!(try repo.delete(1)));
}
