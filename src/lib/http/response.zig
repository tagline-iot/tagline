const std = @import("std");

pub const StatusResponse = struct {
    status: []const u8,
};

pub const ErrorResponse = struct {
    @"error": []const u8,
};

pub const CookieSameSite = enum {
    strict,
    lax,
    none,
};

pub const Cookie = struct {
    name: []const u8,
    value: []const u8,
    path: ?[]const u8 = null,
    max_age: ?i64 = null,
    http_only: bool = false,
    secure: bool = false,
    same_site: ?CookieSameSite = null,

    pub fn init(name: []const u8, value: []const u8) Cookie {
        return .{ .name = name, .value = value };
    }

    pub fn withPath(self: Cookie, path: []const u8) Cookie {
        var result = self;
        result.path = path;
        return result;
    }

    pub fn withMaxAge(self: Cookie, seconds: i64) Cookie {
        var result = self;
        result.max_age = seconds;
        return result;
    }

    pub fn httpOnly(self: Cookie) Cookie {
        var result = self;
        result.http_only = true;
        return result;
    }

    pub fn withSecure(self: Cookie) Cookie {
        var result = self;
        result.secure = true;
        return result;
    }

    pub fn sameSite(self: Cookie, value: CookieSameSite) Cookie {
        var result = self;
        result.same_site = value;
        return result;
    }
};

const http_transport = @import("transport.zig");
const request_mod = @import("request.zig");
const fs = @import("os").fs;
const logger = @import("../logger.zig");

pub const Status = enum(u16) {
    @"continue" = 100,
    switching_protocols = 101,
    ok = 200,
    created = 201,
    accepted = 202,
    partial_content = 206,
    moved_permanently = 301,
    found = 302,
    see_other = 303,
    no_content = 204,
    not_modified = 304,
    temporary_redirect = 307,
    permanent_redirect = 308,
    bad_request = 400,
    unauthorized = 401,
    forbidden = 403,
    not_found = 404,
    method_not_allowed = 405,
    conflict = 409,
    gone = 410,
    payload_too_large = 413,
    range_not_satisfiable = 416,
    unprocessable_entity = 422,
    unsupported_media_type = 415,
    too_many_requests = 429,
    bad_gateway = 502,
    service_unavailable = 503,
    gateway_timeout = 504,
    internal_server_error = 500,
    _,

    pub fn code(self: Status) u16 {
        return @backingInt(self);
    }

    pub fn reason(self: Status) []const u8 {
        return switch (self) {
            .@"continue" => "Continue",
            .switching_protocols => "Switching Protocols",
            .ok => "OK",
            .created => "Created",
            .accepted => "Accepted",
            .partial_content => "Partial Content",
            .moved_permanently => "Moved Permanently",
            .found => "Found",
            .see_other => "See Other",
            .no_content => "No Content",
            .not_modified => "Not Modified",
            .temporary_redirect => "Temporary Redirect",
            .permanent_redirect => "Permanent Redirect",
            .bad_request => "Bad Request",
            .unauthorized => "Unauthorized",
            .forbidden => "Forbidden",
            .not_found => "Not Found",
            .method_not_allowed => "Method Not Allowed",
            .conflict => "Conflict",
            .gone => "Gone",
            .payload_too_large => "Payload Too Large",
            .range_not_satisfiable => "Range Not Satisfiable",
            .unprocessable_entity => "Unprocessable Entity",
            .unsupported_media_type => "Unsupported Media Type",
            .too_many_requests => "Too Many Requests",
            .bad_gateway => "Bad Gateway",
            .service_unavailable => "Service Unavailable",
            .gateway_timeout => "Gateway Timeout",
            .internal_server_error => "Internal Server Error",
            else => "Unknown Status",
        };
    }

    pub fn isInformational(self: Status) bool {
        const status_code = self.code();
        return status_code >= 100 and status_code < 200;
    }

    pub fn isEmpty(self: Status) bool {
        return switch (self) {
            .no_content, .not_modified => true,
            else => false,
        };
    }
};

