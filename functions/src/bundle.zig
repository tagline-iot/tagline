//! A function made of several files (ADR-0006 Bundles): the file deployed
//! as the function, and the local files it imports, each kept as its own ES
//! module.
//!
//! Files are named by their path relative to the directory of the entry
//! file, starting with `./` or `../` (`./todo.js`, `./lib/view.js`,
//! `../shared/auth.js`), so they never look like `tagline:` modules or
//! package names. The runtime resolves `import "./x.js"` from a file to the
//! same names (`normalize`).
//!
//! A bundle is stored and handed to the runtime as one blob, in place of a
//! single file's source: `magic`, then the JSON
//! `{"entry": "./todo.js", "modules": {"./lib/view.js": "...", "./todo.js": "..."}}`
//! with the files in path order, so the same files give the same blob and
//! the same SHA-256. A source that does not start with `magic` (which is
//! never valid JavaScript) is a single file, as before.

const std = @import("std");
const qjs = @import("quickjs").c_api;
const runtime_mod = @import("runtime.zig");

pub const magic = "\x00tagline-bundle/1\n";
/// Files in one bundle, the entry included.
pub const max_files = 256;
pub const max_path_bytes = 512;

pub const Error = error{ OutOfMemory, InvalidBundle, InvalidPath, DuplicatePath, TooManyFiles, MissingEntry };

pub const File = struct { path: []const u8, source: []const u8 };

pub fn isBundle(source: []const u8) bool {
    return std.mem.startsWith(u8, source, magic);
}

/// Whether `path` names a file of a bundle: `./` or one or more `../`, then
/// one or more segments, none of them empty, `.` or `..`; no backslash or
/// control character; UTF-8.
pub fn validPath(path: []const u8) bool {
    if (path.len == 0 or path.len > max_path_bytes or !std.unicode.utf8ValidateSlice(path)) return false;
    for (path) |byte| if (byte < 0x20 or byte == 0x7f or byte == '\\') return false;
    var rest = path;
    if (std.mem.startsWith(u8, rest, "./")) {
        rest = rest[2..];
    } else {
        if (!std.mem.startsWith(u8, rest, "../")) return false;
        while (std.mem.startsWith(u8, rest, "../")) rest = rest[3..];
    }
    if (rest.len == 0) return false;
    var segments = std.mem.splitScalar(u8, rest, '/');
    while (segments.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return false;
    }
    return true;
}

/// The name `specifier` resolves to when imported from the file named
/// `base`. A specifier that starts with `./` or `../` is a file: its path
/// from the entry's directory, normalized (`validPath`), or null when it
/// is not a valid path. Anything else (`tagline:data`) is returned as it
/// is. Owned by the caller.
pub fn normalize(allocator: std.mem.Allocator, base: []const u8, specifier: []const u8) error{OutOfMemory}!?[]u8 {
    if (!std.mem.startsWith(u8, specifier, "./") and !std.mem.startsWith(u8, specifier, "../")) return try allocator.dupe(u8, specifier);
    var segments: std.ArrayList([]const u8) = .empty;
    defer segments.deinit(allocator);
    // The base's directory, when the base is a file of the bundle.
    if (validPath(base)) {
        var parts = std.mem.splitScalar(u8, base, '/');
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part, ".")) continue;
            try segments.append(allocator, part);
        }
        _ = segments.pop();
    }
    var parts = std.mem.splitScalar(u8, specifier, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..") and segments.items.len > 0 and !std.mem.eql(u8, segments.items[segments.items.len - 1], "..")) {
            _ = segments.pop();
        } else try segments.append(allocator, part);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (segments.items.len == 0 or !std.mem.eql(u8, segments.items[0], "..")) try out.appendSlice(allocator, "./");
    for (segments.items, 0..) |segment, index| {
        if (index > 0) try out.append(allocator, '/');
        try out.appendSlice(allocator, segment);
    }
    if (!validPath(out.items)) {
        out.deinit(allocator);
        return null;
    }
    return try out.toOwnedSlice(allocator);
}

