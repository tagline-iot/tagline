//! `storage` library root (OCaml `Storage`): reusable SQLite plumbing for
//! the LNS — private paths, WAL, migrations, transactions and query helpers.
//! Application schemas and queries stay in their own libraries.

pub const Db = @import("lns_storage/db.zig");
pub const Query = @import("lns_storage/query.zig");
