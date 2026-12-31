//! SQLite readers shared by traffic projections.
//! OCaml `lib/lns_rpc/traffic_read.ml`.

const Db = @import("../../../lib/db/lns_storage/db.zig");
const StorageQuery = @import("../../../lib/db/lns_storage/query.zig");
const ApiError = @import("api_error.zig").ApiError;
const Timestamp = @import("timestamp.zig");
const Result = @import("compat").Result;

/// Map any protected storage error to the traffic API's unavailable error.
pub fn query(db: *Db, comptime T: type, result: anyerror!T) Result(T, ApiError) {
    return switch (db.protect(T, result)) {
        .ok => |value| .{ .ok = value },
        .err => .{ .err = .{ .unavailable = .storage_unavailable } },
    };
}

/// Parse a stored SQLite timestamp, aborting the protected storage operation
/// with the same diagnostic as OCaml when the row is malformed.
pub fn timestamp(db: *Db, value: []const u8) error{Db}!i64 {
    return Timestamp.ofSql(value) orelse StorageQuery.storageFail(db, "invalid traffic timestamp");
}

/// Read a nullable column while preserving the database's native NULL check.
pub fn optional(comptime T: type, rows: *const Db.Rows, index: usize, read: anytype) ?T {
    if (rows.isNull(index)) return null;
    return read(rows, index);
}

/// OCaml `Int32.of_float (Float.round value)` (ties away from zero).
pub fn rssi(value: f64) i32 {
    return @intFromFloat(@round(value));
}