pub const Response = struct {
    allocator: std.mem.Allocator,
    status: Status = .ok,
    content_type: ?[]const u8 = "text/plain; charset=utf-8",
    body: []const u8 = "",
    owns_body: bool = false,
    prepared_content_length: ?usize = null,
    headers: std.ArrayListUnmanaged(request_mod.Header) = .empty,
    owned_header_values: std.ArrayListUnmanaged([]u8) = .empty,
    file: ?File = null,

    pub const File = struct {
        path: []u8,
        delete_after_response: bool = false,
        content_range: ?[]u8 = null,
        start: u64 = 0,
        length: u64 = 0,
        total_length: u64 = 0,
    };

    pub fn init(allocator: std.mem.Allocator) Response {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Response) void {
        self.resetBody();
        self.resetFile();
        for (self.owned_header_values.items) |value| self.allocator.free(value);
        self.owned_header_values.deinit(self.allocator);
        self.headers.deinit(self.allocator);
    }

    pub fn setText(self: *Response, status: Status, body: []const u8) void {
        self.resetBody();
        self.status = status;
        self.content_type = "text/plain; charset=utf-8";
        self.body = body;
    }

    pub fn setJson(self: *Response, payload: anytype) !void {
        try self.setJsonStatus(.ok, payload);
    }

    pub fn setJsonStatus(self: *Response, status: Status, payload: anytype) !void {
        const json = try std.json.Stringify.valueAlloc(self.allocator, payload, .{});
        self.resetBody();
        self.status = status;
        self.content_type = "application/json";
        self.body = json;
        self.owns_body = true;
    }

    pub fn setOwnedBody(self: *Response, status: Status, content_type: []const u8, body: []const u8) void {
        self.resetBody();
        self.status = status;
        self.content_type = content_type;
        self.body = body;
        self.owns_body = true;
    }

    pub fn setFile(self: *Response, path: []const u8, content_type: []const u8) !void {
        self.resetBody();
        self.resetFile();
        self.file = .{ .path = try self.allocator.dupe(u8, path) };
        self.status = .ok;
        self.content_type = content_type;
    }

    /// Stream a private temporary file and unlink it when this response is
    /// released. The HTTP server opens the file before releasing the request.
    pub fn setTemporaryFile(self: *Response, path: []const u8, content_type: []const u8) !void {
        try self.setFile(path, content_type);
        self.file.?.delete_after_response = true;
    }

    pub fn redirect(self: *Response, status: Status, location: []const u8) !void {
        return RedirectResponse.set(self, status, location);
    }

    pub fn prepare(self: *Response, req: request_mod.Request) !void {
        self.prepared_content_length = null;

        if (self.file) |*file| {
            var io_backend = std.Io.Threaded.init(self.allocator, .{});
            defer io_backend.deinit();
            const io = io_backend.io();
            const opened = std.Io.Dir.openFileAbsolute(io, file.path, .{}) catch {
                self.status = .not_found;
                self.resetFile();
                self.content_type = "text/plain; charset=utf-8";
                self.body = "file not found\n";
                return;
            };
            defer opened.close(io);
            const stat = try opened.stat(io);
            file.total_length = stat.size;
            file.start = 0;
            file.length = stat.size;
            self.status = .ok;
            try self.setHeader("Accept-Ranges", "bytes");
            try self.applyRange(req.header("Range"));
            self.prepared_content_length = @intCast(file.length);
            self.body = "";
            if (req.method == .HEAD) self.prepared_content_length = @intCast(file.length);
            return;
        }

        if (self.status.isInformational() or self.status.isEmpty()) {
            self.content_type = null;
            self.body = "";
            return;
        }

        if (req.method == .HEAD) {
            self.prepared_content_length = self.body.len;
            self.body = "";
        }
    }

    fn applyRange(self: *Response, range_header: ?[]const u8) !void {
        const file = &(self.file orelse return);
        const value = range_header orelse return;
        if (!std.mem.startsWith(u8, value, "bytes=")) return;
        const spec = std.mem.trim(u8, value[6..], " \t");
        if (std.mem.indexOfScalar(u8, spec, ',') != null) return;
        const dash = std.mem.indexOfScalar(u8, spec, '-') orelse return;
        const first = std.mem.trim(u8, spec[0..dash], " \t");
        const last = std.mem.trim(u8, spec[dash + 1 ..], " \t");
        if (file.total_length == 0) {
            self.status = .range_not_satisfiable;
            try self.setHeader("Content-Range", "bytes */0");
            file.length = 0;
            return;
        }

        var start: u64 = undefined;
        var end: u64 = file.total_length - 1;
        if (first.len == 0) {
            const suffix = std.fmt.parseInt(u64, last, 10) catch return;
            if (suffix == 0) return;
            start = if (suffix > file.total_length) 0 else file.total_length - suffix;
        } else {
            start = std.fmt.parseInt(u64, first, 10) catch return;
            if (start >= file.total_length) {
                self.status = .range_not_satisfiable;
                var content_range: [96]u8 = undefined;
                const rendered = try std.fmt.bufPrint(&content_range, "bytes */{d}", .{file.total_length});
                file.content_range = try self.allocator.dupe(u8, rendered);
                try self.setHeader("Content-Range", file.content_range.?);
                file.length = 0;
                return;
            }
            if (last.len != 0) end = std.fmt.parseInt(u64, last, 10) catch return;
            if (end >= file.total_length) end = file.total_length - 1;
            if (start > end) return;
        }
        file.start = start;
        file.length = end - start + 1;
        self.status = .partial_content;
        var content_range: [96]u8 = undefined;
        const rendered = try std.fmt.bufPrint(&content_range, "bytes {d}-{d}/{d}", .{ start, end, file.total_length });
        file.content_range = try self.allocator.dupe(u8, rendered);
        try self.setHeader("Content-Range", file.content_range.?);
    }

    pub fn setHeader(self: *Response, name: []const u8, value: []const u8) !void {
        for (self.headers.items) |*header| {
            if (std.ascii.eqlIgnoreCase(header.name, name)) {
                header.value = value;
                return;
            }
        }
        try self.headers.append(self.allocator, .{ .name = name, .value = value });
    }

    /// Like `setHeader`, but copies the name and value, for headers built
    /// from data that does not outlive the response.
    pub fn setOwnedHeader(self: *Response, name: []const u8, value: []const u8) !void {
        const owned_name = try self.allocator.dupe(u8, name);
        self.owned_header_values.append(self.allocator, owned_name) catch |err| {
            self.allocator.free(owned_name);
            return err;
        };
        const owned_value = try self.allocator.dupe(u8, value);
        self.owned_header_values.append(self.allocator, owned_value) catch |err| {
            self.allocator.free(owned_value);
            return err;
        };
        try self.setHeader(owned_name, owned_value);
    }

    /// Like `setOwnedHeader`, but adds the header even when one with the same
    /// name exists, for headers that may repeat such as `Set-Cookie`.
    pub fn addOwnedHeader(self: *Response, name: []const u8, value: []const u8) !void {
        const owned_name = try self.allocator.dupe(u8, name);
        self.owned_header_values.append(self.allocator, owned_name) catch |err| {
            self.allocator.free(owned_name);
            return err;
        };
        const owned_value = try self.allocator.dupe(u8, value);
        self.owned_header_values.append(self.allocator, owned_value) catch |err| {
            self.allocator.free(owned_value);
            return err;
        };
        try self.headers.append(self.allocator, .{ .name = owned_name, .value = owned_value });
    }

    pub fn setCookie(self: *Response, cookie: Cookie) !void {
        if (!validCookiePart(cookie.name) or !validCookiePart(cookie.value)) return error.InvalidCookie;
        if (cookie.path) |path| if (!validCookiePart(path)) return error.InvalidCookie;

        var value = std.ArrayList(u8).empty;
        errdefer value.deinit(self.allocator);
        try value.appendSlice(self.allocator, cookie.name);
        try value.append(self.allocator, '=');
        try value.appendSlice(self.allocator, cookie.value);
        if (cookie.path) |path| {
            try value.appendSlice(self.allocator, "; Path=");
            try value.appendSlice(self.allocator, path);
        }
        if (cookie.max_age) |max_age| {
            var max_age_buf: [32]u8 = undefined;
            const rendered = try std.fmt.bufPrint(&max_age_buf, "; Max-Age={d}", .{max_age});
            try value.appendSlice(self.allocator, rendered);
        }
        if (cookie.http_only) try value.appendSlice(self.allocator, "; HttpOnly");
        if (cookie.secure) try value.appendSlice(self.allocator, "; Secure");
        if (cookie.same_site) |same_site| {
            try value.appendSlice(self.allocator, "; SameSite=");
            try value.appendSlice(self.allocator, switch (same_site) {
                .strict => "Strict",
                .lax => "Lax",
                .none => "None",
            });
        }

        const owned = try value.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(owned);
        try self.owned_header_values.append(self.allocator, owned);
        try self.headers.append(self.allocator, .{ .name = "Set-Cookie", .value = owned });
    }

    pub fn writeTo(self: *const Response, conn: *http_transport.Connection) !void {
        const bytes = try self.renderFullResponse(self.allocator);
        defer self.allocator.free(bytes);
        try conn.writeAll(bytes);
    }

    /// Serialize the full response (status line + headers + body) into a single
    /// owned buffer. Callers that send asynchronously (uv_write) need one
    /// contiguous buffer that stays alive until the write completes; the caller
    /// owns the returned slice and must free it.
    pub fn renderFullResponse(self: *const Response, allocator: std.mem.Allocator) ![]u8 {
        const headers = try self.renderHeaders(allocator);
        defer allocator.free(headers);
        var out = try allocator.alloc(u8, headers.len + self.body.len);
        @memcpy(out[0..headers.len], headers);
        @memcpy(out[headers.len..], self.body);
        return out;
    }

    pub fn renderHeaders(self: *const Response, allocator: std.mem.Allocator) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);

        try out.print(allocator, "HTTP/1.1 {d} {s}\r\n", .{ self.status.code(), self.status.reason() });
        if (self.content_type) |content_type| {
            try out.print(allocator, "Content-Type: {s}\r\n", .{content_type});
        }
        if (!self.status.isInformational() and !self.status.isEmpty()) {
            try out.print(allocator, "Content-Length: {d}\r\n", .{self.prepared_content_length orelse self.body.len});
        }
        try out.appendSlice(allocator, "Connection: close\r\n");
        for (self.headers.items) |header| {
            try out.print(allocator, "{s}: {s}\r\n", .{ header.name, header.value });
        }
        try out.appendSlice(allocator, "\r\n");
        return out.toOwnedSlice(allocator);
    }

    /// Headers for a response whose body is streamed until the connection
    /// closes: no Content-Length and no `Connection: close`, so the handler
    /// sets `Connection` itself (`Upgrade` for WebSocket).
    pub fn renderStreamHeaders(self: *const Response, allocator: std.mem.Allocator) ![]u8 {
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);

        try out.print(allocator, "HTTP/1.1 {d} {s}\r\n", .{ self.status.code(), self.status.reason() });
        if (self.content_type) |content_type| {
            try out.print(allocator, "Content-Type: {s}\r\n", .{content_type});
        }
        for (self.headers.items) |header| {
            try out.print(allocator, "{s}: {s}\r\n", .{ header.name, header.value });
        }
        try out.appendSlice(allocator, "\r\n");
        return out.toOwnedSlice(allocator);
    }

    fn resetBody(self: *Response) void {
        if (self.owns_body) {
            self.allocator.free(self.body);
            self.owns_body = false;
        }
        self.body = "";
    }

    fn resetFile(self: *Response) void {
        if (self.file) |file| {
            if (file.delete_after_response) fs.unlink(file.path) catch |err| switch (err) {
                error.FileNotFound => {},
                else => logger.warn("http", "temp_file_left", "cannot remove a file served for deletion", .{ .path = file.path, .error_name = @errorName(err) }),
            };
            self.allocator.free(file.path);
            if (file.content_range) |content_range| self.allocator.free(content_range);
        }
        self.file = null;
    }
};

