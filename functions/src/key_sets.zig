//! Fetches and caches JSON Web Key Sets (RFC 7517) for `jwt.verify`.
//!
//! Functions verify tokens from an identity provider against its published
//! keys. The sandbox cannot reach the network, so the trusted process
//! fetches a granted JWKS URL for it, through a `host.KeySetSource` backed
//! by one `Cache` shared by all invocations:
//!
//! - a fetched set is served for `ttl_ns` (10 minutes);
//! - `refresh` (asked for when a token names a key ID the copy lacks, after
//!   the provider rotated its keys) refetches at most once per
//!   `min_refresh_ns` (1 minute), so tokens with made-up key IDs cannot make
//!   the server hammer the provider;
//! - when a refetch fails, the stale copy is served; with no copy, the error
//!   is remembered for `failure_backoff_ns` so a provider outage fails fast;
//! - a fetch takes at most `timeout_ns`, and a body over `max_bytes` or not
//!   a JSON object with a `keys` array is refused.

const std = @import("std");
const host = @import("host.zig");

const Io = std.Io;

pub const Options = struct {
    ttl_ns: u64 = 10 * std.time.ns_per_min,
    min_refresh_ns: u64 = std.time.ns_per_min,
    failure_backoff_ns: u64 = 10 * std.time.ns_per_s,
    timeout_ns: u64 = 5 * std.time.ns_per_s,
    max_bytes: usize = 256 * 1024,
    /// Distinct URLs kept; the least recently fetched is dropped beyond this.
    max_entries: usize = 256,
};

pub const FetchError = error{ OutOfMemory, KeySetUnavailable };

/// Gets the body of `url`. Tests replace the network with their own.
pub const Fetcher = struct {
    context: ?*anyopaque = null,
    fetch: *const fn (context: ?*anyopaque, io: Io, allocator: std.mem.Allocator, url: []const u8, options: Options) FetchError![]u8,
};

pub const http_fetcher: Fetcher = .{ .fetch = httpFetch };

const Entry = struct {
    /// The last valid key set, owned by the cache.
    body: ?[]u8 = null,
    /// When `body` was fetched.
    fetched_ns: u64 = 0,
    /// When a fetch was last started, successful or not.
    attempted_ns: u64 = 0,
    /// The last fetch failed (and `attempted_ns` says when).
    failed: bool = false,
};

