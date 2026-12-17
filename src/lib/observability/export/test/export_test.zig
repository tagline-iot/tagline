//! Port of test/observability_export/export_test.ml: drop policy, encoding,
//! configuration and the exporter worker under collector outage,
//! saturation, gateway bursts, export timeouts, recovery and shutdown.
//! Deterministic: a mock clock, fixed random seeds and no real sleeps.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const O = @import("../../../observability.zig");
const Metrics = O.Metrics;
const Context = O.Context;
const Result = @import("../../../result.zig").Result;
const core = @import("../../../async/async_core.zig");
const yojson = @import("../../../compat/yojson.zig");
const E = @import("../../export.zig");
const ExportBuffer = E.ExportBuffer;
const otlp_json = E.otlp_json;
const otlp_config = E.otlp_config;
const otlp_http = E.otlp_http;
const exporter_mod = E.exporter;
const Exporter = E.Exporter;
const Json = yojson.Value;

// ---------------------------------------------------------------- helpers

/// `random_bytes seed`: a fixed-seed generator (not OCaml's `Random`).
const Rng = struct {
    prng: std.Random.DefaultPrng,

    fn init(seed: u64) Rng {
        return .{ .prng = .init(seed) };
    }

    fn fill(ctx: ?*anyopaque, out: []u8) void {
        const self: *Rng = @ptrCast(@alignCast(ctx.?));
        self.prng.random().bytes(out);
    }
};

/// An always-enabled source for `O.Memory`: a settable clock and seeded IDs.
const Source = struct {
    time: i64 = 0,
    rng: Rng,

    fn from(ctx: *anyopaque) *Source {
        return @ptrCast(@alignCast(ctx));
    }
    fn enabled(_: *anyopaque, _: O.Level, _: O.Event) bool {
        return true;
    }
    fn emit(_: *anyopaque, _: *const O.Entry) void {}
    fn nowNs(ctx: *anyopaque) i64 {
        return from(ctx).time;
    }
    fn randomBytes(ctx: *anyopaque, out: []u8) void {
        Rng.fill(&from(ctx).rng, out);
    }
    const vtable: O.Observer.VTable = .{ .enabled = enabled, .emit = emit, .now_ns = nowNs, .random_bytes = randomBytes };
    fn observer(self: *Source) O.Observer {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

/// The value of one rendered sample, 0 when absent.
fn metric(metrics: *const Metrics, sample: []const u8) !i64 {
    const text = try metrics.render(testing.allocator);
    defer testing.allocator.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len > sample.len and std.mem.startsWith(u8, line, sample) and line[sample.len] == ' ') {
            return std.fmt.parseInt(i64, line[sample.len + 1 ..], 10) catch 0;
        }
    }
    return 0;
}

fn dropped(comptime signal: []const u8, comptime reason: []const u8) []const u8 {
    return "lorawan_observability_dropped_total{signal=\"" ++ signal ++ "\",reason=\"" ++ reason ++ "\"}";
}

fn failures(comptime signal: []const u8) []const u8 {
    return "lorawan_export_failures_total{signal=\"" ++ signal ++ "\"}";
}

const telemetry_depth = "lorawan_queue_depth{queue=\"telemetry\"}";

const ConfigArgs = struct {
    queue_capacity: i64 = 16,
    batch_size: i64 = 4,
    flush_interval: f64 = 1,
    export_timeout: f64 = 0.5,
    shutdown_timeout: f64 = 1,
    traces: ?f64 = 1,
    logs: ?O.Level = .debug,
};

fn config(a: ConfigArgs) !exporter_mod.Config {
    return switch (exporter_mod.config(a.queue_capacity, a.batch_size, a.flush_interval, a.export_timeout, a.shutdown_timeout, a.traces, a.logs)) {
        .ok => |c| c,
        .err => |m| {
            std.debug.print("config: {s}\n", .{m});
            return error.TestUnexpectedResult;
        },
    };
}

fn idx(v: Json, i: usize) Json {
    return v.list[i];
}

fn mem(v: Json, key: []const u8) Json {
    return v.member(key) orelse .null;
}

fn str(v: Json) []const u8 {
    return v.string;
}

// ------------------------------------------------------------ export buffer

test "export buffer example" {
    var buffer = try ExportBuffer([]const u8).init(testing.allocator, 3);
    defer buffer.deinit(testing.allocator);
    const steps = [_]struct { O.Level, []const u8, []const u8 }{
        .{ .debug, "a", "accepted" },
        .{ .info, "b", "accepted" },
        .{ .debug, "c", "accepted" },
        .{ .err, "d", "evicted a" },
        .{ .debug, "e", "rejected" },
        .{ .warning, "f", "evicted c" },
        .{ .info, "g", "rejected" },
        .{ .info, "h", "rejected" },
    };
    for (steps) |step| {
        var buf: [32]u8 = undefined;
        const got = switch (buffer.push(step[0], step[1])) {
            .accepted => "accepted",
            .evicted => |old| try std.fmt.bufPrint(&buf, "evicted {s}", .{old}),
            .rejected => "rejected",
        };
        try testing.expectEqualStrings(step[2], got);
    }
    try testing.expectEqual(@as(usize, 3), buffer.len());
    var taken: [2][]const u8 = undefined;
    try testing.expectEqual(@as(usize, 2), buffer.take(&taken));
    try testing.expectEqualStrings("b", taken[0]);
    try testing.expectEqualStrings("d", taken[1]);
    try testing.expectEqualStrings("f", buffer.takeOne().?);
    try testing.expect(buffer.takeOne() == null);
    try testing.expectEqual(@as(usize, 0), buffer.len());
    try testing.expectError(error.InvalidArgument, ExportBuffer(u8).init(testing.allocator, 0));
}

