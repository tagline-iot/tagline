//! The event a function with `"event": "request"` receives for an HTTP call
//! (ADR-0006): the whole request, shaped like an API Gateway HTTP event.
//!
//! ```json
//! {"method": "GET", "path": "/users/42", "rawPath": "/fn/acme/api/users/42",
//!  "rawQueryString": "page=2&tag=a&tag=b", "query": {"page": "2", "tag": "a,b"},
//!  "headers": {"accept": "application/json", "user-agent": "curl/8"},
//!  "cookies": {"session": "abc"},
//!  "body": null, "isBase64Encoded": false,
//!  "requestContext": {"requestId": "...", "sourceIp": "127.0.0.1",
//!                     "userAgent": "curl/8", "timeEpochMs": 1765600000000}}
//! ```
//!
//! `path` is the part after `/fn/<tenant>/<name>`, always starting with `/`,
//! as sent (not percent-decoded), with its trailing slash: `/fn/acme/api/`
//! gives `/` and `/fn/acme/api/users/` gives `/users/`. Header names are lowercase; repeated
//! headers are joined with `, ` and repeated query keys with `,`. Query keys
//! and values are decoded. Cookies come from the `Cookie` header, which is
//! not repeated in `headers`; the first of a repeated name wins. A body that
//! is not UTF-8 is base64 with `isBase64Encoded: true`; an empty body is null.

const std = @import("std");
const request_mod = @import("../../lib/http/request.zig");
const uri_mod = @import("../../lib/http/uri.zig");

pub const Options = struct {
    /// The sub-path after `/fn/<tenant>/<name>`, without its leading `/`.
    sub_path: []const u8 = "",
    request_id: ?[]const u8 = null,
    source_ip: ?[]const u8 = null,
    time_ms: i64,
    /// Leave out `Authorization`: it carried the admin credentials, which
    /// function code must not see.
    hide_authorization: bool = false,
};

pub fn writeAlloc(allocator: std.mem.Allocator, req: request_mod.Request, options: Options) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    var json: std.json.Stringify = .{ .writer = &out.writer };

    try json.beginObject();
    try json.objectField("method");
    try json.write(@tagName(req.method));
    try json.objectField("path");
    const trailing_slash = options.sub_path.len != 0 and std.mem.endsWith(u8, req.path, "/") and !std.mem.endsWith(u8, options.sub_path, "/");
    try json.write(try std.fmt.allocPrint(arena, "/{s}{s}", .{ options.sub_path, if (trailing_slash) "/" else "" }));
    try json.objectField("rawPath");
    try json.write(req.path);
    const raw_query = rawQueryString(req.target);
    try json.objectField("rawQueryString");
    try json.write(raw_query);

    try json.objectField("query");
    try writeQuery(arena, &json, raw_query);
    try json.objectField("headers");
    try writeHeaders(arena, &json, req.headers, options.hide_authorization);
    try json.objectField("cookies");
    try writeCookies(&json, req.headers);

    try json.objectField("body");
    const base64 = req.body.len != 0 and !std.unicode.utf8ValidateSlice(req.body);
    if (req.body.len == 0) {
        try json.write(null);
    } else if (base64) {
        const encoder = std.base64.standard.Encoder;
        const encoded = try arena.alloc(u8, encoder.calcSize(req.body.len));
        try json.write(encoder.encode(encoded, req.body));
    } else {
        try json.write(req.body);
    }
    try json.objectField("isBase64Encoded");
    try json.write(base64);

    try json.objectField("requestContext");
    try json.write(.{
        .requestId = options.request_id,
        .sourceIp = options.source_ip,
        .userAgent = req.header("User-Agent"),
        .timeEpochMs = options.time_ms,
    });
    try json.endObject();
    return out.toOwnedSlice();
}

fn rawQueryString(target: []const u8) []const u8 {
    const start = std.mem.findScalar(u8, target, '?') orelse return "";
    const query = target[start + 1 ..];
    return query[0 .. std.mem.findScalar(u8, query, '#') orelse query.len];
}

