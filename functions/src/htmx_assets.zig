//! The htmx files the server serves to function pages (ADR-0010), embedded
//! from `js/vendor/htmx`. The server answers
//! `GET /_tagline/htmx/<version>/<name>` with them; `tagline:html`'s
//! `page({ htmx })` links to the same paths.

const std = @import("std");

/// The htmx version, and the version segment of every asset URL. Change it
/// whenever the files change: responses are cached as immutable.
pub const version = "2.0.11";

/// The URL prefix of the assets, without a trailing slash.
pub const path_prefix = "/_tagline/htmx/" ++ version;

/// The served name of `js/tagline-ws.js`.
pub const tagline_ws = "tagline-ws-1.js";

pub const Asset = struct {
    name: []const u8,
    bytes: []const u8,
    content_type: []const u8 = "text/javascript; charset=utf-8",
    /// Strong ETag. The bytes of a name never change within a version.
    etag: []const u8,
    /// From an npm package, with a checksum in the vendor README.
    vendored: bool = true,
};

fn asset(comptime name: []const u8) Asset {
    return .{
        .name = name,
        .bytes = @embedFile("js/vendor/htmx/" ++ name),
        .etag = "\"htmx-" ++ version ++ "-" ++ name ++ "\"",
    };
}

pub const assets = [_]Asset{
    asset("htmx.min.js"),
    asset("sse.min.js"),
    asset("ws.min.js"),
    // Ours: unwraps the stream hub's WebSocket events for the ws extension.
    // Responses are immutable: bump the number in the name when it changes.
    .{
        .name = tagline_ws,
        .bytes = @embedFile("js/tagline-ws.js"),
        .etag = "\"htmx-" ++ version ++ "-" ++ tagline_ws ++ "\"",
        .vendored = false,
    },
};

/// The asset for a version and name from the URL, or null.
pub fn find(requested_version: []const u8, name: []const u8) ?*const Asset {
    if (!std.mem.eql(u8, requested_version, version)) return null;
    for (&assets) |*item| {
        if (std.mem.eql(u8, item.name, name)) return item;
    }
    return null;
}

/// Whether an `If-None-Match` header names this ETag (a list, `W/` or `*`).
pub fn matchesEtag(if_none_match: []const u8, etag: []const u8) bool {
    var parts = std.mem.splitScalar(u8, if_none_match, ',');
    while (parts.next()) |raw| {
        var tag = std.mem.trim(u8, raw, " \t");
        if (std.mem.eql(u8, tag, "*")) return true;
        if (std.mem.startsWith(u8, tag, "W/")) tag = tag[2..];
        if (std.mem.eql(u8, tag, etag)) return true;
    }
    return false;
}

test "htmx assets are embedded and found by version and name" {
    const htmx = find(version, "htmx.min.js") orelse return error.TestExpectedAsset;
    try std.testing.expect(std.mem.indexOf(u8, htmx.bytes, "htmx") != null);
    try std.testing.expect(find(version, "sse.min.js") != null);
    try std.testing.expect(find(version, "ws.min.js") != null);
    try std.testing.expect(std.mem.indexOf(u8, find(version, tagline_ws).?.bytes, "defineExtension(\"tagline-ws\"") != null);
    try std.testing.expect(find("1.9.12", "htmx.min.js") == null);
    try std.testing.expect(find(version, "htmx.js") == null);
    try std.testing.expect(find(version, "../htmx.min.js") == null);
    try std.testing.expect(find(version, "") == null);
}

test "htmx assets match the checksums in the vendor README" {
    const readme = @embedFile("js/vendor/htmx/README.md");
    for (assets) |item| {
        if (!item.vendored) continue;
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(item.bytes, &digest, .{});
        const hex = std.fmt.bytesToHex(digest, .lower);
        var line_buffer: [128]u8 = undefined;
        const line = try std.fmt.bufPrint(&line_buffer, "sha256 `{s}`: `{s}`", .{ item.name, &hex });
        if (std.mem.indexOf(u8, readme, line) == null) {
            std.debug.print("vendor README lacks: {s}\n", .{line});
            return error.TestChecksumMismatch;
        }
    }
    try std.testing.expect(std.mem.indexOf(u8, readme, "htmx.org@" ++ version) != null);
}

test "htmx asset ETags match If-None-Match lists" {
    const etag = assets[0].etag;
    try std.testing.expect(matchesEtag(etag, etag));
    try std.testing.expect(matchesEtag("\"other\", " ++ etag, etag));
    try std.testing.expect(matchesEtag("W/" ++ etag, etag));
    try std.testing.expect(matchesEtag("*", etag));
    try std.testing.expect(!matchesEtag("\"other\"", etag));
    try std.testing.expect(!matchesEtag("", etag));
    try std.testing.expect(!matchesEtag(",,,", etag));
}
