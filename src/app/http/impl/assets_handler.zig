//! Tenant static assets (ADR-0011).
//!
//!     GET    /static/:tenant/:path*        public; ETag and 304, type from the extension
//!     PUT    /api/assets/:tenant/:path*    the body is the file; creates the tenant if needed
//!     GET    /api/assets/:tenant           paths, types, sizes and hashes
//!     DELETE /api/assets/:tenant/:path*

const std = @import("std");

const context_mod = @import("../../../lib/http/context.zig");
const response_mod = @import("../../../lib/http/response.zig");
const service_mod = @import("../../functions/service.zig");
const static_assets = @import("../../static_assets.zig");

const Context = context_mod.Context;

fn unavailable(ctx: *Context) !void {
    try ctx.res.setJsonStatus(.service_unavailable, .{ .@"error" = "functions_unavailable", .message = "the functions runtime is not running" });
}

fn fail(ctx: *Context, status: response_mod.Status, code: []const u8, message: []const u8) !void {
    try ctx.res.setJsonStatus(status, .{ .@"error" = code, .message = message });
}

/// The decoded asset path, owned by `ctx.allocator`.
fn assetPath(ctx: *Context) !?[]u8 {
    return ctx.paramAlloc("path");
}

pub fn serve(ctx: *Context) !void {
    const service = ctx.services.functions orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    const path = (try assetPath(ctx)) orelse return ctx.res.setText(.not_found, "not found\n");
    defer ctx.allocator.free(path);
    // The type comes from the path, as it did at upload: a static string.
    const content_type = static_assets.contentType(path) orelse return ctx.res.setText(.not_found, "not found\n");

    const if_none_match = ctx.req.header("If-None-Match");
    // A revalidation reads only the hash, not the bytes.
    var asset = (try service.getAsset(ctx.allocator, tenant, path, if_none_match == null)) orelse
        return ctx.res.setText(.not_found, "not found\n");
    defer asset.deinit(ctx.allocator);

    var etag_buffer: [66]u8 = undefined;
    try ctx.res.setOwnedHeader("ETag", try std.fmt.bufPrint(&etag_buffer, "\"{s}\"", .{&asset.sha256}));
    try ctx.res.setHeader("Cache-Control", static_assets.cache_control);
    try ctx.res.setHeader("X-Content-Type-Options", "nosniff");
    if (static_assets.isSvg(content_type)) try ctx.res.setHeader("Content-Security-Policy", static_assets.svg_policy);
    if (if_none_match) |tags| {
        if (static_assets.matchesEtag(tags, &asset.sha256)) return ctx.res.setText(.not_modified, "");
        // Stale: read the bytes after all.
        const full = (try service.getAsset(ctx.allocator, tenant, path, true)) orelse return ctx.res.setText(.not_found, "not found\n");
        asset.deinit(ctx.allocator);
        asset = full;
    }
    // The response frees the bytes.
    const body = asset.body;
    asset.body = &.{};
    ctx.res.setOwnedBody(.ok, content_type, body);
}

pub fn put(ctx: *Context) !void {
    const service = ctx.services.functions orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    const path = (try assetPath(ctx)) orelse return fail(ctx, .bad_request, "invalid_path", "an asset path is required");
    defer ctx.allocator.free(path);
    const saved = service.putAsset(tenant, path, ctx.req.body) catch |err| return switch (err) {
        error.InvalidName => fail(ctx, .bad_request, "invalid_name", "tenant names use lowercase letters, digits, '-' and '_' (at most 64)"),
        error.InvalidAssetPath => fail(ctx, .bad_request, "invalid_path", "asset paths are 1-16 segments of A-Z a-z 0-9 . _ - (not starting with .), at most 255 bytes, ending in an allowed extension (css, js, mjs, json, map, txt, csv, png, jpg, jpeg, gif, webp, avif, ico, svg, woff, woff2, ttf, otf, pdf, wasm, mp3, mp4, webm)"),
        error.AssetTooLarge => fail(ctx, .payload_too_large, "asset_too_large", "an asset is at most 8 MiB"),
        error.TooManyAssets => fail(ctx, .payload_too_large, "too_many_assets", "a tenant has at most 1000 assets"),
        error.TenantQuotaExceeded => fail(ctx, .payload_too_large, "asset_quota_exceeded", "a tenant's assets are at most 128 MiB in all"),
        else => err,
    };
    const status: response_mod.Status = if (saved.result == .created) .created else .ok;
    try ctx.res.setJsonStatus(status, .{
        .tenant = tenant,
        .path = path,
        .contentType = saved.content_type,
        .size = ctx.req.body.len,
        .sha256 = &saved.sha256,
        .result = @tagName(saved.result),
    });
}

