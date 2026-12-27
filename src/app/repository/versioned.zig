//! What functions, workers and workflows share: a row pointing at one of
//! its immutable versions. Rolling back moves the pointer.

const std = @import("std");

const db_mod = @import("../../lib/db.zig");
const Db = db_mod.Db;

pub const TargetError = error{
    NotDeployed,
    VersionNotFound,
    NoPreviousVersion,
};

/// A deployed function, worker or workflow at its current version.
pub const Deployed = struct {
    tenant_id: []const u8,
    name: []const u8,
    version: i64,
    /// The newest version below the current one: where a rollback goes.
    previous: ?i64,
    /// Above `version` after a rollback.
    latest: i64,
    /// When the current version was stored.
    created_at_ms: i64,
    /// The version's manifest, spec or definition.
    document: []const u8,
};

pub const Tables = struct {
    /// The table of pointers, and its column with the current version.
    current: []const u8,
    pointer: []const u8,
    /// The table of versions, its number column and its JSON column.
    versions: []const u8,
    number: []const u8,
    document: []const u8,
};

pub fn Versioned(comptime t: Tables) type {
    const same = "v.tenant_id = c.tenant_id AND v.name = c.name";
    const previous = "(SELECT MAX(v." ++ t.number ++ ") FROM " ++ t.versions ++ " v WHERE " ++ same ++ " AND v." ++ t.number ++ " < c." ++ t.pointer ++ ")";
    return struct {
        /// The version a rollback goes to: `wanted` when it exists, or the
        /// previous version when `wanted` is null.
        pub fn target(db: *Db, tenant_id: []const u8, name: []const u8, wanted: ?i64) !i64 {
            db.lock();
            defer db.unlock();
            const stmt = try db.prepare("SELECT CASE WHEN ?3 IS NULL THEN " ++ previous ++ " ELSE " ++
                "(SELECT v." ++ t.number ++ " FROM " ++ t.versions ++ " v WHERE " ++ same ++ " AND v." ++ t.number ++ " = ?3) END " ++
                "FROM " ++ t.current ++ " c WHERE c.tenant_id = ?1 AND c.name = ?2;");
            defer stmt.deinit();
            try stmt.bindText(1, tenant_id);
            try stmt.bindText(2, name);
            try stmt.bindOptionalInt64(3, wanted);
            switch (stmt.step()) {
                .row => {},
                .done => return error.NotDeployed,
                else => return error.SqliteStepFailed,
            }
            // Versions are positive, and NULL reads as 0.
            const version = stmt.readInt64(0);
            if (version > 0) return version;
            return if (wanted == null) error.NoPreviousVersion else error.VersionNotFound;
        }

        /// Every tenant's rows, by tenant and name. Strings are allocated
        /// in `arena`.
        pub fn deployed(db: *Db, arena: std.mem.Allocator) ![]Deployed {
            db.lock();
            defer db.unlock();
            const stmt = try db.prepare("SELECT c.tenant_id, c.name, c." ++ t.pointer ++ ", COALESCE(" ++ previous ++ ", 0), " ++
                "(SELECT MAX(v." ++ t.number ++ ") FROM " ++ t.versions ++ " v WHERE " ++ same ++ "), a.created_at_ms, a." ++ t.document ++ " " ++
                "FROM " ++ t.current ++ " c JOIN " ++ t.versions ++ " a ON a.tenant_id = c.tenant_id AND a.name = c.name AND a." ++ t.number ++ " = c." ++ t.pointer ++ " " ++
                "ORDER BY c.tenant_id, c.name;");
            defer stmt.deinit();
            var out: std.ArrayList(Deployed) = .empty;
            while (true) switch (stmt.step()) {
                .row => {
                    const before = stmt.readInt64(3);
                    try out.append(arena, .{
                        .tenant_id = try arena.dupe(u8, stmt.readText(0) orelse return error.InvalidDeployment),
                        .name = try arena.dupe(u8, stmt.readText(1) orelse return error.InvalidDeployment),
                        .version = stmt.readInt64(2),
                        .previous = if (before > 0) before else null,
                        .latest = stmt.readInt64(4),
                        .created_at_ms = stmt.readInt64(5),
                        .document = try arena.dupe(u8, stmt.readText(6) orelse return error.InvalidDeployment),
                    });
                },
                .done => return out.items,
                else => return error.SqliteStepFailed,
            };
        }
    };
}