fn validCookiePart(value: []const u8) bool {
    for (value) |byte| {
        if (byte < 0x20 or byte >= 0x7f or byte == ';' or byte == ',' or byte == '=') return false;
    }
    return value.len != 0;
}

pub const BinaryFileResponse = struct {
    pub fn set(response: *Response, path: []const u8, content_type: []const u8) !void {
        try response.setFile(path, content_type);
    }
};

/// A redirect response has no entity body and carries its destination in the
/// Location header.
pub const RedirectResponse = struct {
    pub fn set(response: *Response, status: Status, location: []const u8) !void {
        response.setText(status, "");
        response.content_type = null;
        try response.setHeader("Location", location);
    }
};

test "prepare removes entity headers for no content responses" {
    var res = Response.init(std.testing.allocator);
    defer res.deinit();

    res.setText(.no_content, "should be dropped");
    try res.prepare(testRequest(.GET));

    try std.testing.expectEqual(Status.no_content, res.status);
    try std.testing.expectEqual(@as(?[]const u8, null), res.content_type);
    try std.testing.expectEqualStrings("", res.body);
    try std.testing.expectEqual(@as(?usize, null), res.prepared_content_length);
}

test "prepare keeps head content length while suppressing body" {
    var res = Response.init(std.testing.allocator);
    defer res.deinit();

    res.setText(.ok, "hello");
    try res.prepare(testRequest(.HEAD));

    try std.testing.expectEqual(Status.ok, res.status);
    try std.testing.expectEqualStrings("", res.body);
    try std.testing.expectEqual(@as(?usize, 5), res.prepared_content_length);
    try std.testing.expectEqualStrings("text/plain; charset=utf-8", res.content_type.?);
}

