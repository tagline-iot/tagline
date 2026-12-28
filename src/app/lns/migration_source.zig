//! Read-only inventory and integrity checks for a staged Tagline LNS/Join pair.
const std = @import("std");
const dbstore = @import("dbstore");

pub const Inventory = struct {
    tenants: i64,
    gateways: i64,
    applications: i64,
    device_groups: i64,
    device_profiles: i64,
    devices: i64,
    credentials: i64,
};

pub fn inspect(allocator: std.mem.Allocator, lns_path: []const u8, join_path: []const u8) !Inventory {
    var lns = try openReadOnly(allocator, lns_path);
    defer lns.close() catch {};
    var join = try openReadOnly(allocator, join_path);
    defer join.close() catch {};
    try quickCheck(&lns);
    try quickCheck(&join);
    const attach = try lns.prepare("ATTACH DATABASE ?1 AS migration_join;");
    defer attach.deinit();
    try attach.bindText(1, join_path);
    try attach.run();
    const unmatched = try scalar(&lns, "SELECT COUNT(*) FROM devices AS d LEFT JOIN migration_join.join_credentials AS c ON c.tenant_id=d.tenant_id AND c.dev_eui=d.dev_eui AND c.join_eui=d.join_eui WHERE c.dev_eui IS NULL;");
    if (unmatched != 0) return error.CredentialMismatch;
    const inventory: Inventory = .{
        .tenants = try count(&lns, "tenants"),
        .gateways = try count(&lns, "gateways"),
        .applications = try count(&lns, "applications"),
        .device_groups = try count(&lns, "device_groups"),
        .device_profiles = try count(&lns, "device_profiles"),
        .devices = try count(&lns, "devices"),
        .credentials = try count(&join, "join_credentials"),
    };
    if (try countInvalidKeys(&join) != 0) return error.InvalidAppKey;
    return inventory;
}

fn openReadOnly(allocator: std.mem.Allocator, path: []const u8) !dbstore.Connection {
    const zpath = try std.mem.concatWithSentinel(allocator, u8, &.{path}, 0);
    defer allocator.free(zpath);
    const connection = try dbstore.Connection.open(zpath);
    errdefer connection.close() catch {};
    try connection.exec("PRAGMA query_only=ON; PRAGMA trusted_schema=OFF;");
    return connection;
}

fn quickCheck(connection: *dbstore.Connection) !void {
    const statement = try connection.prepare("PRAGMA quick_check(1);");
    defer statement.deinit();
    if (!(try statement.next())) return error.InvalidDatabase;
    if (!std.mem.eql(u8, statement.readText(0) orelse "", "ok")) return error.InvalidDatabase;
}

fn count(connection: *dbstore.Connection, table: []const u8) !i64 {
    var sql: [96]u8 = undefined;
    const query = try std.fmt.bufPrint(&sql, "SELECT COUNT(*) FROM {s};", .{table});
    const statement = try connection.prepare(query);
    defer statement.deinit();
    if (!(try statement.next())) return error.InvalidDatabase;
    return statement.readInt64(0);
}

fn countInvalidKeys(connection: *dbstore.Connection) !i64 {
    return scalar(connection, "SELECT COUNT(*) FROM join_credentials WHERE typeof(app_key) != 'blob' OR length(app_key) != 16;");
}

fn scalar(connection: *dbstore.Connection, query: []const u8) !i64 {
    const statement = try connection.prepare(query);
    defer statement.deinit();
    if (!(try statement.next())) return error.InvalidDatabase;
    return statement.readInt64(0);
}
