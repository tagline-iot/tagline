const std = @import("std");
const builtin = @import("builtin");

const time_mod = @import("time.zig");
const fs = @import("os").fs;
const os = @import("os").process;

pub const Level = enum(u8) {
    debug,
    info,
    warn,
    err,
};

// Records come from any thread. The lock covers the writes and the open log
// file; a waiting thread sleeps on a futex rather than spinning. `enabled`
// and `min_level` are atomics, so a record below the level is dropped
// without the lock.
var mutex: std.Io.Mutex = .init;
var enabled: std.atomic.Value(bool) = .init(!builtin.is_test);
var min_level: std.atomic.Value(Level) = .init(.info);
var file_allocator: ?std.mem.Allocator = null;
var file_log_dir: ?[]u8 = null;
/// The open file of the current day, under `file_log_dir`.
var day_file: ?DayFile = null;

const DayFile = struct {
    file: fs.File,
    day: i64,
};

const ms_per_day: i64 = 24 * 60 * 60 * 1000;

/// A record up to this size, newline included, is encoded on the stack; a
/// longer one in a heap buffer.
const stack_record_bytes = 4096;

fn lock() void {
    mutex.lockUncancelable(std.Io.Threaded.global_single_threaded.io());
}

fn unlock() void {
    mutex.unlock(std.Io.Threaded.global_single_threaded.io());
}

pub fn setEnabled(value: bool) void {
    enabled.store(value, .monotonic);
}

pub fn setLevel(level: Level) void {
    min_level.store(level, .monotonic);
}

pub fn currentLevel() Level {
    return min_level.load(.monotonic);
}

pub fn configureFileLogging(allocator: std.mem.Allocator, log_dir: []const u8) !void {
    var io_backend = std.Io.Threaded.init(allocator, .{});
    defer io_backend.deinit();
    try std.Io.Dir.cwd().createDirPath(io_backend.io(), log_dir);
    try restrictPathMode(log_dir, 0o700);
    const copy = try allocator.dupe(u8, log_dir);

    lock();
    defer unlock();

    closeDayFile();
    if (file_log_dir) |existing| {
        file_allocator.?.free(existing);
    }
    file_log_dir = copy;
    file_allocator = allocator;
}

pub fn deinit() void {
    lock();
    defer unlock();

    closeDayFile();
    if (file_log_dir) |existing| {
        file_allocator.?.free(existing);
        file_log_dir = null;
        file_allocator = null;
    }
}

pub fn debug(scope: []const u8, event: []const u8, message: []const u8, fields: anytype) void {
    log(.debug, scope, event, message, fields);
}

pub fn info(scope: []const u8, event: []const u8, message: []const u8, fields: anytype) void {
    log(.info, scope, event, message, fields);
}

pub fn warn(scope: []const u8, event: []const u8, message: []const u8, fields: anytype) void {
    log(.warn, scope, event, message, fields);
}

pub fn err(scope: []const u8, event: []const u8, message: []const u8, fields: anytype) void {
    log(.err, scope, event, message, fields);
}

fn log(level: Level, scope: []const u8, event: []const u8, message: []const u8, fields: anytype) void {
    if (!enabled.load(.monotonic)) return;
    if (@backingInt(level) < @backingInt(min_level.load(.monotonic))) return;

    const record = .{
        .ts_ms = time_mod.milliTimestamp(),
        .level = @tagName(level),
        .scope = scope,
        .event = event,
        .message = message,
        .fields = fields,
    };
    // Encoded before taking the lock, so other threads wait only for the
    // writes.
    var stack: [stack_record_bytes]u8 = undefined;
    var heap: std.Io.Writer.Allocating = .init(std.heap.smp_allocator);
    defer heap.deinit();
    const line = encodeLine(&stack, &heap, record) orelse return;

    lock();
    defer unlock();
    writeStderr(line);
    writeFileRecord(line, @divFloor(time_mod.milliTimestamp(), ms_per_day));
}

/// `record` as one JSON line, newline included: in `stack` when it fits,
/// else in `heap`. Null when the heap buffer cannot grow.
fn encodeLine(stack: []u8, heap: *std.Io.Writer.Allocating, record: anytype) ?[]const u8 {
    var fixed: std.Io.Writer = .fixed(stack);
    if (writeLine(&fixed, record)) return fixed.buffered() else |_| {}
    writeLine(&heap.writer, record) catch return null;
    return heap.written();
}

