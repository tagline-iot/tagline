//! Redaction of captured events (ADR-0012 Replay). Best effort: it knows
//! credential headers and common field names, not every secret a tenant may
//! put in an event.
//!
//! - Values of object keys that name a credential header (`authorization`,
//!   `proxy-authorization`, `cookie`, `set-cookie`), or `cookies`, become
//!   `"[redacted]"`, whatever their type.
//! - So do values of keys that contain `password`, `token`, `secret`, `csrf`
//!   or `apikey`/`api_key`/`api-key`, in any case (`access_token`,
//!   `clientSecret`, `_csrf`).
//! - `rawQueryString` values have the same parameters replaced, and so has
//!   the `body` of an object whose `headers` give the content type
//!   `application/x-www-form-urlencoded` (a posted form).
//! - A string that holds a JSON object or array (a request body) is
//!   redacted inside and written back as a string.

const std = @import("std");

pub const placeholder = "[redacted]";

/// Whether the value under `key` is replaced.
pub fn sensitiveKey(key: []const u8) bool {
    const exact = [_][]const u8{ "authorization", "proxy-authorization", "cookie", "set-cookie", "cookies" };
    for (exact) |name| if (std.ascii.eqlIgnoreCase(key, name)) return true;
    const parts = [_][]const u8{ "password", "token", "secret", "csrf", "apikey", "api_key", "api-key" };
    for (parts) |part| if (std.ascii.findIgnoreCase(key, part) != null) return true;
    return false;
}

/// The redacted form of `json`, owned by the caller. Errors when `json` is
/// not valid JSON.
pub fn redactJson(allocator: std.mem.Allocator, json: []const u8) error{ OutOfMemory, InvalidJson }![]u8 {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var value = std.json.parseFromSliceLeaky(std.json.Value, a, json, .{ .duplicate_field_behavior = .use_last, .parse_numbers = false }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidJson,
    };
    try redactValue(a, &value);
    return std.json.Stringify.valueAlloc(allocator, value, .{}) catch error.OutOfMemory;
}

fn redactValue(a: std.mem.Allocator, value: *std.json.Value) error{OutOfMemory}!void {
    switch (value.*) {
        .object => |*object| {
            const form = postsForm(object.*);
            var entries = object.iterator();
            while (entries.next()) |entry| {
                if (sensitiveKey(entry.key_ptr.*)) {
                    entry.value_ptr.* = .{ .string = placeholder };
                } else if (entry.value_ptr.* == .string and (std.mem.eql(u8, entry.key_ptr.*, "rawQueryString") or
                    (form and std.mem.eql(u8, entry.key_ptr.*, "body"))))
                {
                    entry.value_ptr.* = .{ .string = try redactQuery(a, entry.value_ptr.string) };
                } else {
                    try redactValue(a, entry.value_ptr);
                }
            }
        },
        .array => |*array| for (array.items) |*item| try redactValue(a, item),
        .string => |text| {
            const trimmed = std.mem.trim(u8, text, " \t\r\n");
            if (trimmed.len == 0 or (trimmed[0] != '{' and trimmed[0] != '[')) return;
            var inner = std.json.parseFromSliceLeaky(std.json.Value, a, trimmed, .{ .duplicate_field_behavior = .use_last, .parse_numbers = false }) catch return;
            try redactValue(a, &inner);
            value.* = .{ .string = try std.json.Stringify.valueAlloc(a, inner, .{}) };
        },
        else => {},
    }
}

/// Whether `object` is a request whose `headers` name a form body
/// (`Content-Type: application/x-www-form-urlencoded`, in any case).
fn postsForm(object: std.json.ObjectMap) bool {
    const headers = object.get("headers") orelse return false;
    if (headers != .object) return false;
    var entries = headers.object.iterator();
    while (entries.next()) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.key_ptr.*, "content-type") or entry.value_ptr.* != .string) continue;
        const media = std.mem.trim(u8, entry.value_ptr.string, " \t");
        const name = "application/x-www-form-urlencoded";
        return media.len >= name.len and std.ascii.eqlIgnoreCase(media[0..name.len], name);
    }
    return false;
}

