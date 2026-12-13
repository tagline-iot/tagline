//! What a tenant asset may be (ADR-0011): its path, its content type (from
//! the extension, never from the uploader), and the limits.

const std = @import("std");

pub const max_asset_bytes = 8 * 1024 * 1024;
pub const max_assets_per_tenant = 1000;
pub const max_bytes_per_tenant = 128 * 1024 * 1024;
pub const max_path_bytes = 255;
pub const max_segments = 16;
pub const max_segment_bytes = 64;

pub const cache_control = "public, max-age=300";
/// An SVG opened directly runs no script and loads nothing remote.
pub const svg_policy = "sandbox; default-src 'none'; img-src data:; style-src 'unsafe-inline'";

const types = [_]struct { []const u8, []const u8 }{
    .{ "css", "text/css; charset=utf-8" },
    .{ "js", "text/javascript; charset=utf-8" },
    .{ "mjs", "text/javascript; charset=utf-8" },
    .{ "json", "application/json" },
    .{ "map", "application/json" },
    .{ "txt", "text/plain; charset=utf-8" },
    .{ "csv", "text/csv; charset=utf-8" },
    .{ "png", "image/png" },
    .{ "jpg", "image/jpeg" },
    .{ "jpeg", "image/jpeg" },
    .{ "gif", "image/gif" },
    .{ "webp", "image/webp" },
    .{ "avif", "image/avif" },
    .{ "ico", "image/x-icon" },
    .{ "svg", "image/svg+xml" },
    .{ "woff", "font/woff" },
    .{ "woff2", "font/woff2" },
    .{ "ttf", "font/ttf" },
    .{ "otf", "font/otf" },
    .{ "pdf", "application/pdf" },
    .{ "wasm", "application/wasm" },
    .{ "mp3", "audio/mpeg" },
    .{ "mp4", "video/mp4" },
    .{ "webm", "video/webm" },
};

/// The content type for `path`'s extension (case-insensitive), or null when
/// the extension is not allowed.
pub fn contentType(path: []const u8) ?[]const u8 {
    const slash = if (std.mem.lastIndexOfScalar(u8, path, '/')) |index| index + 1 else 0;
    const name = path[slash..];
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
    if (dot == 0) return null;
    const extension = name[dot + 1 ..];
    for (types) |entry| {
        if (std.ascii.eqlIgnoreCase(entry[0], extension)) return entry[1];
    }
    return null;
}

pub fn isSvg(content_type: []const u8) bool {
    return std.mem.eql(u8, content_type, "image/svg+xml");
}

/// 1-16 segments of 1-64 `A-Z a-z 0-9 . _ -`, none starting with `.`, at
/// most 255 bytes, with an allowed extension.
pub fn validPath(path: []const u8) bool {
    if (path.len == 0 or path.len > max_path_bytes) return false;
    var segments: usize = 0;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |segment| {
        segments += 1;
        if (segments > max_segments) return false;
        if (segment.len == 0 or segment.len > max_segment_bytes or segment[0] == '.') return false;
        for (segment) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_' and byte != '-') return false;
        }
    }
    return contentType(path) != null;
}

/// The SHA-256 of `bytes` as lowercase hex: the stored hash and the ETag.
pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Whether an `If-None-Match` header names `"<sha256>"` (a list, `W/` or `*`).
pub fn matchesEtag(if_none_match: []const u8, sha256_hex: []const u8) bool {
    var parts = std.mem.splitScalar(u8, if_none_match, ',');
    while (parts.next()) |raw| {
        var tag = std.mem.trim(u8, raw, " \t");
        if (std.mem.eql(u8, tag, "*")) return true;
        if (std.mem.startsWith(u8, tag, "W/")) tag = tag[2..];
        if (tag.len == sha256_hex.len + 2 and tag[0] == '"' and tag[tag.len - 1] == '"' and std.mem.eql(u8, tag[1 .. tag.len - 1], sha256_hex)) return true;
    }
    return false;
}

const testing = std.testing;

test "asset paths: segments, characters and allowed extensions" {
    for ([_][]const u8{ "app.css", "css/app.css", "img/logo-2x.PNG", "fonts/Inter_400.woff2", "a/b/c/d.js", "x.min.js" }) |path| {
        try testing.expect(validPath(path));
    }
    for ([_][]const u8{
        "",         "index.html", "page.htm", ".env.js", "css/.hidden.css", "../app.css", "a//b.css", "/app.css",
        "app.css/", "app",        "app.",     "a b.css", "a%2Fb.css",
        "ü.css",
        "a\\b.css",
    }) |path| {
        try testing.expect(!validPath(path));
    }
    try testing.expect(validPath("a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/x.css"));
    try testing.expect(!validPath("a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/x.css"));
    var long: [300]u8 = undefined;
    // A segment of 64 bytes passes, of 65 does not.
    @memset(&long, 'a');
    @memcpy(long[60..64], ".css");
    try testing.expect(validPath(long[0..64]));
    @memset(&long, 'a');
    @memcpy(long[61..65], ".css");
    try testing.expect(!validPath(long[0..65]));
    // Four segments: 3 x (64 + "/") + 60 is 255 bytes, which passes; 256 does not.
    @memset(&long, 'a');
    for (0..3) |index| long[index * 65 + 64] = '/';
    @memcpy(long[251..255], ".css");
    try testing.expect(validPath(long[0..255]));
    @memset(long[195..], 'a');
    @memcpy(long[252..256], ".css");
    try testing.expect(!validPath(long[0..256]));
}

test "asset content types come from the extension" {
    try testing.expectEqualStrings("text/css; charset=utf-8", contentType("css/app.css").?);
    try testing.expectEqualStrings("image/png", contentType("LOGO.PNG").?);
    try testing.expectEqualStrings("image/svg+xml", contentType("icons/x.svg").?);
    try testing.expect(contentType("index.html") == null);
    try testing.expect(contentType("dir.css/file") == null);
    try testing.expect(isSvg(contentType("a.svg").?));
}

test "asset ETags match If-None-Match lists" {
    const hex = sha256Hex("body");
    var tag_buffer: [80]u8 = undefined;
    const tag = try std.fmt.bufPrint(&tag_buffer, "\"{s}\"", .{&hex});
    try testing.expect(matchesEtag(tag, &hex));
    var list_buffer: [100]u8 = undefined;
    try testing.expect(matchesEtag(try std.fmt.bufPrint(&list_buffer, "\"x\", W/{s}", .{tag}), &hex));
    try testing.expect(matchesEtag("*", &hex));
    try testing.expect(!matchesEtag("\"x\"", &hex));
    try testing.expect(!matchesEtag(&hex, &hex));
}