fn writeQuery(arena: std.mem.Allocator, json: *std.json.Stringify, raw: []const u8) !void {
    var keys: std.ArrayList([]const u8) = .empty;
    var values: std.ArrayList(std.ArrayList(u8)) = .empty;
    var pairs = std.mem.tokenizeScalar(u8, raw, '&');
    while (pairs.next()) |pair| {
        const separator = std.mem.findScalar(u8, pair, '=');
        const raw_key = if (separator) |index| pair[0..index] else pair;
        const raw_value = if (separator) |index| pair[index + 1 ..] else "";
        const key = uri_mod.percentDecodeAlloc(arena, raw_key, true) catch raw_key;
        const value = uri_mod.percentDecodeAlloc(arena, raw_value, true) catch raw_value;
        const existing = for (keys.items, 0..) |earlier, i| {
            if (std.mem.eql(u8, earlier, key)) break i;
        } else null;
        if (existing) |index| {
            try values.items[index].append(arena, ',');
            try values.items[index].appendSlice(arena, value);
        } else {
            try keys.append(arena, key);
            var joined: std.ArrayList(u8) = .empty;
            try joined.appendSlice(arena, value);
            try values.append(arena, joined);
        }
    }
    try json.beginObject();
    for (keys.items, values.items) |key, value| {
        try json.objectField(key);
        try json.write(value.items);
    }
    try json.endObject();
}

fn writeHeaders(arena: std.mem.Allocator, json: *std.json.Stringify, headers: []const request_mod.Header, hide_authorization: bool) !void {
    try json.beginObject();
    for (headers, 0..) |header, index| {
        if (std.ascii.eqlIgnoreCase(header.name, "cookie")) continue;
        if (hide_authorization and std.ascii.eqlIgnoreCase(header.name, "authorization")) continue;
        // The first header of a name writes every value of that name.
        const repeated = for (headers[0..index]) |earlier| {
            if (std.ascii.eqlIgnoreCase(earlier.name, header.name)) break true;
        } else false;
        if (repeated) continue;
        var value: std.ArrayList(u8) = .empty;
        for (headers[index..]) |later| {
            if (!std.ascii.eqlIgnoreCase(later.name, header.name)) continue;
            if (value.items.len != 0) try value.appendSlice(arena, ", ");
            try value.appendSlice(arena, later.value);
        }
        try json.objectField(try std.ascii.allocLowerString(arena, header.name));
        try json.write(value.items);
    }
    try json.endObject();
}

fn writeCookies(json: *std.json.Stringify, headers: []const request_mod.Header) !void {
    try json.beginObject();
    var seen: [64][]const u8 = undefined;
    var count: usize = 0;
    for (headers) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "cookie")) continue;
        var parts = std.mem.tokenizeScalar(u8, header.value, ';');
        while (parts.next()) |part| {
            const pair = std.mem.trim(u8, part, " \t");
            const separator = std.mem.findScalar(u8, pair, '=') orelse continue;
            const name = std.mem.trim(u8, pair[0..separator], " \t");
            if (name.len == 0) continue;
            const duplicate = for (seen[0..count]) |earlier| {
                if (std.mem.eql(u8, earlier, name)) break true;
            } else false;
            if (duplicate or count == seen.len) continue;
            seen[count] = name;
            count += 1;
            try json.objectField(name);
            try json.write(std.mem.trim(u8, pair[separator + 1 ..], " \t\""));
        }
    }
    try json.endObject();
}

