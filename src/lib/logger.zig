const std = @import("std");
const builtin = @import("builtin");

const time_mod = @import("time.zig");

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
    try restrictPathMode(allocator, log_dir, 0o700);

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

    const path_z = std.heap.page_allocator.dupeSentinel(u8, path, 0) catch return;
    defer std.heap.page_allocator.free(path_z);

    const file = std.c.fopen(path_z.ptr, "ab") orelse return;
    defer _ = std.c.fclose(file);

    // fopen honours the process umask, which may be too permissive. Tighten
    // both existing and newly-created managed log files before writing.
    _ = std.c.chmod(path_z.ptr, 0o600);

    _ = std.c.fwrite(encoded.ptr, 1, encoded.len, file);
    _ = std.c.fwrite("\n", 1, 1, file);
}

fn restrictPathMode(allocator: std.mem.Allocator, path: []const u8, mode: std.c.mode_t) !void {
    if (builtin.os.tag == .windows) return;
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    if (std.c.chmod(path_z.ptr, mode) != 0) return error.FilePermissionsFailed;
}

fn writeStderr(bytes: []const u8) void {
    _ = std.c.write(std.posix.STDERR_FILENO, bytes.ptr, bytes.len);
}
