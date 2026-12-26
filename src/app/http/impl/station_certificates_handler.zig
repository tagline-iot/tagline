//! Platform admin management for Basic Station mTLS material.
const std = @import("std");
const builtin = @import("builtin");
const context_mod = @import("../../../lib/http/context.zig");

const Request = struct {
    host: []const u8,
    gateway_eui: []const u8 = "a84041ffff24a4b8",
    regenerate: bool = false,
};
const File = struct { id: []const u8, name: []const u8 };
const files = [_]File{
    .{ .id = "gateway-ca", .name = "tc.trust.crt" },
    .{ .id = "gateway-cert", .name = "tc.crt" },
    .{ .id = "gateway-key", .name = "tc.key" },
    .{ .id = "server-cert", .name = "station-cert.pem" },
    .{ .id = "server-key", .name = "station-key.pem" },
    .{ .id = "issuing-ca", .name = "station-dev-ca.pem" },
    .{ .id = "issuing-ca-key", .name = "station-dev-ca-key.pem" },
    .{ .id = "client-map", .name = "station-client-map" },
    .{ .id = "ca-serial", .name = "station-dev-ca.srl" },
};

pub fn status(ctx: *context_mod.Context) !void {
    if (ctx.req.queryParam("file") != null) return download(ctx);
    const dir = ctx.services.lns_station_cert_dir orelse return unavailable(ctx);
    const result = try ctx.allocator.alloc(bool, files.len);
    defer ctx.allocator.free(result);
    for (files, 0..) |file, i| result[i] = fileExists(ctx.allocator, dir, file.name);
    try ctx.res.setJson(.{ .configured = true, .files = result });
}

pub fn download(ctx: *context_mod.Context) !void {
    const id = (try ctx.req.queryParamAlloc(ctx.allocator, "file")) orelse return error.BadRequest;
    defer ctx.allocator.free(id);
    const dir = ctx.services.lns_station_cert_dir orelse return unavailable(ctx);
    for (files) |file| {
        if (!std.mem.eql(u8, id, file.id)) continue;
        const path = try std.fs.path.join(ctx.allocator, &.{ dir, file.name });
        defer ctx.allocator.free(path);
        ctx.res.setFile(path, "application/x-pem-file") catch |err| {
            if (err == error.FileNotFound) {
                try ctx.res.setJsonStatus(.not_found, .{ .@"error" = "certificate_not_found" });
                return;
            }
            return err;
        };
        try ctx.res.setHeader("Content-Disposition", try std.fmt.allocPrint(ctx.allocator, "attachment; filename=\"{s}\"", .{file.name}));
        try ctx.res.setHeader("Cache-Control", "no-store");
        return;
    }
    try ctx.res.setJsonStatus(.not_found, .{ .@"error" = "certificate_not_found" });
}

pub fn generate(ctx: *context_mod.Context) !void {
    const dir = ctx.services.lns_station_cert_dir orelse return unavailable(ctx);
    const script = ctx.services.lns_station_cert_script orelse return unavailable(ctx);
    const parsed = try ctx.parseJson(Request);
    defer parsed.deinit();
    const request = parsed.value;
    if (!validHost(request.host) or !validEui(request.gateway_eui)) {
        try ctx.res.setJsonStatus(.bad_request, .{ .@"error" = "invalid_certificate_request", .message = "host must be a DNS name or IP address, and gateway_eui must contain 16 hexadecimal digits" });
        return;
    }
    const uri = try std.fmt.allocPrint(ctx.allocator, "wss://{s}", .{request.host});
    defer ctx.allocator.free(uri);

    var io_backend = std.Io.Threaded.init(ctx.allocator, .{});
    defer io_backend.deinit();
    var env_map = try currentEnvMap(ctx.allocator);
    defer env_map.deinit();
    try env_map.put("TAGLINE_LNS_DIR", dir);
    try env_map.put("TAGLINE_LNS_STATION_PUBLIC_URI", uri);
    try env_map.put("TAGLINE_LNS_STATION_GATEWAY_EUI", request.gateway_eui);
    try env_map.put("TAGLINE_LNS_STATION_REGENERATE_MTLS", if (request.regenerate) "1" else "0");
    try env_map.put("TAGLINE_LNS_STATION_REGENERATE_LEAF", if (request.regenerate) "0" else "1");
    const result = std.process.run(ctx.allocator, io_backend.io(), .{
        .argv = &.{ "/bin/bash", script },
        .environ_map = &env_map,
        .stderr_limit = .limited(8192),
        .stdout_limit = .limited(8192),
    }) catch {
        try ctx.res.setJsonStatus(.service_unavailable, .{ .@"error" = "certificate_generation_failed", .message = "Could not run the certificate generator" });
        return;
    };
    defer ctx.allocator.free(result.stdout);
    defer ctx.allocator.free(result.stderr);
    if (!result.term.success()) {
        try ctx.res.setJsonStatus(.unprocessable_entity, .{ .@"error" = "certificate_generation_failed", .message = "Certificate generation failed; check the host, EUI, and OpenSSL installation" });
        return;
    }
    try ctx.res.setJson(.{ .status = "generated", .host = request.host, .gateway_eui = request.gateway_eui, .ca_rotated = request.regenerate, .restart_required = true });
}

fn unavailable(ctx: *context_mod.Context) !void {
    try ctx.res.setJsonStatus(.service_unavailable, .{ .@"error" = "station_certificates_unavailable", .message = "Basic Station certificate storage is not configured on this host" });
}
fn validEui(value: []const u8) bool {
    if (value.len != 16) return false;
    for (value) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}
fn validHost(value: []const u8) bool {
    if (value.len == 0 or value.len > 253 or std.mem.indexOfAny(u8, value, "/:@?# \t\r\n") != null) return false;
    for (value) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == ':')) return false;
    return true;
}
fn fileExists(allocator: std.mem.Allocator, dir: []const u8, name: []const u8) bool {
    const path = std.fs.path.join(allocator, &.{ dir, name }) catch return false;
    defer allocator.free(path);
    var io_backend = std.Io.Threaded.init(allocator, .{});
    defer io_backend.deinit();
    const file = std.Io.Dir.openFileAbsolute(io_backend.io(), path, .{}) catch return false;
    defer file.close(io_backend.io());
    const stat = file.stat(io_backend.io()) catch return false;
    return stat.kind == .file;
}
fn currentEnvMap(allocator: std.mem.Allocator) !std.process.Environ.Map {
    const environ = switch (builtin.os.tag) {
        .windows => std.process.Environ{ .block = .global },
        else => std.process.Environ{ .block = .{ .slice = std.mem.span(std.c.environ) } },
    };
    return std.process.Environ.createMap(environ, allocator);
}
