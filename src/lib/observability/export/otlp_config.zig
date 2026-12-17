//! Pure validation of the remote OTLP/HTTP endpoint and its authentication
//! headers.
//!
//! Export is plaintext HTTP to an IP literal on loopback only: a local
//! OpenTelemetry Collector (or agent) inside the trusted host boundary, which
//! forwards to a central collector with TLS and authentication. Non-loopback
//! hosts and `https` are rejected rather than sending telemetry or
//! credentials in clear text.
//!
//! Port of lib/observability/export/otlp_config.ml.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("../../result.zig").Result;

const loopback6: [16]u8 = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };

/// `Ipaddr.t`.
pub const Address = union(enum) {
    v4: [4]u8,
    v6: [16]u8,

    pub fn isLoopback(self: Address) bool {
        return switch (self) {
            .v4 => |a| a[0] == 127,
            .v6 => |a| std.mem.eql(u8, &a, &loopback6),
        };
    }

    /// `Ipaddr.to_string` for the addresses an endpoint can hold
    /// (127.0.0.0/8 and ::1); other IPv6 values print uncompressed.
    pub fn format(self: Address, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            .v4 => |a| try w.print("{d}.{d}.{d}.{d}", .{ a[0], a[1], a[2], a[3] }),
            .v6 => |a| {
                if (self.isLoopback()) return w.writeAll("::1");
                for (0..8) |i| {
                    if (i != 0) try w.writeByte(':');
                    try w.print("{x}", .{@as(u16, a[2 * i]) << 8 | a[2 * i + 1]});
                }
            },
        }
    }
};

pub fn isLoopback(address: Address) bool {
    return address.isLoopback();
}

/// Dotted decimal, four parts of 0..255 without leading zeros (as Ipaddr).
fn parseV4(text: []const u8) ?[4]u8 {
    var out: [4]u8 = undefined;
    var parts = std.mem.splitScalar(u8, text, '.');
    var i: usize = 0;
    while (parts.next()) |part| : (i += 1) {
        if (i == 4 or part.len == 0 or part.len > 3) return null;
        if (part.len > 1 and part[0] == '0') return null;
        var value: u16 = 0;
        for (part) |ch| {
            if (ch < '0' or ch > '9') return null;
            value = value * 10 + (ch - '0');
        }
        if (value > 255) return null;
        out[i] = @intCast(value);
    }
    return if (i == 4) out else null;
}

/// Hex groups (any number of digits, value at most 0xffff), at most one
/// `::`, optionally ending in a dotted IPv4 address.
fn parseV6(text: []const u8) ?[16]u8 {
    var groups: [8]u16 = undefined;
    var n: usize = 0;
    var gap: ?usize = null;
    var rest = text;
    if (std.mem.startsWith(u8, rest, "::")) {
        gap = 0;
        rest = rest[2..];
    } else if (rest.len == 0 or rest[0] == ':') return null;
    while (rest.len > 0) {
        const end = std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
        const part = rest[0..end];
        if (part.len == 0) return null;
        if (end == rest.len and std.mem.indexOfScalar(u8, part, '.') != null) {
            const v4 = parseV4(part) orelse return null;
            if (n + 2 > 8) return null;
            groups[n] = @as(u16, v4[0]) << 8 | v4[1];
            groups[n + 1] = @as(u16, v4[2]) << 8 | v4[3];
            n += 2;
            rest = rest[end..];
            break;
        }
        var value: u32 = 0;
        for (part) |ch| {
            const digit = std.fmt.charToDigit(ch, 16) catch return null;
            value = value * 16 + digit;
            if (value > 0xffff) return null;
        }
        if (n == 8) return null;
        groups[n] = @intCast(value);
        n += 1;
        rest = rest[end..];
        if (rest.len == 0) break;
        // rest starts with ':'
        if (std.mem.startsWith(u8, rest, "::")) {
            if (gap != null) return null;
            gap = n;
            rest = rest[2..];
        } else {
            rest = rest[1..];
            if (rest.len == 0) return null;
        }
    }
    var full: [8]u16 = @splat(0);
    if (gap) |g| {
        if (n >= 8) return null;
        @memcpy(full[0..g], groups[0..g]);
        @memcpy(full[8 - (n - g) ..], groups[g..n]);
    } else {
        if (n != 8) return null;
        full = groups;
    }
    var out: [16]u8 = undefined;
    for (full, 0..) |g, i| {
        out[2 * i] = @intCast(g >> 8);
        out[2 * i + 1] = @truncate(g);
    }
    return out;
}

/// `Ipaddr.of_string`.
pub fn parseAddress(text: []const u8) ?Address {
    if (parseV4(text)) |a| return .{ .v4 = a };
    if (parseV6(text)) |a| return .{ .v6 = a };
    return null;
}

pub const Endpoint = struct {
    host: Address,
    port: u16,
    /// "" or "/prefix", without a trailing '/'. Borrows the parsed text.
    base_path: []const u8,

    /// `endpoint_to_string`: `http://HOST:PORT/PATH`.
    pub fn format(self: Endpoint, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.host) {
            .v4 => try w.print("http://{f}", .{self.host}),
            .v6 => try w.print("http://[{f}]", .{self.host}),
        }
        try w.print(":{d}{s}", .{ self.port, self.base_path });
    }

    /// `HOST:PORT`, the HTTP `Host` header.
    pub fn writeAuthority(self: Endpoint, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self.host) {
            .v4 => try w.print("{f}", .{self.host}),
            .v6 => try w.print("[{f}]", .{self.host}),
        }
        try w.print(":{d}", .{self.port});
    }
};

/// 4318, the OTLP/HTTP port.
pub const default_port: u16 = 4318;

