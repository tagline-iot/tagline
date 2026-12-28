//! Secure intake for Tagline LNS migration bundles. Upload parts are staged
//! with private permissions; the native migration runner consumes pending jobs.
const std = @import("std");
const dbstore = @import("dbstore");
const context_mod = @import("../../../lib/http/context.zig");
const source_mod = @import("../../lns/migration_source.zig");
const station_credentials_mod = @import("../../lns/station_credentials.zig");
const station_listener_mod = @import("../../lns/listeners/station_listener.zig");

// The HTTP transport caps the whole request at 64 MiB. Keep an individual
// database below that so multipart headers and the matching Join/AppKey files
// fit in one request; real OCaml LNS backups can exceed 20 MiB.
const max_part_bytes = 56 * 1024 * 1024;
const Part = struct { name: []const u8, bytes: []const u8 };

/// Download a consistent online backup of one database from the configured
/// Tagline LNS state directory. SQLite's backup API includes committed WAL
/// content while the LNS continues serving requests.
pub fn downloadDatabase(ctx: *context_mod.Context) !void {
    const kind = (try ctx.req.queryParamAlloc(ctx.allocator, "file")) orelse return invalidDatabaseDownload(ctx);
    defer ctx.allocator.free(kind);
    const file_name = if (std.mem.eql(u8, kind, "lns")) "lns.sqlite3" else if (std.mem.eql(u8, kind, "join")) "join.sqlite3" else return invalidDatabaseDownload(ctx);
    const source_dir = ctx.services.lns_station_cert_dir orelse return ctx.res.setJsonStatus(.service_unavailable, .{ .@"error" = "lns_storage_unavailable", .message = "LNS storage directory is not configured on this host" });
    const configured_path = if (std.mem.eql(u8, kind, "lns")) std.c.getenv("TAGLINE_LNS_DB_PATH") else std.c.getenv("TAGLINE_LNS_JOIN_DB_PATH");
    const source_path = if (configured_path) |path| try ctx.allocator.dupe(u8, std.mem.span(path)) else try std.fs.path.join(ctx.allocator, &.{ source_dir, file_name });
    defer ctx.allocator.free(source_path);
    const source_z = try std.mem.concatWithSentinel(ctx.allocator, u8, &.{source_path}, 0);
    defer ctx.allocator.free(source_z);
    var source = dbstore.Connection.open(source_z) catch return ctx.res.setJsonStatus(.not_found, .{ .@"error" = "lns_database_not_found", .message = "The requested LNS database is not available" });
    defer source.close() catch {};
    source.exec("PRAGMA query_only=ON; PRAGMA trusted_schema=OFF;") catch return ctx.res.setJsonStatus(.service_unavailable, .{ .@"error" = "lns_database_unavailable", .message = "Could not prepare the source database for backup" });
    source.setBusyTimeout(5_000) catch {};

    const parent = std.fs.path.dirname(ctx.services.control_db_path) orelse ".";
    const migration_dir = try std.fs.path.join(ctx.allocator, &.{ parent, "lns-migrations" });
    defer ctx.allocator.free(migration_dir);
    try mkdirPrivate(migration_dir);
    const export_dir = try std.fs.path.join(ctx.allocator, &.{ parent, "lns-migrations", "downloads" });
    defer ctx.allocator.free(export_dir);
    try mkdirPrivate(export_dir);
    const id = randomId();
    const snapshot_name = try std.fmt.allocPrint(ctx.allocator, "{s}-{s}.sqlite3", .{ kind, &id });
    defer ctx.allocator.free(snapshot_name);
    const snapshot_path = try std.fs.path.join(ctx.allocator, &.{ export_dir, snapshot_name });
    defer ctx.allocator.free(snapshot_path);
    try createEmptyPrivate(snapshot_path);
    var transferred = false;
    defer if (!transferred) unlinkPath(ctx.allocator, snapshot_path);
    const snapshot_z = try std.mem.concatWithSentinel(ctx.allocator, u8, &.{snapshot_path}, 0);
    defer ctx.allocator.free(snapshot_z);
    var snapshot = dbstore.Connection.open(snapshot_z) catch return ctx.res.setJsonStatus(.service_unavailable, .{ .@"error" = "lns_backup_failed", .message = "Could not create the database backup" });
    defer snapshot.close() catch {};
    snapshot.copyFrom(source) catch return ctx.res.setJsonStatus(.service_unavailable, .{ .@"error" = "lns_backup_failed", .message = "Could not create a consistent SQLite backup" });
    try ctx.res.setTemporaryFile(snapshot_path, "application/vnd.sqlite3");
    try ctx.res.setHeader("Content-Disposition", try std.fmt.allocPrint(ctx.allocator, "attachment; filename=\"{s}\"", .{file_name}));
    try ctx.res.setHeader("Cache-Control", "no-store");
    transferred = true;
}

