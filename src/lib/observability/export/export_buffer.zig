//! Pure, bounded, priority-aware FIFO of pending telemetry.
//!
//! Drop policy when the buffer is full: a new item evicts the *oldest* item
//! of the *lowest* priority that is strictly below its own; if there is none,
//! the new item is rejected. So DEBUG records are dropped before INFO, INFO
//! before WARN and WARN before ERROR, and among equal priorities the records
//! already queued are kept. `take` returns items oldest first regardless of
//! priority.
//!
//! Single thread; every operation is O(1) or O(max) and never fails after
//! `init`.
//!
//! Port of lib/observability/export/export_buffer.ml.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Level = @import("../../observability.zig").Level;

pub fn Push(comptime T: type) type {
    return union(enum) {
        accepted,
        /// Accepted after dropping this lower-priority item.
        evicted: T,
        /// Full of items at or above this priority; the new one is dropped.
        rejected,
    };
}

fn rank(level: Level) usize {
    return switch (level) {
        .err => 0,
        .warning => 1,
        .info => 2,
        .debug => 3,
    };
}

/// One FIFO per level, ordered by a global sequence number so that `take`
/// can merge them back into insertion order. Each lane is a ring of
/// `capacity` slots (any lane may hold every item).
pub fn ExportBuffer(comptime T: type) type {
    return struct {
        const Self = @This();
        const Slot = struct { seq: u64, item: T };
        const Lane = struct {
            slots: []Slot,
            head: usize = 0,
            len: usize = 0,

            fn peek(lane: *const Lane) ?*const Slot {
                return if (lane.len == 0) null else &lane.slots[lane.head];
            }

            fn add(lane: *Lane, slot: Slot) void {
                lane.slots[(lane.head + lane.len) % lane.slots.len] = slot;
                lane.len += 1;
            }

            fn pop(lane: *Lane) Slot {
                const slot = lane.slots[lane.head];
                lane.head = (lane.head + 1) % lane.slots.len;
                lane.len -= 1;
                return slot;
            }
        };

        capacity: usize,
        /// Index 0 is Error, 3 is Debug.
        lanes: [4]Lane,
        length: usize = 0,
        next: u64 = 0,

        /// `error.InvalidArgument` for a non-positive capacity.
        pub fn init(gpa: Allocator, capacity: i64) (Allocator.Error || error{InvalidArgument})!Self {
            if (capacity <= 0) return error.InvalidArgument;
            const n: usize = @intCast(capacity);
            var self: Self = .{ .capacity = n, .lanes = undefined };
            var made: usize = 0;
            errdefer for (self.lanes[0..made]) |lane| gpa.free(lane.slots);
            for (&self.lanes) |*lane| {
                lane.* = .{ .slots = try gpa.alloc(Slot, n) };
                made += 1;
            }
            return self;
        }

        pub fn deinit(self: *Self, gpa: Allocator) void {
            for (self.lanes) |lane| gpa.free(lane.slots);
        }

        fn add(self: *Self, lane: usize, item: T) void {
            self.lanes[lane].add(.{ .seq = self.next, .item = item });
            self.next += 1;
        }

        /// The lowest-priority non-empty lane strictly below `lane`, if any.
        fn victim(self: *const Self, lane: usize) ?usize {
            var index: usize = self.lanes.len - 1;
            while (index > lane) : (index -= 1) {
                if (self.lanes[index].len != 0) return index;
            }
            return null;
        }

        pub fn push(self: *Self, priority: Level, item: T) Push(T) {
            const lane = rank(priority);
            if (self.length < self.capacity) {
                self.add(lane, item);
                self.length += 1;
                return .accepted;
            }
            const index = self.victim(lane) orelse return .rejected;
            const dropped = self.lanes[index].pop();
            self.add(lane, item);
            return .{ .evicted = dropped.item };
        }

        /// The lane whose head is oldest.
        fn oldest(self: *const Self) ?usize {
            var best: ?usize = null;
            var best_seq: u64 = 0;
            for (&self.lanes, 0..) |*lane, index| {
                const head = lane.peek() orelse continue;
                if (best == null or head.seq < best_seq) {
                    best = index;
                    best_seq = head.seq;
                }
            }
            return best;
        }

        /// Removes at most `out.len` items into `out` in insertion order and
        /// returns how many.
        pub fn take(self: *Self, out: []T) usize {
            var n: usize = 0;
            while (n < out.len) : (n += 1) {
                const index = self.oldest() orelse break;
                out[n] = self.lanes[index].pop().item;
                self.length -= 1;
            }
            return n;
        }

        /// Removes and returns the oldest item.
        pub fn takeOne(self: *Self) ?T {
            var one: [1]T = undefined;
            return if (self.take(&one) == 1) one[0] else null;
        }

        pub fn len(self: *const Self) usize {
            return self.length;
        }
    };
}

// PORT STATUS
// source: lib/observability/export/export_buffer.ml (+ .mli)
// status: complete
// divergences: `create` → `init(gpa, capacity)` (error.InvalidArgument for
//   Invalid_argument) with four preallocated rings instead of `Queue.t`;
//   `take ~max` fills a caller slice; `clear` → repeated `takeOne`.