fn rankOf(level: O.Level) u8 {
    return switch (level) {
        .err => 0,
        .warning => 1,
        .info => 2,
        .debug => 3,
    };
}

test "export buffer model" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(20261124);
    const random = prng.random();
    const levels = [_]O.Level{ .err, .warning, .info, .debug };
    const Item = struct { seq: u32, rank: u8 };
    for (1..51) |_| {
        const capacity = 1 + random.uintLessThan(usize, 12);
        var buffer = try ExportBuffer(Item).init(gpa, @intCast(capacity));
        defer buffer.deinit(gpa);
        var model: std.ArrayList(Item) = .empty; // oldest first
        defer model.deinit(gpa);
        var seq: u32 = 0;
        for (1..401) |_| {
            if (random.uintLessThan(u8, 4) == 0) {
                const max = random.uintLessThan(usize, 5);
                var taken: [4]Item = undefined;
                const n = buffer.take(taken[0..max]);
                const expected = @min(max, model.items.len);
                try testing.expectEqual(expected, n);
                for (taken[0..n], model.items[0..n]) |a, b| try testing.expectEqual(b.seq, a.seq);
                try model.replaceRange(gpa, 0, n, &.{});
            } else {
                const level = levels[random.uintLessThan(usize, 4)];
                seq += 1;
                const item: Item = .{ .seq = seq, .rank = rankOf(level) };
                const got = buffer.push(level, item);
                if (model.items.len < capacity) {
                    try model.append(gpa, item);
                    try testing.expect(got == .accepted);
                } else {
                    var victim: ?usize = null;
                    for (model.items, 0..) |candidate, i| {
                        if (candidate.rank <= item.rank) continue;
                        if (victim) |v| if (model.items[v].rank >= candidate.rank) continue;
                        victim = i;
                    }
                    if (victim) |v| {
                        const old = model.orderedRemove(v);
                        try model.append(gpa, item);
                        try testing.expect(got == .evicted);
                        try testing.expectEqual(old.seq, got.evicted.seq);
                    } else try testing.expect(got == .rejected);
                }
                try testing.expect(buffer.len() <= capacity);
            }
        }
    }
}

// ----------------------------------------------------------- configuration

test "export config bounds" {
    const reject = struct {
        fn f(a: ConfigArgs) !void {
            switch (exporter_mod.config(a.queue_capacity, a.batch_size, a.flush_interval, a.export_timeout, a.shutdown_timeout, a.traces, a.logs)) {
                .ok => return error.TestUnexpectedResult,
                .err => {},
            }
        }
    }.f;
    const base: ConfigArgs = .{ .export_timeout = 1, .logs = null };
    var a = base;
    a.queue_capacity = 0;
    try reject(a);
    a = base;
    a.queue_capacity = exporter_mod.max_queue_capacity + 1;
    try reject(a);
    a = base;
    a.batch_size = 0;
    try reject(a);
    a = base;
    a.queue_capacity = 8;
    a.batch_size = 9;
    try reject(a);
    a = base;
    a.flush_interval = 0;
    try reject(a);
    a = base;
    a.flush_interval = std.math.nan(f64);
    try reject(a);
    a = base;
    a.flush_interval = 61;
    try reject(a);
    a = base;
    a.export_timeout = 0;
    try reject(a);
    a = base;
    a.export_timeout = 10.5;
    try reject(a);
    a = base;
    a.shutdown_timeout = -1;
    try reject(a);
    a = base;
    a.shutdown_timeout = std.math.inf(f64);
    try reject(a);
    a = base;
    a.traces = 1.5;
    try reject(a);
    a = base;
    a.traces = -0.1;
    try reject(a);
    a = base;
    a.traces = null;
    try reject(a);
    a = base;
    a.shutdown_timeout = 0;
    a.traces = null;
    a.logs = .warning;
    _ = try config(a);
    const d = exporter_mod.default_config;
    try testing.expect(d.queue_capacity == 2048 and d.batch_size == 256 and d.export_timeout == 2);
    // The messages name the field and its bounds (`%g` of the maximum).
    a = base;
    a.flush_interval = 61;
    try testing.expectEqualStrings("flush interval must be in (0, 60] seconds", exporter_mod.config(a.queue_capacity, a.batch_size, a.flush_interval, a.export_timeout, a.shutdown_timeout, a.traces, a.logs).err);
    a = base;
    a.shutdown_timeout = -1;
    try testing.expectEqualStrings("shutdown timeout must be in [0, 30] seconds", exporter_mod.config(a.queue_capacity, a.batch_size, a.flush_interval, a.export_timeout, a.shutdown_timeout, a.traces, a.logs).err);
}

// ---------------------------------------------------- endpoint and headers

