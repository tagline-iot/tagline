const std = @import("std");
const builtin = @import("builtin");

const time_mod = @import("time.zig");
const fs = @import("fs.zig");
const os = @import("uv").os_process;

pub const Level = enum {
    debug,
    info,
    warn,
    err,
};

var mutex: std.atomic.Mutex = .unlocked;
var enabled: bool = !builtin.is_test;
var min_level: Level = .info;
var file_allocator: ?std.mem.Allocator = null;
var file_log_dir: ?[]u8 = null;

const ms_per_day: i64 = 24 * 60 * 60 * 1000;

pub fn setEnabled(value: bool) void {
    lockMutex();
    defer mutex.unlock();
    enabled = value;
}

pub fn setLevel(level: Level) void {
    lockMutex();
    defer mutex.unlock();
    min_level = level;
}

pub fn currentLevel() Level {
    lockMutex();
    defer mutex.unlock();
    return min_level;
}

pub fn configureFileLogging(allocator: std.mem.Allocator, log_dir: []const u8) !void {
    var io_backend = std.Io.Threaded.init(allocator, .{});
    defer io_backend.deinit();
    try std.Io.Dir.cwd().createDirPath(io_backend.io(), log_dir);
    try restrictPathMode(log_dir, 0o700);

    lockMutex();
    defer mutex.unlock();

    if (file_log_dir) |existing| {
        file_allocator.?.free(existing);
    }
    file_log_dir = try allocator.dupe(u8, log_dir);
    file_allocator = allocator;
}

pub fn deinit() void {
    lockMutex();
    defer mutex.unlock();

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
    lockMutex();
    defer mutex.unlock();
    if (!enabled) return;
    if (@backingInt(level) < @backingInt(min_level)) return;

    const record = .{
        .ts_ms = time_mod.milliTimestamp(),
        .level = @tagName(level),
        .scope = scope,
        .event = event,
        .message = message,
        .fields = fields,
    };
    const encoded = std.json.Stringify.valueAlloc(std.heap.page_allocator, record, .{ .emit_null_optional_fields = false }) catch return;
    defer std.heap.page_allocator.free(encoded);

    writeStderr(encoded);
    writeStderr("\n");
    writeFileRecord(encoded);
}

fn lockMutex() void {
    while (!mutex.tryLock()) {
        std.atomic.spinLoopHint();
    }
}

fn writeFileRecord(encoded: []const u8) void {
    const dir = file_log_dir orelse return;
    const day = @divFloor(time_mod.milliTimestamp(), ms_per_day);

    const filename = std.fmt.allocPrint(std.heap.page_allocator, "tagline-{d}.log", .{day}) catch return;
    defer std.heap.page_allocator.free(filename);

    const path = std.fs.path.join(std.heap.page_allocator, &.{ dir, filename }) catch return;
    defer std.heap.page_allocator.free(path);

    const record = std.mem.concat(std.heap.page_allocator, u8, &.{ encoded, "\n" }) catch return;
    defer std.heap.page_allocator.free(record);

    const file = fs.open(path, .{ .access = .write_only, .create = true, .append = true, .mode = 0o600 }) catch return;
    defer file.close();

    // The create mode is masked by the umask, and an existing file may be
    // more permissive. Tighten managed log files before writing.
    file.chmod(0o600) catch {};

    // One write per record, so appending processes do not interleave lines.
    file.writeAll(record) catch {};
}

fn restrictPathMode(path: []const u8, mode: fs.Mode) !void {
    if (builtin.os.tag == .windows) return;
    fs.chmod(path, mode) catch return error.FilePermissionsFailed;
}

fn writeStderr(bytes: []const u8) void {
    os.writeAll(os.stderr, bytes) catch {};
}