test "the request event carries method, sub-path, query, headers, cookies and body" {
    const headers = [_]request_mod.Header{
        .{ .name = "Host", .value = "example" },
        .{ .name = "Authorization", .value = "Basic YWRtaW46YWRtaW4=" },
        .{ .name = "Cookie", .value = "session=abc; theme=dark" },
        .{ .name = "X-Tag", .value = "one" },
        .{ .name = "x-tag", .value = "two" },
        .{ .name = "Cookie", .value = "session=other; lang=\"en\"" },
        .{ .name = "User-Agent", .value = "test/1" },
    };
    const req = request_mod.Request.init(.PUT, "/fn/acme/api/users/42?page=2&tag=a&tag=b&q=hello+world%21&flag", "/fn/acme/api/users/42", "{\"name\":\"Ada\"}", &headers);
    const json = try writeAlloc(std.testing.allocator, req, .{ .sub_path = "users/42", .request_id = "r1", .source_ip = "10.0.0.1", .time_ms = 1000, .hide_authorization = true });
    defer std.testing.allocator.free(json);
    try std.testing.expectEqualStrings(
        "{\"method\":\"PUT\",\"path\":\"/users/42\",\"rawPath\":\"/fn/acme/api/users/42\"," ++
            "\"rawQueryString\":\"page=2&tag=a&tag=b&q=hello+world%21&flag\"," ++
            "\"query\":{\"page\":\"2\",\"tag\":\"a,b\",\"q\":\"hello world!\",\"flag\":\"\"}," ++
            "\"headers\":{\"host\":\"example\",\"x-tag\":\"one, two\",\"user-agent\":\"test/1\"}," ++
            "\"cookies\":{\"session\":\"abc\",\"theme\":\"dark\",\"lang\":\"en\"}," ++
            "\"body\":\"{\\\"name\\\":\\\"Ada\\\"}\",\"isBase64Encoded\":false," ++
            "\"requestContext\":{\"requestId\":\"r1\",\"sourceIp\":\"10.0.0.1\",\"userAgent\":\"test/1\",\"timeEpochMs\":1000}}",
        json,
    );
}

test "a public function sees Authorization; binary bodies are base64; empty is null" {
    const headers = [_]request_mod.Header{.{ .name = "Authorization", .value = "Bearer t" }};
    const binary = request_mod.Request.init(.POST, "/fn/acme/up", "/fn/acme/up", "\xff\x00\x01", &headers);
    const json = try writeAlloc(std.testing.allocator, binary, .{ .time_ms = 0 });
    defer std.testing.allocator.free(json);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"path\":\"/\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"authorization\":\"Bearer t\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, json, "\"body\":\"/wAB\",\"isBase64Encoded\":true") != null);

    const empty = request_mod.Request.init(.GET, "/fn/acme/up", "/fn/acme/up", "", &.{});
    const empty_json = try writeAlloc(std.testing.allocator, empty, .{ .time_ms = 0 });
    defer std.testing.allocator.free(empty_json);
    try std.testing.expect(std.mem.indexOf(u8, empty_json, "\"query\":{},\"headers\":{},\"cookies\":{},\"body\":null,\"isBase64Encoded\":false") != null);
}

test "the event path keeps a trailing slash" {
    const headers = [_]request_mod.Header{};
    const cases = [_]struct { raw: []const u8, sub_path: []const u8, path: []const u8 }{
        .{ .raw = "/fn/acme/api", .sub_path = "", .path = "\"path\":\"/\"" },
        .{ .raw = "/fn/acme/api/", .sub_path = "", .path = "\"path\":\"/\"" },
        .{ .raw = "/fn/acme/api/users/", .sub_path = "users", .path = "\"path\":\"/users/\"" },
        .{ .raw = "/fn/acme/api/users", .sub_path = "users", .path = "\"path\":\"/users\"" },
    };
    for (cases) |case| {
        const req = request_mod.Request.init(.GET, case.raw, case.raw, "", &headers);
        const json = try writeAlloc(std.testing.allocator, req, .{ .sub_path = case.sub_path, .time_ms = 0 });
        defer std.testing.allocator.free(json);
        try std.testing.expect(std.mem.find(u8, json, case.path) != null);
    }
}