/// The blob for `files`, whose paths must be valid and distinct, and one of
/// which is `entry`. Owned by the caller.
pub fn encode(allocator: std.mem.Allocator, entry: []const u8, files: []const File) Error![]u8 {
    if (files.len > max_files) return error.TooManyFiles;
    const sorted = try allocator.dupe(File, files);
    defer allocator.free(sorted);
    std.mem.sort(File, sorted, {}, struct {
        fn lessThan(_: void, a: File, b: File) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);
    var has_entry = false;
    for (sorted, 0..) |file, index| {
        if (!validPath(file.path)) return error.InvalidPath;
        if (index > 0 and std.mem.eql(u8, sorted[index - 1].path, file.path)) return error.DuplicatePath;
        if (!std.unicode.utf8ValidateSlice(file.source)) return error.InvalidBundle;
        if (std.mem.eql(u8, file.path, entry)) has_entry = true;
    }
    if (!has_entry) return error.MissingEntry;

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    const w = &out.writer;
    w.writeAll(magic) catch return error.OutOfMemory;
    var json: std.json.Stringify = .{ .writer = w };
    writeJson(&json, entry, sorted) catch return error.OutOfMemory;
    return out.toOwnedSlice() catch error.OutOfMemory;
}

fn writeJson(json: *std.json.Stringify, entry: []const u8, files: []const File) !void {
    try json.beginObject();
    try json.objectField("entry");
    try json.write(entry);
    try json.objectField("modules");
    try json.beginObject();
    for (files) |file| {
        try json.objectField(file.path);
        try json.write(file.source);
    }
    try json.endObject();
    try json.endObject();
}

/// A parsed blob. Its strings live in its arena.
pub const Bundle = struct {
    arena: std.heap.ArenaAllocator,
    entry: []const u8,
    files: []const File,

    pub fn deinit(self: *Bundle) void {
        self.arena.deinit();
    }

    /// The source of the file named `path`.
    pub fn get(self: *const Bundle, path: []const u8) ?[]const u8 {
        for (self.files) |file| {
            if (std.mem.eql(u8, file.path, path)) return file.source;
        }
        return null;
    }

    pub fn entrySource(self: *const Bundle) []const u8 {
        return self.get(self.entry).?;
    }
};

/// Parse and check a blob (`isBundle`).
pub fn parse(allocator: std.mem.Allocator, blob: []const u8) Error!Bundle {
    if (!isBundle(blob)) return error.InvalidBundle;
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    const Shape = struct { entry: []const u8, modules: std.json.ArrayHashMap([]const u8) };
    const shape = std.json.parseFromSliceLeaky(Shape, a, blob[magic.len..], .{}) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidBundle,
    };
    const files = try a.alloc(File, shape.modules.map.count());
    var entries = shape.modules.map.iterator();
    var index: usize = 0;
    while (entries.next()) |entry| : (index += 1) files[index] = .{ .path = entry.key_ptr.*, .source = entry.value_ptr.* };
    // The same checks as `encode`.
    const reencoded = try encode(allocator, shape.entry, files);
    allocator.free(reencoded);
    return .{ .arena = arena, .entry = shape.entry, .files = files };
}

/// QuickJS's module normalizer for `normalize`: an invalid file path stays
/// as written, so that loading it fails with its name.
pub fn quickjsNormalize(context: ?*qjs.JSContext, base_ptr: [*c]const u8, name_ptr: [*c]const u8, _: ?*anyopaque) callconv(.c) [*c]u8 {
    const base = std.mem.span(@as([*:0]const u8, @ptrCast(base_ptr)));
    const name = std.mem.span(@as([*:0]const u8, @ptrCast(name_ptr)));
    var buffer: [max_path_bytes * 2]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const normalized = (normalize(fixed.allocator(), base, name) catch null) orelse name;
    return qjs.js_strndup(context, normalized.ptr, normalized.len);
}

// ---------------------------------------------------------------------------
// Collecting a function's files

