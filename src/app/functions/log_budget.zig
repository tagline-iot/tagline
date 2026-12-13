//! A per-tenant budget of function log bytes per window (ADR-0012
//! Structured logs). It keeps one tenant's logging from flooding the
//! server log. Lines past the budget are counted, not written. The first
//! line allowed in a later window reports how many were dropped. Safe to
//! call from any thread.

const std = @import("std");

pub const LogBudget = struct {
    allocator: std.mem.Allocator,
    bytes_per_window: usize,
    window_ms: i64 = 60_000,
    mutex: std.atomic.Mutex = .unlocked,
    tenants: std.StringHashMapUnmanaged(State) = .empty,

    const State = struct {
        window_start_ms: i64,
        used: usize = 0,
        dropped: u64 = 0,
    };

    pub const Decision = struct {
        allowed: bool,
        /// Lines dropped in earlier windows, to report before this line.
        /// Zero unless `allowed`.
        dropped_before: u64 = 0,
    };

    pub fn init(allocator: std.mem.Allocator, bytes_per_window: usize) LogBudget {
        return .{ .allocator = allocator, .bytes_per_window = bytes_per_window };
    }

    pub fn deinit(self: *LogBudget) void {
        var keys = self.tenants.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.tenants.deinit(self.allocator);
    }

    /// Charge `bytes` to `tenant` at `now_ms`.
    pub fn take(self: *LogBudget, tenant: []const u8, bytes: usize, now_ms: i64) Decision {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();

        const state = self.stateFor(tenant, now_ms) orelse return .{ .allowed = true };
        var dropped_before: u64 = 0;
        if (now_ms - state.window_start_ms >= self.window_ms) {
            dropped_before = state.dropped;
            state.* = .{ .window_start_ms = now_ms };
        }
        if (state.used + bytes > self.bytes_per_window) {
            // Keep earlier drops for the next line that gets through.
            state.dropped += dropped_before + 1;
            return .{ .allowed = false };
        }
        state.used += bytes;
        return .{ .allowed = true, .dropped_before = dropped_before };
    }

    /// The tenant's state, created on first use; null when out of memory,
    /// in which case the line is allowed rather than lost.
    fn stateFor(self: *LogBudget, tenant: []const u8, now_ms: i64) ?*State {
        if (self.tenants.getPtr(tenant)) |state| return state;
        const key = self.allocator.dupe(u8, tenant) catch return null;
        self.tenants.put(self.allocator, key, .{ .window_start_ms = now_ms }) catch {
            self.allocator.free(key);
            return null;
        };
        return self.tenants.getPtr(tenant);
    }
};

test "log budget drops lines past the window's bytes and reports them once" {
    var budget = LogBudget.init(std.testing.allocator, 100);
    defer budget.deinit();
    try std.testing.expectEqual(LogBudget.Decision{ .allowed = true }, budget.take("acme", 60, 0));
    try std.testing.expectEqual(LogBudget.Decision{ .allowed = false }, budget.take("acme", 60, 10));
    try std.testing.expectEqual(LogBudget.Decision{ .allowed = false }, budget.take("acme", 50, 20));
    // Another tenant has its own budget.
    try std.testing.expectEqual(LogBudget.Decision{ .allowed = true }, budget.take("other", 90, 20));
    // A new window: the two drops are reported with the first line through.
    try std.testing.expectEqual(LogBudget.Decision{ .allowed = true, .dropped_before = 2 }, budget.take("acme", 10, 60_000));
    try std.testing.expectEqual(LogBudget.Decision{ .allowed = true }, budget.take("acme", 10, 60_001));
    // A line larger than the whole budget is dropped, and drops carry over.
    try std.testing.expectEqual(LogBudget.Decision{ .allowed = false }, budget.take("acme", 500, 120_000));
    try std.testing.expectEqual(LogBudget.Decision{ .allowed = true, .dropped_before = 1 }, budget.take("acme", 5, 180_000));
}
