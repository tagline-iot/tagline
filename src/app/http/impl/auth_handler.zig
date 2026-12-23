//! Platform admin login/logout endpoints. The session itself is an HttpOnly
//! signed cookie, so the browser never needs to persist the submitted secret.
const std = @import("std");
const context_mod = @import("../../../lib/http/context.zig");
const authenticator_mod = @import("../../../lib/http/authenticator.zig");
const response_mod = @import("../../../lib/http/response.zig");
const time_mod = @import("../../../lib/time.zig");

const LoginBody = struct {
    username: []const u8,
    password: []const u8,
};

pub fn login(ctx: *context_mod.Context) !void {
    defer std.crypto.secureZero(u8, @constCast(ctx.req.body));
    const parsed = std.json.parseFromSlice(LoginBody, ctx.allocator, ctx.req.body, .{}) catch {
        try ctx.res.setJsonStatus(.bad_request, .{ .@"error" = "invalid_request", .message = "username and password are required" });
        return;
    };
    defer parsed.deinit();

    if (!sameOrigin(ctx)) {
        try ctx.res.setJsonStatus(.forbidden, .{ .@"error" = "cross_origin", .message = "login requests must come from this site" });
        return;
    }

    const auth = ctx.services.authenticator;
    if (auth.authenticateCredentials(parsed.value.username, parsed.value.password) == null) {
        try ctx.res.setHeader("Cache-Control", "no-store");
        try ctx.res.setJsonStatus(.unauthorized, .{ .@"error" = "invalid_credentials", .message = "The username or password is incorrect." });
        return;
    }

    const expires_at_ms = time_mod.milliTimestamp() + authenticator_mod.session_ttl_ms;
    const token = try auth.issueSession(ctx.allocator, expires_at_ms);
    defer ctx.allocator.free(token);
    var cookie = response_mod.Cookie.init(authenticator_mod.session_cookie_name, token)
        .withPath("/")
        .withMaxAge(@divTrunc(authenticator_mod.session_ttl_ms, 1000))
        .httpOnly()
        .sameSite(.strict);
    if (isHttps(ctx)) cookie = cookie.withSecure();
    try ctx.res.setCookie(cookie);
    try ctx.res.setHeader("Cache-Control", "no-store");
    try ctx.res.setJson(.{ .authenticated = true });
}

pub fn session(ctx: *context_mod.Context) !void {
    const authenticated = ctx.services.authenticator.authenticateRequest(
        ctx.allocator,
        ctx.req.header("Authorization"),
        ctx.req.header("Cookie"),
        time_mod.milliTimestamp(),
    ) catch null;
    try ctx.res.setHeader("Cache-Control", "no-store");
    try ctx.res.setJson(.{ .authenticated = authenticated != null });
}

pub fn logout(ctx: *context_mod.Context) !void {
    var cookie = response_mod.Cookie.init(authenticator_mod.session_cookie_name, "expired")
        .withPath("/")
        .withMaxAge(0)
        .httpOnly()
        .sameSite(.strict);
    if (isHttps(ctx)) cookie = cookie.withSecure();
    try ctx.res.setCookie(cookie);
    try ctx.res.setHeader("Cache-Control", "no-store");
    try ctx.res.setJson(.{ .authenticated = false });
}

fn isHttps(ctx: *context_mod.Context) bool {
    if (ctx.req.header("Origin")) |origin| {
        if (std.ascii.startsWithIgnoreCase(origin, "https://")) return true;
    }
    const forwarded = ctx.req.header("X-Forwarded-Proto") orelse return false;
    return std.ascii.eqlIgnoreCase(std.mem.trim(u8, forwarded, " \t"), "https");
}

fn sameOrigin(ctx: *context_mod.Context) bool {
    const origin = ctx.req.header("Origin") orelse return true;
    const host = ctx.req.header("Host") orelse return false;
    const scheme_end = std.mem.indexOf(u8, origin, "://") orelse return false;
    const authority = origin[scheme_end + 3 ..];
    const end = std.mem.indexOfScalar(u8, authority, '/') orelse authority.len;
    return std.ascii.eqlIgnoreCase(authority[0..end], host);
}
