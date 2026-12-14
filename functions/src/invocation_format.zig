//! Text output of `tagline-fn logs`: invocation records as the admin API
//! returns them (ADR-0012 Invocation records).

const std = @import("std");

pub const ErrorInfo = struct {
    name: ?[]const u8 = null,
    message: []const u8 = "",
    stack: ?[]const u8 = null,
};

pub const LogLine = struct {
    atMs: i64 = 0,
    level: []const u8 = "",
    message: []const u8 = "",
    attrs: ?std.json.Value = null,
};

pub const Record = struct {
    seq: i64 = 0,
    id: []const u8,
    function: []const u8,
    version: i64 = 0,
    trigger: []const u8 = "",
    attempt: i64 = 1,
    startedAtMs: i64 = 0,
    queueMs: i64 = 0,
    durationMs: i64 = 0,
    status: []const u8,
    @"error": ?ErrorInfo = null,
    logs: []const LogLine = &.{},
    logsDropped: i64 = 0,
    traceId: ?[]const u8 = null,
    parentId: ?[]const u8 = null,
    hostCalls: ?std.json.ArrayHashMap(HostCalls) = null,
};

/// Calls of one kind and the time spent in them.
pub const HostCalls = struct {
    calls: u64 = 0,
    ms: f64 = 0,
};

pub const Page = struct {
    invocations: []const Record,
    before: ?i64 = null,
};

pub const parse_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .allocate = .alloc_always };

/// `2026-12-13T09:41:07.123Z`
pub fn writeTime(w: *std.Io.Writer, ms: i64) !void {
    const seconds: u64 = @intCast(@max(@divFloor(ms, 1000), 0));
    const epoch = std.time.epoch.EpochSeconds{ .secs = seconds };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day = epoch.getDaySeconds();
    try w.print("{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u32, month_day.day_index) + 1,
        day.getHoursIntoDay(),
        day.getMinutesIntoHour(),
        day.getSecondsIntoMinute(),
        @as(u64, @intCast(@mod(ms, 1000))),
    });
}

/// One line per record:
/// `<started>  <function>@<version>  <trigger>  <status>  <ms>ms  <id>[#attempt]  [<error>]`
pub fn writeSummary(w: *std.Io.Writer, record: Record) !void {
    try writeTime(w, record.startedAtMs);
    try w.print("  {s}@{d}  {s}  {s}  {d}ms  {s}", .{ record.function, record.version, record.trigger, record.status, record.durationMs, record.id });
    if (record.attempt > 1) try w.print("#{d}", .{record.attempt});
    if (record.@"error") |info| {
        try w.writeAll("  ");
        try writeErrorHead(w, info);
    }
    try w.writeAll("\n");
}

fn writeErrorHead(w: *std.Io.Writer, info: ErrorInfo) !void {
    if (info.name) |name| try w.print("{s}: ", .{name});
    // The first line only; the full message is in the record.
    var lines = std.mem.splitScalar(u8, info.message, '\n');
    try w.writeAll(lines.first());
}

/// A record with its error stack and log lines.
pub fn writeDetail(w: *std.Io.Writer, record: Record) !void {
    try w.print("{s}  {s}@{d}  {s}  attempt {d}\n", .{ record.id, record.function, record.version, record.trigger, record.attempt });
    try w.writeAll("started ");
    try writeTime(w, record.startedAtMs);
    try w.print(", queued {d} ms, ran {d} ms: {s}\n", .{ record.queueMs, record.durationMs, record.status });
    if (record.traceId) |trace_id| {
        try w.print("trace {s}", .{trace_id});
        if (record.parentId) |parent| try w.print(", started by {s}", .{parent});
        try w.writeAll("\n");
    }
    if (record.hostCalls) |host_calls| if (host_calls.map.count() > 0) {
        try w.writeAll("host calls");
        for (host_calls.map.keys(), host_calls.map.values(), 0..) |kind, calls, i| {
            try w.print("{s} {s} {d} in {d} ms", .{ if (i == 0) ":" else ",", kind, calls.calls, calls.ms });
        }
        try w.writeAll("\n");
    };
    if (record.@"error") |info| {
        if (info.name) |name| try w.print("{s}: ", .{name});
        try w.print("{s}\n", .{info.message});
        if (info.stack) |stack| try w.print("{s}\n", .{stack});
    }
    if (record.logs.len > 0 or record.logsDropped > 0) try w.writeAll("\n");
    for (record.logs) |line| {
        try writeTime(w, line.atMs);
        try w.print(" {s: <5} {s}", .{ line.level, line.message });
        if (line.attrs) |attrs| {
            try w.writeAll(" ");
            try std.json.Stringify.value(attrs, .{}, w);
        }
        try w.writeAll("\n");
    }
    if (record.logsDropped > 0) try w.print("({d} more lines were not kept: a record keeps 16 KiB of logs)\n", .{record.logsDropped});
}

const testing = std.testing;

test "records print as one summary line, or in detail with logs" {
    const body =
        \\{"seq":7,"id":"abc","function":"pay","version":3,"trigger":"http","attempt":2,"startedAtMs":1765618867123,
        \\ "queueMs":1,"durationMs":12,"status":"exception",
        \\ "error":{"name":"TypeError","message":"x is undefined\nsecond line","stack":"    at handler (pay.js:5:3)"},
        \\ "logs":[{"atMs":1765618867125,"level":"info","message":"paying","attrs":{"order":"o-1"}},{"atMs":1765618867126,"level":"warn","message":"late"}],
        \\ "logsDropped":4,"traceId":"4bf92f3577b34da6a3ce929d0e0e4736","parentId":"p-1",
        \\ "hostCalls":{"kv":{"calls":2,"ms":0.125},"passwords":{"calls":1,"ms":42}}}
    ;
    const parsed = try std.json.parseFromSlice(Record, testing.allocator, body, parse_options);
    defer parsed.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeSummary(&out.writer, parsed.value);
    try testing.expectEqualStrings("2025-12-13T09:41:07.123Z  pay@3  http  exception  12ms  abc#2  TypeError: x is undefined\n", out.written());
    out.clearRetainingCapacity();
    try writeDetail(&out.writer, parsed.value);
    try testing.expectEqualStrings(
        \\abc  pay@3  http  attempt 2
        \\started 2025-12-13T09:41:07.123Z, queued 1 ms, ran 12 ms: exception
        \\trace 4bf92f3577b34da6a3ce929d0e0e4736, started by p-1
        \\host calls: kv 2 in 0.125 ms, passwords 1 in 42 ms
        \\TypeError: x is undefined
        \\second line
        \\    at handler (pay.js:5:3)
        \\
        \\2025-12-13T09:41:07.125Z info  paying {"order":"o-1"}
        \\2025-12-13T09:41:07.126Z warn  late
        \\(4 more lines were not kept: a record keeps 16 KiB of logs)
        \\
    , out.written());
}