fn writeLine(writer: *std.Io.Writer, record: anytype) std.Io.Writer.Error!void {
    try std.json.Stringify.value(record, .{ .emit_null_optional_fields = false }, writer);
    try writer.writeByte('\n');
}

/// Appends `line` to the file of `day` (days since the epoch), opening it
/// when the day changed. The caller holds the lock.
fn writeFileRecord(line: []const u8, day: i64) void {
    const dir = file_log_dir orelse return;
    if (day_file) |current| {
        if (current.day != day) closeDayFile();
    }
    if (day_file == null) day_file = openDayFile(dir, day) orelse return;

    // One write per record, so appending processes do not interleave lines.
    day_file.?.file.writeAll(line) catch {
        // Open the file again for the next record.
        closeDayFile();
    };
}

fn openDayFile(dir: []const u8, day: i64) ?DayFile {
    var buffer: [fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buffer, "{s}/tagline-{d}.log", .{ std.mem.trimEnd(u8, dir, "/"), day }) catch return null;
    const file = fs.open(path, .{ .access = .write_only, .create = true, .append = true, .mode = 0o600 }) catch return null;
    // The create mode is masked by the umask, and an existing file may be
    // more permissive. Tighten managed log files before writing. It fails
    // only on a file another user owns; the directory is 0700
    // (`configureFileLogging`), so a looser mode exposes nothing.
    file.chmod(0o600) catch {};
    return .{ .file = file, .day = day };
}

fn closeDayFile() void {
    if (day_file) |current| current.file.close();
    day_file = null;
}

fn restrictPathMode(path: []const u8, mode: fs.Mode) !void {
    if (builtin.os.tag == .windows) return;
    fs.chmod(path, mode) catch return error.FilePermissionsFailed;
}

fn writeStderr(bytes: []const u8) void {
    os.writeBestEffort(os.stderr, bytes);
}

const testing = std.testing;

test "a short record is encoded on the stack as one JSON line" {
    var stack: [stack_record_bytes]u8 = undefined;
    var heap: std.Io.Writer.Allocating = .init(testing.allocator);
    defer heap.deinit();
    const line = encodeLine(&stack, &heap, .{ .level = "info", .count = 3, .missing = @as(?u8, null) }).?;
    try testing.expectEqualStrings("{\"level\":\"info\",\"count\":3}\n", line);
    try testing.expect(line.ptr == &stack);
    try testing.expectEqual(@as(usize, 0), heap.written().len);
}

test "a record longer than the stack buffer is encoded on the heap" {
    var stack: [stack_record_bytes]u8 = undefined;
    var heap: std.Io.Writer.Allocating = .init(testing.allocator);
    defer heap.deinit();
    const long: [stack_record_bytes]u8 = @splat('x');
    const line = encodeLine(&stack, &heap, .{ .message = @as([]const u8, &long) }).?;
    try testing.expect(line.ptr == heap.written().ptr);
    try testing.expectEqual(long.len + "{\"message\":\"\"}\n".len, line.len);
    try testing.expect(std.mem.endsWith(u8, line, "\"}\n"));
}

test "records go to the file of their day, which is kept open and private" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);

    try configureFileLogging(testing.allocator, root);
    defer deinit();
    lock();
    writeFileRecord("one\n", 20000);
    const first = day_file.?.file;
    writeFileRecord("two\n", 20000);
    try testing.expectEqual(first, day_file.?.file);
    writeFileRecord("three\n", 20001);
    unlock();

    var buffer: [64]u8 = undefined;
    var path_buffer: [fs.max_path_bytes]u8 = undefined;
    const day_one = try std.fmt.bufPrint(&path_buffer, "{s}/tagline-20000.log", .{root});
    try testing.expectEqualStrings("one\ntwo\n", try fs.readFile(day_one, &buffer, .{}));
    try testing.expectEqual(@as(u32, 0o600), (try fs.stat(day_one, .{})).permissions());
    const day_two = try std.fmt.bufPrint(&path_buffer, "{s}/tagline-20001.log", .{root});
    try testing.expectEqualStrings("three\n", try fs.readFile(day_two, &buffer, .{}));
}