test "export endpoints" {
    const accept = [_][2][]const u8{
        .{ "http://127.0.0.1:4318", "http://127.0.0.1:4318" },
        .{ "http://127.0.0.2", "http://127.0.0.2:4318" },
        .{ "http://[::1]:9/otlp/", "http://[::1]:9/otlp" },
        .{ "http://127.0.0.1:4318/", "http://127.0.0.1:4318" },
    };
    for (accept) |case| {
        const endpoint = switch (otlp_config.parseEndpoint(case[0])) {
            .ok => |e| e,
            .err => |m| {
                std.debug.print("{s} rejected: {s}\n", .{ case[0], m });
                return error.TestUnexpectedResult;
            },
        };
        var buf: [64]u8 = undefined;
        try testing.expectEqualStrings(case[1], try std.fmt.bufPrint(&buf, "{f}", .{endpoint}));
    }
    const reject = [_][]const u8{
        "https://127.0.0.1:4318",   "http://10.0.0.1:4318",       "http://0.0.0.0:4318",
        "http://localhost:4318",    "http://[2001:db8::1]:4318",  "http://user:pw@127.0.0.1:4318",
        "http://127.0.0.1:0",       "http://127.0.0.1:65536",     "http://127.0.0.1:+80",
        "http://127.0.0.1:4318/v1?x=1", "http://127.0.0.1:4318/a b", "http://::1:4318",
        "127.0.0.1:4318",           "",
    };
    for (reject) |text| {
        if (otlp_config.parseEndpoint(text) == .ok) {
            std.debug.print("{s} accepted\n", .{text});
            return error.TestUnexpectedResult;
        }
    }
}

test "export endpoint addresses match Ipaddr" {
    // Captured from `Ipaddr.of_string` (ipaddr 5.x) in the OCaml switch.
    const cases = [_]struct { []const u8, ?[]const u8 }{
        .{ "127.0.0.1", "127.0.0.1" }, .{ "127.1", null },           .{ "127.0.0.01", null },
        .{ "127.000.0.1", null },      .{ "0127.0.0.1", null },      .{ "127.0.0.256", null },
        .{ "127.0.0.1.", null },       .{ " 127.0.0.1", null },      .{ "127.0.0.1/8", null },
        .{ "::1", "::1" },             .{ "0:0:0:0:0:0:0:1", "::1" }, .{ "::0001", "::1" },
        .{ "::01", "::1" },            .{ "0::1", "::1" },           .{ "::1%eth0", null },
        .{ "0:0::0:1", "::1" },        .{ "::1:", null },            .{ "::00001", "::1" },
        .{ "127.0.0.0x1", null },      .{ "+127.0.0.1", null },      .{ "127.+0.0.1", null },
        .{ "1.2.3", null },            .{ "127.0.0.1 ", null },      .{ "::0:1", "::1" },
        .{ "0000:0000::1", "::1" },
    };
    for (cases) |case| {
        const parsed = otlp_config.parseAddress(case[0]);
        if (case[1]) |want| {
            var buf: [64]u8 = undefined;
            const a = parsed orelse {
                std.debug.print("{s} rejected\n", .{case[0]});
                return error.TestUnexpectedResult;
            };
            try testing.expectEqualStrings(want, try std.fmt.bufPrint(&buf, "{f}", .{a}));
        } else if (parsed != null) {
            std.debug.print("{s} accepted\n", .{case[0]});
            return error.TestUnexpectedResult;
        }
    }
    // Valid but not loopback.
    for ([_][]const u8{ "::ffff:127.0.0.1", "::127.0.0.1", "::", "FE80::1" }) |text| {
        const a = otlp_config.parseAddress(text) orelse return error.TestUnexpectedResult;
        try testing.expect(!a.isLoopback());
    }
}

fn parseHeaders(text: []const u8, out: *[otlp_config.max_headers]otlp_config.Header, failure: *otlp_config.HeaderError) ?[]otlp_config.Header {
    return otlp_config.parseHeaders(text, out, failure);
}

test "export headers" {
    var out: [otlp_config.max_headers]otlp_config.Header = undefined;
    var failure: otlp_config.HeaderError = .{};
    const text = "# collector credentials\r\nAuthorization: Bearer s3cr3t-token \r\n\nX-Scope-OrgID:   lns\n";
    const headers = parseHeaders(text, &out, &failure) orelse {
        std.debug.print("headers rejected: {s}\n", .{failure.message()});
        return error.TestUnexpectedResult;
    };
    try testing.expectEqual(@as(usize, 2), headers.len);
    try testing.expectEqualStrings("Authorization", headers[0].name);
    try testing.expectEqualStrings("Bearer s3cr3t-token", headers[0].value);
    try testing.expectEqualStrings("X-Scope-OrgID", headers[1].name);
    try testing.expectEqualStrings("lns", headers[1].value);

    var many: std.Io.Writer.Allocating = .init(testing.allocator);
    defer many.deinit();
    for (0..otlp_config.max_headers + 1) |i| {
        if (i != 0) try many.writer.writeByte('\n');
        try many.writer.print("X-{d}: v", .{i});
    }
    const rejects = [_][]const u8{
        "Authorization Bearer hunter2", "Bad Name: Bearer hunter2", "Host: hunter2",
        "content-length: 7",            "Authorization: Bearer\x01hunter2", ": hunter2",
        many.written(),
    };
    for (rejects) |r| {
        if (parseHeaders(r, &out, &failure) != null) {
            std.debug.print("headers accepted: {s}\n", .{r});
            return error.TestUnexpectedResult;
        }
        for ([_][]const u8{ "hunter2", "Bearer" }) |secret| {
            if (std.mem.indexOf(u8, failure.message(), secret) != null) {
                std.debug.print("header error leaks the value: {s}\n", .{failure.message()});
                return error.TestUnexpectedResult;
            }
        }
    }
}

test "export request format" {
    const endpoint = otlp_config.parseEndpoint("http://127.0.0.1:4318/otlp").ok;
    const body = "{\"resourceLogs\":[]}";
    const request = try otlp_http.request(testing.allocator, endpoint, &.{.{ .name = "Authorization", .value = "Bearer t" }}, .logs, body);
    defer testing.allocator.free(request);
    try testing.expectEqualStrings("POST /otlp/v1/logs HTTP/1.1\r\n" ++
        "Host: 127.0.0.1:4318\r\n" ++
        "Content-Type: application/json\r\n" ++
        "Content-Length: 19\r\n" ++
        "Connection: close\r\n" ++
        "Authorization: Bearer t\r\n" ++
        "\r\n" ++ body, request);
}