test "redirect response sets status and location" {
    var res = Response.init(std.testing.allocator);
    defer res.deinit();

    try RedirectResponse.set(&res, .see_other, "/login");
    try res.prepare(testRequest(.GET));

    try std.testing.expectEqual(Status.see_other, res.status);
    try std.testing.expectEqualStrings("/login", res.headers.items[0].value);
    const rendered = try res.renderFullResponse(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.startsWith(u8, rendered, "HTTP/1.1 303 See Other\r\n"));
}

test "binary file response prepares byte ranges without loading the file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "large.bin", .data = "0123456789" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "large.bin", std.testing.allocator);
    defer std.testing.allocator.free(path);

    var res = Response.init(std.testing.allocator);
    defer res.deinit();
    try BinaryFileResponse.set(&res, path, "application/octet-stream");
    try res.prepare(testRequestWithHeaders(.GET, &.{.{ .name = "Range", .value = "bytes=2-5" }}));

    try std.testing.expectEqual(Status.partial_content, res.status);
    try std.testing.expectEqual(@as(u64, 4), res.file.?.length);
    try std.testing.expectEqualStrings("bytes 2-5/10", res.headers.items[1].value);
    try std.testing.expectEqualStrings("", res.body);
}

test "cookie builder emits attributes and allows multiple cookies" {
    var res = Response.init(std.testing.allocator);
    defer res.deinit();

    try res.setCookie(Cookie.init("session", "abc").withPath("/").withMaxAge(3600).httpOnly().withSecure().sameSite(.lax));
    try res.setCookie(Cookie.init("theme", "dark"));

    const rendered = try res.renderHeaders(std.testing.allocator);
    defer std.testing.allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Set-Cookie: session=abc; Path=/; Max-Age=3600; HttpOnly; Secure; SameSite=Lax\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "Set-Cookie: theme=dark\r\n") != null);
}

fn testRequest(method: request_mod.Method) request_mod.Request {
    return request_mod.Request.init(method, "/", "/", "", &.{});
}

fn testRequestWithHeaders(method: request_mod.Method, headers: []const request_mod.Header) request_mod.Request {
    return request_mod.Request.init(method, "/", "/", "", headers);
}
