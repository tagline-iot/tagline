//! Invocation records in the making (ADR-0012 Invocation records).
//!
//! - `Capture` is an invocation's log sink. It passes each line on to the
//!   server log and keeps up to 16 KiB of lines for the record, oldest
//!   first, counting the rest.
//! - `Pending` queues a tenant's finished records from any thread. The loop
//!   thread writes them in one transaction per tick, so an HTTP response
//!   never waits for a database write.

const std = @import("std");
const functions = @import("functions");
const dbstore = @import("../../lib/db/dbstore.zig");

const db_mod = @import("../../lib/db.zig");
const invocations = @import("../repository/impl/invocations_repository.zig");

pub const Record = invocations.Record;

pub const Capture = struct {
    allocator: std.mem.Allocator,
    /// Where lines go besides the record: the server log.
    forward: functions.runtime.LogSink,
    clock: *const fn () i64,
    /// JSON lines; at most `invocations.max_log_bytes`.
    lines: std.ArrayList(u8) = .empty,
    dropped: i64 = 0,

    pub fn init(allocator: std.mem.Allocator, forward: functions.runtime.LogSink, clock: *const fn () i64) Capture {
        return .{ .allocator = allocator, .forward = forward, .clock = clock };
    }

    pub fn deinit(self: *Capture) void {
        self.lines.deinit(self.allocator);
    }

    pub fn sink(self: *Capture) functions.runtime.LogSink {
        return .{ .context = self, .write = write };
    }

    /// Called on the invoking thread; one invocation writes at a time.
    fn write(context: ?*anyopaque, level: functions.runtime.LogLevel, invocation: *const functions.runtime.Context, message: []const u8, attrs: []const u8) void {
        const self: *Capture = @ptrCast(@alignCast(context.?));
        self.forward.write(self.forward.context, level, invocation, message, attrs);
        self.append(level, message, attrs, self.clock());
    }

    /// Keep the line if it fits; once one does not, count it and every
    /// later line.
    pub fn append(self: *Capture, level: functions.runtime.LogLevel, message: []const u8, attrs: []const u8, now_ms: i64) void {
        if (self.dropped > 0) {
            self.dropped += 1;
            return;
        }
        var line: std.Io.Writer.Allocating = .init(self.allocator);
        defer line.deinit();
        encodeLine(&line.writer, level, message, attrs, now_ms) catch {
            self.dropped += 1;
            return;
        };
        const separator: usize = @intFromBool(self.lines.items.len > 0);
        if (self.lines.items.len + separator + line.written().len > invocations.max_log_bytes) {
            self.dropped += 1;
            return;
        }
        if (separator == 1) self.lines.append(self.allocator, '\n') catch {
            self.dropped += 1;
            return;
        };
        self.lines.appendSlice(self.allocator, line.written()) catch {
            self.dropped += 1;
            return;
        };
    }
};

/// `{"atMs","level","message","attrs"?}`. Fields that are not valid JSON (a
/// sandboxed child is not trusted) are kept as a string.
fn encodeLine(w: *std.Io.Writer, level: functions.runtime.LogLevel, message: []const u8, attrs: []const u8, now_ms: i64) !void {
    try w.print("{{\"atMs\":{d},\"level\":\"{s}\",\"message\":", .{ now_ms, @tagName(level) });
    try std.json.Stringify.value(message, .{}, w);
    if (attrs.len > 0) {
        try w.writeAll(",\"attrs\":");
        var buffer: [4096]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        const valid = std.json.validate(fixed.allocator(), attrs) catch false;
        if (valid) try w.writeAll(attrs) else try std.json.Stringify.value(attrs, .{}, w);
    }
    try w.writeAll("}");
}

