//! Validation of RPC arguments against the text and range rules in the v1
//! Thrift IDL. Failures contain only a field path and stable reason; input
//! values such as passwords and API keys are never included. Pure except for
//! `scopes`, which allocates its sorted result in the caller's arena.
//! OCaml `lib/lns_rpc/validate.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Result = @import("../../../lib/result.zig").Result;
const domain = @import("../domain.zig");
const store = @import("../store.zig");
const ApiError = @import("api_error.zig").ApiError;
const Scope = @import("scope.zig").Scope;
const Timestamp = @import("timestamp.zig");
const Common = @import("common.zig").Common;

pub const Page = struct { limit: usize, cursor: ?[]const u8 };
pub const max_roles = 32;

fn invalid(field: []const u8, reason: []const u8) ApiError {
    return ApiError.invalidArg(field, reason);
}

pub fn required(comptime T: type, field: []const u8, value: ?T) Result(T, ApiError) {
    return if (value) |v| .{ .ok = v } else .{ .err = invalid(field, "missing") };
}

const TextInfo = struct { count: usize, first: u21, last: u21 };

fn textInfo(value: []const u8) ?TextInfo {
    var view = std.unicode.Utf8View.init(value) catch return null;
    var it = view.iterator();
    var info: TextInfo = .{ .count = 0, .first = 0, .last = 0 };
    while (it.nextCodepoint()) |point| {
        if (info.count == 0) info.first = point;
        info.last = point;
        info.count += 1;
    }
    return info;
}

fn isControl(point: u21) bool {
    return point <= 0x1f or point == 0x7f;
}

/// Unicode White_Space characters not already classified as controls.
fn isSpace(point: u21) bool {
    return switch (point) {
        0x20, 0x85, 0xa0, 0x1680, 0x2028, 0x2029, 0x202f, 0x205f, 0x3000, 0x2000...0x200a => true,
        else => false,
    };
}

fn text(field: []const u8, value: []const u8, max: usize) Result([]const u8, ApiError) {
    const info = textInfo(value) orelse return .{ .err = invalid(field, "invalid_utf8") };
    if (info.count == 0) return .{ .err = invalid(field, "empty") };
    if (info.count > max) return .{ .err = invalid(field, "too_long") };
    var it = (std.unicode.Utf8View.init(value) catch unreachable).iterator();
    while (it.nextCodepoint()) |point| {
        if (isControl(point)) return .{ .err = invalid(field, "control_character") };
    }
    if (isSpace(info.first) or isSpace(info.last)) return .{ .err = invalid(field, "surrounding_whitespace") };
    return .{ .ok = value };
}

pub fn name(field: []const u8, value: []const u8) Result([]const u8, ApiError) {
    return text(field, value, 128);
}

pub fn description(field: []const u8, value: []const u8) Result([]const u8, ApiError) {
    return text(field, value, 1024);
}

pub fn optional(comptime T: type, comptime U: type, check: *const fn (T) Result(U, ApiError), value: ?T) Result(?U, ApiError) {
    if (value) |v| return switch (check(v)) {
        .ok => |out| .{ .ok = out },
        .err => |e| .{ .err = e },
    };
    return .{ .ok = null };
}

pub fn email(field: []const u8, value: []const u8) Result([]const u8, ApiError) {
    if (value.len < 3 or value.len > 254) return .{ .err = invalid(field, "malformed") };
    const info = textInfo(value) orelse return .{ .err = invalid(field, "malformed") };
    _ = info;
    const at = std.mem.indexOfScalar(u8, value, '@') orelse return .{ .err = invalid(field, "malformed") };
    if (at == 0 or at + 1 == value.len or std.mem.indexOfScalar(u8, value[at + 1 ..], '@') != null)
        return .{ .err = invalid(field, "malformed") };
    var it = (std.unicode.Utf8View.init(value) catch unreachable).iterator();
    while (it.nextCodepoint()) |point| {
        if (isControl(point) or isSpace(point)) return .{ .err = invalid(field, "malformed") };
    }
    return .{ .ok = value };
}