pub const Collected = struct {
    arena: std.heap.ArenaAllocator,
    /// `./<entry file name>`.
    entry: []const u8,
    /// The entry first, then the files it imports, in the order found.
    files: []const File,

    pub fn deinit(self: *Collected) void {
        self.arena.deinit();
    }

    /// The source to deploy or run: the entry's own source when it imports
    /// no file, otherwise the blob. Owned by the caller.
    pub fn source(self: *const Collected, allocator: std.mem.Allocator) Error![]u8 {
        if (self.files.len == 1) return allocator.dupe(u8, self.files[0].source);
        return encode(allocator, self.entry, self.files);
    }
};

/// Why collecting failed, and where, when known.
pub const Report = struct {
    message: ?[]u8 = null,
    /// The file the problem is in, on disk, and its 1-based position.
    file: ?[]u8 = null,
    line: u32 = 0,
    column: u32 = 0,

    pub fn deinit(self: *Report, allocator: std.mem.Allocator) void {
        if (self.message) |text| allocator.free(text);
        if (self.file) |text| allocator.free(text);
        self.* = .{};
    }
};

const Request = struct { name: []const u8, importer: []const u8, specifier: []const u8 };

const Collector = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    directory: []const u8,
    files: std.ArrayList(File) = .empty,
    max_file_bytes: usize,
    /// Every import seen, to say where a failing one is.
    requests: std.ArrayList(Request) = .empty,
    /// The import that failed to load, when one did.
    failed: ?[]const u8 = null,

    /// Where the file `name` (`./lib/x.js`) is on disk.
    fn diskPath(self: *Collector, name: []const u8) ![]u8 {
        return std.fs.path.resolve(self.arena, &.{ self.directory, name });
    }

    fn source(self: *Collector, name: []const u8) ?[]const u8 {
        for (self.files.items) |file| {
            if (std.mem.eql(u8, file.path, name)) return file.source;
        }
        return null;
    }
};

/// The file at `entry_path` and every local file it imports, directly or
/// not, with static `import` and `export ... from`. Each file is compiled,
/// not run, and `tagline:` imports must name modules the runtime has. On
/// error.InvalidBundle or error.CannotRead, `report` says why (a syntax
/// error, a missing file, a package or unknown module) and where; it is
/// owned by the caller.
pub fn collect(allocator: std.mem.Allocator, io: std.Io, entry_path: []const u8, max_file_bytes: usize, report: *Report) (Error || error{CannotRead})!Collected {
    report.* = .{};
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var collector = Collector{
        .arena = a,
        .io = io,
        .directory = std.fs.path.dirname(entry_path) orelse ".",
        .max_file_bytes = max_file_bytes,
    };
    const entry = try std.fmt.allocPrint(a, "./{s}", .{std.fs.path.basename(entry_path)});
    if (!validPath(entry)) return error.InvalidPath;

    const runtime = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    defer qjs.JS_FreeRuntime(runtime);
    qjs.JS_SetModuleLoaderFunc(runtime, &collectNormalize, &collectModule, &collector);
    const context = qjs.JS_NewContext(runtime) orelse return error.OutOfMemory;
    defer qjs.JS_FreeContext(context);

    const entry_source = std.Io.Dir.cwd().readFileAlloc(io, entry_path, a, .limited(max_file_bytes + 1)) catch |err| {
        report.message = try std.fmt.allocPrint(allocator, "cannot read {s}: {s}", .{ entry_path, @errorName(err) });
        return error.CannotRead;
    };
    try collector.files.append(a, .{ .path = entry, .source = entry_source });
    if (!compile(context, entry, entry_source)) {
        try describeFailure(allocator, context, &collector, report);
        return error.InvalidBundle;
    }
    if (collector.files.items.len > max_files) return error.TooManyFiles;
    return .{ .arena = arena, .entry = entry, .files = collector.files.items };
}