/// A tenant's finished records waiting to be written. Safe to push from any
/// thread; flush from one.
pub const Pending = struct {
    allocator: std.mem.Allocator,
    mutex: std.atomic.Mutex = .unlocked,
    arena: std.heap.ArenaAllocator,
    records: std.ArrayList(Record) = .empty,
    /// Records dropped because the queue was full; reported by `flush`.
    dropped: u64 = 0,

    /// At most one retention's worth: a fuller queue would only be pruned.
    pub const max_pending = 1000;

    pub fn init(allocator: std.mem.Allocator) Pending {
        return .{ .allocator = allocator, .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Pending) void {
        self.records.deinit(self.allocator);
        self.arena.deinit();
    }

    /// Copy a record into the queue.
    pub fn push(self: *Pending, record: Record) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();
        if (self.records.items.len >= max_pending) {
            self.dropped += 1;
            return;
        }
        const copy = copyRecord(self.arena.allocator(), record) catch {
            self.dropped += 1;
            return;
        };
        self.records.append(self.allocator, copy) catch {
            self.dropped += 1;
        };
    }

    pub const Flushed = struct { written: usize, dropped: u64 };

    /// Write queued records in one transaction. On a write error the
    /// records are dropped (and counted) rather than retried forever.
    pub fn flush(self: *Pending, db: *db_mod.Db, retention: invocations.Retention, now_ms: i64) !Flushed {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        var records: std.ArrayList(Record) = .empty;
        var dropped: u64 = 0;
        {
            while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
            defer self.mutex.unlock();
            std.mem.swap(std.heap.ArenaAllocator, &arena, &self.arena);
            std.mem.swap(std.ArrayList(Record), &records, &self.records);
            std.mem.swap(u64, &dropped, &self.dropped);
        }
        defer {
            records.deinit(self.allocator);
            arena.deinit();
        }
        if (records.items.len == 0) return .{ .written = 0, .dropped = dropped };
        invocations.Repository.init(db).insertAll(records.items, retention, now_ms) catch |err| {
            if (err == error.OutOfMemory) return err;
            return error.InvocationRecordsNotWritten;
        };
        return .{ .written = records.items.len, .dropped = dropped };
    }
};

fn copyRecord(allocator: std.mem.Allocator, record: Record) !Record {
    var copy = record;
    copy.id = try allocator.dupe(u8, record.id);
    copy.function = try allocator.dupe(u8, record.function);
    copy.trigger = try allocator.dupe(u8, record.trigger);
    copy.status = try allocator.dupe(u8, record.status);
    copy.error_name = if (record.error_name) |text| try allocator.dupe(u8, text) else null;
    copy.error_message = if (record.error_message) |text| try allocator.dupe(u8, text) else null;
    copy.error_stack = if (record.error_stack) |text| try allocator.dupe(u8, text) else null;
    copy.logs = try allocator.dupe(u8, record.logs);
    copy.trace_id = if (record.trace_id) |text| try allocator.dupe(u8, text) else null;
    copy.parent_id = if (record.parent_id) |text| try allocator.dupe(u8, text) else null;
    copy.host_calls = if (record.host_calls) |text| try allocator.dupe(u8, text) else null;
    copy.event = if (record.event) |text| try allocator.dupe(u8, text) else null;
    return copy;
}

/// Enough for every kind at its largest counts.
pub const host_calls_bytes = 768;

/// Host calls as `{kind: {calls, ms}}`, kinds with no calls left out, or
/// null when there were none. `ms` keeps microseconds.
pub fn formatHostCalls(timings: functions.host.CallTimings, buffer: *[host_calls_bytes]u8) ?[]const u8 {
    if (timings.totalCalls() == 0) return null;
    var writer = std.Io.Writer.fixed(buffer);
    writer.writeByte('{') catch unreachable;
    var first = true;
    for (std.enums.values(functions.host.CallKind)) |kind| {
        const calls = timings.calls[@backingInt(kind)];
        if (calls == 0) continue;
        if (!first) writer.writeByte(',') catch unreachable;
        first = false;
        writer.print("\"{s}\":{{\"calls\":{d},\"ms\":", .{ @tagName(kind), calls }) catch unreachable;
        writeMs(&writer, timings.ns[@backingInt(kind)]) catch unreachable;
        writer.writeByte('}') catch unreachable;
    }
    writer.writeByte('}') catch unreachable;
    return writer.buffered();
}

/// Milliseconds with up to three decimals, without trailing zeros.
fn writeMs(writer: *std.Io.Writer, ns: u64) !void {
    const us = ns / std.time.ns_per_us;
    try writer.print("{d}", .{us / 1000});
    var fraction = us % 1000;
    if (fraction == 0) return;
    var digits: usize = 3;
    while (fraction % 10 == 0) : (digits -= 1) fraction /= 10;
    try writer.print(".{d:0>[1]}", .{ fraction, digits });
}

/// The largest captured event; a larger one is not kept.
pub const max_captured_event_bytes = 1024 * 1024;

/// The redacted event for a function that captures events (ADR-0012
/// Replay), owned by the caller; null when it does not, or when the event
/// cannot be captured.
pub fn capturedEvent(allocator: std.mem.Allocator, capture_events: bool, event_json: []const u8) ?[]u8 {
    if (!capture_events) return null;
    const redacted = functions.redact.redactJson(allocator, event_json) catch return null;
    if (redacted.len > max_captured_event_bytes) {
        allocator.free(redacted);
        return null;
    }
    return redacted;
}