// --------------------------------------------------------------- encoding

const Joined = struct {
    source: *Source,
    observer: O.Observer,

    fn exchange(self: Joined, _: Context) Result(void, void) {
        self.source.time = 250;
        return .{ .err = {} };
    }

    fn dedup(self: Joined, parent: Context) Result(void, void) {
        return O.withSpan(self.observer, .err, .join_exchange, parent, self, exchange);
    }
};

fn resolveFields(_: void) O.Fields {
    return .{ .outcome = .succeeded };
}

fn toRecords(gpa: Allocator, entries: []const O.Entry, end_unix_ns: i64) ![]otlp_json.Record {
    const records = try gpa.alloc(otlp_json.Record, entries.len);
    for (records, entries) |*r, e| r.* = .{ .entry = e, .end_unix_ns = end_unix_ns };
    return records;
}

test "export encoding" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var source: Source = .{ .rng = .init(1) };
    var recorder = try O.Memory.init(testing.allocator, 16, source.observer());
    defer recorder.deinit();
    const observer = recorder.observer();
    const reception = O.recordSpan(observer, .debug, .gateway_receive, &.{}, 10, .succeeded, .empty);
    const joined: Joined = .{ .source = &source, .observer = observer };
    _ = O.withSpanLinks(observer, .warning, .uplink_deduplicate, &.{reception}, .empty, joined, Joined.dedup);
    O.log(observer, .info, .gateway_resolve, .empty, {}, resolveFields);
    const records = try toRecords(a, recorder.snapshot(), 1_000_000);

    const traces = try yojson.fromString(a, try otlp_json.traces(a, "lns", records));
    const resource = idx(mem(traces, "resourceSpans"), 0);
    try testing.expectEqualStrings("lns", str(mem(mem(idx(mem(mem(resource, "resource"), "attributes"), 0), "value"), "stringValue")));
    const spans = mem(idx(mem(resource, "scopeSpans"), 0), "spans").list;
    try testing.expectEqual(@as(usize, 3), spans.len); // the log record is not a span
    var dedup: Json = .null;
    var join: Json = .null;
    for (spans) |s| {
        if (std.mem.eql(u8, str(mem(s, "name")), "uplink.deduplicate")) dedup = s;
        if (std.mem.eql(u8, str(mem(s, "name")), "join.exchange")) join = s;
        const trace_id = str(mem(s, "traceId"));
        const span_id = str(mem(s, "spanId"));
        try testing.expect(trace_id.len == 32 and span_id.len == 16);
        for (trace_id) |ch| try testing.expect(std.ascii.isDigit(ch) or (ch >= 'a' and ch <= 'f'));
        for (span_id) |ch| try testing.expect(std.ascii.isDigit(ch) or (ch >= 'a' and ch <= 'f'));
    }
    try testing.expectEqualStrings(str(mem(dedup, "spanId")), str(mem(join, "parentSpanId")));
    try testing.expect(mem(dedup, "parentSpanId") == .null);
    try testing.expectEqual(@as(i64, 3), mem(join, "kind").int);
    try testing.expectEqual(@as(i64, 1), mem(dedup, "kind").int);
    try testing.expectEqualStrings("999750", str(mem(join, "startTimeUnixNano")));
    try testing.expectEqualStrings("1000000", str(mem(join, "endTimeUnixNano")));
    try testing.expectEqual(@as(i64, 0), mem(mem(join, "status"), "code").int);
    const links = mem(dedup, "links").list;
    try testing.expectEqual(@as(usize, 1), links.len);
    try testing.expectEqualStrings(reception.spanId().?, str(mem(links[0], "spanId")));
    try testing.expectEqualStrings(reception.traceId().?, str(mem(links[0], "traceId")));
    var result: ?Json = null;
    for (mem(join, "attributes").list) |attr| {
        if (std.mem.eql(u8, str(mem(attr, "key")), "lorawan.result")) result = attr;
    }
    try testing.expectEqualStrings("rejected", str(mem(mem(result.?, "value"), "stringValue")));

    const logs = try yojson.fromString(a, try otlp_json.logs(a, "lns", records));
    const log_records = mem(idx(mem(idx(mem(logs, "resourceLogs"), 0), "scopeLogs"), 0), "logRecords").list;
    try testing.expectEqual(@as(usize, 4), log_records.len);
    const severities = [_][]const u8{ "DEBUG", "ERROR", "WARN", "INFO" };
    const numbers = [_]i64{ 5, 17, 13, 9 };
    for (log_records, severities, numbers) |r, s, n| {
        try testing.expectEqualStrings(s, str(mem(r, "severityText")));
        try testing.expectEqual(n, mem(r, "severityNumber").int);
    }
    const untraced = log_records[3];
    try testing.expect(mem(untraced, "traceId") == .null);
    try testing.expectEqualStrings("gateway.resolve", str(mem(mem(untraced, "body"), "stringValue")));
}

