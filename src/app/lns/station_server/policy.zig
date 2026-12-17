//! Pure decisions for the Station data connection.
//!
//! Port of lib/basic_station_server/policy.ml. `Routes` and `Pending` are
//! persistent maps in OCaml; here they are **mutable** containers owned by
//! the listener and by each connection (`install`/`add`/`take` update in
//! place). `Pending` keeps its storage preallocated to its capacity and
//! iterates in signed key order, like `Map.Make (Int64)`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Bs = @import("../../../lib/lorawan/basic_station.zig");

pub const Phase = enum { await_version, active };
pub const Decision = enum { configure, deliver, unexpected_message, unsupported_version };

pub fn receive(phase: Phase, message: Bs.Incoming) Decision {
    return switch (message) {
        .version => |v| switch (phase) {
            .await_version => if (v.protocol == 2) .configure else .unsupported_version,
            .active => .unexpected_message,
        },
        .updf, .jreq, .propdf, .dntxed, .timesync_request => switch (phase) {
            .await_version => .unexpected_message,
            .active => .deliver,
        },
    };
}

/// The active connection per router EUI.
pub fn Routes(comptime V: type) type {
    return struct {
        entries: std.AutoHashMapUnmanaged(u64, V) = .empty,

        const Self = @This();

        pub const empty: Self = .{};

        pub fn deinit(self: *Self, gpa: Allocator) void {
            self.entries.deinit(gpa);
        }

        pub fn find(self: *const Self, router: u64) ?V {
            return self.entries.get(router);
        }

        /// `exists`: whether `pred(context, router, value)` holds for an entry.
        pub fn exists(self: *const Self, context: anytype, comptime pred: fn (@TypeOf(context), u64, V) bool) bool {
            var it = self.entries.iterator();
            while (it.next()) |entry| if (pred(context, entry.key_ptr.*, entry.value_ptr.*)) return true;
            return false;
        }

        /// Installs `conn` and returns the connection it replaced.
        pub fn install(self: *Self, gpa: Allocator, router: u64, conn: V) Allocator.Error!?V {
            const slot = try self.entries.getOrPut(gpa, router);
            const old: ?V = if (slot.found_existing) slot.value_ptr.* else null;
            slot.value_ptr.* = conn;
            return old;
        }

        /// Removes the route only while it still names `conn`.
        pub fn removeCurrent(self: *Self, router: u64, conn: V, comptime equal: fn (V, V) bool) void {
            const current = self.entries.get(router) orelse return;
            if (equal(current, conn)) _ = self.entries.remove(router);
        }
    };
}

/// Outstanding downlinks of one connection, keyed by `diid`.
pub fn Pending(comptime V: type) type {
    return struct {
        keys: []i64,
        values: []V,
        len: usize,

        const Self = @This();
        pub const Error = error{ Full, Duplicate };

        /// A non-positive capacity (OCaml `Invalid_argument`) is
        /// `error.InvalidArgument`.
        pub fn empty(gpa: Allocator, capacity: i64) (Allocator.Error || error{InvalidArgument})!Self {
            if (capacity <= 0) return error.InvalidArgument;
            const n: usize = @intCast(capacity);
            const keys = try gpa.alloc(i64, n);
            errdefer gpa.free(keys);
            return .{ .keys = keys, .values = try gpa.alloc(V, n), .len = 0 };
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            gpa.free(self.keys);
            gpa.free(self.values);
            self.* = undefined;
        }

        fn search(self: *const Self, id: i64) struct { found: bool, index: usize } {
            var lo: usize = 0;
            var hi = self.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (self.keys[mid] < id) lo = mid + 1 else hi = mid;
            }
            return .{ .found = lo < self.len and self.keys[lo] == id, .index = lo };
        }

        pub fn add(self: *Self, id: i64, value: V) Error!void {
            const at = self.search(id);
            if (at.found) return error.Duplicate;
            if (self.len >= self.keys.len) return error.Full;
            std.mem.copyBackwards(i64, self.keys[at.index + 1 .. self.len + 1], self.keys[at.index..self.len]);
            std.mem.copyBackwards(V, self.values[at.index + 1 .. self.len + 1], self.values[at.index..self.len]);
            self.keys[at.index] = id;
            self.values[at.index] = value;
            self.len += 1;
        }

        pub fn find(self: *const Self, id: i64) ?V {
            const at = self.search(id);
            return if (at.found) self.values[at.index] else null;
        }

        /// Removes and returns the entry for `id`.
        pub fn take(self: *Self, id: i64) ?V {
            const at = self.search(id);
            if (!at.found) return null;
            const value = self.values[at.index];
            std.mem.copyForwards(i64, self.keys[at.index .. self.len - 1], self.keys[at.index + 1 .. self.len]);
            std.mem.copyForwards(V, self.values[at.index .. self.len - 1], self.values[at.index + 1 .. self.len]);
            self.len -= 1;
            return value;
        }

        /// Keeps the entries for which `keep(context, id, value)` holds.
        pub fn filter(self: *Self, context: anytype, comptime keep: fn (@TypeOf(context), i64, V) bool) void {
            var kept: usize = 0;
            for (0..self.len) |i| {
                if (keep(context, self.keys[i], self.values[i])) {
                    self.keys[kept] = self.keys[i];
                    self.values[kept] = self.values[i];
                    kept += 1;
                }
            }
            self.len = kept;
        }

        /// Entries in ascending signed `diid` order.
        pub fn ids(self: *const Self) []const i64 {
            return self.keys[0..self.len];
        }

        pub fn items(self: *const Self) []const V {
            return self.values[0..self.len];
        }
    };
}

// PORT STATUS
// source: lib/basic_station_server/policy.ml (+ .mli)
// status: complete
// divergences: `Routes`/`Pending` are mutable (see the module doc); router
//   keys are `u64` EUIs; `iter` → `ids`/`items` slices; closures → context
//   plus comptime function; `Invalid_argument` → `error.InvalidArgument`.
