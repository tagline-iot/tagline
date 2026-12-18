//! Authenticated, tenant- and method-bound traffic cursors.
//! OCaml `lib/lns_rpc/traffic_cursor.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const ApiError = @import("api_error.zig").ApiError;
const Common = @import("common.zig").Common;
const Validate = @import("validate.zig");
const Result = @import("../../../lib/result.zig").Result;

pub const TrafficCursor = struct {
    /// Borrowed stable server key. It is never logged or returned.
    key: []const u8,

    pub fn init(key: []const u8) error{InvalidArgument}!TrafficCursor {
        if (key.len < 32) return error.InvalidArgument;
        return .{ .key = key };
    }

    fn signature(
        self: *const TrafficCursor,
        arena: Allocator,
        stream: []const u8,
        tenant: []const u8,
        position: []const u8,
    ) Allocator.Error![64]u8 {
        const message = try std.mem.concat(arena, u8, &.{ stream, "\x00", tenant, "\x00", position });
        var digest: [32]u8 = undefined;
        HmacSha256.create(&digest, self.key, message);
        return std.fmt.bytesToHex(digest, .lower);
    }

    /// HMAC-SHA-256 cursor: lowercase hex signature, a dot, then position.
    pub fn encode(
        self: *const TrafficCursor,
        arena: Allocator,
        stream: []const u8,
        tenant: []const u8,
        position: []const u8,
    ) Allocator.Error![]const u8 {
        const tag = try self.signature(arena, stream, tenant, position);
        return std.mem.concat(arena, u8, &.{ &tag, ".", position });
    }

    fn invalid(field: []const u8) ApiError {
        return ApiError.invalidArg(field, "malformed");
    }

    /// The returned position borrows `value`.
    pub fn decode(
        self: *const TrafficCursor,
        arena: Allocator,
        stream: []const u8,
        tenant: []const u8,
        field: []const u8,
        value: []const u8,
    ) Allocator.Error!Result([]const u8, ApiError) {
        const delimiter = std.mem.indexOfScalar(u8, value, '.') orelse return .{ .err = invalid(field) };
        if (delimiter != 64) return .{ .err = invalid(field) };
        const position = value[65..];
        const expected = try self.signature(arena, stream, tenant, position);
        var difference: u8 = 0;
        for (value[0..64], expected) |given, want| difference |= given ^ want;
        if (difference != 0) return .{ .err = invalid(field) };
        return .{ .ok = position };
    }

    pub const Position = struct { time: []const u8, id: []const u8 };
    pub const Page = struct { limit: usize, position: ?Position };

    pub fn page(
        self: *const TrafficCursor,
        arena: Allocator,
        stream: []const u8,
        tenant: []const u8,
        args: ?Common.PageRequest,
    ) Allocator.Error!Result(Page, ApiError) {
        const validated = Validate.page(args);
        const request = switch (validated) {
            .ok => |p| p,
            .err => |err| return .{ .err = err },
        };
        const position_text = request.cursor orelse return .{ .ok = .{ .limit = request.limit, .position = null } };
        const decoded = try self.decode(arena, stream, tenant, "page.cursor", position_text);
        const position = switch (decoded) {
            .ok => |value| value,
            .err => |err| return .{ .err = err },
        };
        const slash = std.mem.indexOfScalar(u8, position, '/') orelse return .{ .err = invalid("page.cursor") };
        if (std.mem.indexOfScalar(u8, position[slash + 1 ..], '/') != null) return .{ .err = invalid("page.cursor") };
        return .{ .ok = .{
            .limit = request.limit,
            .position = .{ .time = position[0..slash], .id = position[slash + 1 ..] },
        } };
    }

    pub fn Row(comptime T: type) type {
        return struct { time: []const u8, id: []const u8, item: T };
    }

    pub fn Finished(comptime T: type) type {
        return struct { items: []const T, next_cursor: ?[]const u8 };
    }

    /// Return the first `limit` items and a cursor only when another row
    /// exists. `rows` must already be ordered by `(time, id)`.
    pub fn finish(
        self: *const TrafficCursor,
        comptime T: type,
        arena: Allocator,
        stream: []const u8,
        tenant: []const u8,
        limit: usize,
        rows: []const Row(T),
    ) Allocator.Error!Finished(T) {
        const count = @min(limit, rows.len);
        const items = try arena.alloc(T, count);
        for (rows[0..count], items) |row, *item| item.* = row.item;
        var next: ?[]const u8 = null;
        if (count != 0 and rows.len > limit) {
            const last = rows[count - 1];
            const position = try std.mem.concat(arena, u8, &.{ last.time, "/", last.id });
            next = try self.encode(arena, stream, tenant, position);
        }
        return .{ .items = items, .next_cursor = next };
    }
};

// PORT STATUS
// source: lib/lns_rpc/traffic_cursor.ml (+ .mli)
// todos: 0    confidence: medium
// note: key is borrowed from server configuration; cursors and positions
//       borrow request data or are allocated in the caller's arena
