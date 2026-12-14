//! The one connection a debug session talks over (ADR-0013 Debugger core):
//! a WebSocket in a worker thread, or frames on a sandboxed child's socket.
//! Messages are whole Chrome DevTools Protocol JSON texts.

const std = @import("std");

pub const Error = error{ Closed, OutOfMemory };

pub const Channel = struct {
    context: ?*anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Send one message. The text is borrowed for the call.
        send: *const fn (context: ?*anyopaque, message: []const u8) Error!void,
        /// Wait for the next message; the caller frees it with `allocator`.
        receive: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator) Error![]u8,
        /// The next message if one has arrived, without waiting.
        poll: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator) Error!?[]u8,
    };

    pub fn send(self: Channel, message: []const u8) Error!void {
        return self.vtable.send(self.context, message);
    }

    pub fn receive(self: Channel, allocator: std.mem.Allocator) Error![]u8 {
        return self.vtable.receive(self.context, allocator);
    }

    pub fn poll(self: Channel, allocator: std.mem.Allocator) Error!?[]u8 {
        return self.vtable.poll(self.context, allocator);
    }
};

/// A scripted client for tests. Each step is a message the client sends:
/// on `receive` (the session is waiting), or on `poll` (the session is
/// running) for steps marked `running`. A step with `after` waits until the
/// session has sent a message containing that text since the previous
/// step. When the steps run out, the client disconnects.
pub const Script = struct {
    steps: []const Step,
    next: usize = 0,
    /// Everything the session sent, one message per line.
    sent: std.ArrayList(u8) = .empty,
    /// Where the next step's `after` is looked for in `sent`.
    mark: usize = 0,
    /// Set when a step's `after` never appeared.
    failure: ?[]const u8 = null,
    /// Every step may be sent on `poll`, as to a relay that only polls (a
    /// sandbox supervisor). Running out of steps keeps the client
    /// connected.
    polled: bool = false,
    closed: bool = false,
    allocator: std.mem.Allocator,

    pub const Step = struct {
        after: ?[]const u8 = null,
        send: []const u8,
        running: bool = false,
        /// Milliseconds to wait before sending, as a slow client would.
        delay_ms: u32 = 0,
        /// Disconnect instead of sending.
        close: bool = false,
    };

    pub fn init(allocator: std.mem.Allocator, steps: []const Step) Script {
        return .{ .allocator = allocator, .steps = steps };
    }

    pub fn deinit(self: *Script) void {
        self.sent.deinit(self.allocator);
    }

    pub fn channel(self: *Script) Channel {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable = Channel.VTable{ .send = sendFn, .receive = receiveFn, .poll = pollFn };

    fn of(context: ?*anyopaque) *Script {
        return @ptrCast(@alignCast(context.?));
    }

    fn sendFn(context: ?*anyopaque, message: []const u8) Error!void {
        const self = of(context);
        try self.sent.appendSlice(self.allocator, message);
        try self.sent.append(self.allocator, '\n');
    }

    /// Whether the next step may be sent, moving the mark past its `after`.
    fn ready(self: *Script, step: Step) bool {
        const after = step.after orelse return true;
        const at = std.mem.find(u8, self.sent.items[self.mark..], after) orelse return false;
        self.mark += at + after.len;
        return true;
    }

    fn receiveFn(context: ?*anyopaque, allocator: std.mem.Allocator) Error![]u8 {
        const self = of(context);
        if (self.closed or self.next >= self.steps.len) return error.Closed;
        const step = self.steps[self.next];
        if (step.running or !self.ready(step)) {
            // A blocked session would wait forever: the test is wrong.
            self.failure = step.after orelse step.send;
            return error.Closed;
        }
        return self.take(allocator, step);
    }

    fn pollFn(context: ?*anyopaque, allocator: std.mem.Allocator) Error!?[]u8 {
        const self = of(context);
        if (self.closed) return error.Closed;
        if (self.next >= self.steps.len) return null;
        const step = self.steps[self.next];
        if (!(step.running or self.polled) or !self.ready(step)) return null;
        return try self.take(allocator, step);
    }

    fn take(self: *Script, allocator: std.mem.Allocator, step: Step) Error![]u8 {
        self.next += 1;
        if (step.delay_ms > 0) {
            var remaining: std.c.timespec = .{ .sec = @intCast(step.delay_ms / 1000), .nsec = @intCast(@as(u64, step.delay_ms % 1000) * std.time.ns_per_ms) };
            while (std.c.nanosleep(&remaining, &remaining) != 0) {}
        }
        if (step.close) {
            self.closed = true;
            return error.Closed;
        }
        return allocator.dupe(u8, step.send);
    }

    /// The messages sent whose text contains `needle`.
    pub fn count(self: *const Script, needle: []const u8) usize {
        var n: usize = 0;
        var lines = std.mem.splitScalar(u8, self.sent.items, '\n');
        while (lines.next()) |line| {
            if (std.mem.find(u8, line, needle) != null) n += 1;
        }
        return n;
    }

    /// The first message sent containing all of `needles`, or null.
    pub fn find(self: *const Script, needles: []const []const u8) ?[]const u8 {
        var lines = std.mem.splitScalar(u8, self.sent.items, '\n');
        next: while (lines.next()) |line| {
            for (needles) |needle| {
                if (std.mem.find(u8, line, needle) == null) continue :next;
            }
            return line;
        }
        return null;
    }
};
