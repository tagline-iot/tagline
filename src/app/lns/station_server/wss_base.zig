//! The public WSS base of the Station service and the endpoints derived
//! from it (`valid_public_wss_base`, `endpoint` and the discovery path of
//! lib/basic_station_server/basic_station_server.ml).
//!
//! OCaml parses the base with the `uri` library, which is lenient: a
//! non-numeric port or a space in the host turns into path text. This
//! parser accepts a strict subset (scheme `wss` in any case, a non-empty
//! reg-name or bracketed host, an optional numeric port, a path, and no
//! userinfo, query or fragment) and rejects the rest. For every base both
//! accept, the paths and the endpoint URI equal `Uri.path`/`Uri.to_string`
//! byte for byte (checked against the OCaml library in
//! test/wss_base_test.zig).

const std = @import("std");
const Allocator = std.mem.Allocator;

const WssBase = @This();

/// "wss://host[:port]", as `Uri.to_string` prints it.
origin: []const u8,
/// The percent-encoded path with trailing slashes removed (may be empty).
path: []const u8,
/// One allocation holding `origin` and `path`.
storage: []u8,

fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
}

fn isSubDelim(c: u8) bool {
    return switch (c) {
        '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=' => true,
        else => false,
    };
}

fn validHost(host: []const u8) bool {
    if (host.len == 0) return false;
    if (host[0] == '[') {
        if (host.len < 3 or host[host.len - 1] != ']') return false;
        for (host[1 .. host.len - 1]) |c| if (!std.ascii.isHex(c) and c != ':' and c != '.') return false;
        return true;
    }
    var i: usize = 0;
    while (i < host.len) : (i += 1) {
        const c = host[i];
        if (c == '%') {
            if (i + 2 >= host.len or !std.ascii.isHex(host[i + 1]) or !std.ascii.isHex(host[i + 2])) return false;
            i += 2;
        } else if (!isUnreserved(c) and !isSubDelim(c)) return false;
    }
    return true;
}

const Parts = struct { host: []const u8, port: ?[]const u8, path: []const u8 };

fn split(base: []const u8) ?Parts {
    const scheme_end = std.mem.indexOf(u8, base, "://") orelse return null;
    if (!std.ascii.eqlIgnoreCase(base[0..scheme_end], "wss")) return null;
    const rest = base[scheme_end + 3 ..];
    if (std.mem.indexOfAny(u8, rest, "?#") != null) return null;
    const authority_end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const authority = rest[0..authority_end];
    if (std.mem.indexOfScalar(u8, authority, '@') != null) return null;
    // A bracketed IPv6 host may contain colons; the port follows `]`.
    const host_end = if (authority.len > 0 and authority[0] == '[')
        (std.mem.indexOfScalar(u8, authority, ']') orelse return null) + 1
    else
        std.mem.indexOfScalar(u8, authority, ':') orelse authority.len;
    const host = authority[0..host_end];
    if (!validHost(host)) return null;
    var port: ?[]const u8 = null;
    if (host_end < authority.len) {
        if (authority[host_end] != ':') return null;
        const digits = authority[host_end + 1 ..];
        for (digits) |c| if (!std.ascii.isDigit(c)) return null;
        if (digits.len > 0) port = digits;
    }
    return .{ .host = host, .port = port, .path = rest[authority_end..] };
}

/// The host used for TLS certificate identity validation, without IPv6 brackets.
pub fn hostname(base: []const u8) ?[]const u8 {
    const host = (split(base) orelse return null).host;
    return if (host[0] == '[') host[1 .. host.len - 1] else host;
}

/// Checks the public discovery endpoint without opening a socket.
pub fn valid(base: []const u8) bool {
    return split(base) != null;
}

/// Writes `path` as `Uri.path` re-encodes it: unreserved and sub-delimiter
/// characters, `:`, `@`, `/` and well-formed `%XX` escapes stay; any other
/// byte becomes `%XX` (uppercase).
fn writePath(w: *std.Io.Writer, path: []const u8) std.Io.Writer.Error!void {
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        const c = path[i];
        if (c == '%' and i + 2 < path.len and std.ascii.isHex(path[i + 1]) and std.ascii.isHex(path[i + 2])) {
            try w.writeAll(path[i .. i + 3]);
            i += 2;
        } else if (isUnreserved(c) or isSubDelim(c) or c == ':' or c == '@' or c == '/') {
            try w.writeByte(c);
        } else {
            try w.print("%{X:0>2}", .{c});
        }
    }
}

/// Parses and normalizes a base. `error.InvalidArgument` matches the OCaml
/// `Invalid_argument "Station invalid public WSS base"`.
pub fn parse(gpa: Allocator, base: []const u8) (Allocator.Error || error{InvalidArgument})!WssBase {
    const parts = split(base) orelse return error.InvalidArgument;
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    w.print("wss://{s}", .{parts.host}) catch return error.OutOfMemory;
    if (parts.port) |port| w.print(":{s}", .{port}) catch return error.OutOfMemory;
    const origin_len = out.written().len;
    writePath(w, parts.path) catch return error.OutOfMemory;
    var path_end = out.written().len;
    while (path_end > origin_len and out.written()[path_end - 1] == '/') path_end -= 1;
    const storage = try out.toOwnedSlice();
    return .{ .origin = storage[0..origin_len], .path = storage[origin_len..path_end], .storage = storage };
}

pub fn deinit(self: WssBase, gpa: Allocator) void {
    gpa.free(self.storage);
}

/// `data_path router`: "/gateway/<16 lowercase hex digits>".
pub fn dataPath(router: u64) [25]u8 {
    var out: [25]u8 = undefined;
    _ = std.fmt.bufPrint(&out, "/gateway/{x:0>16}", .{router}) catch unreachable;
    return out;
}

/// `Uri.path (endpoint base router)`.
pub fn endpointPath(self: WssBase, gpa: Allocator, router: u64) Allocator.Error![]u8 {
    return std.mem.concat(gpa, u8, &.{ self.path, &dataPath(router) });
}

/// `Uri.to_string (endpoint base router)`.
pub fn endpoint(self: WssBase, gpa: Allocator, router: u64) Allocator.Error![]u8 {
    return std.mem.concat(gpa, u8, &.{ self.origin, self.path, &dataPath(router) });
}

/// Whether a request target names discovery: "/router-info" or the base
/// path followed by "/router-info".
pub fn isDiscovery(self: WssBase, resource: []const u8) bool {
    const suffix = "/router-info";
    if (std.mem.eql(u8, resource, suffix)) return true;
    return resource.len == self.path.len + suffix.len and std.mem.startsWith(u8, resource, self.path) and
        std.mem.endsWith(u8, resource, suffix);
}

// PORT STATUS
// source: lib/basic_station_server/basic_station_server.ml
//   (`valid_public_wss_base`, `data_path`, `endpoint`, the base trimming in
//   `create`, the discovery check in `upgrade`)
// status: complete
// divergences: strict parser instead of `Uri.of_string` (see the module
//   doc); bases OCaml accepts only through its lenient parse are rejected.
