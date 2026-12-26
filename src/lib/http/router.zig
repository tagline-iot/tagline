const std = @import("std");

const context_mod = @import("context.zig");
const request_mod = @import("request.zig");
const runtime_mod = @import("runtime.zig");

pub const Route = struct {
    name: ?[]const u8 = null,
    prefix: []const u8 = "",
    group_middlewares: []const runtime_mod.Middleware = &.{},
    defaults: []const RouteDefault = &.{},
    method: request_mod.Method,
    path: []const u8,
    handler: runtime_mod.HandlerFn,
    middlewares: []const runtime_mod.Middleware = &.{},

    pub fn init(method: request_mod.Method, path: []const u8, handler: runtime_mod.HandlerFn, middlewares: []const runtime_mod.Middleware) Route {
        return .{
            .method = method,
            .path = path,
            .handler = handler,
            .middlewares = middlewares,
        };
    }

    pub fn initNamed(name: []const u8, method: request_mod.Method, path: []const u8, handler: runtime_mod.HandlerFn, middlewares: []const runtime_mod.Middleware) Route {
        var route = init(method, path, handler, middlewares);
        route.name = name;
        return route;
    }

    pub fn withDefaults(self: Route, defaults: []const RouteDefault) Route {
        var result = self;
        result.defaults = defaults;
        return result;
    }
};

pub const RouteDefault = struct { name: []const u8, value: []const u8 };

pub const TrailingSlash = enum { strict, ignore };

pub const RouteGroup = struct {
    prefix: []const u8,
    middlewares: []const runtime_mod.Middleware = &.{},

    pub fn init(prefix: []const u8, middlewares: []const runtime_mod.Middleware) RouteGroup {
        return .{ .prefix = prefix, .middlewares = middlewares };
    }

    pub fn route(self: RouteGroup, method: request_mod.Method, path: []const u8, handler: runtime_mod.HandlerFn) Route {
        var result = Route.init(method, path, handler, &.{});
        result.prefix = self.prefix;
        result.group_middlewares = self.middlewares;
        return result;
    }

    pub fn namedRoute(self: RouteGroup, name: []const u8, method: request_mod.Method, path: []const u8, handler: runtime_mod.HandlerFn) Route {
        var result = self.route(method, path, handler);
        result.name = name;
        return result;
    }
};

pub const UrlParam = struct {
    name: []const u8,
    value: []const u8,
};

pub const UrlGenerator = struct {
    routes: []const Route,

    pub fn init(routes: []const Route) UrlGenerator {
        return .{ .routes = routes };
    }

    pub fn generateAlloc(self: UrlGenerator, allocator: std.mem.Allocator, name: []const u8, params: []const UrlParam) ![]u8 {
        return self.generateWithQueryAlloc(allocator, name, params, &.{});
    }

    pub fn generateWithQueryAlloc(
        self: UrlGenerator,
        allocator: std.mem.Allocator,
        name: []const u8,
        params: []const UrlParam,
        query: []const UrlParam,
    ) ![]u8 {
        const route = self.find(name) orelse return error.RouteNotFound;
        var output = std.ArrayList(u8).empty;
        errdefer output.deinit(allocator);

        var pattern_buf: [512]u8 = undefined;
        const route_path = if (route.prefix.len == 0) route.path else std.fmt.bufPrint(&pattern_buf, "{s}{s}", .{ route.prefix, route.path }) catch return error.RoutePathTooLong;
        var parts = std.mem.splitScalar(u8, std.mem.trim(u8, route_path, "/"), '/');
        var first = true;
        while (parts.next()) |part| {
            const spec = parseParameter(part);
            const parameter_name = if (spec) |value| value.name else null;
            const raw_value = if (parameter_name) |parameter| findParam(params, parameter) orelse findDefault(route.defaults, parameter) else null;
            if (spec != null and raw_value == null and spec.?.optional) continue;
            try output.append(allocator, '/');
            if (spec != null) {
                const value = raw_value orelse return error.MissingRouteParameter;
                if (!matchesRequirement(spec.?.requirement, value)) return error.InvalidRouteParameter;
                try appendEncoded(allocator, &output, value, spec.?.wildcard);
            } else {
                try output.appendSlice(allocator, part);
            }
            first = false;
        }
        if (first) try output.append(allocator, '/');

        for (query, 0..) |entry, index| {
            try output.append(allocator, if (index == 0) '?' else '&');
            try appendEncoded(allocator, &output, entry.name, true);
            try output.append(allocator, '=');
            try appendEncoded(allocator, &output, entry.value, true);
        }
        return output.toOwnedSlice(allocator);
    }

    fn find(self: UrlGenerator, name: []const u8) ?*const Route {
        for (self.routes) |*route| {
            if (route.name) |route_name| if (std.mem.eql(u8, route_name, name)) return route;
        }
        return null;
    }
};