test "export mac stop encoding" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var source: Source = .{ .rng = .init(42) };
    var recorder = try O.Memory.init(testing.allocator, 4, source.observer());
    defer recorder.deinit();
    const observer = recorder.observer();
    const parent = O.recordSpan(observer, .debug, .uplink_commit, &.{}, 1, .succeeded, .empty);
    const event: O.Event = .{ .mac_commands_stopped = .{
        .reason = .unknown_cid,
        .source = .port0,
        .cid = 0x42,
        .offset = 1,
        .version = .v1_0_4,
        .tenant = "test-tenant",
        .dev_eui = "000000000000002a",
    } };
    _ = O.recordSpan(observer, .debug, event, &.{}, 0, .succeeded, parent);
    const records = try toRecords(a, recorder.snapshot(), 2);

    const traces = try yojson.fromString(a, try otlp_json.traces(a, "lns", records));
    const stop = idx(mem(idx(mem(idx(mem(traces, "resourceSpans"), 0), "scopeSpans"), 0), "spans"), 1);
    try testing.expectEqualStrings("uplink.mac_commands_stopped", str(mem(stop, "name")));
    try testing.expectEqualStrings(parent.spanId().?, str(mem(stop, "parentSpanId")));
    const keys = [_][]const u8{ "event.name", "lorawan.result", "cid", "offset", "source", "protocol_version" };
    const attrs = mem(stop, "attributes").list;
    try testing.expectEqual(keys.len, attrs.len);
    for (attrs, keys) |attr, k| try testing.expectEqualStrings(k, str(mem(attr, "key")));
    try testing.expectEqualStrings("66", str(mem(mem(attrs[2], "value"), "intValue")));
    try testing.expectEqualStrings("1", str(mem(mem(attrs[3], "value"), "intValue")));

    const logs = try yojson.fromString(a, try otlp_json.logs(a, "lns", records));
    const log_attrs = mem(idx(mem(idx(mem(idx(mem(logs, "resourceLogs"), 0), "scopeLogs"), 0), "logRecords"), 1), "attributes").list;
    var tenant: ?[]const u8 = null;
    var dev_eui: ?[]const u8 = null;
    for (log_attrs) |attr| {
        const key = str(mem(attr, "key"));
        if (std.mem.eql(u8, key, "tenant")) tenant = str(mem(mem(attr, "value"), "stringValue"));
        if (std.mem.eql(u8, key, "dev_eui")) dev_eui = str(mem(mem(attr, "value"), "stringValue"));
    }
    try testing.expectEqualStrings("test-tenant", tenant.?);
    try testing.expectEqualStrings("000000000000002a", dev_eui.?);
}

// ------------------------------------------------ the exporter on a mock clock

const Respond = union(enum) { ok, stall, fail: otlp_http.Error };

const Call = struct { signal: otlp_json.Signal, json: Json };

const Collector = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    calls: std.ArrayList(Call) = .empty, // oldest first
    respond: Respond = .ok,

    fn deinit(self: *Collector) void {
        self.calls.deinit(testing.allocator);
        self.arena.deinit();
    }

    fn sender(self: *Collector) exporter_mod.Sender {
        return .{ .ctx = self, .start = start };
    }

    fn start(ctx: *anyopaque, request: *exporter_mod.Request) void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        const json = yojson.fromString(self.arena.allocator(), request.body) catch @panic("collector: bad JSON");
        self.calls.append(testing.allocator, .{ .signal = request.signal, .json = json }) catch @panic("oom");
        switch (self.respond) {
            .ok => request.complete(.ok),
            .stall => {},
            .fail => |e| request.complete(.{ .http = e }),
        }
    }

    fn records(call: Call) []const Json {
        return switch (call.signal) {
            .traces => mem(idx(mem(idx(mem(call.json, "resourceSpans"), 0), "scopeSpans"), 0), "spans").list,
            .logs => mem(idx(mem(idx(mem(call.json, "resourceLogs"), 0), "scopeLogs"), 0), "logRecords").list,
        };
    }

    /// Every record sent, in order.
    fn sent(self: *Collector, gpa: Allocator) ![]Json {
        var out: std.ArrayList(Json) = .empty;
        for (self.calls.items) |call| try out.appendSlice(gpa, records(call));
        return out.toOwnedSlice(gpa);
    }

    fn batchSizes(self: *const Collector, out: []usize) []usize {
        for (self.calls.items, 0..) |call, i| out[i] = records(call).len;
        return out[0..self.calls.items.len];
    }
};

const Captured = struct {
    messages: std.ArrayList(struct { O.Level, []u8 }) = .empty,

    fn write(ctx: ?*anyopaque, level: O.Level, text: []const u8) void {
        const self: *Captured = @ptrCast(@alignCast(ctx.?));
        const copy = testing.allocator.dupe(u8, text) catch @panic("oom");
        self.messages.append(testing.allocator, .{ level, copy }) catch @panic("oom");
    }

    fn deinit(self: *Captured) void {
        for (self.messages.items) |m| testing.allocator.free(m[1]);
        self.messages.deinit(testing.allocator);
    }
};

