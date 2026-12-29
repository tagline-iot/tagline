//! Stream tokens: short-lived grants to subscribe to channels of one tenant,
//! and optionally to send messages on them over WebSocket, for browsers
//! whose `EventSource` and `WebSocket` cannot send an `Authorization`
//! header (ADR-0009).
//!
//! A token is `base64url(claims) "." base64url(HMAC-SHA256(key, claims))`
//! with claims `v1 \n <tenant> \n <expires_at_ms> \n <channel>,<channel>...
//! [\n send]`.
//! `*` as a channel grants every channel of the tenant. Tokens are
//! stateless: they cannot be revoked before they expire, which bounds their
//! lifetime (at most a day).

const std = @import("std");
const os = @import("os");
const functions = @import("functions");

const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const base64 = std.base64.url_safe_no_pad;

pub const max_ttl_ms: i64 = 24 * 60 * 60_000;
pub const default_ttl_ms: i64 = 60 * 60_000;
pub const max_channels = 16;

pub const Error = error{ InvalidChannel, TooManyChannels, InvalidTtl, OutOfMemory };

pub const Access = struct {
    /// WebSocket clients may send messages, which invoke functions.
    send: bool = false,
};

pub const Signer = struct {
    key: [HmacSha256.key_length]u8,

    /// A signer keyed by `secret`, or by random bytes when it is null.
    pub fn init(secret: ?[]const u8) Signer {
        var key: [HmacSha256.key_length]u8 = undefined;
        if (secret) |value| {
            std.crypto.hash.sha2.Sha256.hash(value, &key, .{});
        } else os.randomBytes(&key);
        return .{ .key = key };
    }

    pub fn issue(self: Signer, allocator: std.mem.Allocator, tenant: []const u8, channels: []const []const u8, expires_at_ms: i64, grant: Access) Error![]u8 {
        if (channels.len == 0 or channels.len > max_channels) return error.TooManyChannels;
        for (channels) |channel| if (!std.mem.eql(u8, channel, "*") and !validChannel(channel)) return error.InvalidChannel;
        var claims: std.ArrayList(u8) = .empty;
        defer claims.deinit(allocator);
        try claims.print(allocator, "v1\n{s}\n{d}\n", .{ tenant, expires_at_ms });
        for (channels, 0..) |channel, index| {
            if (index != 0) try claims.append(allocator, ',');
            try claims.appendSlice(allocator, channel);
        }
        if (grant.send) try claims.appendSlice(allocator, "\nsend");
        var mac: [HmacSha256.mac_length]u8 = undefined;
        HmacSha256.create(&mac, claims.items, &self.key);
        const claims_len = base64.Encoder.calcSize(claims.items.len);
        const mac_len = base64.Encoder.calcSize(mac.len);
        const token = try allocator.alloc(u8, claims_len + 1 + mac_len);
        _ = base64.Encoder.encode(token[0..claims_len], claims.items);
        token[claims_len] = '.';
        _ = base64.Encoder.encode(token[claims_len + 1 ..], &mac);
        return token;
    }

    /// Whether `token` is genuine, unexpired, and grants `channel` of `tenant`.
    pub fn allows(self: Signer, token: []const u8, tenant: []const u8, channel: []const u8, now_ms: i64) bool {
        return self.access(token, tenant, channel, now_ms) != null;
    }

    /// What `token` grants on `channel` of `tenant`, or null if nothing.
    pub fn access(self: Signer, token: []const u8, tenant: []const u8, channel: []const u8, now_ms: i64) ?Access {
        const dot = std.mem.findScalar(u8, token, '.') orelse return null;
        var claims_buffer: [1024]u8 = undefined;
        const claims_len = base64.Decoder.calcSizeForSlice(token[0..dot]) catch return null;
        if (claims_len > claims_buffer.len) return null;
        const claims = claims_buffer[0..claims_len];
        base64.Decoder.decode(claims, token[0..dot]) catch return null;
        var mac: [HmacSha256.mac_length]u8 = undefined;
        if ((base64.Decoder.calcSizeForSlice(token[dot + 1 ..]) catch return null) != mac.len) return null;
        base64.Decoder.decode(&mac, token[dot + 1 ..]) catch return null;
        var expected: [HmacSha256.mac_length]u8 = undefined;
        HmacSha256.create(&expected, claims, &self.key);
        if (!std.crypto.timing_safe.eql([HmacSha256.mac_length]u8, mac, expected)) return null;

        var fields = std.mem.splitScalar(u8, claims, '\n');
        if (!std.mem.eql(u8, fields.next() orelse return null, "v1")) return null;
        if (!std.mem.eql(u8, fields.next() orelse return null, tenant)) return null;
        const expires = std.fmt.parseInt(i64, fields.next() orelse return null, 10) catch return null;
        if (now_ms >= expires) return null;
        var granted = std.mem.splitScalar(u8, fields.next() orelse return null, ',');
        while (granted.next()) |name| {
            if (std.mem.eql(u8, name, "*") or std.mem.eql(u8, name, channel)) break;
        } else return null;
        const flag = fields.next();
        if (fields.next() != null) return null;
        if (flag) |value| {
            if (!std.mem.eql(u8, value, "send")) return null;
            return .{ .send = true };
        }
        return .{};
    }
};

/// Channel names: 1-64 of `a-z 0-9 - _ .`, starting with a letter or digit.
pub const validChannel = functions.manifest.validStreamChannel;

test "tokens grant listed channels of one tenant until they expire" {
    const allocator = std.testing.allocator;
    const signer = Signer.init("secret");
    const token = try signer.issue(allocator, "acme", &.{ "metrics", "alerts" }, 10_000, .{});
    defer allocator.free(token);
    try std.testing.expect(signer.allows(token, "acme", "metrics", 9_999));
    try std.testing.expect(signer.allows(token, "acme", "alerts", 0));
    try std.testing.expect(!signer.allows(token, "acme", "metrics", 10_000));
    try std.testing.expect(!signer.allows(token, "acme", "other", 0));
    try std.testing.expect(!signer.allows(token, "globex", "metrics", 0));
    try std.testing.expect(!Signer.init("other").allows(token, "acme", "metrics", 0));

    // Tampering with either half fails.
    var forged = try allocator.dupe(u8, token);
    defer allocator.free(forged);
    forged[3] ^= 1;
    try std.testing.expect(!signer.allows(forged, "acme", "metrics", 0));
    try std.testing.expect(!signer.allows(token[0 .. token.len - 2], "acme", "metrics", 0));
    try std.testing.expect(!signer.allows("", "acme", "metrics", 0));
    try std.testing.expect(!signer.allows("abc.def", "acme", "metrics", 0));

    const any = try signer.issue(allocator, "acme", &.{"*"}, 10_000, .{ .send = true });
    defer allocator.free(any);
    try std.testing.expect(signer.allows(any, "acme", "anything", 0));
    try std.testing.expect(signer.access(any, "acme", "anything", 0).?.send);
    try std.testing.expect(!signer.access(token, "acme", "metrics", 0).?.send);
    try std.testing.expectError(error.InvalidChannel, signer.issue(allocator, "acme", &.{"Bad"}, 1, .{}));
    try std.testing.expectError(error.TooManyChannels, signer.issue(allocator, "acme", &.{}, 1, .{}));
}

test "channel names" {
    try std.testing.expect(validChannel("metrics") and validChannel("site-1.temp_c"));
    try std.testing.expect(!validChannel("") and !validChannel("Metrics") and !validChannel("-x") and !validChannel("a/b") and !validChannel("a b"));
}