pub const Cache = struct {
    allocator: std.mem.Allocator,
    io: Io,
    options: Options,
    fetcher: Fetcher,
    mutex: Io.Mutex = .init,
    entries: std.StringHashMapUnmanaged(Entry) = .empty,

    /// `allocator` must be thread-safe; `io` must support `concurrent`
    /// (a `std.Io.Threaded`), which bounds a fetch by `timeout_ns`.
    pub fn init(allocator: std.mem.Allocator, io: Io, options: Options, fetcher: Fetcher) Cache {
        return .{ .allocator = allocator, .io = io, .options = options, .fetcher = fetcher };
    }

    pub fn deinit(self: *Cache) void {
        var iterator = self.entries.iterator();
        while (iterator.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            if (entry.value_ptr.body) |body| self.allocator.free(body);
        }
        self.entries.deinit(self.allocator);
    }

    /// The key-set source the runtime calls, for `Request.key_sets`.
    pub fn source(self: *Cache) host.KeySetSource {
        return .{ .context = self, .fetch = sourceFetch };
    }

    fn sourceFetch(context: ?*anyopaque, allocator: std.mem.Allocator, url: []const u8, refresh: bool) FetchError![]u8 {
        const self: *Cache = @ptrCast(@alignCast(context.?));
        return self.get(allocator, url, refresh);
    }

    /// The key set at `url` as JSON, owned by the caller.
    pub fn get(self: *Cache, allocator: std.mem.Allocator, url: []const u8, refresh: bool) FetchError![]u8 {
        return self.getAt(allocator, url, refresh, self.nowNs());
    }

    fn nowNs(self: *Cache) u64 {
        return @intCast(@max(0, Io.Clock.awake.now(self.io).toNanoseconds()));
    }

    pub fn getAt(self: *Cache, allocator: std.mem.Allocator, url: []const u8, refresh: bool, now_ns: u64) FetchError![]u8 {
        // Decide under the lock whether to fetch; record the attempt so
        // concurrent callers serve the cached copy instead of fetching too.
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.entries.getPtr(url)) |entry| {
                const since_attempt = now_ns -| entry.attempted_ns;
                if (entry.body) |body| {
                    const fresh = now_ns -| entry.fetched_ns < self.options.ttl_ns;
                    const may_refresh = since_attempt >= self.options.min_refresh_ns;
                    const retrying = entry.failed and since_attempt < self.options.failure_backoff_ns;
                    if ((fresh and !(refresh and may_refresh)) or retrying) return allocator.dupe(u8, body);
                } else if (entry.failed and since_attempt < self.options.failure_backoff_ns) {
                    return error.KeySetUnavailable;
                }
                entry.attempted_ns = now_ns;
            } else {
                try self.entries.ensureUnusedCapacity(self.allocator, 1);
                if (self.entries.count() >= self.options.max_entries) self.evictOldest();
                const key = try self.allocator.dupe(u8, url);
                self.entries.putAssumeCapacity(key, .{ .attempted_ns = now_ns });
            }
        }

        const fetched = self.fetchValid(url);

        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // The entry may have been evicted meanwhile; then just answer.
        const entry = self.entries.getPtr(url);
        const body = fetched catch |err| {
            if (entry) |stale| {
                stale.failed = true;
                if (stale.body) |body| return allocator.dupe(u8, body);
            }
            return err;
        };
        if (entry) |current| {
            if (current.body) |old| self.allocator.free(old);
            current.* = .{ .body = body, .fetched_ns = now_ns, .attempted_ns = now_ns };
            return allocator.dupe(u8, body);
        }
        defer self.allocator.free(body);
        return allocator.dupe(u8, body);
    }

    fn evictOldest(self: *Cache) void {
        var oldest: ?[]const u8 = null;
        var oldest_ns: u64 = std.math.maxInt(u64);
        var iterator = self.entries.iterator();
        while (iterator.next()) |entry| if (entry.value_ptr.attempted_ns < oldest_ns) {
            oldest_ns = entry.value_ptr.attempted_ns;
            oldest = entry.key_ptr.*;
        };
        const key = oldest orelse return;
        const removed = self.entries.fetchRemove(key).?;
        if (removed.value.body) |body| self.allocator.free(body);
        self.allocator.free(removed.key);
    }

    /// Fetch `url` and check it is a key set; owned by the cache allocator.
    fn fetchValid(self: *Cache, url: []const u8) FetchError![]u8 {
        const body = try self.fetcher.fetch(self.fetcher.context, self.io, self.allocator, url, self.options);
        errdefer self.allocator.free(body);
        if (!isKeySet(self.allocator, body)) return error.KeySetUnavailable;
        return body;
    }
};

/// A JSON object whose `keys` is an array of objects.
pub fn isKeySet(allocator: std.mem.Allocator, body: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, body, .{}) catch return false;
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |object| object,
        else => return false,
    };
    const keys = switch (object.get("keys") orelse return false) {
        .array => |array| array,
        else => return false,
    };
    for (keys.items) |key| if (key != .object) return false;
    return true;
}

// --- HTTP ----------------------------------------------------------------------------

const Race = union(enum) {
    fetched: FetchError![]u8,
    timeout: Io.Cancelable!void,
};

/// GET `url` with `std.http.Client`, cancelled after `options.timeout_ns`.
fn httpFetch(context: ?*anyopaque, io: Io, allocator: std.mem.Allocator, url: []const u8, options: Options) FetchError![]u8 {
    _ = context;
    var buffer: [2]Race = undefined;
    var select = Io.Select(Race).init(io, &buffer);
    select.concurrent(.fetched, fetchOnce, .{ io, allocator, url, options.max_bytes }) catch return error.KeySetUnavailable;
    select.concurrent(.timeout, Io.sleep, .{ io, .fromNanoseconds(@intCast(options.timeout_ns)), .awake }) catch {
        // No second unit of concurrency: wait for the fetch alone.
        const only = select.await() catch {
            select.cancelDiscard();
            return error.KeySetUnavailable;
        };
        return only.fetched;
    };
    const first = select.await() catch Race{ .timeout = {} };
    // Cancel the other task; a fetch that completed anyway is freed.
    while (select.cancel()) |rest| switch (rest) {
        .fetched => |late| if (late) |body| allocator.free(body) else |_| {},
        .timeout => {},
    };
    return switch (first) {
        .fetched => |result| result,
        .timeout => error.KeySetUnavailable,
    };
}

