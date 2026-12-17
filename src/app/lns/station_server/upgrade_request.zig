//! The HTTP request head of a Station upgrade, parsed as the source's
//! Cohttp does: `Http.Private.Parser.parse_request` from the pinned `http`
//! library, then `Cohttp.Request.is_valid_uri`.
//!
//! The parser's quirks are kept: the method and target are tokens up to the
//! next space anywhere in the buffer, a header key is everything before the
//! next colon (it must be all tchar), leading spaces of a value are skipped
//! and the value is trimmed of ` \x0c\n\r\t`. Values borrow `buf`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Header = struct { name: []const u8, value: []const u8 };

pub const Request = struct {
    meth: []const u8,
    resource: []const u8,
    /// `HTTP/1.1` (or `HTTP/1.0`).
    http_1_1: bool,
    headers: []const Header,

    /// `Cohttp.Header.get_multi`: the values of `name`, any case.
    pub fn count(self: Request, name: []const u8) usize {
        var n: usize = 0;
        for (self.headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, name)) n += 1;
        }
        return n;
    }

    /// The value when `name` occurs exactly once (`header` in the source).
    pub fn single(self: Request, name: []const u8) ?[]const u8 {
        var found: ?[]const u8 = null;
        for (self.headers) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, name)) continue;
            if (found != null) return null;
            found = h.value;
        }
        return found;
    }

    /// `Websocket.upgrade_present`: a `connection` value lists "upgrade".
    pub fn upgradePresent(self: Request) bool {
        for (self.headers) |h| {
            if (!std.ascii.eqlIgnoreCase(h.name, "connection")) continue;
            var parts = std.mem.splitScalar(u8, h.value, ',');
            while (parts.next()) |part| {
                if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, part, " \t\n\r\x0b\x0c"), "upgrade")) return true;
            }
        }
        return false;
    }
};

pub const Parsed = union(enum) {
    partial,
    invalid,
    ok: struct { request: Request, consumed: usize },
};

fn isTchar(c: u8) bool {
    return switch (c) {
        '0'...'9', 'a'...'z', 'A'...'Z', '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~' => true,
        else => false,
    };
}

fn isSpace(c: u8) bool {
    return switch (c) {
        ' ', '\x0c', '\n', '\r', '\t' => true,
        else => false,
    };
}

const Fail = error{ Partial, Invalid, OutOfMemory };

const Source = struct {
    buf: []const u8,
    pos: usize = 0,

    fn rest(s: *const Source) []const u8 {
        return s.buf[s.pos..];
    }

    fn token(s: *Source) Fail![]const u8 {
        const at = std.mem.indexOfScalar(u8, s.rest(), ' ') orelse return error.Partial;
        const t = s.rest()[0..at];
        s.pos += at + 1;
        return t;
    }

    fn string(s: *Source, text: []const u8) Fail!void {
        if (s.rest().len < text.len) return error.Partial;
        if (!std.mem.eql(u8, s.rest()[0..text.len], text)) return error.Invalid;
        s.pos += text.len;
    }

    fn header(s: *Source) Fail!Header {
        const colon = std.mem.indexOfScalar(u8, s.rest(), ':') orelse return error.Partial;
        if (colon == 0) return error.Invalid;
        const key = s.rest()[0..colon];
        for (key) |c| if (!isTchar(c)) return error.Invalid;
        s.pos += colon + 1;
        while (s.pos < s.buf.len and s.buf[s.pos] == ' ') s.pos += 1;
        const cr = std.mem.indexOfScalar(u8, s.rest(), '\r') orelse return error.Partial;
        const value = std.mem.trim(u8, s.rest()[0..cr], " \x0c\n\r\t");
        s.pos += cr;
        return .{ .name = key, .value = value };
    }
};

/// `Cohttp.Request.is_valid_uri`: "*", CONNECT, a URI with a scheme
/// (`([^:/?#]+):` as `Uri.of_string` reads it), or an empty or absolute path.
fn validUri(resource: []const u8, meth: []const u8) bool {
    if (std.mem.eql(u8, resource, "*") or std.mem.eql(u8, meth, "CONNECT")) return true;
    const stop = std.mem.indexOfAny(u8, resource, "/?#") orelse resource.len;
    if (std.mem.indexOfScalar(u8, resource[0..stop], ':')) |colon| if (colon > 0) return true;
    return resource.len == 0 or resource[0] == '/';
}

/// Parses a request head from the start of `buf`; headers live in `arena`.
pub fn parse(arena: Allocator, buf: []const u8) Allocator.Error!Parsed {
    var s: Source = .{ .buf = buf };
    const result = parseInner(arena, &s) catch |err| return switch (err) {
        error.Partial => .partial,
        error.Invalid => .invalid,
        error.OutOfMemory => error.OutOfMemory,
    };
    if (!validUri(result.resource, result.meth)) return .invalid;
    return .{ .ok = .{ .request = result, .consumed = s.pos } };
}

fn parseInner(arena: Allocator, s: *Source) Fail!Request {
    const meth = try s.token();
    const resource = try s.token();
    try s.string("HTTP/1.");
    if (s.rest().len < 1) return error.Partial;
    const minor = s.rest()[0];
    s.pos += 1;
    if (minor != '1' and minor != '0') return error.Invalid;
    try s.string("\r\n");
    var headers: std.ArrayList(Header) = .empty;
    while (true) {
        if (s.rest().len > 0 and s.rest()[0] == '\r') {
            try s.string("\r\n");
            break;
        }
        try headers.append(arena, try s.header());
        try s.string("\r\n");
    }
    return .{ .meth = meth, .resource = resource, .http_1_1 = minor == '1', .headers = headers.items };
}

/// `valid_key`: 24 characters that `Base64.decode` turns into 16 bytes, so
/// 22 alphabet characters and "==" (unused trailing bits are ignored).
pub fn validKey(key: []const u8) bool {
    if (key.len != 24 or !std.mem.endsWith(u8, key, "==")) return false;
    for (key[0..22]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '+' and c != '/') return false;
    }
    return true;
}

// PORT STATUS
// source: `Http.Private.Parser.request` (pinned `http` library) and
//   `Cohttp.Request.Private.Make.read`/`is_valid_uri`, `valid_key` from
//   lib/basic_station_server/basic_station_server.ml
// status: complete for request heads (no bodies)
// divergences: `Uri.of_string` scheme detection is the RFC 3986 regex
//   prefix; header values are trimmed as `to_string_trim` (never past the
//   line).
