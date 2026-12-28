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
//! byte for byte (checked against the OCaml library by the tests in this
//! file).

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

// `WssBase` against the OCaml `uri` library: the rows are the output of a
// scratch OCaml program run in the source switch (`Uri.of_string`, the
// `valid_public_wss_base` match, the base trimming of `create`, then
// `Uri.path`/`Uri.to_string` of the endpoint for router
// 0x0102030405060708).
const testing = std.testing;
const Accepted = struct { router_info: []const u8, data_path: []const u8, endpoint: []const u8 };

const Row = struct {
    input: []const u8,
    ocaml: union(enum) {
        accepted: Accepted,
        rejected,
        /// Accepted by OCaml only through its lenient parse (a non-numeric
        /// port or stray characters in the host become path text). The
        /// strict parser rejects these (PORTING.md §10).
        lenient,
    },
};

const rows = [_]Row{
    .{ .input = "wss://station.test", .ocaml = .{ .accepted = .{ .router_info = "/router-info", .data_path = "/gateway/0102030405060708", .endpoint = "wss://station.test/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/", .ocaml = .{ .accepted = .{ .router_info = "/router-info", .data_path = "/gateway/0102030405060708", .endpoint = "wss://station.test/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test///", .ocaml = .{ .accepted = .{ .router_info = "/router-info", .data_path = "/gateway/0102030405060708", .endpoint = "wss://station.test/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/lns/", .ocaml = .{ .accepted = .{ .router_info = "/lns/router-info", .data_path = "/lns/gateway/0102030405060708", .endpoint = "wss://station.test/lns/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/lns//", .ocaml = .{ .accepted = .{ .router_info = "/lns/router-info", .data_path = "/lns/gateway/0102030405060708", .endpoint = "wss://station.test/lns/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test:443/lns", .ocaml = .{ .accepted = .{ .router_info = "/lns/router-info", .data_path = "/lns/gateway/0102030405060708", .endpoint = "wss://station.test:443/lns/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test:", .ocaml = .{ .accepted = .{ .router_info = "/router-info", .data_path = "/gateway/0102030405060708", .endpoint = "wss://station.test/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test:abc/x", .ocaml = .lenient },
    .{ .input = "wss://[::1]:8443/a", .ocaml = .{ .accepted = .{ .router_info = "/a/router-info", .data_path = "/a/gateway/0102030405060708", .endpoint = "wss://[::1]:8443/a/gateway/0102030405060708" } } },
    .{ .input = "wss://[::1/a", .ocaml = .rejected },
    .{ .input = "wss://user@station.test", .ocaml = .rejected },
    .{ .input = "wss://@station.test", .ocaml = .rejected },
    .{ .input = "wss://station.test?", .ocaml = .rejected },
    .{ .input = "wss://station.test?a=1", .ocaml = .rejected },
    .{ .input = "wss://station.test#", .ocaml = .rejected },
    .{ .input = "wss://station.test#f", .ocaml = .rejected },
    .{ .input = "WSS://station.test", .ocaml = .{ .accepted = .{ .router_info = "/router-info", .data_path = "/gateway/0102030405060708", .endpoint = "wss://station.test/gateway/0102030405060708" } } },
    .{ .input = "Wss://Station.Test/A%20B", .ocaml = .{ .accepted = .{ .router_info = "/A%20B/router-info", .data_path = "/A%20B/gateway/0102030405060708", .endpoint = "wss://Station.Test/A%20B/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/a b", .ocaml = .{ .accepted = .{ .router_info = "/a%20b/router-info", .data_path = "/a%20b/gateway/0102030405060708", .endpoint = "wss://station.test/a%20b/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/a%2Fb/", .ocaml = .{ .accepted = .{ .router_info = "/a%2Fb/router-info", .data_path = "/a%2Fb/gateway/0102030405060708", .endpoint = "wss://station.test/a%2Fb/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/\xc3\xa4", .ocaml = .{ .accepted = .{ .router_info = "/%C3%A4/router-info", .data_path = "/%C3%A4/gateway/0102030405060708", .endpoint = "wss://station.test/%C3%A4/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/a;b", .ocaml = .{ .accepted = .{ .router_info = "/a;b/router-info", .data_path = "/a;b/gateway/0102030405060708", .endpoint = "wss://station.test/a;b/gateway/0102030405060708" } } },
    .{ .input = "ws://station.test", .ocaml = .rejected },
    .{ .input = "https://station.test", .ocaml = .rejected },
    .{ .input = "wss:///path", .ocaml = .rejected },
    .{ .input = "wss://", .ocaml = .rejected },
    .{ .input = "wss:station.test", .ocaml = .rejected },
    .{ .input = "wss:/station.test", .ocaml = .rejected },
    .{ .input = "//station.test", .ocaml = .rejected },
    .{ .input = "station.test", .ocaml = .rejected },
    .{ .input = "wss://station.test/%zz", .ocaml = .{ .accepted = .{ .router_info = "/%25zz/router-info", .data_path = "/%25zz/gateway/0102030405060708", .endpoint = "wss://station.test/%25zz/gateway/0102030405060708" } } },
    .{ .input = "wss://sta tion.test/", .ocaml = .lenient },
    .{ .input = "wss://station.test/a?b#c", .ocaml = .rejected },
    .{ .input = "wss://a:b@station.test", .ocaml = .rejected },
    .{ .input = "", .ocaml = .rejected },
    .{ .input = "wss://station.test:0", .ocaml = .{ .accepted = .{ .router_info = "/router-info", .data_path = "/gateway/0102030405060708", .endpoint = "wss://station.test:0/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/~user/", .ocaml = .{ .accepted = .{ .router_info = "/~user/router-info", .data_path = "/~user/gateway/0102030405060708", .endpoint = "wss://station.test/~user/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/a+b", .ocaml = .{ .accepted = .{ .router_info = "/a+b/router-info", .data_path = "/a+b/gateway/0102030405060708", .endpoint = "wss://station.test/a+b/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/a%", .ocaml = .{ .accepted = .{ .router_info = "/a%25/router-info", .data_path = "/a%25/gateway/0102030405060708", .endpoint = "wss://station.test/a%25/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test\\x", .ocaml = .lenient },
    .{ .input = "wss://station.test/[x]", .ocaml = .{ .accepted = .{ .router_info = "/%5Bx%5D/router-info", .data_path = "/%5Bx%5D/gateway/0102030405060708", .endpoint = "wss://station.test/%5Bx%5D/gateway/0102030405060708" } } },
    .{ .input = "wss://station.test/!$&'()*+,;=:@", .ocaml = .{ .accepted = .{ .router_info = "/!$&'()*+,;=:@/router-info", .data_path = "/!$&'()*+,;=:@/gateway/0102030405060708", .endpoint = "wss://station.test/!$&'()*+,;=:@/gateway/0102030405060708" } } },
};

test "wss base matches the OCaml uri library" {
    const router: u64 = 0x0102030405060708;
    for (rows) |row| {
        switch (row.ocaml) {
            .rejected, .lenient => {
                try testing.expect(!valid(row.input));
                try testing.expectError(error.InvalidArgument, parse(testing.allocator, row.input));
            },
            .accepted => |expected| {
                try testing.expect(valid(row.input));
                const base = try parse(testing.allocator, row.input);
                defer base.deinit(testing.allocator);
                const router_info = try std.mem.concat(testing.allocator, u8, &.{ base.path, "/router-info" });
                defer testing.allocator.free(router_info);
                try testing.expectEqualStrings(expected.router_info, router_info);
                try testing.expect(base.isDiscovery(router_info) and base.isDiscovery("/router-info"));
                const path = try base.endpointPath(testing.allocator, router);
                defer testing.allocator.free(path);
                try testing.expectEqualStrings(expected.data_path, path);
                const uri = try base.endpoint(testing.allocator, router);
                defer testing.allocator.free(uri);
                try testing.expectEqualStrings(expected.endpoint, uri);
            },
        }
    }
}