pub fn list(ctx: *Context) !void {
    const service = ctx.services.functions orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    const infos = try service.listAssets(ctx.allocator, tenant);
    defer service_mod.freeAssetInfos(ctx.allocator, infos);
    const Item = struct { path: []const u8, contentType: []const u8, size: i64, sha256: []const u8, updatedAtMs: i64 };
    const items = try ctx.allocator.alloc(Item, infos.len);
    defer ctx.allocator.free(items);
    var total: i64 = 0;
    for (infos, items) |*info, *item| {
        item.* = .{ .path = info.path, .contentType = info.content_type, .size = info.size, .sha256 = &info.sha256, .updatedAtMs = info.updated_at_ms };
        total += info.size;
    }
    try ctx.res.setJson(.{ .tenant = tenant, .assets = items, .totalBytes = total });
}

pub fn delete(ctx: *Context) !void {
    const service = ctx.services.functions orelse return unavailable(ctx);
    const tenant = ctx.param("tenant") orelse return error.BadRequest;
    const path = (try assetPath(ctx)) orelse return fail(ctx, .bad_request, "invalid_path", "an asset path is required");
    defer ctx.allocator.free(path);
    service.deleteAsset(tenant, path) catch |err| return switch (err) {
        error.AssetNotFound => fail(ctx, .not_found, "asset_not_found", "no such asset"),
        else => err,
    };
    ctx.res.setText(.no_content, "");
}

const testing = std.testing;
const request_mod = @import("../../../lib/http/request.zig");
const services_mod = @import("../../../lib/http/services.zig");

fn testContext(fixture: anytype, method: request_mod.Method, tenant: []const u8, path: []const u8, body: []const u8, headers: []const request_mod.Header) !Context {
    var services: services_mod.Services = undefined;
    services.functions = fixture.service;
    var ctx = Context.init(testing.allocator, services, request_mod.Request.init(method, "/", "/", body, headers));
    errdefer ctx.deinit();
    try ctx.setParams(&.{ .{ .name = "tenant", .value = tenant }, .{ .name = "path", .value = path } });
    return ctx;
}

fn header(ctx: *const Context, name: []const u8) ?[]const u8 {
    for (ctx.res.headers.items) |item| if (std.ascii.eqlIgnoreCase(item.name, name)) return item.value;
    return null;
}

