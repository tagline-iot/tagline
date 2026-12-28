//! Frames between the supervisor and a sandbox process, over a stream
//! socket. A frame is a little-endian u32 length, then a kind byte, then
//! the body. Bodies are sequences of fields: integers (i64), single bytes,
//! and length-prefixed byte strings. Everything a sandbox sends is
//! untrusted: readers bound every length and reject trailing bytes.

const std = @import("std");
const linux = std.os.linux;
const uv = @import("uv");
const host_mod = @import("../host.zig");
const runtime = @import("../runtime.zig");

pub const max_frame_bytes: usize = 16 * 1024 * 1024;

pub const Kind = enum(u8) {
    /// Supervisor to sandbox: run an invocation.
    invoke = 1,
    /// Supervisor to sandbox: the answer to a call.
    reply = 2,
    /// Sandbox to supervisor: confinement is in place.
    ready = 3,
    /// Supervisor to sandbox: a debugger client's message (ADR-0013); the
    /// body is the message.
    debug_message = 4,
    /// Supervisor to sandbox: the debugger client left.
    debug_close = 5,
    /// Sandbox to supervisor: a host call.
    call = 10,
    /// Sandbox to supervisor: a log line (level, message, fields JSON or empty).
    log = 11,
    /// Sandbox to supervisor: the invocation finished.
    done = 12,
    /// Sandbox to supervisor: a message for the debugger client; the body
    /// is the message, relayed unread.
    debug_out = 13,
    /// Sandbox to supervisor: the run stopped for the debugger (1) or goes
    /// on (0), so the kill timer stops while it waits.
    debug_hold = 14,
};

pub const Op = enum(u8) {
    kv_get = 1,
    kv_put,
    kv_delete,
    kv_increment,
    kv_scan,
    publish,
    begin,
    commit,
    rollback,
    doc_get,
    doc_write,
    doc_query,
    secret_get,
    key_set,
    stream_token,
    doc_get_many,
    workflow_start,
};

pub const DecodeError = error{Malformed};

pub const Writer = struct {
    allocator: std.mem.Allocator,
    list: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, kind: Kind) error{OutOfMemory}!Writer {
        var self = Writer{ .allocator = allocator };
        try self.list.appendSlice(allocator, &[_]u8{ 0, 0, 0, 0, @backingInt(kind) });
        return self;
    }

    pub fn deinit(self: *Writer) void {
        self.list.deinit(self.allocator);
    }

    /// Bytes as they are, as the rest of the body.
    pub fn raw(self: *Writer, value: []const u8) error{OutOfMemory}!void {
        try self.list.appendSlice(self.allocator, value);
    }

    pub fn byte(self: *Writer, value: u8) error{OutOfMemory}!void {
        try self.list.append(self.allocator, value);
    }

    pub fn int(self: *Writer, value: i64) error{OutOfMemory}!void {
        var buffer: [8]u8 = undefined;
        std.mem.writeInt(i64, &buffer, value, .little);
        try self.list.appendSlice(self.allocator, &buffer);
    }

    pub fn bytes(self: *Writer, value: []const u8) error{OutOfMemory}!void {
        var buffer: [4]u8 = undefined;
        std.mem.writeInt(u32, &buffer, @intCast(value.len), .little);
        try self.list.appendSlice(self.allocator, &buffer);
        try self.list.appendSlice(self.allocator, value);
    }

    pub fn optionalBytes(self: *Writer, value: ?[]const u8) error{OutOfMemory}!void {
        try self.byte(@intFromBool(value != null));
        if (value) |data| try self.bytes(data);
    }

    pub fn optionalInt(self: *Writer, value: ?i64) error{OutOfMemory}!void {
        try self.byte(@intFromBool(value != null));
        if (value) |number| try self.int(number);
    }

    /// The finished frame; valid until the writer changes.
    pub fn frame(self: *Writer) []const u8 {
        std.mem.writeInt(u32, self.list.items[0..4], @intCast(self.list.items.len - 4), .little);
        return self.list.items;
    }
};