pub fn upload(ctx: *context_mod.Context) !void {
    defer std.crypto.secureZero(u8, @constCast(ctx.req.body));
    const boundary = multipartBoundary(ctx.req.header("Content-Type") orelse return badRequest(ctx));
    const parts = parseParts(ctx.allocator, ctx.req.body, boundary orelse {
        try badRequest(ctx);
        return;
    }) catch {
        try badRequest(ctx);
        return;
    };
    defer ctx.allocator.free(parts);
    var lns: ?[]const u8 = null;
    var join: ?[]const u8 = null;
    var legacy_keys: ?[]const u8 = null;
    var station_credentials: ?[]const u8 = null;
    var station_client_map: ?[]const u8 = null;
    for (parts) |part| {
        const target: *?[]const u8 = if (std.mem.eql(u8, part.name, "lns_db")) &lns else if (std.mem.eql(u8, part.name, "join_db")) &join else if (std.mem.eql(u8, part.name, "app_keys")) &legacy_keys else if (std.mem.eql(u8, part.name, "station_credentials")) &station_credentials else if (std.mem.eql(u8, part.name, "station_client_map")) &station_client_map else return badRequest(ctx);
        if (target.* != null or part.bytes.len == 0 or part.bytes.len > max_part_bytes) return badRequest(ctx);
        target.* = part.bytes;
    }
    const lns_bytes = lns orelse return badRequest(ctx);
    const join_bytes = join orelse return badRequest(ctx);
    // Older import forms included an AppKey export. Tagline stores AppKeys in
    // join.sqlite3, which is the authoritative source used by the importer.
    if (!isSqlite(lns_bytes) or !isSqlite(join_bytes)) return badRequest(ctx);
    if (station_credentials) |contents| {
        var parsed_credentials = station_credentials_mod.parse(ctx.allocator, contents) catch return badRequest(ctx);
        defer parsed_credentials.deinit(ctx.allocator);
    }
    if (station_client_map) |contents| {
        var diagnostic: ?station_listener_mod.Diagnostic = null;
        var parsed_map = station_listener_mod.parseCertificateMap(ctx.allocator, contents, &diagnostic) catch return badRequest(ctx);
        defer parsed_map.deinit(ctx.allocator);
    }

    const id = randomId();
    const parent = std.fs.path.dirname(ctx.services.control_db_path) orelse ".";
    const root = try std.fs.path.join(ctx.allocator, &.{ parent, "lns-migrations" });
    defer ctx.allocator.free(root);
    try mkdirPrivate(root);
    const job_dir = try std.fs.path.join(ctx.allocator, &.{ root, &id });
    defer ctx.allocator.free(job_dir);
    try mkdirNewPrivate(job_dir);
    errdefer removeJob(job_dir);
    try writePrivate(job_dir, "lns.sqlite3", lns_bytes);
    try writePrivate(job_dir, "join.sqlite3", join_bytes);
    try writePrivate(job_dir, "station-credentials", station_credentials orelse "");
    try writePrivate(job_dir, "station-client-map", station_client_map orelse "");
    const lns_path = try std.fs.path.join(ctx.allocator, &.{ job_dir, "lns.sqlite3" });
    defer ctx.allocator.free(lns_path);
    const join_path = try std.fs.path.join(ctx.allocator, &.{ job_dir, "join.sqlite3" });
    defer ctx.allocator.free(join_path);
    const inventory = source_mod.inspect(ctx.allocator, lns_path, join_path) catch {
        try badRequest(ctx);
        return;
    };
    const manifest = try std.fmt.allocPrint(ctx.allocator, "{{\"id\":\"{s}\",\"status\":\"pending\",\"tenants\":{d},\"gateways\":{d},\"applications\":{d},\"deviceGroups\":{d},\"deviceProfiles\":{d},\"devices\":{d},\"credentials\":{d}}}\n", .{
        &id, inventory.tenants, inventory.gateways, inventory.applications, inventory.device_groups, inventory.device_profiles, inventory.devices, inventory.credentials,
    });
    defer ctx.allocator.free(manifest);
    try writePrivate(job_dir, "job.json", manifest);
    const station_credentials_path = if (station_credentials != null) try std.fs.path.join(ctx.allocator, &.{ job_dir, "station-credentials" }) else null;
    defer if (station_credentials_path) |path| ctx.allocator.free(path);
    const station_client_map_path = if (station_client_map != null) try std.fs.path.join(ctx.allocator, &.{ job_dir, "station-client-map" }) else null;
    defer if (station_client_map_path) |path| ctx.allocator.free(path);
    try ctx.res.setJsonStatus(.accepted, .{ .id = &id, .status = "pending", .station_credentials_path = station_credentials_path, .station_client_map_path = station_client_map_path });
}

