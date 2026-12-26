//! Shared fixtures for the lns_join tests (OCaml `with_path`, `with_db`,
//! `with_sql`, `check` and `ok`).

const std = @import("std");
const testing = std.testing;
const Db = @import("../../../../lib/db/lns_storage.zig").Db;
const Commissioning = @import("../commissioning.zig");
const store_support = @import("../../store/test/support.zig");

pub const check = store_support.check;
pub const ok = store_support.ok;
pub const cells = store_support.cells;
const schema = @import("../schema.zig");

/// A fresh private directory holding `join.db`, removed with its SQLite
/// sidecars by `deinit`.
pub const TempPath = struct {
    dir_buf: [128]u8 = undefined,
    path_buf: [160]u8 = undefined,
    dir: [:0]const u8 = "",
    path: [:0]const u8 = "",

    pub fn init(self: *TempPath, label: []const u8) !void {
        var ts: std.c.timespec = undefined;
        _ = std.c.clock_gettime(.REALTIME, &ts);
        self.dir = try std.fmt.bufPrintSentinel(&self.dir_buf, "/tmp/join-{s}-{d}-{d}", .{ label, std.c.getpid(), ts.nsec }, 0);
        if (std.c.mkdir(self.dir.ptr, 0o700) != 0) return error.MkdirFailed;
        self.path = try std.fmt.bufPrintSentinel(&self.path_buf, "{s}/join.db", .{self.dir}, 0);
    }

    pub fn deinit(self: *TempPath) void {
        var buf: [192]u8 = undefined;
        for ([_][]const u8{ "", "-wal", "-shm", "-journal" }) |suffix| {
            const p = std.fmt.bufPrintSentinel(&buf, "{s}{s}", .{ self.path, suffix }, 0) catch unreachable;
            _ = std.c.unlink(p.ptr);
        }
        _ = std.c.rmdir(self.dir.ptr);
    }
};

/// OCaml `with_db`: the commissioning connection.
pub fn openDb(path: []const u8) !Db {
    return switch (Commissioning.openDb(testing.allocator, path)) {
        .ok => |db| db,
        .err => error.OpenFailed,
    };
}

/// OCaml `with_sql`: a raw fixture connection with the join migrations.
pub fn openSql(path: []const u8) !Db {
    return switch (Db.open(testing.allocator, path, &schema.migrations)) {
        .ok => |db| db,
        .err => error.OpenFailed,
    };
}

/// Structural equality of commissioning errors (OCaml `=`).
pub fn errorEql(a: Commissioning.Error, b: Commissioning.Error) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .invalid_argument => |x| std.mem.eql(u8, x.field, b.invalid_argument.field) and std.mem.eql(u8, x.reason, b.invalid_argument.reason),
        .conflict => |x| std.mem.eql(u8, x, b.conflict),
        .resource_in_use => |ids| ids.len == b.resource_in_use.len and for (ids, b.resource_in_use) |x, y| {
            if (!std.mem.eql(u8, x, y)) break false;
        } else true,
        else => true,
    };
}

pub fn isErr(result: anytype, expected: Commissioning.Error) bool {
    return result == .err and errorEql(result.err, expected);
}

pub fn credentialEql(a: Commissioning.Credential, b: Commissioning.Credential) bool {
    const states_equal = switch (a.state) {
        .prepared => b.state == .prepared,
        .active => |x| b.state == .active and b.state.active.activated_at == x.activated_at,
    };
    return a.tenant_id.eql(b.tenant_id) and a.dev_eui.eql(b.dev_eui) and a.join_eui.eql(b.join_eui) and
        std.mem.eql(u8, a.credential_ref, b.credential_ref) and a.created_at == b.created_at and states_equal;
}

pub fn isCredential(result: anytype, expected: Commissioning.Credential) bool {
    return result == .ok and credentialEql(result.ok, expected);
}