/// `a=1&token=x` becomes `a=1&token=[redacted]`. Names are compared as
/// written, without percent-decoding.
fn redactQuery(a: std.mem.Allocator, query: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pairs = std.mem.splitScalar(u8, query, '&');
    var first = true;
    while (pairs.next()) |pair| {
        if (!first) try out.append(a, '&');
        first = false;
        const equals = std.mem.findScalar(u8, pair, '=') orelse {
            try out.appendSlice(a, pair);
            continue;
        };
        if (sensitiveKey(pair[0..equals])) {
            try out.appendSlice(a, pair[0 .. equals + 1]);
            try out.appendSlice(a, placeholder);
        } else try out.appendSlice(a, pair);
    }
    return out.items;
}

const testing = std.testing;

test "credential headers, cookies and named fields are redacted" {
    const event =
        \\{"method":"POST","rawQueryString":"page=2&access_token=abc&x","query":{"page":"2","access_token":"abc"},
        \\ "headers":{"Authorization":"Bearer abc","accept":"*/*","cookie":"s=1"},"cookies":{"s":"1"},
        \\ "body":"{\"user\":\"ada\",\"password\":\"pw\",\"nested\":[{\"clientSecret\":7}]}",
        \\ "order":{"id":"o-1","apiKey":{"k":1}},"note":"{not json"}
    ;
    const redacted = try redactJson(testing.allocator, event);
    defer testing.allocator.free(redacted);
    try testing.expectEqualStrings(
        "{\"method\":\"POST\",\"rawQueryString\":\"page=2&access_token=[redacted]&x\",\"query\":{\"page\":\"2\",\"access_token\":\"[redacted]\"}," ++
            "\"headers\":{\"Authorization\":\"[redacted]\",\"accept\":\"*/*\",\"cookie\":\"[redacted]\"},\"cookies\":\"[redacted]\"," ++
            "\"body\":\"{\\\"user\\\":\\\"ada\\\",\\\"password\\\":\\\"[redacted]\\\",\\\"nested\\\":[{\\\"clientSecret\\\":\\\"[redacted]\\\"}]}\"," ++
            "\"order\":{\"id\":\"o-1\",\"apiKey\":\"[redacted]\"},\"note\":\"{not json\"}",
        redacted,
    );
    const plain = try redactJson(testing.allocator, "[1,1.50,\"two\",null,12345678901234567890]");
    defer testing.allocator.free(plain);
    try testing.expectEqualStrings("[1,1.50,\"two\",null,12345678901234567890]", plain);
    try testing.expectError(error.InvalidJson, redactJson(testing.allocator, "{"));
}

test "a posted form's fields are redacted like a query string" {
    const event =
        \\{"method":"POST","headers":{"Content-Type":"application/x-www-form-urlencoded; charset=utf-8"},
        \\ "body":"_csrf=abc&name=alice&password=pw&user%5Bpassword%5D=pw2&note=a%3Db","isBase64Encoded":false}
    ;
    const redacted = try redactJson(testing.allocator, event);
    defer testing.allocator.free(redacted);
    try testing.expectEqualStrings(
        "{\"method\":\"POST\",\"headers\":{\"Content-Type\":\"application/x-www-form-urlencoded; charset=utf-8\"}," ++
            "\"body\":\"_csrf=[redacted]&name=alice&password=[redacted]&user%5Bpassword%5D=[redacted]&note=a%3Db\",\"isBase64Encoded\":false}",
        redacted,
    );
    // The same text in a body of another type is kept.
    const text = try redactJson(testing.allocator, "{\"headers\":{\"content-type\":\"text/plain\"},\"body\":\"password=pw\"}");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("{\"headers\":{\"content-type\":\"text/plain\"},\"body\":\"password=pw\"}", text);
}
