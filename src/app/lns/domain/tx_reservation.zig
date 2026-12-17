//! Bounded transmit reservations for one gateway.
//!
//! Port of lib/lns_domain/tx_reservation.ml. The OCaml set is an immutable
//! list; here it is a **mutable** set whose storage is allocated once for
//! `capacity`, so `reserve`/`release`/`prune` never allocate. Use `clone`
//! where the OCaml code keeps using an older value.

const std = @import("std");
const Allocator = std.mem.Allocator;
const TenantId = @import("tenant_id.zig").TenantId;
const Result = @import("../../../lib/result.zig").Result;

pub const Tag = struct {
    tenant: TenantId,
    attempt: i64,

    pub fn eql(a: Tag, b: Tag) bool {
        return a.tenant.eql(b.tenant) and a.attempt == b.attempt;
    }
};

/// Half-open interval on the caller's shared monotonic timeline.
pub const Interval = struct {
    start: i64,
    stop: i64,
    tag: Tag,

    pub fn eql(a: Interval, b: Interval) bool {
        return a.start == b.start and a.stop == b.stop and a.tag.eql(b.tag);
    }
};

pub const Error = union(enum) {
    invalid_interval,
    overlap: Tag,
    duplicate_tag,
    full,

    pub fn eql(a: Error, b: Error) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .overlap => |tag| tag.eql(b.overlap),
            else => true,
        };
    }
};

const TxReservation = @This();

/// Oldest first. The OCaml list is newest first, so searches run backwards.
intervals: []Interval,
len: usize,

/// A non-positive capacity (OCaml `Invalid_argument`) is
/// `error.InvalidArgument`.
pub fn empty(gpa: Allocator, capacity: i64) (Allocator.Error || error{InvalidArgument})!TxReservation {
    if (capacity <= 0) return error.InvalidArgument;
    return .{ .intervals = try gpa.alloc(Interval, @intCast(capacity)), .len = 0 };
}

pub fn deinit(self: *TxReservation, gpa: Allocator) void {
    gpa.free(self.intervals);
    self.* = undefined;
}

pub fn clone(self: *const TxReservation, gpa: Allocator) Allocator.Error!TxReservation {
    const intervals = try gpa.alloc(Interval, self.intervals.len);
    @memcpy(intervals[0..self.len], self.intervals[0..self.len]);
    return .{ .intervals = intervals, .len = self.len };
}

/// The reservations, in unspecified order.
pub fn toList(self: *const TxReservation) []const Interval {
    return self.intervals[0..self.len];
}

/// Rejects empty or inverted intervals, overlaps (with a conflicting tag),
/// and reuse of a tag for a second interval. On error the set is unchanged.
pub fn reserve(self: *TxReservation, interval: Interval) ?Error {
    if (interval.start >= interval.stop) return .invalid_interval;
    var index = self.len;
    while (index > 0) {
        index -= 1;
        const existing = self.intervals[index];
        if (interval.start < existing.stop and existing.start < interval.stop) return .{ .overlap = existing.tag };
    }
    for (self.toList()) |existing| if (existing.tag.eql(interval.tag)) return .duplicate_tag;
    if (self.len >= self.intervals.len) return .full;
    self.intervals[self.len] = interval;
    self.len += 1;
    return null;
}

fn filter(self: *TxReservation, context: anytype, comptime keep: fn (@TypeOf(context), Interval) bool) void {
    var kept: usize = 0;
    for (self.intervals[0..self.len]) |interval| {
        if (keep(context, interval)) {
            self.intervals[kept] = interval;
            kept += 1;
        }
    }
    self.len = kept;
}

/// Removes the reservation with the given tenant and attempt, if present.
pub fn release(self: *TxReservation, tag: Tag) void {
    self.filter(tag, struct {
        fn keep(released: Tag, interval: Interval) bool {
            return !interval.tag.eql(released);
        }
    }.keep);
}

/// Removes intervals ending at or before `before`.
pub fn prune(self: *TxReservation, before: i64) void {
    self.filter(before, struct {
        fn keep(limit: i64, interval: Interval) bool {
            return interval.stop > limit;
        }
    }.keep);
}

/// Finds the first start at or after `not_before` whose half-open interval
/// of length `duration` is disjoint from all reservations. This is a
/// timeline query independent of tag uniqueness and capacity. Returns null
/// for a non-positive duration or if the first possible stop exceeds
/// `Int64.max_int`.
pub fn earliestFit(self: *const TxReservation, not_before: i64, duration: i64) ?i64 {
    if (duration <= 0) return null;
    const latest_start = std.math.maxInt(i64) - duration;
    // Reservations are disjoint, so every start before the end of an
    // overlapping one also overlaps it: jump to its end until none overlaps.
    // This visits the same forced starts as the OCaml sorted scan and stops
    // at the same first fit, without sorting a copy.
    var start = not_before;
    outer: while (true) {
        if (start > latest_start) return null;
        for (self.toList()) |interval| {
            if (interval.stop > start and start + duration > interval.start) {
                start = interval.stop;
                continue :outer;
            }
        }
        return start;
    }
}

/// Rebuilds a set by validating each reservation against earlier entries.
/// A non-positive capacity is `error.InvalidArgument`. On a validation
/// error, returns it and allocates nothing.
pub fn ofList(gpa: Allocator, capacity: i64, intervals: []const Interval) (Allocator.Error || error{InvalidArgument})!Result(TxReservation, Error) {
    var self = try empty(gpa, capacity);
    for (intervals) |interval| {
        if (self.reserve(interval)) |err| {
            self.deinit(gpa);
            return .{ .err = err };
        }
    }
    return .{ .ok = self };
}

// PORT STATUS
// source: lib/lns_domain/tx_reservation.ml (+ .mli)
// status: complete
// divergences: mutable set with preallocated storage and `clone` (see the
//   module doc); `reserve` returns `?Error`; `earliest_fit` scans without
//   sorting; `Invalid_argument` → `error.InvalidArgument`.
