const std = @import("std");

const request_mod = @import("request.zig");
const response_mod = @import("response.zig");
const services_mod = @import("services.zig");
const uri_mod = @import("uri.zig");
const deferred_mod = @import("deferred.zig");
const stream_mod = @import("stream.zig");

pub const Deferred = deferred_mod.Deferred;
pub const StreamHandler = stream_mod.Handler;

pub const RouteParam = struct {
    name: []const u8,
    value: []const u8,
};

pub const Context = struct {
    allocator: std.mem.Allocator,
    services: services_mod.Services,
    req: request_mod.Request,
    res: response_mod.Response,
    user_id: ?[]const u8 = null,
    request_id: ?[]const u8 = null,
    /// The client's IP address: the peer, or behind a trusted reverse proxy
    /// the last `X-Forwarded-For` hop. Valid for the request's lifetime.
    client_ip: ?[]const u8 = null,
    params: std.ArrayListUnmanaged(RouteParam) = .empty,
    /// Set by `deferResponse`; the server sends the response later.
    deferred: ?*Deferred = null,
    /// Set by `openStream`; the server keeps the connection as a stream.
    stream_handler: ?StreamHandler = null,

    pub fn init(
        allocator: std.mem.Allocator,
        services: services_mod.Services,
        req: request_mod.Request,
    ) Context {
        return .{
            .allocator = allocator,
            .services = services,
            .req = req,
            .res = response_mod.Response.init(allocator),
        };
    }

    pub fn deinit(self: *Context) void {
        if (self.request_id) |request_id| self.allocator.free(request_id);
        self.params.deinit(self.allocator);
        self.res.deinit();
    }

    /// Keep the connection open and respond later through the returned
    /// `Deferred` (see deferred.zig). Call it as the handler's last step:
    /// once the handler returns, the server owns the connection until
    /// `Deferred.finish` runs on the event-loop thread.
    pub fn deferResponse(self: *Context) !*Deferred {
        if (self.deferred) |existing| return existing;
        self.deferred = try Deferred.create(self.allocator);
        return self.deferred.?;
    }

    /// Keep the connection open as a stream (see stream.zig) once the
    /// handler returns. Set the status and headers first; the body is
    /// ignored.
    pub fn openStream(self: *Context, handler: StreamHandler) void {
        self.stream_handler = handler;
    }

    pub fn setParams(self: *Context, params: []const RouteParam) !void {
        self.params.clearRetainingCapacity();
        try self.params.appendSlice(self.allocator, params);
    }

    pub fn param(self: *const Context, name: []const u8) ?[]const u8 {
        for (self.params.items) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.value;
        }
        return null;
    }

    /// Percent-decoded variant of `param`. Path segments are not form-encoded,
    /// so `+` is left intact and only `%XX` triples are decoded. The result is
    /// owned by the caller.
    pub fn paramAlloc(self: *const Context, name: []const u8) !?[]u8 {
        const raw = self.param(name) orelse return null;
        return try uri_mod.percentDecodeAlloc(self.allocator, raw, false);
    }

    /// Bind the request body to `T` using the context allocator. Unknown JSON
    /// fields are ignored, and any malformed payload surfaces as
    /// `error.BadRequest` so the recover middleware renders a 400. The returned
    /// value owns its backing memory; call `deinit()` on it when done.
    pub fn parseJson(self: *Context, comptime T: type) !std.json.Parsed(T) {
        return std.json.parseFromSlice(T, self.allocator, self.req.body, .{
            .ignore_unknown_fields = true,
        }) catch return error.BadRequest;
    }
};

test "Context paramAlloc percent-decodes path params without plus handling" {
    var ctx = Context.init(std.testing.allocator, undefined, request_mod.Request.init(.GET, "/", "/", "", &.{}));
    defer ctx.deinit();

    try ctx.setParams(&.{.{ .name = "id", .value = "a%2Fb+c" }});

    const decoded = (try ctx.paramAlloc("id")).?;
    defer std.testing.allocator.free(decoded);
    try std.testing.expectEqualStrings("a/b+c", decoded);

    try std.testing.expect((try ctx.paramAlloc("missing")) == null);
}

test "Context parseJson binds the body and maps malformed payloads to BadRequest" {
    const Payload = struct { name: []const u8, count: u32 = 0 };

    {
        var ctx = Context.init(std.testing.allocator, undefined, request_mod.Request.init(.POST, "/", "/", "{\"name\":\"ada\",\"count\":3,\"extra\":true}", &.{}));
        defer ctx.deinit();

        const parsed = try ctx.parseJson(Payload);
        defer parsed.deinit();
        try std.testing.expectEqualStrings("ada", parsed.value.name);
        try std.testing.expectEqual(@as(u32, 3), parsed.value.count);
    }

    {
        var ctx = Context.init(std.testing.allocator, undefined, request_mod.Request.init(.POST, "/", "/", "{not json", &.{}));
        defer ctx.deinit();
        try std.testing.expectError(error.BadRequest, ctx.parseJson(Payload));
    }
}