/// The record of a finished invocation. `finished_at_ms` is now; the start
/// is derived from the run time. Slices are borrowed from the arguments,
/// and the host calls from `host_buffer`. `event` is a captured event.
pub fn recordOf(context: *const functions.runtime.Context, outcome: *const functions.Outcome, queue_ns: u64, capture: *const Capture, finished_at_ms: i64, host_buffer: *[host_calls_bytes]u8, event: ?[]const u8) Record {
    const duration_ms: i64 = @intCast(outcome.duration_ns / std.time.ns_per_ms);
    var record = Record{
        .id = context.invocation_id,
        .function = context.function_name,
        .version = context.version,
        .trigger = context.trigger,
        .attempt = context.attempt,
        .started_at_ms = finished_at_ms - duration_ms,
        .queue_ms = @intCast(queue_ns / std.time.ns_per_ms),
        .duration_ms = duration_ms,
        .status = if (outcome.failure) |kind| @tagName(kind) else "ok",
        .logs = capture.lines.items,
        .logs_dropped = capture.dropped,
        .trace_id = context.trace_id,
        .parent_id = context.parent_id,
        .host_calls = formatHostCalls(outcome.host_calls, host_buffer),
        .event = event,
    };
    if (outcome.failure != null) {
        const parts = functions.runtime.splitError(outcome.body);
        record.error_name = if (parts.name.len > 0) parts.name else null;
        record.error_message = parts.message;
        record.error_stack = if (parts.stack.len > 0) parts.stack else null;
    }
    return record;
}

const testing = std.testing;

fn nullSink(_: ?*anyopaque, _: functions.runtime.LogLevel, _: *const functions.runtime.Context, _: []const u8, _: []const u8) void {}

fn fixedClock() i64 {
    return 42;
}

test "a capture keeps the oldest lines within the bound and counts the rest" {
    var capture = Capture.init(testing.allocator, .{ .write = nullSink }, fixedClock);
    defer capture.deinit();
    capture.append(.info, "paid", "{\"amount\":5}", 1);
    capture.append(.warn, "odd", "{not json", 2);
    try testing.expectEqualStrings(
        "{\"atMs\":1,\"level\":\"info\",\"message\":\"paid\",\"attrs\":{\"amount\":5}}\n" ++
            "{\"atMs\":2,\"level\":\"warn\",\"message\":\"odd\",\"attrs\":\"{not json\"}",
        capture.lines.items,
    );
    const big: [6000]u8 = @splat('x');
    capture.append(.info, &big, "", 3);
    capture.append(.info, &big, "", 4);
    capture.append(.info, &big, "", 5); // over 16 KiB: counted
    capture.append(.info, "short", "", 6); // after a drop: counted too
    try testing.expectEqual(@as(i64, 2), capture.dropped);
    try testing.expect(capture.lines.items.len <= invocations.max_log_bytes);
}

test "pending records are written in one flush and the queue is bounded" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(directory);
    const path = try std.fs.path.join(testing.allocator, &.{ directory, "tenant.db" });
    defer testing.allocator.free(path);
    const db = try dbstore.create(testing.allocator, path);
    defer db.destroy();
    try invocations.ensureSchema(db);

    var pending = Pending.init(testing.allocator);
    defer pending.deinit();
    for (0..Pending.max_pending + 3) |_| {
        pending.push(.{ .id = "i", .function = "f", .version = 1, .trigger = "http", .attempt = 1, .started_at_ms = 1, .queue_ms = 0, .duration_ms = 1, .status = "ok" });
    }
    const flushed = try pending.flush(db, .{}, 10);
    try testing.expectEqual(@as(usize, Pending.max_pending), flushed.written);
    try testing.expectEqual(@as(u64, 3), flushed.dropped);
    const again = try pending.flush(db, .{}, 10);
    try testing.expectEqual(@as(usize, 0), again.written);
}

test "host calls are written per kind with microsecond milliseconds" {
    var buffer: [host_calls_bytes]u8 = undefined;
    try testing.expect(formatHostCalls(.{}, &buffer) == null);
    var timings: functions.host.CallTimings = .{};
    timings.add(.kv, 125_400);
    timings.add(.kv, 0);
    timings.add(.passwords, 42_000_000);
    timings.add(.publish, 1_050_000);
    try testing.expectEqualStrings(
        "{\"kv\":{\"calls\":2,\"ms\":0.125},\"publish\":{\"calls\":1,\"ms\":1.05},\"passwords\":{\"calls\":1,\"ms\":42}}",
        formatHostCalls(timings, &buffer).?,
    );
    // The largest values fit.
    var full: functions.host.CallTimings = .{};
    for (&full.calls, &full.ns) |*calls, *ns| {
        calls.* = std.math.maxInt(u32);
        ns.* = std.math.maxInt(u64) - 1;
    }
    try testing.expect(formatHostCalls(full, &buffer) != null);
}