pub fn status(ctx: *context_mod.Context) !void {
    const raw_id = (try ctx.paramAlloc("id")) orelse return error.BadRequest;
    defer ctx.allocator.free(raw_id);
    if (raw_id.len != 32) return notFound(ctx);
    for (raw_id) |byte| if (!std.ascii.isHex(byte) or std.ascii.isUpper(byte)) return notFound(ctx);
    const parent = std.fs.path.dirname(ctx.services.control_db_path) orelse ".";
    const job_dir = try std.fs.path.join(ctx.allocator, &.{ parent, "lns-migrations", raw_id });
    defer ctx.allocator.free(job_dir);
    for ([_][]const u8{ "lns.sqlite3", "join.sqlite3", "station-credentials", "station-client-map", "job.json" }) |name| {
        const path = try std.fs.path.join(ctx.allocator, &.{ job_dir, name });
        defer ctx.allocator.free(path);
        const z = try std.mem.concatWithSentinel(ctx.allocator, u8, &.{path}, 0);
        defer ctx.allocator.free(z);
        const fd = std.c.open(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true });
        if (fd < 0) return notFound(ctx);
        _ = std.c.close(fd);
    }
    const lns_path = try std.fs.path.join(ctx.allocator, &.{ job_dir, "lns.sqlite3" });
    defer ctx.allocator.free(lns_path);
    const join_path = try std.fs.path.join(ctx.allocator, &.{ job_dir, "join.sqlite3" });
    defer ctx.allocator.free(join_path);
    const inventory = source_mod.inspect(ctx.allocator, lns_path, join_path) catch return notFound(ctx);
    const manifest_path = try std.fs.path.join(ctx.allocator, &.{ job_dir, "job.json" });
    defer ctx.allocator.free(manifest_path);
    const manifest = readManifest(ctx.allocator, manifest_path) catch return notFound(ctx);
    defer manifest.deinit();
    try ctx.res.setJson(.{ .id = raw_id, .status = manifest.value.status, .inventory = inventory });
}

const Manifest = struct { id: []const u8, status: []const u8 };

fn readManifest(allocator: std.mem.Allocator, path: []const u8) !std.json.Parsed(Manifest) {
    const z = try std.mem.concatWithSentinel(allocator, u8, &.{path}, 0);
    defer allocator.free(z);
    const fd = std.c.open(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true });
    if (fd < 0) return error.InvalidManifest;
    defer _ = std.c.close(fd);
    var bytes: [4096]u8 = undefined;
    const length = std.c.read(fd, &bytes, bytes.len);
    if (length <= 0) return error.InvalidManifest;
    return std.json.parseFromSlice(Manifest, allocator, bytes[0..@intCast(length)], .{ .ignore_unknown_fields = true });
}

fn multipartBoundary(content_type: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, content_type, "multipart/form-data;")) return null;
    var it = std.mem.tokenizeScalar(u8, content_type["multipart/form-data;".len..], ';');
    while (it.next()) |parameter| {
        const item = std.mem.trim(u8, parameter, " \t");
        if (!std.mem.startsWith(u8, item, "boundary=")) continue;
        const value = std.mem.trim(u8, item["boundary=".len..], "\" \t");
        if (value.len == 0 or value.len > 70 or std.mem.indexOfAny(u8, value, "\r\n\x00") != null) return null;
        return value;
    }
    return null;
}

fn parseParts(allocator: std.mem.Allocator, body: []const u8, boundary: []const u8) ![]Part {
    const marker = try std.fmt.allocPrint(allocator, "--{s}", .{boundary});
    defer allocator.free(marker);
    const next_marker = try std.fmt.allocPrint(allocator, "\r\n--{s}", .{boundary});
    defer allocator.free(next_marker);
    var result: std.ArrayList(Part) = .empty;
    errdefer result.deinit(allocator);
    if (!std.mem.startsWith(u8, body, marker)) return error.InvalidMultipart;
    var rest = body[marker.len..];
    while (std.mem.startsWith(u8, rest, "\r\n")) {
        rest = rest[2..];
        const header_end = std.mem.indexOf(u8, rest, "\r\n\r\n") orelse return error.InvalidMultipart;
        const headers = rest[0..header_end];
        const name = dispositionName(headers) orelse return error.InvalidMultipart;
        const data = rest[header_end + 4 ..];
        const data_end = std.mem.indexOf(u8, data, next_marker) orelse return error.InvalidMultipart;
        try result.append(allocator, .{ .name = name, .bytes = data[0..data_end] });
        rest = data[data_end + next_marker.len ..];
        if (std.mem.startsWith(u8, rest, "--")) break;
    }
    if (result.items.len < 2 or result.items.len > 5) return error.InvalidMultipart;
    return result.toOwnedSlice(allocator);
}