/// Compile `source` as the module `name`, which loads what it imports.
fn compile(context: *qjs.JSContext, name: []const u8, source: []const u8) bool {
    var name_buffer: [max_path_bytes + 1]u8 = undefined;
    @memcpy(name_buffer[0..name.len], name);
    name_buffer[name.len] = 0;
    const source_z = std.heap.c_allocator.dupeSentinel(u8, source, 0) catch return false;
    defer std.heap.c_allocator.free(source_z);
    const compiled = qjs.JS_Eval(context, source_z.ptr, source.len, &name_buffer, qjs.JS_EVAL_TYPE_MODULE | qjs.JS_EVAL_FLAG_COMPILE_ONLY);
    if (qjs.JS_IsException(compiled)) return false;
    qjs.JS_FreeValue(context, compiled);
    return true;
}

/// `quickjsNormalize`, remembering which file asked for what.
fn collectNormalize(context: ?*qjs.JSContext, base_ptr: [*c]const u8, name_ptr: [*c]const u8, opaque_ptr: ?*anyopaque) callconv(.c) [*c]u8 {
    const normalized = quickjsNormalize(context, base_ptr, name_ptr, null);
    if (normalized == null) return normalized;
    const collector: *Collector = @ptrCast(@alignCast(opaque_ptr.?));
    const a = collector.arena;
    const request = Request{
        .name = a.dupe(u8, std.mem.span(normalized)) catch return normalized,
        .importer = a.dupe(u8, std.mem.span(@as([*:0]const u8, @ptrCast(base_ptr)))) catch return normalized,
        .specifier = a.dupe(u8, std.mem.span(@as([*:0]const u8, @ptrCast(name_ptr)))) catch return normalized,
    };
    // The requests only say where a failing import is: without memory, that
    // message names no importer, and the bundle itself is unaffected.
    collector.requests.append(a, request) catch |err| switch (err) {
        error.OutOfMemory => {},
    };
    return normalized;
}

fn collectModule(maybe_context: ?*qjs.JSContext, name_ptr: [*c]const u8, opaque_ptr: ?*anyopaque) callconv(.c) ?*qjs.JSModuleDef {
    const context = maybe_context.?;
    const collector: *Collector = @ptrCast(@alignCast(opaque_ptr.?));
    const name = std.mem.span(@as([*:0]const u8, @ptrCast(name_ptr)));
    if (std.mem.startsWith(u8, name, "tagline:")) {
        if (runtime_mod.isHostModule(name)) return qjs.JS_NewCModule(context, name_ptr, &emptyInit);
        collector.failed = name;
        _ = qjs.JS_ThrowReferenceError(context, "cannot import '%s': there is no such tagline: module", name_ptr);
        return null;
    }
    if (!validPath(name)) {
        collector.failed = name;
        if (std.mem.startsWith(u8, name, ".")) {
            _ = qjs.JS_ThrowReferenceError(context, "cannot import '%s': not a path to a file", name_ptr);
        } else {
            _ = qjs.JS_ThrowReferenceError(context, "cannot import '%s': a function imports tagline: modules and its own files (./, ../), not packages", name_ptr);
        }
        return null;
    }
    const path = collector.diskPath(name) catch return null;
    const source = std.Io.Dir.cwd().readFileAlloc(collector.io, path, collector.arena, .limited(collector.max_file_bytes + 1)) catch |err| {
        collector.failed = name;
        const reason = if (err == error.FileNotFound) "no such file" else @errorName(err);
        const text = std.fmt.allocPrintSentinel(collector.arena, "cannot import '{s}': {s}: {s}", .{ name, reason, path }, 0) catch return null;
        _ = qjs.JS_ThrowReferenceError(context, "%s", text.ptr);
        return null;
    };
    if (source.len > collector.max_file_bytes) {
        collector.failed = name;
        _ = qjs.JS_ThrowRangeError(context, "cannot import '%s': the file is larger than 1 MiB", name_ptr);
        return null;
    }
    const owned_name = collector.arena.dupe(u8, name) catch return null;
    collector.files.append(collector.arena, .{ .path = owned_name, .source = source }) catch return null;
    const source_z = collector.arena.dupeSentinel(u8, source, 0) catch return null;
    const compiled = qjs.JS_Eval(context, source_z.ptr, source.len, name_ptr, qjs.JS_EVAL_TYPE_MODULE | qjs.JS_EVAL_FLAG_COMPILE_ONLY);
    if (qjs.JS_IsException(compiled)) return null;
    const definition = @import("quickjs").moduleDef(compiled);
    // The module stays alive in the context; only this reference goes.
    qjs.JS_FreeValue(context, compiled);
    return definition;
}