fn fetchOnce(io: Io, allocator: std.mem.Allocator, url: []const u8, max_bytes: usize) FetchError![]u8 {
    var client: std.http.Client = .{ .allocator = allocator, .io = io };
    defer client.deinit();
    const buffer = try allocator.alloc(u8, max_bytes);
    defer allocator.free(buffer);
    var writer: Io.Writer = .fixed(buffer);
    const result = client.fetch(.{
        .location = .{ .url = url },
        .method = .GET,
        .keep_alive = false,
        .redirect_behavior = .init(3),
        .headers = .{ .accept_encoding = .{ .override = "identity" } },
        .extra_headers = &.{.{ .name = "accept", .value = "application/json, application/jwk-set+json" }},
        .response_writer = &writer,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.KeySetUnavailable,
    };
    if (result.status != .ok) return error.KeySetUnavailable;
    return allocator.dupe(u8, writer.buffered());
}

// --- tests ---------------------------------------------------------------------------

const testing = std.testing;

const FakeProvider = struct {
    body: []const u8 = "{\"keys\":[{\"kty\":\"OKP\",\"kid\":\"a\"}]}",
    fail: bool = false,
    fetches: usize = 0,

    fn fetch(context: ?*anyopaque, io: Io, allocator: std.mem.Allocator, url: []const u8, options: Options) FetchError![]u8 {
        _ = io;
        _ = url;
        _ = options;
        const self: *FakeProvider = @ptrCast(@alignCast(context.?));
        self.fetches += 1;
        if (self.fail) return error.KeySetUnavailable;
        return allocator.dupe(u8, self.body);
    }

    fn fetcher(self: *FakeProvider) Fetcher {
        return .{ .context = self, .fetch = fetch };
    }
};

fn expectGet(cache: *Cache, url: []const u8, refresh: bool, now_s: u64, expected: []const u8) !void {
    const body = try cache.getAt(testing.allocator, url, refresh, now_s * std.time.ns_per_s);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings(expected, body);
}

test "a key set is cached, refreshed at most once a minute, and served stale on failure" {
    var provider = FakeProvider{};
    var cache = Cache.init(testing.allocator, testing.io, .{}, provider.fetcher());
    defer cache.deinit();
    const url = "https://idp.test/jwks";
    const first = "{\"keys\":[{\"kty\":\"OKP\",\"kid\":\"a\"}]}";
    const rotated = "{\"keys\":[{\"kty\":\"OKP\",\"kid\":\"b\"}]}";

    try expectGet(&cache, url, false, 1000, first);
    try expectGet(&cache, url, false, 1100, first);
    try testing.expectEqual(@as(usize, 1), provider.fetches);

    // A refresh within a minute of the last fetch serves the cached copy.
    provider.body = rotated;
    try expectGet(&cache, url, true, 1030, first);
    try testing.expectEqual(@as(usize, 1), provider.fetches);
    try expectGet(&cache, url, true, 1061, rotated);
    try testing.expectEqual(@as(usize, 2), provider.fetches);

    // Past the TTL the provider is down: the stale copy, retried after the backoff.
    provider.fail = true;
    try expectGet(&cache, url, false, 1061 + 601, rotated);
    try expectGet(&cache, url, false, 1061 + 605, rotated);
    try testing.expectEqual(@as(usize, 3), provider.fetches);
    try expectGet(&cache, url, false, 1061 + 612, rotated);
    try testing.expectEqual(@as(usize, 4), provider.fetches);
}

test "a failing provider with no copy fails fast, and bodies must be key sets" {
    var provider = FakeProvider{ .fail = true };
    var cache = Cache.init(testing.allocator, testing.io, .{ .max_entries = 2 }, provider.fetcher());
    defer cache.deinit();
    try testing.expectError(error.KeySetUnavailable, cache.getAt(testing.allocator, "https://a/", false, 0));
    try testing.expectError(error.KeySetUnavailable, cache.getAt(testing.allocator, "https://a/", true, std.time.ns_per_s));
    try testing.expectEqual(@as(usize, 1), provider.fetches);

    provider.fail = false;
    provider.body = "{\"keys\":\"nope\"}";
    try testing.expectError(error.KeySetUnavailable, cache.getAt(testing.allocator, "https://b/", false, 0));
    provider.body = "{\"keys\":[]}";
    try expectGet(&cache, "https://c/", false, 0, "{\"keys\":[]}");
    try expectGet(&cache, "https://d/", false, 1, "{\"keys\":[]}");
    try testing.expectEqual(@as(usize, 2), cache.entries.count());

    try testing.expect(isKeySet(testing.allocator, "{\"keys\":[{\"kty\":\"RSA\"}],\"other\":1}"));
    try testing.expect(!isKeySet(testing.allocator, "[]"));
    try testing.expect(!isKeySet(testing.allocator, "{\"keys\":[1]}"));
}

test "the HTTP fetcher reports an unreachable provider" {
    try testing.expectError(error.KeySetUnavailable, httpFetch(null, testing.io, testing.allocator, "http://127.0.0.1:1/jwks", .{ .timeout_ns = std.time.ns_per_s }));
}