fn parsePort(text: []const u8) Result(u16, []const u8) {
    const bad: Result(u16, []const u8) = .{ .err = "the port must be in 1..65535" };
    if (text.len == 0) return bad;
    var value: u32 = 0;
    for (text) |ch| {
        if (ch < '0' or ch > '9') return bad;
        value = value * 10 + (ch - '0');
        if (value > 65535) return bad;
    }
    if (value < 1) return bad;
    return .{ .ok = @intCast(value) };
}

const HostPort = struct { host: Address, port: u16 };

/// "ADDR[:PORT]" or "[V6][:PORT]".
fn parseAuthority(authority: []const u8) Result(HostPort, []const u8) {
    var host: []const u8 = undefined;
    var port: ?[]const u8 = null;
    if (std.mem.startsWith(u8, authority, "[")) {
        const close = std.mem.indexOfScalar(u8, authority, ']') orelse return .{ .err = "unterminated IPv6 literal" };
        host = authority[1..close];
        const rest = authority[close + 1 ..];
        if (rest.len != 0) {
            if (rest[0] != ':') return .{ .err = "unexpected text after the IPv6 literal" };
            port = rest[1..];
        }
    } else {
        var parts = std.mem.splitScalar(u8, authority, ':');
        host = parts.next().?;
        port = parts.next();
        if (parts.next() != null) return .{ .err = "an IPv6 address must be in brackets" };
    }
    const address = parseAddress(host) orelse return .{ .err = "the host must be an IP address literal" };
    const number = if (port) |p| switch (parsePort(p)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    } else default_port;
    if (!address.isLoopback()) return .{ .err = "the host must be a loopback address (no TLS in this build; export to a local collector that forwards with TLS)" };
    return .{ .ok = .{ .host = address, .port = number } };
}

fn validPathChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or switch (ch) {
        '-', '.', '_', '~', '/' => true,
        else => false,
    };
}

/// `http://ADDR[:PORT][/PATH]` where ADDR is a loopback IPv4 literal or
/// `[::1]`. No user info, query or fragment. The endpoint borrows `text`.
pub fn parseEndpoint(text: []const u8) Result(Endpoint, []const u8) {
    const rest = if (std.mem.startsWith(u8, text, "http://"))
        text[7..]
    else if (std.mem.startsWith(u8, text, "https://"))
        return .{ .err = "https is not available (no TLS in this build); use http:// to a loopback collector" }
    else
        return .{ .err = "the endpoint must start with http://" };
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..slash];
    var path = rest[slash..];
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return .{ .err = "user info is not allowed; use --otlp-headers-file" };
    for (path) |ch| if (!validPathChar(ch)) return .{ .err = "the path may contain only letters, digits and - . _ ~ /" };
    const hp = switch (parseAuthority(authority)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    while (std.mem.endsWith(u8, path, "/")) path = path[0 .. path.len - 1];
    return .{ .ok = .{ .host = hp.host, .port = hp.port, .base_path = path } };
}

pub const Header = struct { name: []const u8, value: []const u8 };

/// 32.
pub const max_headers = 32;

fn tokenChar(ch: u8) bool {
    return std.ascii.isAlphanumeric(ch) or switch (ch) {
        '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

fn valueChar(ch: u8) bool {
    return ch >= 0x20 and ch != 0x7f;
}

const reserved = [_][]const u8{ "host", "content-type", "content-length", "connection", "transfer-encoding" };

/// OCaml `String.trim`: space, \t, \n, \r and \x0c.
fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\n\r\x0c");
}

/// A one-line message naming the line number only, never a header value.
pub const HeaderError = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,

    pub fn message(self: *const HeaderError) []const u8 {
        return self.buf[0..self.len];
    }

    fn set(self: *HeaderError, comptime fmt: []const u8, args: anytype) void {
        self.len = (std.fmt.bufPrint(&self.buf, fmt, args) catch unreachable).len;
    }
};

/// The contents of a headers file: one `Name: value` per line; blank lines
/// and lines starting with '#' are ignored. Names are HTTP tokens; values are
/// trimmed and contain no control characters. Host, Content-Type,
/// Content-Length, Connection and Transfer-Encoding are reserved. The
/// headers borrow `text`; `out` holds them on success.
pub fn parseHeaders(text: []const u8, out: *[max_headers]Header, failure: *HeaderError) ?[]Header {
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 1;
    while (lines.next()) |raw| : (number += 1) {
        const line = if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw;
        const trimmed = trim(line);
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        if (n >= max_headers) {
            failure.set("more than {d} headers", .{max_headers});
            return null;
        }
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse {
            failure.set("headers line {d}: expected Name: value", .{number});
            return null;
        };
        const name = line[0..colon];
        const value = trim(line[colon + 1 ..]);
        var bad_name = name.len == 0;
        for (name) |ch| bad_name = bad_name or !tokenChar(ch);
        if (bad_name) {
            failure.set("headers line {d}: invalid header name", .{number});
            return null;
        }
        for (reserved) |r| if (std.ascii.eqlIgnoreCase(r, name)) {
            failure.set("headers line {d}: reserved header name", .{number});
            return null;
        };
        for (value) |ch| if (!valueChar(ch)) {
            failure.set("headers line {d}: control character in the value", .{number});
            return null;
        };
        out[n] = .{ .name = name, .value = value };
        n += 1;
    }
    return out[0..n];
}

// PORT STATUS
// source: lib/observability/export/otlp_config.ml (+ .mli)
// status: complete
// divergences: `Ipaddr.t` → `Address` with a local parser (IPv4 strict
//   dotted decimal; IPv6 groups of any digit count up to 0xffff, as Ipaddr
//   accepts "::00001"); `endpoint_to_string` → `Endpoint.format`;
//   results borrow the input text; `parse_headers` fills a caller array and
//   reports through `HeaderError`.