const Harness = struct {
    queue: core.RunQueue = .{},
    mock: core.MockClock = undefined,
    metrics: *Metrics,
    exporter: *Exporter = undefined,
    rng: Rng,
    source: Exporter.Source = undefined,
    observer: O.Observer = undefined,
    finished: bool = false,
    wall_base: i64 = 1_800_000_000_000_000_000,

    fn nowNs(ctx: ?*anyopaque) i64 {
        const self: *Harness = @ptrCast(@alignCast(ctx.?));
        return @intCast(self.mock.now_ns);
    }

    fn wallNs(ctx: ?*anyopaque) i64 {
        const self: *Harness = @ptrCast(@alignCast(ctx.?));
        return self.wall_base +% @as(i64, @intCast(self.mock.now_ns));
    }

    fn randomBytes(ctx: ?*anyopaque, out: []u8) void {
        const self: *Harness = @ptrCast(@alignCast(ctx.?));
        Rng.fill(&self.rng, out);
    }

    fn start(self: *Harness, cfg: exporter_mod.Config, collector: *Collector, log: exporter_mod.Log) !void {
        self.mock = .init(&self.queue);
        self.exporter = try Exporter.start(testing.allocator, cfg, .{
            .queue = &self.queue,
            .clock = self.mock.clock(),
            .wall = .{ .ctx = self, .now = wallNs },
            .metrics = self.metrics,
            .service = "lns-test",
            .sender = collector.sender(),
            .log = log,
        });
        self.source = .{ .exporter = self.exporter, .ctx = self, .now_ns = nowNs, .random_bytes = randomBytes };
        self.observer = self.source.observer();
    }

    /// `settle`: runs queued tasks until none are left (200 rounds at most).
    fn settle(self: *Harness) void {
        for (0..200) |_| if (self.queue.drain() == 0) break;
    }

    fn setTime(self: *Harness, secs: f64) void {
        self.mock.set(@intFromFloat(secs * 1e9));
        self.settle();
    }

    fn onStopped(e: *Exporter) void {
        _ = e;
    }

    /// The body returned: stop, advancing the clock until the shutdown
    /// finished (a stalled collector makes it wait for its deadline).
    fn stop(self: *Harness) void {
        self.exporter.stop(null);
        self.settle();
        while (self.exporter.phase != .stopped) {
            const next = self.mock.timers.earliest() orelse break;
            self.mock.set(next);
            self.settle();
        }
        std.debug.assert(self.exporter.phase == .stopped);
    }

    fn deinit(self: *Harness) void {
        self.exporter.destroy();
    }
};

fn okSpan(_: void, _: Context) Result(void, void) {
    return .ok;
}
fn rejectedSpan(_: void, _: Context) Result(void, void) {
    return .{ .err = {} };
}
fn raisedSpan(_: void, _: Context) error{Raised}!Result(void, void) {
    return error.Raised;
}

fn span(observer: O.Observer, level: O.Level, outcome: O.Outcome, parent: Context) void {
    switch (outcome) {
        .succeeded => _ = O.withSpan(observer, level, .uplink_commit, parent, {}, okSpan),
        .rejected => _ = O.withSpan(observer, level, .uplink_commit, parent, {}, rejectedSpan),
        .raised => _ = O.withSpan(observer, level, .uplink_commit, parent, {}, raisedSpan) catch {},
    }
}

fn logAt(observer: O.Observer, level: O.Level) void {
    O.log(observer, level, .gateway_resolve, .empty, {}, resolveFields);
}

test "export batching" {
    var metrics: Metrics = .init(testing.allocator);
    defer metrics.deinit();
    var c: Collector = .{};
    defer c.deinit();
    var h: Harness = .{ .metrics = &metrics, .rng = .init(7) };
    try h.start(try config(.{ .logs = null }), &c, .{});
    defer h.deinit();
    for (0..10) |_| span(h.observer, .debug, .succeeded, .empty);
    try testing.expectEqual(@as(usize, 0), c.calls.items.len); // nothing sent from the emitter
    h.settle();
    var sizes: [8]usize = undefined;
    try testing.expectEqualSlices(usize, &.{ 4, 4 }, c.batchSizes(&sizes));
    h.setTime(1);
    try testing.expectEqualSlices(usize, &.{ 4, 4, 2 }, c.batchSizes(&sizes));
    const stats = h.exporter.stats();
    try testing.expectEqual(@as(usize, 10), stats.exported);
    try testing.expectEqual(@as(usize, 0), stats.dropped);
    try testing.expectEqual(@as(i64, 0), try metric(&metrics, telemetry_depth));
    for (c.calls.items) |call| try testing.expect(call.signal == .traces);
    h.stop();
}

// Saturation while the collector holds a batch: emitting never runs the
// worker, the buffer stays bounded, and WARN/ERROR survive DEBUG.
test "export saturation" {
    var metrics: Metrics = .init(testing.allocator);
    defer metrics.deinit();
    var c: Collector = .{ .respond = .stall };
    defer c.deinit();
    var h: Harness = .{ .metrics = &metrics, .rng = .init(7) };
    try h.start(try config(.{ .traces = null }), &c, .{});
    defer h.deinit();
    for (0..4) |_| logAt(h.observer, .debug);
    h.settle();
    try testing.expectEqual(@as(usize, 1), c.calls.items.len); // one batch in flight
    // Another "fiber" queued before the burst must not run during it.
    var other_ran = false;
    const Other = struct {
        task: core.Task = .{ .run = run },
        flag: *bool,
        fn run(task: *core.Task) void {
            const self: *@This() = @fieldParentPtr("task", task);
            self.flag.* = true;
        }
    };
    var other: Other = .{ .flag = &other_ran };
    h.queue.post(&other.task);
    for (0..10_000) |_| logAt(h.observer, .debug);
    try testing.expect(!other_ran); // emit never yields
    h.settle();
    try testing.expectEqual(@as(usize, 16), h.exporter.stats().pending);
    for (0..4) |_| {
        logAt(h.observer, .err);
        logAt(h.observer, .warning);
    }
    try testing.expectEqual(@as(i64, 10_000 - 16 + 8), try metric(&metrics, dropped("logs", "queue_full")));
    c.respond = .ok;
    h.setTime(0.5);
    try testing.expectEqual(@as(i64, 4), try metric(&metrics, dropped("logs", "deadline")));
    try testing.expectEqual(@as(i64, 1), try metric(&metrics, failures("logs")));
    h.setTime(1.5);
    var errors: usize = 0;
    var warnings: usize = 0;
    var debugs: usize = 0;
    var delivered: usize = 0;
    for (c.calls.items[1..]) |call| for (Collector.records(call)) |r| {
        delivered += 1;
        const text = str(mem(r, "severityText"));
        if (std.mem.eql(u8, text, "ERROR")) errors += 1;
        if (std.mem.eql(u8, text, "WARN")) warnings += 1;
        if (std.mem.eql(u8, text, "DEBUG")) debugs += 1;
    };
    try testing.expectEqual(@as(usize, 16), delivered);
    try testing.expectEqual(@as(usize, 4), errors);
    try testing.expectEqual(@as(usize, 4), warnings);
    try testing.expectEqual(@as(usize, 8), debugs);
    try testing.expectEqual(@as(i64, 0), try metric(&metrics, telemetry_depth));
    h.stop();
}