fn emptyInit(_: ?*qjs.JSContext, _: ?*qjs.JSModuleDef) callconv(.c) c_int {
    return 0;
}

/// Fill `report` from the pending exception: the message, and the file and
/// position from a failed import (the line that imports it) or from the
/// stack (`at ./lib/x.js:5:2`, a syntax error).
fn describeFailure(allocator: std.mem.Allocator, context: *qjs.JSContext, collector: *Collector, report: *Report) error{OutOfMemory}!void {
    const exception = qjs.JS_GetException(context);
    defer qjs.JS_FreeValue(context, exception);
    const text = qjs.JS_ToCString(context, exception);
    defer if (text != null) qjs.JS_FreeCString(context, text);
    report.message = try allocator.dupe(u8, if (text != null) std.mem.span(text) else "the function could not be compiled");

    if (collector.failed) |failed| {
        for (collector.requests.items) |request| {
            if (!std.mem.eql(u8, request.name, failed)) continue;
            const importer_source = collector.source(request.importer) orelse break;
            report.file = try allocator.dupe(u8, collector.diskPath(request.importer) catch break);
            const at = specifierOffset(importer_source, request.specifier) orelse 0;
            setPosition(report, importer_source, at);
            return;
        }
        return;
    }
    const stack = qjs.JS_GetPropertyStr(context, exception, "stack");
    defer qjs.JS_FreeValue(context, stack);
    if (!qjs.JS_IsString(stack)) return;
    const stack_text = qjs.JS_ToCString(context, stack);
    defer if (stack_text != null) qjs.JS_FreeCString(context, stack_text);
    if (stack_text == null) return;
    var lines = std.mem.splitScalar(u8, std.mem.span(stack_text), '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (!std.mem.startsWith(u8, line, "at ")) continue;
        const location = std.mem.trim(u8, line[3..], "()");
        // name:line:column, or name:line
        var parts = std.mem.splitBackwardsScalar(u8, location, ':');
        const last = parts.next() orelse continue;
        const middle = parts.next() orelse continue;
        const name_end = parts.index orelse continue;
        var name = location[0..name_end];
        var line_number = std.fmt.parseInt(u32, middle, 10) catch 0;
        var column = std.fmt.parseInt(u32, last, 10) catch 0;
        if (line_number == 0) {
            name = location[0 .. location.len - last.len - 1];
            line_number = column;
            column = 1;
        }
        if (collector.source(name) == null) continue;
        report.file = try allocator.dupe(u8, collector.diskPath(name) catch return);
        report.line = line_number;
        report.column = column;
        return;
    }
}

/// Where `specifier` is quoted in `source`.
fn specifierOffset(source: []const u8, specifier: []const u8) ?usize {
    for ([_]u8{ '"', '\'' }) |quote| {
        var at: usize = 0;
        while (std.mem.findScalarPos(u8, source, at, quote)) |open| : (at = open + 1) {
            const rest = source[open + 1 ..];
            if (std.mem.startsWith(u8, rest, specifier) and rest.len > specifier.len and rest[specifier.len] == quote) return open + 1;
        }
    }
    return null;
}

fn setPosition(report: *Report, source: []const u8, offset: usize) void {
    var line: u32 = 1;
    var line_start: usize = 0;
    for (source[0..@min(offset, source.len)], 0..) |byte, index| {
        if (byte == '\n') {
            line += 1;
            line_start = index + 1;
        }
    }
    report.line = line;
    report.column = @intCast(offset - line_start + 1);
}

