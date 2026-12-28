const std = @import("std");

const db_mod = @import("../db.zig");

const Db = db_mod.Db;
const Statement = db_mod.Statement;

const MemoryDb = struct {
    allocator: std.mem.Allocator,
    interface: Db,

    const vtable = Db.VTable{
        .lock = lock,
        .unlock = unlock,
        .exec = exec,
        .prepare = prepare,
        .changes = changes,
        .destroy = destroy,
        .connection = connection,
    };

    pub fn create(allocator: std.mem.Allocator) !*Db {
        const self = try allocator.create(MemoryDb);
        self.* = .{
            .allocator = allocator,
            .interface = .{
                .allocator = allocator,
                .vtable = &vtable,
            },
        };
        return &self.interface;
    }

    fn fromDb(db: *Db) *MemoryDb {
        return @fieldParentPtr("interface", db);
    }

    fn lock(_: *Db) void {}

    fn unlock(_: *Db) void {}

    fn exec(_: *Db, _: []const u8) !void {}

    fn prepare(_: *Db, _: []const u8) !Statement {
        return error.UnsupportedMemoryDbPrepare;
    }

    fn changes(_: *Db) i64 {
        return 0;
    }

    fn destroy(db: *Db) void {
        const self = fromDb(db);
        self.allocator.destroy(self);
    }

    fn connection(_: *Db) db_mod.Connection {
        unreachable;
    }
};

pub const create = MemoryDb.create;