test "export outage and recovery" {
    var metrics: Metrics = .init(testing.allocator);
    defer metrics.deinit();
    var captured: Captured = .{};
    defer captured.deinit();
    var c: Collector = .{ .respond = .{ .fail = .unreachable_ } };
    defer c.deinit();
    var h: Harness = .{ .metrics = &metrics, .rng = .init(7) };
    try h.start(try config(.{ .traces = null }), &c, .{ .ctx = &captured, .write = Captured.write });
    defer h.deinit();
    for (0..4) |_| logAt(h.observer, .info);
    h.settle();
    for (0..4) |_| logAt(h.observer, .info);
    h.settle();
    try testing.expectEqual(@as(usize, 1), c.calls.items.len); // backing off: one attempt
    h.setTime(1);
    try testing.expectEqual(@as(usize, 2), c.calls.items.len);
    try testing.expectEqual(@as(i64, 2), try metric(&metrics, failures("logs")));
    try testing.expectEqual(@as(i64, 8), try metric(&metrics, dropped("logs", "export_error")));
    c.respond = .ok;
    for (0..4) |_| logAt(h.observer, .info);
    h.setTime(2);
    const stats = h.exporter.stats();
    try testing.expectEqual(@as(usize, 4), stats.exported);
    try testing.expectEqual(@as(usize, 2), stats.failed_batches);
    h.stop();
    const m = captured.messages.items;
    try testing.expectEqual(@as(usize, 2), m.len);
    try testing.expectEqual(O.Level.warning, m[0][0]);
    try testing.expectEqualStrings("telemetry export failing (logs): collector unreachable; dropping failed batches", m[0][1]);
    try testing.expectEqual(O.Level.info, m[1][0]);
    try testing.expectEqualStrings("telemetry export recovered after 2 failed batch(es)", m[1][1]);
}

test "export timeout" {
    var metrics: Metrics = .init(testing.allocator);
    defer metrics.deinit();
    var c: Collector = .{ .respond = .stall };
    defer c.deinit();
    var h: Harness = .{ .metrics = &metrics, .rng = .init(7) };
    try h.start(try config(.{ .logs = null }), &c, .{});
    defer h.deinit();
    for (0..4) |_| span(h.observer, .debug, .succeeded, .empty);
    h.settle();
    h.setTime(0.49);
    try testing.expectEqual(@as(usize, 0), h.exporter.stats().dropped);
    h.setTime(0.5);
    try testing.expectEqual(@as(i64, 4), try metric(&metrics, dropped("traces", "deadline")));
    try testing.expectEqual(@as(i64, 1), try metric(&metrics, failures("traces")));
    c.respond = .ok;
    h.setTime(1.5);
    for (0..4) |_| span(h.observer, .debug, .succeeded, .empty);
    h.settle();
    try testing.expectEqual(@as(usize, 4), h.exporter.stats().exported);
    h.stop();
}

const Burst = struct {
    h: *Harness,
    observer: O.Observer,
    completed: *usize,

    // The OCaml fibers yield to each other only: the exporter's worker was
    // queued behind them and never ran during the burst (checked against
    // the OCaml build: no call in flight), so no queue drain here.
    fn route(self: Burst, _: Context) Result(void, void) {
        self.completed.* += 1;
        return .ok;
    }

    fn receive(self: Burst, reception: Context) Result(void, void) {
        return O.withSpan(self.observer, .debug, .uplink_route, reception, self, route);
    }
};

// A burst of gateway receptions while the collector is stuck: every packet
// completes without the clock moving, and packet metrics count every uplink.
test "export gateway burst" {
    var metrics: Metrics = .init(testing.allocator);
    defer metrics.deinit();
    var c: Collector = .{ .respond = .stall };
    defer c.deinit();
    var h: Harness = .{ .metrics = &metrics, .rng = .init(7) };
    try h.start(try config(.{}), &c, .{});
    defer h.deinit();
    var metrics_observer: O.MetricsObserver = .{ .metrics = &metrics };
    // `Combined` takes its clock and IDs from the first observer.
    var combined: O.Combined = .{ .observers = &.{ h.observer, metrics_observer.observer() } };
    const observer = combined.observer();
    var completed: usize = 0;
    const burst: Burst = .{ .h = &h, .observer = observer, .completed = &completed };
    for (0..200) |_| _ = O.withSpan(observer, .debug, .gateway_receive, .empty, burst, Burst.receive);
    try testing.expectEqual(@as(usize, 200), completed);
    try testing.expectEqual(@as(u64, 0), h.mock.now_ns); // the clock never moved
    try testing.expectEqual(@as(i64, 200), try metric(&metrics, "lorawan_uplinks_total{result=\"success\",protocol_version=\"1.0.4\"}"));
    try testing.expectEqual(@as(i64, 200), try metric(&metrics, "lorawan_gateway_receptions_total{transport=\"semtech_udp\",result=\"success\"}"));
    const stats = h.exporter.stats();
    const sent = try c.sent(testing.allocator);
    defer testing.allocator.free(sent);
    try testing.expectEqual(@as(usize, 0), c.calls.items.len);
    try testing.expect(stats.pending <= 16);
    try testing.expectEqual(@as(usize, 800), stats.pending + stats.dropped + sent.len);
    try testing.expectEqual(@as(i64, @intCast(stats.dropped)), try metric(&metrics, dropped("traces", "queue_full")) + try metric(&metrics, dropped("logs", "queue_full")));
    h.stop();
}

