const std = @import("std");

const app_mod = @import("../../app.zig");
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const base64 = std.base64.url_safe_no_pad;

pub const session_cookie_name = "tagline_platform_session";
pub const session_ttl_ms: i64 = 8 * 60 * 60 * 1000;

pub const Authenticator = struct {
    admin: app_mod.AdminConfig,

    pub fn authenticateBasic(self: Authenticator, allocator: std.mem.Allocator, header: ?[]const u8) !?[]const u8 {
        if (!self.admin.isConfigured()) return "anonymous";

        const value = header orelse return error.Unauthorized;
        if (!std.ascii.startsWithIgnoreCase(value, "Basic ")) return error.Unauthorized;

        const encoded = std.mem.trim(u8, value["Basic ".len..], " \t");
        const decoded_len = std.base64.standard.Decoder.calcSizeForSlice(encoded) catch return error.Unauthorized;
        const decoded = try allocator.alloc(u8, decoded_len);
        defer allocator.free(decoded);

        _ = std.base64.standard.Decoder.decode(decoded, encoded) catch return error.Unauthorized;
        const sep = std.mem.indexOfScalar(u8, decoded, ':') orelse return error.Unauthorized;
        return self.authenticateCredentials(decoded[0..sep], decoded[sep + 1 ..]) orelse error.Unauthorized;
    }

    pub fn authenticateRequest(
        self: Authenticator,
        allocator: std.mem.Allocator,
        authorization: ?[]const u8,
        cookie_header: ?[]const u8,
        now_ms: i64,
    ) !?[]const u8 {
        if (!self.admin.isConfigured()) return "anonymous";
        if (authorization) |header| return self.authenticateBasic(allocator, header);
        if (self.authenticateCookie(cookie_header, now_ms)) return self.admin.user.?;
        return error.Unauthorized;
    }

    pub fn authenticateCredentials(self: Authenticator, username: []const u8, password: []const u8) ?[]const u8 {
        if (!self.admin.isConfigured()) return null;
        if (!std.mem.eql(u8, username, self.admin.user.?)) return null;
        if (!std.mem.eql(u8, password, self.admin.pass.?)) return null;
        return self.admin.user.?;
    }

    pub fn issueSession(self: Authenticator, allocator: std.mem.Allocator, expires_at_ms: i64) ![]u8 {
        if (!self.admin.isConfigured()) return error.AdminNotConfigured;
        const claims = try std.fmt.allocPrint(allocator, "v1\n{s}\n{d}", .{ self.admin.user.?, expires_at_ms });
        defer allocator.free(claims);
        const key = sessionKey(self.admin.pass.?);
        var mac: [HmacSha256.mac_length]u8 = undefined;
        HmacSha256.create(&mac, claims, &key);
        const encoded_len = base64.Encoder.calcSize(mac.len);
        const token = try allocator.alloc(u8, 24 + encoded_len);
        errdefer allocator.free(token);
        const expiry = try std.fmt.bufPrint(token[0..24], "{d}.", .{expires_at_ms});
        _ = base64.Encoder.encode(token[expiry.len .. expiry.len + encoded_len], &mac);
        return try allocator.realloc(token, expiry.len + encoded_len);
    }

    pub fn authenticateCookie(self: Authenticator, cookie_header: ?[]const u8, now_ms: i64) bool {
        if (!self.admin.isConfigured()) return true;
        const token = cookieValue(cookie_header orelse return false, session_cookie_name) orelse return false;
        if (token.len > 96) return false;
        const separator = std.mem.indexOfScalar(u8, token, '.') orelse return false;
        const expires_at_ms = std.fmt.parseInt(i64, token[0..separator], 10) catch return false;
        if (expires_at_ms <= now_ms or expires_at_ms - now_ms > session_ttl_ms) return false;

        const encoded_mac = token[separator + 1 ..];
        if ((base64.Decoder.calcSizeForSlice(encoded_mac) catch return false) != HmacSha256.mac_length) return false;
        var actual: [HmacSha256.mac_length]u8 = undefined;
        base64.Decoder.decode(&actual, encoded_mac) catch return false;
        const claims = std.fmt.allocPrint(std.heap.page_allocator, "v1\n{s}\n{d}", .{ self.admin.user.?, expires_at_ms }) catch return false;
        defer std.heap.page_allocator.free(claims);
        const key = sessionKey(self.admin.pass.?);
        var expected: [HmacSha256.mac_length]u8 = undefined;
        HmacSha256.create(&expected, claims, &key);
        return std.crypto.timing_safe.eql([HmacSha256.mac_length]u8, actual, expected);
    }
};

fn sessionKey(password: []const u8) [HmacSha256.key_length]u8 {
    var key: [HmacSha256.key_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(password, &key, .{});
    return key;
}

fn cookieValue(header: []const u8, name: []const u8) ?[]const u8 {
    var entries = std.mem.splitScalar(u8, header, ';');
    while (entries.next()) |entry| {
        const item = std.mem.trim(u8, entry, " \t");
        const equal = std.mem.indexOfScalar(u8, item, '=') orelse continue;
        if (std.mem.eql(u8, std.mem.trim(u8, item[0..equal], " \t"), name)) {
            return std.mem.trim(u8, item[equal + 1 ..], " \t\"");
        }
    }
    return null;
}