const testing = std.testing;

test "file paths: valid forms and normalization" {
    for ([_][]const u8{ "./a.js", "./lib/a.js", "../a.js", "../../shared/a.mjs", "./a b.js" }) |path| try testing.expect(validPath(path));
    for ([_][]const u8{ "", "a.js", "/a.js", "./", "./a//b.js", "./a/./b.js", "./a/../b.js", "./../a.js", "../", "./a\\b.js", "tagline:data", "./a\x01.js" }) |path| try testing.expect(!validPath(path));

    const cases = [_]struct { base: []const u8, specifier: []const u8, expected: ?[]const u8 }{
        .{ .base = "./todo.js", .specifier = "./lib/view.js", .expected = "./lib/view.js" },
        .{ .base = "./lib/view.js", .specifier = "./util.js", .expected = "./lib/util.js" },
        .{ .base = "./lib/view.js", .specifier = "../todo.js", .expected = "./todo.js" },
        .{ .base = "./todo.js", .specifier = "../shared/auth.js", .expected = "../shared/auth.js" },
        .{ .base = "../shared/auth.js", .specifier = "./keys.js", .expected = "../shared/keys.js" },
        .{ .base = "../shared/auth.js", .specifier = "../../x.js", .expected = "../../x.js" },
        .{ .base = "./todo.js", .specifier = "./a/./b/../c.js", .expected = "./a/c.js" },
        .{ .base = "./todo.js", .specifier = "tagline:data", .expected = "tagline:data" },
        .{ .base = "todo.js", .specifier = "./x.js", .expected = "./x.js" },
        .{ .base = "./todo.js", .specifier = "./", .expected = null },
    };
    for (cases) |case| {
        const got = try normalize(testing.allocator, case.base, case.specifier);
        defer if (got) |text| testing.allocator.free(text);
        if (case.expected) |expected| try testing.expectEqualStrings(expected, got.?) else try testing.expect(got == null);
    }
}

test "a bundle round-trips in path order, and bad ones are refused" {
    const files = [_]File{
        .{ .path = "./todo.js", .source = "import { v } from \"./lib/view.js\";\nexport const handler = () => v;" },
        .{ .path = "./lib/view.js", .source = "export const v = 1;" },
    };
    const blob = try encode(testing.allocator, "./todo.js", &files);
    defer testing.allocator.free(blob);
    try testing.expect(isBundle(blob));
    try testing.expectEqualStrings(magic ++
        \\{"entry":"./todo.js","modules":{"./lib/view.js":"export const v = 1;","./todo.js":"import { v } from \"./lib/view.js\";\nexport const handler = () => v;"}}
    , blob);
    const reversed = [_]File{ files[1], files[0] };
    const same = try encode(testing.allocator, "./todo.js", &reversed);
    defer testing.allocator.free(same);
    try testing.expectEqualStrings(blob, same);

    var bundle = try parse(testing.allocator, blob);
    defer bundle.deinit();
    try testing.expectEqualStrings("./todo.js", bundle.entry);
    try testing.expectEqualStrings("export const v = 1;", bundle.get("./lib/view.js").?);
    try testing.expect(bundle.get("./nope.js") == null);

    try testing.expectError(error.MissingEntry, encode(testing.allocator, "./other.js", &files));
    try testing.expectError(error.InvalidPath, encode(testing.allocator, "./todo.js", &.{ files[0], .{ .path = "lib/view.js", .source = "" } }));
    try testing.expectError(error.DuplicatePath, encode(testing.allocator, "./todo.js", &.{ files[0], files[0] }));
    try testing.expectError(error.InvalidBundle, parse(testing.allocator, "export const handler = 1;"));
    try testing.expectError(error.InvalidBundle, parse(testing.allocator, magic ++ "{\"entry\":1}"));
    try testing.expectError(error.MissingEntry, parse(testing.allocator, magic ++ "{\"entry\":\"./a.js\",\"modules\":{\"./b.js\":\"\"}}"));
}