pub fn password(field: []const u8, value: []const u8) Result([]const u8, ApiError) {
    const info = textInfo(value) orelse return .{ .err = invalid(field, "invalid_utf8") };
    if (info.count < 12) return .{ .err = invalid(field, "too_short") };
    if (info.count > 256) return .{ .err = invalid(field, "too_long") };
    return .{ .ok = value };
}

fn duplicateStrings(values: []const []const u8) bool {
    for (values, 0..) |value, i| {
        for (values[i + 1 ..]) |other| if (std.mem.eql(u8, value, other)) return true;
    }
    return false;
}

fn printableRole(value: []const u8) bool {
    if (value.len == 0 or value.len > 64) return false;
    for (value) |ch| if (ch < 0x21 or ch > 0x7e) return false;
    return true;
}

pub fn roles(field: []const u8, labels: []const []const u8) Result([]const []const u8, ApiError) {
    if (labels.len > max_roles) return .{ .err = invalid(field, "too_many") };
    for (labels) |label| if (!printableRole(label)) return .{ .err = invalid(field, "role_invalid_or_duplicate") };
    if (duplicateStrings(labels)) return .{ .err = invalid(field, "role_invalid_or_duplicate") };
    return .{ .ok = labels };
}

fn scopeLess(_: void, a: Scope, b: Scope) bool {
    return std.mem.order(u8, a.toString(), b.toString()) == .lt;
}

pub fn scopes(arena: Allocator, field: []const u8, spellings: []const []const u8) Allocator.Error!Result([]const Scope, ApiError) {
    if (spellings.len == 0) return .{ .err = invalid(field, "empty") };
    if (spellings.len > Scope.all.len) return .{ .err = invalid(field, "too_many") };
    const parsed = try arena.alloc(Scope, spellings.len);
    for (spellings, 0..) |spelling, i| {
        parsed[i] = Scope.ofString(spelling) orelse return .{ .err = invalid(field, "unsupported_scope") };
    }
    if (duplicateStrings(spellings)) return .{ .err = invalid(field, "scope_unsupported_or_duplicate") };
    std.mem.sort(Scope, parsed, {}, scopeLess);
    return .{ .ok = parsed };
}

pub fn resourceId(field: []const u8, value: []const u8) Result(domain.ResourceId, ApiError) {
    return .{ .ok = domain.ResourceId.ofString(value) catch return .{ .err = invalid(field, "malformed") } };
}

pub fn revision(field: []const u8, value: i64) Result(domain.Revision, ApiError) {
    return .{ .ok = domain.Revision.ofInt64(value) catch return .{ .err = invalid(field, "out_of_range") } };
}

pub fn futureTimestamp(field: []const u8, now_ms: i64, value: i64) Result(i64, ApiError) {
    if (value > Timestamp.max_ms) return .{ .err = invalid(field, "out_of_range") };
    if (value <= now_ms) return .{ .err = invalid(field, "not_in_future") };
    return .{ .ok = value };
}

pub fn tenantId(field: []const u8, value: []const u8) Result(domain.TenantId, ApiError) {
    return .{ .ok = domain.TenantId.ofString(value) catch return .{ .err = invalid(field, "malformed") } };
}

fn lowerHex(value: []const u8, length: usize) bool {
    if (value.len != length) return false;
    for (value) |ch| if (!((ch >= '0' and ch <= '9') or (ch >= 'a' and ch <= 'f'))) return false;
    return true;
}

pub fn eui64(field: []const u8, value: []const u8) Result(domain.Eui64, ApiError) {
    if (!lowerHex(value, 16)) return .{ .err = invalid(field, "malformed") };
    return .{ .ok = domain.Eui64.ofString(value) catch return .{ .err = invalid(field, "malformed") } };
}