test "assets upload, serve with ETags and types, and delete" {
    const service_test = @import("../../functions/service_test.zig");
    var fixture: service_test.Fixture = undefined;
    try fixture.initWith(.{});
    defer fixture.deinit();

    var created = try testContext(&fixture, .PUT, "acme", "css/app.css", "body { color: red }", &.{});
    defer created.deinit();
    try put(&created);
    try testing.expectEqual(.created, created.res.status);
    try testing.expect(std.mem.find(u8, created.res.body, "\"result\":\"created\"") != null);
    var again = try testContext(&fixture, .PUT, "acme", "css/app.css", "body { color: red }", &.{});
    defer again.deinit();
    try put(&again);
    try testing.expectEqual(.ok, again.res.status);
    try testing.expect(std.mem.find(u8, again.res.body, "\"result\":\"unchanged\"") != null);

    // Percent-encoded segments are decoded before the path is checked.
    var served = try testContext(&fixture, .GET, "acme", "css/app%2Ecss", "", &.{});
    defer served.deinit();
    try serve(&served);
    try testing.expectEqual(.ok, served.res.status);
    try testing.expectEqualStrings("text/css; charset=utf-8", served.res.content_type.?);
    try testing.expectEqualStrings("body { color: red }", served.res.body);
    try testing.expectEqualStrings("nosniff", header(&served, "X-Content-Type-Options").?);
    try testing.expectEqualStrings(static_assets.cache_control, header(&served, "Cache-Control").?);
    try testing.expect(header(&served, "Content-Security-Policy") == null);
    const etag = try testing.allocator.dupe(u8, header(&served, "ETag").?);
    defer testing.allocator.free(etag);
    try testing.expectEqual(@as(usize, 66), etag.len);

    var fresh = try testContext(&fixture, .GET, "acme", "css/app.css", "", &.{.{ .name = "If-None-Match", .value = etag }});
    defer fresh.deinit();
    try serve(&fresh);
    try testing.expectEqual(.not_modified, fresh.res.status);
    try testing.expectEqual(@as(usize, 0), fresh.res.body.len);
    var stale = try testContext(&fixture, .GET, "acme", "css/app.css", "", &.{.{ .name = "If-None-Match", .value = "\"old\"" }});
    defer stale.deinit();
    try serve(&stale);
    try testing.expectEqual(.ok, stale.res.status);
    try testing.expectEqualStrings("body { color: red }", stale.res.body);

    var svg = try testContext(&fixture, .PUT, "acme", "icon.svg", "<svg xmlns=\"http://www.w3.org/2000/svg\"><script>alert(1)</script></svg>", &.{});
    defer svg.deinit();
    try put(&svg);
    var svg_served = try testContext(&fixture, .GET, "acme", "icon.svg", "", &.{});
    defer svg_served.deinit();
    try serve(&svg_served);
    try testing.expectEqualStrings("image/svg+xml", svg_served.res.content_type.?);
    try testing.expectEqualStrings(static_assets.svg_policy, header(&svg_served, "Content-Security-Policy").?);

    const refused = [_]struct { []const u8, []const u8, response_mod.Status }{
        .{ "acme", "index.html", .bad_request },
        .{ "acme", "../secret.css", .bad_request },
        .{ "acme", ".env.js", .bad_request },
        .{ "Acme", "app.css", .bad_request },
    };
    for (refused) |case| {
        var ctx = try testContext(&fixture, .PUT, case[0], case[1], "x", &.{});
        defer ctx.deinit();
        try put(&ctx);
        try testing.expectEqual(case[2], ctx.res.status);
    }
    const big = try testing.allocator.alloc(u8, static_assets.max_asset_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    var too_big = try testContext(&fixture, .PUT, "acme", "big.txt", big, &.{});
    defer too_big.deinit();
    try put(&too_big);
    try testing.expectEqual(.payload_too_large, too_big.res.status);

    for ([_][2][]const u8{ .{ "acme", "missing.css" }, .{ "globex", "css/app.css" }, .{ "acme", "index.html" }, .{ "acme", "../x.css" } }) |case| {
        var ctx = try testContext(&fixture, .GET, case[0], case[1], "", &.{});
        defer ctx.deinit();
        try serve(&ctx);
        try testing.expectEqual(.not_found, ctx.res.status);
    }

    var listed = try testContext(&fixture, .GET, "acme", "", "", &.{});
    defer listed.deinit();
    try list(&listed);
    try testing.expect(std.mem.find(u8, listed.res.body, "\"path\":\"css/app.css\",\"contentType\":\"text/css; charset=utf-8\",\"size\":19") != null);
    try testing.expect(std.mem.find(u8, listed.res.body, "\"path\":\"icon.svg\"") != null);

    var deleted = try testContext(&fixture, .DELETE, "acme", "css/app.css", "", &.{});
    defer deleted.deinit();
    try delete(&deleted);
    try testing.expectEqual(.no_content, deleted.res.status);
    var gone = try testContext(&fixture, .DELETE, "acme", "css/app.css", "", &.{});
    defer gone.deinit();
    try delete(&gone);
    try testing.expectEqual(.not_found, gone.res.status);
}