pub const Reader = struct {
    data: []const u8,
    position: usize = 0,

    fn take(self: *Reader, count: usize) DecodeError![]const u8 {
        if (self.data.len - self.position < count) return error.Malformed;
        defer self.position += count;
        return self.data[self.position..][0..count];
    }

    pub fn byte(self: *Reader) DecodeError!u8 {
        return (try self.take(1))[0];
    }

    pub fn boolean(self: *Reader) DecodeError!bool {
        return switch (try self.byte()) {
            0 => false,
            1 => true,
            else => error.Malformed,
        };
    }

    pub fn int(self: *Reader) DecodeError!i64 {
        return std.mem.readInt(i64, (try self.take(8))[0..8], .little);
    }

    pub fn unsigned(self: *Reader, comptime T: type) DecodeError!T {
        return std.math.cast(T, try self.int()) orelse error.Malformed;
    }

    pub fn bytes(self: *Reader) DecodeError![]const u8 {
        const len = std.mem.readInt(u32, (try self.take(4))[0..4], .little);
        return self.take(len);
    }

    pub fn optionalBytes(self: *Reader) DecodeError!?[]const u8 {
        return if (try self.boolean()) try self.bytes() else null;
    }

    pub fn optionalInt(self: *Reader) DecodeError!?i64 {
        return if (try self.boolean()) try self.int() else null;
    }

    pub fn end(self: *Reader) DecodeError!void {
        if (self.position != self.data.len) return error.Malformed;
    }
};

// --- structs -----------------------------------------------------------------------

/// Encode a struct of integers, optional integers, bools and nested such
/// structs, in field order.
pub fn writeStruct(w: *Writer, value: anytype) error{OutOfMemory}!void {
    inline for (comptime std.meta.fieldNames(@TypeOf(value))) |name| {
        const item = @field(value, name);
        switch (@typeInfo(@TypeOf(item))) {
            .int => try w.int(@intCast(item)),
            .bool => try w.byte(@intFromBool(item)),
            .optional => try w.optionalInt(if (item) |number| @intCast(number) else null),
            .@"struct" => try writeStruct(w, item),
            else => @compileError("unsupported field " ++ name),
        }
    }
}

pub fn readStruct(comptime T: type, r: *Reader) DecodeError!T {
    var value: T = undefined;
    inline for (comptime std.meta.fieldNames(T)) |name| {
        const Field = @FieldType(T, name);
        @field(value, name) = switch (@typeInfo(Field)) {
            .int => try r.unsigned(Field),
            .bool => try r.boolean(),
            .optional => |optional| if (try r.optionalInt()) |number| std.math.cast(optional.child, number) orelse return error.Malformed else null,
            .@"struct" => try readStruct(Field, r),
            else => @compileError("unsupported field " ++ name),
        };
    }
    return value;
}

// --- host errors ---------------------------------------------------------------------