fn dispositionName(headers: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, headers, "\r\n");
    while (lines.next()) |line| {
        if (!std.ascii.startsWithIgnoreCase(line, "Content-Disposition:")) continue;
        const marker = "name=\"";
        const at = std.mem.indexOf(u8, line, marker) orelse return null;
        const start = at + marker.len;
        const end = std.mem.indexOfScalarPos(u8, line, start, '"') orelse return null;
        return line[start..end];
    }
    return null;
}

fn isSqlite(bytes: []const u8) bool {
    return bytes.len >= 16 and std.mem.eql(u8, bytes[0..16], "SQLite format 3\x00");
}

fn randomId() [32]u8 {
    var bytes: [16]u8 = undefined;
    std.c.arc4random_buf(&bytes, bytes.len);
    return std.fmt.bytesToHex(bytes, .lower);
}

fn mkdirPrivate(path: []const u8) !void {
    const z = try std.mem.concatWithSentinel(std.heap.page_allocator, u8, &.{path}, 0);
    defer std.heap.page_allocator.free(z);
    if (std.c.mkdir(z, 0o700) != 0 and std.c._errno().* != @as(i32, @intCast(@backingInt(std.c.E.EXIST)))) return error.MigrationStorageUnavailable;
    const fd = std.c.open(z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true });
    if (fd < 0) return error.MigrationStorageUnavailable;
    defer _ = std.c.close(fd);
    if (std.c.fchmod(fd, 0o700) != 0) return error.MigrationStorageUnavailable;
}

fn mkdirNewPrivate(path: []const u8) !void {
    const z = try std.mem.concatWithSentinel(std.heap.page_allocator, u8, &.{path}, 0);
    defer std.heap.page_allocator.free(z);
    if (std.c.mkdir(z, 0o700) != 0) return error.MigrationStorageUnavailable;
}

fn writePrivate(directory: []const u8, name: []const u8, bytes: []const u8) !void {
    const path = try std.fs.path.join(std.heap.page_allocator, &.{ directory, name });
    defer std.heap.page_allocator.free(path);
    const z = try std.mem.concatWithSentinel(std.heap.page_allocator, u8, &.{path}, 0);
    defer std.heap.page_allocator.free(z);
    const fd = std.c.open(z, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.MigrationStorageUnavailable;
    defer _ = std.c.close(fd);
    var offset: usize = 0;
    while (offset < bytes.len) {
        const n = std.c.write(fd, bytes[offset..].ptr, bytes.len - offset);
        if (n <= 0) return error.MigrationStorageUnavailable;
        offset += @intCast(n);
    }
}

fn createEmptyPrivate(path: []const u8) !void {
    const z = try std.mem.concatWithSentinel(std.heap.page_allocator, u8, &.{path}, 0);
    defer std.heap.page_allocator.free(z);
    const fd = std.c.open(z, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) return error.MigrationStorageUnavailable;
    _ = std.c.close(fd);
}

fn unlinkPath(allocator: std.mem.Allocator, path: []const u8) void {
    const z = std.mem.concatWithSentinel(allocator, u8, &.{path}, 0) catch return;
    defer allocator.free(z);
    _ = std.c.unlink(z);
}

fn removeJob(directory: []const u8) void {
    for ([_][]const u8{ "job.json", "station-credentials", "station-client-map", "join.sqlite3", "lns.sqlite3" }) |name| {
        const path = std.fs.path.join(std.heap.page_allocator, &.{ directory, name }) catch continue;
        defer std.heap.page_allocator.free(path);
        const z = std.mem.concatWithSentinel(std.heap.page_allocator, u8, &.{path}, 0) catch continue;
        defer std.heap.page_allocator.free(z);
        _ = std.c.unlink(z);
    }
    const z = std.mem.concatWithSentinel(std.heap.page_allocator, u8, &.{directory}, 0) catch return;
    defer std.heap.page_allocator.free(z);
    _ = std.c.rmdir(z);
}

fn badRequest(ctx: *context_mod.Context) !void {
    try ctx.res.setJsonStatus(.bad_request, .{ .@"error" = "invalid_migration_upload", .message = "upload lns_db and join_db multipart files; both databases must be SQLite files" });
}

fn invalidDatabaseDownload(ctx: *context_mod.Context) !void {
    try ctx.res.setJsonStatus(.bad_request, .{ .@"error" = "invalid_database_download", .message = "file must be lns or join" });
}

fn notFound(ctx: *context_mod.Context) !void {
    try ctx.res.setJsonStatus(.not_found, .{ .@"error" = "migration_not_found", .message = "no staged migration has that id" });
}
