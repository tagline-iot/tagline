const dbstore = @import("dbstore");
const logger = @import("../logger.zig");

/// Open a file-backed database whose failed statements are logged through
/// the application logger.
pub fn create(allocator: @import("std").mem.Allocator, path: []const u8) !*dbstore.Db {
    return dbstore.createWithOptions(allocator, path, .{ .on_exec_error = logExecError });
}

fn logExecError(message: []const u8) void {
    logger.err("storage", "sqlite_exec_failed", "sqlite exec failed", .{ .error_message = message });
}