test "collect follows static imports through the files on disk" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "app/lib");
    try tmp.dir.createDirPath(io, "shared");
    try tmp.dir.writeFile(io, .{ .sub_path = "app/main.js", .data = "import { kv } from \"tagline:data\";\nimport { view } from \"./lib/view.js\";\nexport { auth } from \"../shared/auth.js\";\nexport const handler = () => view();" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/lib/view.js", .data = "import { auth } from \"../../shared/auth.js\";\nexport const view = () => auth;" });
    try tmp.dir.writeFile(io, .{ .sub_path = "shared/auth.js", .data = "export const auth = 1;" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/alone.js", .data = "export const handler = () => 1;" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/missing.js", .data = "import \"./nope.js\";\nexport const handler = () => 1;" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/package.js", .data = "import _ from \"lodash\";\nexport const handler = () => 1;" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/broken.js", .data = "import \"./lib/bad.js\";\nexport const handler = () => 1;" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/lib/bad.js", .data = "export const = ;" });
    try tmp.dir.writeFile(io, .{ .sub_path = "app/typo.js", .data = "// a typo\nimport { kv } from \"tagline:dta\";\nexport const handler = () => 1;" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(root);

    var report: Report = .{};
    defer report.deinit(testing.allocator);
    const main_path = try std.fs.path.join(testing.allocator, &.{ root, "app/main.js" });
    defer testing.allocator.free(main_path);
    var collected = try collect(testing.allocator, io, main_path, 1 << 20, &report);
    defer collected.deinit();
    try testing.expectEqualStrings("./main.js", collected.entry);
    try testing.expectEqual(@as(usize, 3), collected.files.len);
    try testing.expectEqualStrings("./main.js", collected.files[0].path);
    try testing.expectEqualStrings("./lib/view.js", collected.files[1].path);
    try testing.expectEqualStrings("../shared/auth.js", collected.files[2].path);
    const blob = try collected.source(testing.allocator);
    defer testing.allocator.free(blob);
    try testing.expect(isBundle(blob));

    const alone_path = try std.fs.path.join(testing.allocator, &.{ root, "app/alone.js" });
    defer testing.allocator.free(alone_path);
    var alone = try collect(testing.allocator, io, alone_path, 1 << 20, &report);
    defer alone.deinit();
    const plain = try alone.source(testing.allocator);
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings("export const handler = () => 1;", plain);

    const failures = [_]struct { file: []const u8, expected: []const u8, at: []const u8, line: u32, column: u32 }{
        .{ .file = "app/missing.js", .expected = "cannot import './nope.js': no such file", .at = "app/missing.js", .line = 1, .column = 9 },
        .{ .file = "app/package.js", .expected = "cannot import 'lodash': a function imports tagline: modules and its own files", .at = "app/package.js", .line = 1, .column = 16 },
        .{ .file = "app/broken.js", .expected = "SyntaxError", .at = "app/lib/bad.js", .line = 1, .column = 14 },
        .{ .file = "app/typo.js", .expected = "cannot import 'tagline:dta': there is no such tagline: module", .at = "app/typo.js", .line = 2, .column = 21 },
    };
    for (failures) |failure| {
        const path = try std.fs.path.join(testing.allocator, &.{ root, failure.file });
        defer testing.allocator.free(path);
        try testing.expectError(error.InvalidBundle, collect(testing.allocator, io, path, 1 << 20, &report));
        const at = try std.fs.path.join(testing.allocator, &.{ root, failure.at });
        defer testing.allocator.free(at);
        if (std.mem.find(u8, report.message.?, failure.expected) == null or !std.mem.eql(u8, report.file orelse "", at) or
            report.line != failure.line or report.column != failure.column)
        {
            std.debug.print("got {s}:{d}:{d}: {s}\n", .{ report.file orelse "-", report.line, report.column, report.message.? });
            return error.TestUnexpectedResult;
        }
        report.deinit(testing.allocator);
    }
}