pub fn netId(field: []const u8, value: []const u8) Result([]const u8, ApiError) {
    return if (lowerHex(value, 6)) .{ .ok = value } else .{ .err = invalid(field, "malformed") };
}

pub fn int32Range(field: []const u8, min: i64, max: i64, value: i32) Result(i64, ApiError) {
    const wide: i64 = value;
    return if (wide < min or wide > max) .{ .err = invalid(field, "out_of_range") } else .{ .ok = wide };
}

pub fn int64Range(field: []const u8, min: i64, max: i64, value: i64) Result(i64, ApiError) {
    return if (value < min or value > max) .{ .err = invalid(field, "out_of_range") } else .{ .ok = value };
}

pub fn floatRange(field: []const u8, min: f64, max: f64, value: f64) Result(f64, ApiError) {
    return if (!std.math.isFinite(value) or value < min or value > max)
        .{ .err = invalid(field, "out_of_range") }
    else
        .{ .ok = value };
}

pub fn printableSecret(field: []const u8, value: []const u8) Result([]const u8, ApiError) {
    if (value.len == 0) return .{ .err = invalid(field, "empty") };
    if (value.len > 256) return .{ .err = invalid(field, "too_long") };
    for (value) |ch| if (ch < 0x21 or ch > 0x7e) return .{ .err = invalid(field, "malformed") };
    return .{ .ok = value };
}

fn unknown(field: []const u8) Result(void, ApiError) {
    return .{ .err = invalid(field, "unknown_enum_value") };
}

fn unsupported(field: []const u8) Result(void, ApiError) {
    return .{ .err = invalid(field, "unsupported_feature") };
}

pub fn region(field: []const u8, value: Common.Region) Result(void, ApiError) {
    return switch (value) {
        .EU868 => .{ .ok = {} },
        .UNKNOWN => unknown(field),
        else => unsupported(field),
    };
}

pub fn lorawanVersion(field: []const u8, value: Common.LorawanVersion) Result(void, ApiError) {
    return switch (value) {
        .V1_0_4 => .{ .ok = {} },
        .UNKNOWN => unknown(field),
        else => unsupported(field),
    };
}

pub fn deviceClass(field: []const u8, value: Common.DeviceClass) Result(void, ApiError) {
    return switch (value) {
        .A, .B, .C => .{ .ok = {} },
        .UNKNOWN => unknown(field),
        else => unsupported(field),
    };
}

pub fn activationMode(field: []const u8, value: Common.ActivationMode) Result(void, ApiError) {
    return switch (value) {
        .OTAA => .{ .ok = {} },
        .UNKNOWN => unknown(field),
        else => unsupported(field),
    };
}

pub fn gatewayTransport(field: []const u8, value: Common.GatewayTransport) Result(store.Rows.Gateways.Transport, ApiError) {
    return switch (value) {
        .SEMTECH_UDP => .{ .ok = .semtech_udp },
        .BASIC_STATION => .{ .ok = .basic_station },
        .UNKNOWN => .{ .err = invalid(field, "unknown_enum_value") },
        else => .{ .err = invalid(field, "unsupported_feature") },
    };
}

/// Missing page fields use the documented defaults. Cursor bytes borrow the
/// request and are bounded before storage queries use them.
pub fn page(request: ?Common.PageRequest) Result(Page, ApiError) {
    const limit: usize = if (request) |p| if (p.limit) |v| blk: {
        if (v < 1 or v > 100) return .{ .err = invalid("page.limit", "out_of_range") };
        break :blk @intCast(v);
    } else 50 else 50;
    const cursor = if (request) |p| p.cursor else null;
    if (cursor) |c| if (c.len > 256) return .{ .err = invalid("page.cursor", "malformed") };
    return .{ .ok = .{ .limit = limit, .cursor = cursor } };
}

// PORT STATUS
// source: lib/lns_rpc/validate.ml (+ .mli)
// todos: 0    confidence: medium
// note: scopes returns a caller-arena slice; strings and page cursors borrow.
