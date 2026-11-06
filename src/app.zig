const std = @import("std");

const config_mod = @import("app/config.zig");
const sqlite_mod = @import("lib/db/sqlite.zig");
const migrations_mod = @import("app/migrations.zig");
const zeromq_mod = @import("lib/zeromq.zig");

pub const Db = @import("lib/db.zig").Db;
pub const Config = config_mod.Config;
pub const AdminConfig = config_mod.AdminConfig;

pub const App = struct {
    allocator: std.mem.Allocator,
    database: *Db,
    zeromq_context: zeromq_mod.Context,

    pub fn init(allocator: std.mem.Allocator, path: []const u8) !App {
        var zeromq_context = try zeromq_mod.Context.init();
        errdefer zeromq_context.deinit();
        const database = try sqlite_mod.create(allocator, path);
        errdefer database.destroy();
        try database.exec("PRAGMA foreign_keys = ON;");
        try migrations_mod.run(database);
        return .{
            .allocator = allocator,
            .database = database,
            .zeromq_context = zeromq_context,
        };
    }

    pub fn deinit(self: *App) void {
        self.database.destroy();
        self.zeromq_context.deinit();
    }

    pub fn db(self: *App) *Db {
        return self.database;
    }

    pub fn zmq(self: *App) *zeromq_mod.Context {
        return &self.zeromq_context;
    }
};

test "application owns a ZeroMQ context through its lifecycle" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory_path);
    const database_path = try std.fs.path.join(std.testing.allocator, &.{ directory_path, "app.db" });
    defer std.testing.allocator.free(database_path);

    var app = try App.init(std.testing.allocator, database_path);

    try std.testing.expect(app.zmq().isAvailable());

    app.deinit();
    try std.testing.expect(!app.zmq().isAvailable());
}
