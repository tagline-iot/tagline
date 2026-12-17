//! Port of lib/eio_actor/dead_letters.ml: a bounded dead-letter sink
//! (ADR-0004 §4, §19). Keeps the newest `capacity` entries in a ring.
//!
//! An entry carries the payload only as the recipient's optional `describe`
//! text, copied into the entry (truncated to `max_message`). The sink does
//! not log. Single thread; operations never yield.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Cause = enum {
    /// Sent to an incarnation that is no longer running or current.
    stopped_recipient,
    /// Removed from the mailbox when the incarnation ended.
    discarded,
    /// Discarded at capacity under `drop_newest`.
    dropped_newest,
    /// Evicted at capacity under `drop_oldest`.
    dropped_oldest,

    /// `pp_cause`.
    pub fn text(self: Cause) []const u8 {
        return switch (self) {
            .stopped_recipient => "stopped-recipient",
            .discarded => "discarded",
            .dropped_newest => "dropped-newest",
            .dropped_oldest => "dropped-oldest",
        };
    }
};

/// Longest `describe` text kept per entry; longer text is truncated.
pub const max_message = 128;
/// Longest recipient id kept per entry.
pub const max_recipient = 96;

pub const Entry = struct {
    recipient_buf: [max_recipient]u8 = undefined,
    recipient_len: u8 = 0,
    generation: u64,
    cause: Cause,
    message_buf: [max_message]u8 = undefined,
    message_len: ?u8 = null,

    pub fn init(recipient_id: []const u8, generation: u64, cause: Cause, text: ?[]const u8) Entry {
        var e: Entry = .{ .generation = generation, .cause = cause };
        const r = recipient_id[0..@min(recipient_id.len, max_recipient)];
        @memcpy(e.recipient_buf[0..r.len], r);
        e.recipient_len = @intCast(r.len);
        if (text) |m| {
            const n = @min(m.len, max_message);
            @memcpy(e.message_buf[0..n], m[0..n]);
            e.message_len = @intCast(n);
        }
        return e;
    }

    /// `Actor_ref.id` of the intended recipient.
    pub fn recipient(self: *const Entry) []const u8 {
        return self.recipient_buf[0..self.recipient_len];
    }

    /// `describe msg`, if the recipient was spawned with `describe`.
    pub fn message(self: *const Entry) ?[]const u8 {
        const n = self.message_len orelse return null;
        return self.message_buf[0..n];
    }
};

const Self = @This();

ring: []Entry,
next: usize = 0,
len: usize = 0,
total_count: u64 = 0,
overwritten_count: u64 = 0,

/// An empty sink keeping at most `capacity` entries.
/// `error.InvalidArgument` if `capacity == 0`.
pub fn init(gpa: Allocator, max_entries: usize) (Allocator.Error || error{InvalidArgument})!Self {
    if (max_entries == 0) return error.InvalidArgument;
    return .{ .ring = try gpa.alloc(Entry, max_entries) };
}

pub fn deinit(self: *Self, gpa: Allocator) void {
    gpa.free(self.ring);
    self.* = undefined;
}

pub fn capacity(self: *const Self) usize {
    return self.ring.len;
}

/// Adds an entry, overwriting the oldest one when the sink is full.
pub fn record(self: *Self, entry: Entry) void {
    if (self.len == self.ring.len) self.overwritten_count += 1 else self.len += 1;
    self.ring[self.next] = entry;
    self.next = (self.next + 1) % self.ring.len;
    self.total_count += 1;
}

/// The i-th retained entry, oldest first (`entries`).
pub fn get(self: *const Self, i: usize) *const Entry {
    std.debug.assert(i < self.len);
    const first = (self.next + self.ring.len - self.len) % self.ring.len;
    return &self.ring[(first + i) % self.ring.len];
}

/// Number of retained entries; at most `capacity`.
pub fn length(self: *const Self) usize {
    return self.len;
}

/// Entries recorded since creation, including overwritten ones.
pub fn total(self: *const Self) u64 {
    return self.total_count;
}

/// Entries lost because the sink was full.
pub fn overwritten(self: *const Self) u64 {
    return self.overwritten_count;
}

/// Removes the retained entries; the counters are kept.
pub fn clear(self: *Self) void {
    self.len = 0;
    self.next = 0;
}

// PORT STATUS
// source: lib/eio_actor/dead_letters.ml
// status: complete
// deviations: `entries` list → `length` + `get(i)`; entry strings are copied
//   into fixed buffers (recipient ≤ 96 bytes, message ≤ 128 bytes, truncated)
//   so the sink never allocates after init; generation is u64.