/// Host error names in a fixed order, so the code of an error is the same in
/// the supervisor and in the child, which are separate compilations: the
/// order `@typeInfo` gives follows the compilation's global error numbering.
const host_errors = blk: {
    const declared = @typeInfo(host_mod.Error).error_set.error_names.?;
    var names: [declared.len][]const u8 = undefined;
    for (declared, 0..) |name, index| names[index] = name;
    @setEvalBranchQuota(100_000);
    std.mem.sortUnstable([]const u8, &names, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    const sorted = names;
    break :blk sorted;
};

comptime {
    if (host_errors.len > 255) @compileError("host error codes must fit in a byte");
}

pub fn errorCode(err: host_mod.Error) u8 {
    inline for (host_errors, 0..) |name, index| {
        if (err == @field(host_mod.Error, name)) return @intCast(index + 1);
    }
    unreachable;
}

pub fn errorFromCode(code: u8) ?host_mod.Error {
    inline for (host_errors, 0..) |name, index| {
        if (code == index + 1) return @field(host_mod.Error, name);
    }
    return null;
}

/// The enum value whose integer is `code`, if any.
pub fn decodeEnum(comptime E: type, code: u8) ?E {
    inline for (comptime std.meta.tags(E)) |tag| {
        if (code == @backingInt(tag)) return tag;
    }
    return null;
}

pub fn failureCode(kind: ?runtime.FailureKind) u8 {
    const value = kind orelse return 0;
    return @as(u8, @backingInt(value)) + 1;
}

pub fn failureFromCode(code: u8) DecodeError!?runtime.FailureKind {
    if (code == 0) return null;
    return decodeEnum(runtime.FailureKind, code - 1) orelse error.Malformed;
}

// --- I/O -------------------------------------------------------------------------------

pub const IoError = error{ EndOfStream, Timeout, FrameTooLarge, Io, OutOfMemory };

/// The sandbox's write. On a debug sandbox's non-blocking socket, a full
/// buffer is waited out with short sleeps: the sandbox may not `poll`.
pub fn writeAll(fd: linux.fd_t, data: []const u8) IoError!void {
    var written: usize = 0;
    var waits: u5 = 0;
    while (written < data.len) {
        const rc = linux.write(fd, data[written..].ptr, data.len - written);
        switch (linux.errno(rc)) {
            .SUCCESS => written += rc,
            .INTR => continue,
            .AGAIN => backOff(&waits),
            else => return error.Io,
        }
    }
}

/// Sleep before trying a non-blocking socket again: 0.2 ms at first,
/// doubling to 5 ms, so a sandbox paused in a debugger stays nearly idle.
fn backOff(waits: *u5) void {
    const ns = @min(@as(u64, 200 * std.time.ns_per_us) << @min(waits.*, 5), 5 * std.time.ns_per_ms);
    if (waits.* < 31) waits.* += 1;
    var remaining: linux.timespec = .{ .sec = 0, .nsec = @intCast(ns) };
    _ = linux.nanosleep(&remaining, null);
}

/// A frame if one has started to arrive on a non-blocking socket, without
/// waiting otherwise; the sandbox's way to look for debugger messages.
pub fn tryReadFrame(allocator: std.mem.Allocator, fd: linux.fd_t) IoError!?Frame {
    var header: [5]u8 = undefined;
    const rc = linux.read(fd, &header, header.len);
    switch (linux.errno(rc)) {
        .SUCCESS => if (rc == 0) return error.EndOfStream,
        .INTR, .AGAIN => return null,
        else => return error.Io,
    }
    if (rc < header.len) try readExact(fd, header[rc..], null);
    return try readBody(allocator, fd, header, null);
}

/// Whether `fd` has something to read within `timeout_ms`. Supervisor only.
pub fn readable(fd: linux.fd_t, timeout_ms: i32) IoError!bool {
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    const rc = linux.poll(&fds, 1, timeout_ms);
    return switch (linux.errno(rc)) {
        .SUCCESS => rc > 0,
        .INTR => false,
        else => error.Io,
    };
}

/// The supervisor's write: the socket is non-blocking, a dead peer is an
/// error rather than SIGPIPE, and a peer that stops reading cannot hold
/// the caller past the deadline.
pub fn sendAll(fd: linux.fd_t, data: []const u8, deadline_ns: u64) IoError!void {
    var written: usize = 0;
    while (written < data.len) {
        written += uv.os_socket.sendNow(fd, data[written..]) catch |err| switch (err) {
            error.Interrupted => continue,
            error.WouldBlock => {
                try waitReady(fd, linux.POLL.OUT, deadline_ns);
                continue;
            },
            error.SendFailed => return error.Io,
        };
    }
}

pub const Frame = struct {
    kind: u8,
    /// Owned by the caller.
    body: []u8,
};

/// Read one frame. With a deadline (monotonic nanoseconds), waiting past it
/// fails with `error.Timeout`.
pub fn readFrame(allocator: std.mem.Allocator, fd: linux.fd_t, deadline_ns: ?u64) IoError!Frame {
    var header: [5]u8 = undefined;
    try readExact(fd, &header, deadline_ns);
    return readBody(allocator, fd, header, deadline_ns);
}

fn readBody(allocator: std.mem.Allocator, fd: linux.fd_t, header: [5]u8, deadline_ns: ?u64) IoError!Frame {
    const len = std.mem.readInt(u32, header[0..4], .little);
    if (len == 0 or len > max_frame_bytes) return error.FrameTooLarge;
    const body = try allocator.alloc(u8, len - 1);
    errdefer allocator.free(body);
    try readExact(fd, body, deadline_ns);
    return .{ .kind = header[4], .body = body };
}

fn readExact(fd: linux.fd_t, buffer: []u8, deadline_ns: ?u64) IoError!void {
    var filled: usize = 0;
    var waits: u5 = 0;
    while (filled < buffer.len) {
        if (deadline_ns) |deadline| try waitReady(fd, linux.POLL.IN, deadline);
        const rc = linux.read(fd, buffer[filled..].ptr, buffer.len - filled);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return error.EndOfStream;
                filled += rc;
            },
            .INTR => continue,
            // A debug sandbox's socket is non-blocking.
            .AGAIN => if (deadline_ns == null) backOff(&waits),
            else => return error.Io,
        }
    }
}