pub const UrlGeneratorInterface = UrlGenerator;

fn findParam(params: []const UrlParam, name: []const u8) ?[]const u8 {
    for (params) |param| if (std.mem.eql(u8, param.name, name)) return param.value;
    return null;
}

fn findDefault(defaults: []const RouteDefault, name: []const u8) ?[]const u8 {
    for (defaults) |entry| if (std.mem.eql(u8, entry.name, name)) return entry.value;
    return null;
}

fn appendEncoded(allocator: std.mem.Allocator, output: *std.ArrayList(u8), value: []const u8, form: bool) !void {
    const hex = "0123456789ABCDEF";
    for (value) |byte| {
        if ((byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or (byte >= '0' and byte <= '9') or byte == '-' or byte == '.' or byte == '_' or byte == '~' or (form and byte == '/')) {
            try output.append(allocator, byte);
        } else if (form and byte == ' ') {
            try output.append(allocator, '+');
        } else {
            try output.appendSlice(allocator, &.{ '%', hex[byte >> 4], hex[byte & 0x0f] });
        }
    }
}

pub const Match = struct {
    route: *const Route,
    params: ParamBuffer,

    pub fn init(route: *const Route, params: ParamBuffer) Match {
        return .{ .route = route, .params = params };
    }
};

pub const MatchResult = union(enum) {
    matched: Match,
    method_not_allowed: void,
    not_found: void,
};

pub const Router = struct {
    routes: []const Route,
    trailing_slash: TrailingSlash = .strict,
    allocator: std.mem.Allocator = std.heap.page_allocator,
    buckets: [64]Bucket = undefined,
    fallback: Bucket = .{},

    pub fn init(routes: []const Route) Router {
        return build(routes, .strict);
    }

    pub fn initWithOptions(routes: []const Route, trailing_slash: TrailingSlash) Router {
        return build(routes, trailing_slash);
    }

    pub fn match(self: *const Router, req: request_mod.Request) !MatchResult {
        var path_matched = false;
        const bucket = self.buckets[hashPathSegment(req.path) % self.buckets.len];
        for (bucket.items[0..bucket.len]) |route_index| {
            const route = &self.routes[route_index];
            if (try matchPath(route.prefix, route.path, req.path, self.trailing_slash)) |params| {
                if (route.method == req.method or (req.method == .HEAD and route.method == .GET)) {
                    return .{ .matched = Match.init(route, params) };
                }
                path_matched = true;
            }
        }
        for (self.fallback.items[0..self.fallback.len]) |route_index| {
            const route = &self.routes[route_index];
            if (try matchPath(route.prefix, route.path, req.path, self.trailing_slash)) |params| {
                if (route.method == req.method or (req.method == .HEAD and route.method == .GET)) {
                    return .{ .matched = Match.init(route, params) };
                }
                path_matched = true;
            }
        }
        if (path_matched) return .{ .method_not_allowed = {} };
        return .{ .not_found = {} };
    }

    pub fn deinit(self: *Router) void {
        for (&self.buckets) |*bucket| bucket.deinit();
        self.fallback.deinit();
    }

    fn build(routes: []const Route, trailing_slash: TrailingSlash) Router {
        // Routers are usually built at comptime; scanning each route's
        // segments costs backward branches in proportion to the table.
        @setEvalBranchQuota(100_000);
        var result = Router{ .routes = routes, .trailing_slash = trailing_slash };
        for (&result.buckets) |*bucket| bucket.* = .{};
        for (routes, 0..) |route, index| {
            if (firstLiteral(route.prefix, route.path)) |literal| {
                result.buckets[hashBytes(literal) % result.buckets.len].append(index) catch @panic("too many routes in router bucket");
            } else {
                result.fallback.append(index) catch @panic("too many fallback routes in router");
            }
        }
        return result;
    }
};

const Bucket = struct {
    const capacity = 128;

    items: [capacity]usize = undefined,
    len: usize = 0,

    fn append(self: *Bucket, value: usize) !void {
        if (self.len == self.items.len) return error.CapacityExceeded;
        self.items[self.len] = value;
        self.len += 1;
    }

    fn deinit(_: *Bucket) void {}
};

fn firstLiteral(prefix: []const u8, path: []const u8) ?[]const u8 {
    var start: usize = 0;
    while (start < prefix.len) {
        while (start < prefix.len and prefix[start] == '/') : (start += 1) {}
        if (start == prefix.len) break;
        const end = std.mem.indexOfScalarPos(u8, prefix, start, '/') orelse prefix.len;
        const segment = prefix[start..end];
        if (parseParameter(segment) != null) return null;
        return segment;
    }
    while (start < path.len) {
        while (start < path.len and path[start] == '/') : (start += 1) {}
        if (start == path.len) break;
        const end = std.mem.indexOfScalarPos(u8, path, start, '/') orelse path.len;
        const segment = path[start..end];
        if (parseParameter(segment) != null) return null;
        return segment;
    }
    return null;
}

fn hashPathSegment(path: []const u8) u32 {
    var start: usize = 0;
    while (start < path.len and path[start] == '/') : (start += 1) {}
    const end = std.mem.indexOfScalarPos(u8, path, start, '/') orelse path.len;
    return hashBytes(path[start..end]);
}

fn hashBytes(value: []const u8) u32 {
    var hash: u32 = 2166136261;
    for (value) |byte| hash = (hash ^ byte) *% 16777619;
    return hash;
}

const ParamBuffer = struct {
    items: [8]context_mod.RouteParam = undefined,
    len: usize = 0,

    fn init() ParamBuffer {
        return .{ .len = 0 };
    }

    fn deinit(_: *ParamBuffer) void {}

    fn append(self: *ParamBuffer, param: context_mod.RouteParam) !void {
        if (self.len >= self.items.len) return error.TooManyRouteParams;
        self.items[self.len] = param;
        self.len += 1;
    }

    pub fn constSlice(self: *const ParamBuffer) []const context_mod.RouteParam {
        return self.items[0..self.len];
    }
};

const Segment = struct { value: []const u8, start: usize, end: usize };

fn matchPath(prefix: []const u8, pattern: []const u8, path: []const u8, trailing_slash: TrailingSlash) !?ParamBuffer {
    var params = ParamBuffer.init();
    var full_pattern_buf: [512]u8 = undefined;
    const full_pattern = if (prefix.len == 0) pattern else std.fmt.bufPrint(&full_pattern_buf, "{s}{s}", .{ prefix, pattern }) catch return null;
    var pattern_segments: [32]Segment = undefined;
    var path_segments: [32]Segment = undefined;
    const pattern_count = splitSegments(full_pattern, &pattern_segments);
    const path_count = splitSegments(path, &path_segments);
    // A trailing wildcard owns the rest of the path, trailing slash included.
    const ends_in_wildcard = pattern_count != 0 and
        (parseParameter(pattern_segments[pattern_count - 1].value) orelse Parameter{ .name = "", .requirement = null, .optional = false, .wildcard = false }).wildcard;
    if (trailing_slash == .strict and !ends_in_wildcard and path.len > 1 and full_pattern.len > 1) {
        const path_has_slash = path[path.len - 1] == '/';
        const pattern_has_slash = full_pattern[full_pattern.len - 1] == '/';
        if (path_has_slash != pattern_has_slash) return null;
    }
    return if (try matchSegments(pattern_segments[0..pattern_count], path_segments[0..path_count], 0, 0, &params)) params else null;
}

fn splitSegments(path: []const u8, output: []Segment) usize {
    var count: usize = 0;
    var start: usize = 0;
    while (start < path.len) {
        while (start < path.len and path[start] == '/') : (start += 1) {}
        if (start == path.len) break;
        const end = std.mem.indexOfScalarPos(u8, path, start, '/') orelse path.len;
        output[count] = .{ .value = path[start..end], .start = start, .end = end };
        count += 1;
        start = end;
    }
    return count;
}

fn matchSegments(pattern: []const Segment, path: []const Segment, pi: usize, si: usize, params: *ParamBuffer) !bool {
    if (pi == pattern.len) return si == path.len;
    const spec = parseParameter(pattern[pi].value) orelse {
        if (si >= path.len or !std.mem.eql(u8, pattern[pi].value, path[si].value)) return false;
        return matchSegments(pattern, path, pi + 1, si + 1, params);
    };
    if (spec.wildcard) {
        if (si == path.len and !spec.optional) return false;
        if (si < path.len and !matchesRequirement(spec.requirement, path[si].value)) return false;
        const value = if (si == path.len) "" else path[si].value.ptr[0 .. path[path.len - 1].end - path[si].start];
        try params.append(.{ .name = spec.name, .value = value });
        return true;
    }
    if (si == path.len) {
        if (spec.optional) return matchSegments(pattern, path, pi + 1, si, params);
        return false;
    }
    if (!matchesRequirement(spec.requirement, path[si].value)) return false;
    try params.append(.{ .name = spec.name, .value = path[si].value });
    if (try matchSegments(pattern, path, pi + 1, si + 1, params)) return true;
    params.len -= 1;
    return if (spec.optional) try matchSegments(pattern, path, pi + 1, si, params) else false;
}

const Parameter = struct { name: []const u8, requirement: ?[]const u8, optional: bool, wildcard: bool };

fn parseParameter(value: []const u8) ?Parameter {
    if (std.mem.eql(u8, value, "*")) return .{ .name = "*", .requirement = null, .optional = true, .wildcard = true };
    if (value.len < 2) return null;
    if (value[0] == ':') {
        var end = value.len;
        var wildcard = false;
        if (value[end - 1] == '*') {
            wildcard = true;
            end -= 1;
        }
        var optional = false;
        if (end > 1 and value[end - 1] == '?') {
            optional = true;
            end -= 1;
        }
        return .{ .name = value[1..end], .requirement = null, .optional = optional, .wildcard = wildcard };
    }
    if (value[0] != '{' or value[value.len - 1] != '}') return null;
    var inner = value[1 .. value.len - 1];
    var optional = false;
    if (inner.len > 0 and inner[inner.len - 1] == '?') {
        optional = true;
        inner = inner[0 .. inner.len - 1];
    }
    const requirement_start = std.mem.indexOfScalar(u8, inner, '<') orelse return .{ .name = inner, .requirement = null, .optional = optional, .wildcard = false };
    if (inner[inner.len - 1] != '>') return null;
    return .{ .name = inner[0..requirement_start], .requirement = inner[requirement_start + 1 .. inner.len - 1], .optional = optional, .wildcard = false };
}

fn matchesRequirement(requirement: ?[]const u8, value: []const u8) bool {
    const rule = requirement orelse return true;
    if (std.mem.eql(u8, rule, "\\d+")) {
        if (value.len == 0) return false;
        for (value) |byte| if (byte < '0' or byte > '9') return false;
        return true;
    }
    return true;
}

test "router matches parameterized routes" {
    const routes = [_]Route{
        Route.init(.GET, "/api/devices/:id", undefined, &.{}),
    };

    const req = request_mod.Request.init(.GET, "/api/devices/42", "/api/devices/42", "", &.{});

    const router = Router.init(&routes);
    const matched = try router.match(req);
    try std.testing.expect(matched == .matched);
    try std.testing.expectEqualStrings("42", matched.matched.params.constSlice()[0].value);
}

test "router treats HEAD as GET for matching routes" {
    const routes = [_]Route{
        Route.init(.GET, "/healthz", undefined, &.{}),
    };

    const req = request_mod.Request.init(.HEAD, "/healthz", "/healthz", "", &.{});

    const router = Router.init(&routes);
    const matched = try router.match(req);
    try std.testing.expect(matched == .matched);
}

test "router supports a catch-all wildcard route" {
    const routes = [_]Route{
        Route.init(.GET, "/*", undefined, &.{}),
    };

    const req = request_mod.Request.init(.GET, "/assets/app.js", "/assets/app.js", "", &.{});

    const router = Router.init(&routes);
    const matched = try router.match(req);
    try std.testing.expect(matched == .matched);
}

test "url generator expands named routes and encodes query values" {
    const routes = [_]Route{
        Route.initNamed("device_get", .GET, "/api/devices/:id", undefined, &.{}),
    };
    const generator = UrlGenerator.init(&routes);
    const url = try generator.generateWithQueryAlloc(std.testing.allocator, "device_get", &.{.{ .name = "id", .value = "a/b" }}, &.{.{ .name = "q", .value = "hello world" }});
    defer std.testing.allocator.free(url);
    try std.testing.expectEqualStrings("/api/devices/a%2Fb?q=hello+world", url);
}

test "strict slashes still let a trailing wildcard take a trailing slash" {
    const routes = [_]Route{
        Route.initNamed("function", .GET, "/fn/:tenant/:name/:path?*", undefined, &.{}),
        Route.initNamed("exact", .GET, "/users/:id", undefined, &.{}),
    };
    const router = Router.init(&routes);
    for ([_][]const u8{ "/fn/acme/notes", "/fn/acme/notes/", "/fn/acme/notes/me", "/fn/acme/notes/me/" }) |path| {
        const result = try router.match(request_mod.Request.init(.GET, path, path, "", &.{}));
        try std.testing.expect(result == .matched);
    }
    const bare = try router.match(request_mod.Request.init(.GET, "/fn/acme/notes/", "/fn/acme/notes/", "", &.{}));
    try std.testing.expectEqualStrings("", bare.matched.params.constSlice()[2].value);
    const nested = try router.match(request_mod.Request.init(.GET, "/fn/acme/notes/a/b/", "/fn/acme/notes/a/b/", "", &.{}));
    try std.testing.expectEqualStrings("a/b", nested.matched.params.constSlice()[2].value);
    // Other routes keep the strict policy.
    const strict = try router.match(request_mod.Request.init(.GET, "/users/7/", "/users/7/", "", &.{}));
    try std.testing.expect(strict == .not_found);
}

test "router supports constraints, optional segments, wildcard captures, and slash policy" {
    const routes = [_]Route{
        Route.initNamed("asset", .GET, "/files/:path*", undefined, &.{}),
        Route.initNamed("numeric", .GET, "/users/{id<\\d+>}", undefined, &.{}),
        Route.initNamed("optional", .GET, "/posts/{page?}", undefined, &.{}).withDefaults(&.{.{ .name = "page", .value = "1" }}),
    };
    const router = Router.initWithOptions(&routes, .ignore);

    const asset = try router.match(request_mod.Request.init(.GET, "/files/a/b.txt", "/files/a/b.txt", "", &.{}));
    try std.testing.expect(asset == .matched);
    try std.testing.expectEqualStrings("a/b.txt", asset.matched.params.constSlice()[0].value);

    const invalid = try router.match(request_mod.Request.init(.GET, "/users/abc", "/users/abc", "", &.{}));
    try std.testing.expect(invalid == .not_found);
    const slash = try router.match(request_mod.Request.init(.GET, "/files/a/b.txt/", "/files/a/b.txt/", "", &.{}));
    try std.testing.expect(slash == .matched);

    const generator = UrlGenerator.init(&routes);
    const generated = try generator.generateAlloc(std.testing.allocator, "optional", &.{});
    defer std.testing.allocator.free(generated);
    try std.testing.expectEqualStrings("/posts/1", generated);
}
