const sqlite = @import("sqlite3_c");

pub const package_name = "zig-kvstore";
pub const package_version = "0.1.0";

/// The public core handle is introduced in the lifecycle slice.
pub const Store = opaque {};

/// Confirms that the package's SQLite FFI is available without exposing a
/// SQLite handle or making any host runtime part of the core API.
pub fn sqliteVersion() [*:0]const u8 {
    return sqlite.sqlite3_libversion();
}