fn waitReady(fd: linux.fd_t, events: i16, deadline_ns: u64) IoError!void {
    while (true) {
        const now = monotonicNs();
        if (now >= deadline_ns) return error.Timeout;
        const remaining_ms = @min((deadline_ns - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms, std.math.maxInt(i32));
        var fds = [_]linux.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
        const rc = linux.poll(&fds, 1, @intCast(remaining_ms));
        switch (linux.errno(rc)) {
            // Readiness or a hangup: the read or write that follows reports which.
            .SUCCESS => if (rc > 0) return,
            .INTR => {},
            else => return error.Io,
        }
    }
}

pub fn monotonicNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

test "fields round-trip and malformed input is rejected" {
    var w = try Writer.init(std.testing.allocator, .call);
    defer w.deinit();
    try w.byte(7);
    try w.int(-42);
    try w.bytes("hello");
    try w.optionalBytes(null);
    try w.optionalInt(9);
    try writeStruct(&w, host_mod.Limits{ .cpu_time_ns = null, .max_log_bytes = 3 });
    const frame = w.frame();
    try std.testing.expectEqual(@as(u32, @intCast(frame.len - 4)), std.mem.readInt(u32, frame[0..4], .little));
    var r = Reader{ .data = frame[5..] };
    try std.testing.expectEqual(@as(u8, 7), try r.byte());
    try std.testing.expectEqual(@as(i64, -42), try r.int());
    try std.testing.expectEqualStrings("hello", try r.bytes());
    try std.testing.expect((try r.optionalBytes()) == null);
    try std.testing.expectEqual(@as(?i64, 9), try r.optionalInt());
    const limits = try readStruct(host_mod.Limits, &r);
    try std.testing.expect(limits.cpu_time_ns == null);
    try std.testing.expectEqual(@as(usize, 3), limits.max_log_bytes);
    try r.end();

    var short = Reader{ .data = &.{ 5, 0, 0, 0, 'a' } };
    try std.testing.expectError(error.Malformed, short.bytes());
    var bad_bool = Reader{ .data = &.{2} };
    try std.testing.expectError(error.Malformed, bad_bool.boolean());
    try std.testing.expectEqual(error.Conflict, errorFromCode(errorCode(error.Conflict)).?);
    try std.testing.expect(errorFromCode(0) == null and errorFromCode(250) == null);
    try std.testing.expectEqual(runtime.FailureKind.timeout, (try failureFromCode(failureCode(.timeout))).?);
    try std.testing.expectError(error.Malformed, failureFromCode(200));
}
