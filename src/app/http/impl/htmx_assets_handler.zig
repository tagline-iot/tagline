//! Serves the embedded htmx files to function pages (ADR-0010):
//!
//!     GET /_tagline/htmx/:version/:file   htmx.min.js, sse.min.js, ws.min.js
//!
//! The route is public. Responses are immutable for a year: a new htmx
//! version gets a new URL. An `If-None-Match` naming the ETag answers 304.

const std = @import("std");
const functions = @import("functions");
const context_mod = @import("../../../lib/http/context.zig");
const request_mod = @import("../../../lib/http/request.zig");

const htmx_assets = functions.htmx_assets;

pub const cache_control = "public, max-age=31536000, immutable";

pub fn handle(ctx: *context_mod.Context) !void {
    const version = ctx.param("version") orelse "";
    const file = ctx.param("file") orelse "";
    const asset = htmx_assets.find(version, file) orelse {
        ctx.res.setText(.not_found, "not found\n");
        return;
    };

    try ctx.res.setHeader("Cache-Control", cache_control);
    try ctx.res.setHeader("ETag", asset.etag);
    if (ctx.req.header("If-None-Match")) |tags| {
        if (htmx_assets.matchesEtag(tags, asset.etag)) {
            ctx.res.setText(.not_modified, "");
            return;
        }
    }
    // The bytes are embedded in the binary: the response borrows them.
    ctx.res.setText(.ok, asset.bytes);
    ctx.res.content_type = asset.content_type;
}

fn testContext(path_version: []const u8, file: []const u8, headers: []const request_mod.Header) !context_mod.Context {
    var ctx = context_mod.Context.init(
        std.testing.allocator,
        undefined,
        request_mod.Request.init(.GET, "/_tagline/htmx", "/_tagline/htmx", "", headers),
    );
    errdefer ctx.deinit();
    try ctx.setParams(&.{ .{ .name = "version", .value = path_version }, .{ .name = "file", .value = file } });
    return ctx;
}

fn header(ctx: *const context_mod.Context, name: []const u8) ?[]const u8 {
    for (ctx.res.headers.items) |item| {
        if (std.ascii.eqlIgnoreCase(item.name, name)) return item.value;
    }
    return null;
}

test "htmx assets are served as cacheable JavaScript" {
    for (htmx_assets.assets) |asset| {
        var ctx = try testContext(htmx_assets.version, asset.name, &.{});
        defer ctx.deinit();
        try handle(&ctx);
        try std.testing.expectEqual(.ok, ctx.res.status);
        try std.testing.expectEqualStrings("text/javascript; charset=utf-8", ctx.res.content_type.?);
        try std.testing.expectEqualStrings(cache_control, header(&ctx, "Cache-Control").?);
        try std.testing.expectEqualStrings(asset.etag, header(&ctx, "ETag").?);
        try std.testing.expectEqual(asset.bytes.len, ctx.res.body.len);
        try std.testing.expect(!ctx.res.owns_body);
    }
}

test "htmx assets answer 304 for a matching If-None-Match" {
    const etag = htmx_assets.assets[0].etag;
    var ctx = try testContext(htmx_assets.version, "htmx.min.js", &.{.{ .name = "If-None-Match", .value = "\"old\", " ++ etag }});
    defer ctx.deinit();
    try handle(&ctx);
    try std.testing.expectEqual(.not_modified, ctx.res.status);
    try std.testing.expectEqualStrings(etag, header(&ctx, "ETag").?);
    try std.testing.expectEqual(@as(usize, 0), ctx.res.body.len);

    var stale = try testContext(htmx_assets.version, "htmx.min.js", &.{.{ .name = "If-None-Match", .value = "\"old\"" }});
    defer stale.deinit();
    try handle(&stale);
    try std.testing.expectEqual(.ok, stale.res.status);
}

test "htmx assets answer 404 for unknown versions and files" {
    const cases = [_][2][]const u8{
        .{ "1.9.12", "htmx.min.js" },
        .{ htmx_assets.version, "htmx.js" },
        .{ htmx_assets.version, ".." },
        .{ "..", "htmx.min.js" },
        .{ "", "" },
    };
    for (cases) |case| {
        var ctx = try testContext(case[0], case[1], &.{});
        defer ctx.deinit();
        try handle(&ctx);
        try std.testing.expectEqual(.not_found, ctx.res.status);
        try std.testing.expect(header(&ctx, "Cache-Control") == null);
    }
}