test "export shutdown flushes" {
    var metrics: Metrics = .init(testing.allocator);
    defer metrics.deinit();
    var c: Collector = .{};
    defer c.deinit();
    var h: Harness = .{ .metrics = &metrics, .rng = .init(7) };
    try h.start(try config(.{ .traces = null }), &c, .{});
    defer h.deinit();
    for (0..3) |_| logAt(h.observer, .info);
    h.stop();
    const sent = try c.sent(testing.allocator);
    defer testing.allocator.free(sent);
    try testing.expectEqual(@as(usize, 3), sent.len); // partial batch flushed on shutdown
}

test "export shutdown deadline" {
    var metrics: Metrics = .init(testing.allocator);
    defer metrics.deinit();
    var c: Collector = .{ .respond = .stall };
    defer c.deinit();
    var h: Harness = .{ .metrics = &metrics, .rng = .init(3), .wall_base = 0 };
    try h.start(try config(.{ .traces = null, .export_timeout = 5 }), &c, .{});
    defer h.deinit();
    for (0..3) |_| logAt(h.observer, .info);
    h.exporter.stop(null);
    h.settle();
    try testing.expectEqual(@as(usize, 1), c.calls.items.len); // flush attempted
    h.setTime(1);
    try testing.expect(h.exporter.phase == .stopped);
    logAt(h.observer, .info); // emitted after the exporter closed
    const stats = h.exporter.stats();
    try testing.expectEqual(@as(usize, 0), stats.pending);
    try testing.expectEqual(@as(usize, 0), stats.exported);
    try testing.expectEqual(@as(usize, 0), stats.failed_batches); // a cancelled flush is not a failure
    try testing.expectEqual(@as(usize, 4), stats.dropped);
    try testing.expectEqual(@as(i64, 4), try metric(&metrics, dropped("logs", "deadline")));
}

const Pair = struct {
    observer: O.Observer,
    fn root(self: Pair, parent: Context) Result(void, void) {
        span(self.observer, .debug, .succeeded, parent);
        return .ok;
    }
};

test "export sampling" {
    {
        var metrics: Metrics = .init(testing.allocator);
        defer metrics.deinit();
        var c: Collector = .{};
        defer c.deinit();
        var h: Harness = .{ .metrics = &metrics, .rng = .init(7) };
        try h.start(try config(.{ .traces = 0, .logs = null }), &c, .{});
        defer h.deinit();
        for (0..10) |_| span(h.observer, .debug, .succeeded, .empty);
        span(h.observer, .debug, .rejected, .empty);
        span(h.observer, .debug, .raised, .empty);
        try testing.expectEqual(@as(usize, 2), h.exporter.stats().pending); // only failures at ratio 0
        h.stop();
    }
    var metrics: Metrics = .init(testing.allocator);
    defer metrics.deinit();
    var c: Collector = .{};
    defer c.deinit();
    var h: Harness = .{ .metrics = &metrics, .rng = .init(99) };
    try h.start(try config(.{ .queue_capacity = 1024, .batch_size = 1024, .traces = 0.5, .logs = null }), &c, .{});
    defer h.deinit();
    const pair: Pair = .{ .observer = h.observer };
    for (0..400) |_| _ = O.withSpan(h.observer, .debug, .uplink_route, .empty, pair, Pair.root);
    h.stop();
    const sent = try c.sent(testing.allocator);
    defer testing.allocator.free(sent);
    var traces: std.StringHashMapUnmanaged(usize) = .empty;
    defer traces.deinit(testing.allocator);
    for (sent) |s| {
        const entry = try traces.getOrPutValue(testing.allocator, str(mem(s, "traceId")), 0);
        entry.value_ptr.* += 1;
    }
    var it = traces.valueIterator();
    while (it.next()) |n| try testing.expectEqual(@as(usize, 2), n.*); // traces kept whole
    const kept = traces.count();
    if (kept < 140 or kept > 260) {
        std.debug.print("ratio 0.5 kept {d} of 400 traces\n", .{kept});
        return error.TestUnexpectedResult;
    }
}

// PORT STATUS
// source: test/observability_export/export_test.ml
// status: complete
// divergences: `Random.State` seeds → `std.Random.DefaultPrng` with the
//   same seeds (the model and sampling checks are statistical, not
//   golden); `with_exporter` → `Harness` (start, settle = draining the run
//   queue, stop advancing the mock clock to the next timer); Eio fibers in
//   `saturation`/`gateway_burst` → posted tasks and queue drains; the
//   `Logs` reporter → the exporter's `Log` sink; adds `Ipaddr` parity
//   cases captured from the OCaml switch.
