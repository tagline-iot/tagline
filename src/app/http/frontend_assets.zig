const std = @import("std");

pub const Asset = struct {
    path: []u8,
    content_type: []const u8,

    pub fn deinit(self: Asset, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
    }
};

pub const LookupResult = union(enum) {
    file: Asset,
    index: Asset,
    missing_index: []u8,

    pub fn deinit(self: LookupResult, allocator: std.mem.Allocator) void {
        switch (self) {
            .file => |asset| asset.deinit(allocator),
            .index => |asset| asset.deinit(allocator),
            .missing_index => |path| allocator.free(path),
        }
    }
};

/// API paths are deliberately never handled by the frontend fallback.
pub fn shouldHandleSpaPath(path: []const u8) bool {
    return !(std.mem.eql(u8, path, "/api") or std.mem.startsWith(u8, path, "/api/"));
}

/// Finds a requested asset within `root`, falling back to the SPA entry point.
/// A normalized candidate must remain below the configured root, so `..`
/// segments cannot expose arbitrary files.
pub fn lookup(allocator: std.mem.Allocator, root: []const u8, request_path: []const u8) !LookupResult {
    const root_abs = try std.fs.path.resolve(allocator, &.{root});
    defer allocator.free(root_abs);

    const cleaned_path = std.mem.trim(u8, request_path, "/");
    if (cleaned_path.len > 0) {
        if (try resolveExistingFile(allocator, root_abs, cleaned_path)) |asset_path| {
            return .{ .file = .{
                .path = asset_path,
                .content_type = mimeFor(asset_path),
            } };
        }
    }

    const index_path = try std.fs.path.resolve(allocator, &.{ root_abs, "index.html" });
    if (try isRegularFile(index_path)) {
        return .{ .index = .{
            .path = index_path,
            .content_type = "text/html; charset=utf-8",
        } };
    }
    return .{ .missing_index = index_path };
}

pub fn readFileAlloc(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var io_backend = std.Io.Threaded.init(allocator, .{});
    defer io_backend.deinit();
    const io = io_backend.io();

    const file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);

    const stat = try file.stat(io);
    var buffer: [4096]u8 = undefined;
    var reader = file.reader(io, &buffer);
    return reader.interface.readAlloc(allocator, @intCast(stat.size));
}

pub fn mimeFor(path: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    if (std.mem.eql(u8, ext, ".html")) return "text/html; charset=utf-8";
    if (std.mem.eql(u8, ext, ".css")) return "text/css; charset=utf-8";
    if (std.mem.eql(u8, ext, ".js") or std.mem.eql(u8, ext, ".mjs")) return "application/javascript; charset=utf-8";
    if (std.mem.eql(u8, ext, ".json") or std.mem.eql(u8, ext, ".map")) return "application/json";
    if (std.mem.eql(u8, ext, ".svg")) return "image/svg+xml";
    if (std.mem.eql(u8, ext, ".png")) return "image/png";
    if (std.mem.eql(u8, ext, ".jpg") or std.mem.eql(u8, ext, ".jpeg")) return "image/jpeg";
    if (std.mem.eql(u8, ext, ".gif")) return "image/gif";
    if (std.mem.eql(u8, ext, ".webp")) return "image/webp";
    if (std.mem.eql(u8, ext, ".ico")) return "image/x-icon";
    if (std.mem.eql(u8, ext, ".woff2")) return "font/woff2";
    if (std.mem.eql(u8, ext, ".woff")) return "font/woff";
    if (std.mem.eql(u8, ext, ".ttf")) return "font/ttf";
    if (std.mem.eql(u8, ext, ".wasm")) return "application/wasm";
    return "application/octet-stream";
}

fn resolveExistingFile(allocator: std.mem.Allocator, root_abs: []const u8, rel_path: []const u8) !?[]u8 {
    const candidate = try std.fs.path.resolve(allocator, &.{ root_abs, rel_path });
    errdefer allocator.free(candidate);
    if (!isWithinRoot(root_abs, candidate) or !try isRegularFile(candidate)) {
        allocator.free(candidate);
        return null;
    }
    return candidate;
}

fn isWithinRoot(root_abs: []const u8, candidate_abs: []const u8) bool {
    return std.mem.startsWith(u8, candidate_abs, root_abs) and candidate_abs.len > root_abs.len and candidate_abs[root_abs.len] == std.fs.path.sep;
}

fn isRegularFile(path: []const u8) !bool {
    var io_backend = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer io_backend.deinit();
    const io = io_backend.io();
    const file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    defer file.close(io);
    return (try file.stat(io)).kind == .file;
}

test "lookup serves assets, falls back to index, and rejects traversal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "frontend/assets");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "frontend/index.html", .data = "<html>spa</html>" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "frontend/assets/app.js", .data = "console.log('ok');" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "secret.txt", .data = "nope" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, "frontend", std.testing.allocator);
    defer std.testing.allocator.free(root);

    var asset = try lookup(std.testing.allocator, root, "/assets/app.js");
    defer asset.deinit(std.testing.allocator);
    try std.testing.expect(asset == .file);
    try std.testing.expectEqualStrings("application/javascript; charset=utf-8", asset.file.content_type);

    var traversal = try lookup(std.testing.allocator, root, "/../secret.txt");
    defer traversal.deinit(std.testing.allocator);
    try std.testing.expect(traversal == .index);
}
