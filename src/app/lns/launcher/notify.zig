//! Readiness messages that a child sends to the launcher.
//!
//! On Linux a child sends sd_notify(3) datagrams to NOTIFY_SOCKET. On Windows
//! it writes the same assignments, one per line, to the pipe named by
//! TAGLINE_NOTIFY_HANDLE (ADR-0020 §2.6). Both forms end up in `parse`.
//! Pure; never fails on input.
//!
//! Port of lib/lns_launcher/notify.ml.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Notification = @import("protocol.zig").Notification;

const status_prefix = "STATUS=";

fn parseLine(line: []const u8) ?Notification {
    if (std.mem.eql(u8, line, "READY=1")) return .ready;
    if (std.mem.eql(u8, line, "STOPPING=1")) return .stopping;
    if (std.mem.startsWith(u8, line, status_prefix)) {
        const status = line[status_prefix.len..];
        if (std.unicode.utf8ValidateSlice(status)) return .{ .status = status };
    }
    return null;
}

/// Reads newline-separated assignments in order. `READY=1`, `STOPPING=1`
/// and `STATUS=text` (with `text` valid UTF-8) are kept; any other
/// assignment is ignored. Statuses borrow `payload`.
pub fn parse(arena: Allocator, payload: []const u8) Allocator.Error![]const Notification {
    var out: std.ArrayList(Notification) = .empty;
    var it = std.mem.splitScalar(u8, payload, '\n');
    while (it.next()) |line| if (parseLine(line)) |n| try out.append(arena, n);
    return out.items;
}

/// Splits a byte stream into lines of bounded length.
pub const Lines = struct {
    gpa: Allocator,
    max_line_bytes: usize,
    pending: std.ArrayList(u8) = .empty,
    discarding: bool = false,

    /// `error.InvalidArgument` if `max_line_bytes` is not positive.
    pub fn init(gpa: Allocator, max_line_bytes: i64) error{InvalidArgument}!Lines {
        if (max_line_bytes <= 0) return error.InvalidArgument;
        return .{ .gpa = gpa, .max_line_bytes = @intCast(max_line_bytes) };
    }

    pub fn deinit(self: *Lines) void {
        self.pending.deinit(self.gpa);
    }

    /// Appends `part` to the pending line, or switches to discarding when it
    /// would exceed the bound.
    fn append(self: *Lines, part: []const u8) Allocator.Error!void {
        if (self.discarding) return;
        if (self.pending.items.len + part.len > self.max_line_bytes) {
            self.pending.clearRetainingCapacity();
            self.discarding = true;
        } else try self.pending.appendSlice(self.gpa, part);
    }

    /// Appends `chunk` and returns the lines it completed, in order, without
    /// their '\n', copied into `arena`. A line longer than `max_line_bytes`
    /// is dropped whole, up to and including its newline. An unfinished line
    /// at end of stream is never returned.
    pub fn feed(self: *Lines, arena: Allocator, chunk: []const u8) Allocator.Error![]const []const u8 {
        var lines: std.ArrayList([]const u8) = .empty;
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, chunk, start, '\n')) |newline| {
            try self.append(chunk[start..newline]);
            if (!self.discarding) try lines.append(arena, try arena.dupe(u8, self.pending.items));
            self.pending.clearRetainingCapacity();
            self.discarding = false;
            start = newline + 1;
        }
        try self.append(chunk[start..]);
        return lines.items;
    }
};

// PORT STATUS
// source: lib/lns_launcher/notify.ml (+ .mli)
// status: complete
// divergences: Lines.create → Lines.init(gpa, n) with deinit; Invalid_argument
//   → error.InvalidArgument; results go to a caller arena.
