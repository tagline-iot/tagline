//! Port of test/observability/observability_test.ml, including `json`
//! (observability_logs) and `fibers` (interleaved RunQueue tasks).

const std = @import("std");
const testing = std.testing;
const O = @import("../../observability.zig");
const Context = O.Context;
const Result = @import("../../result.zig").Result;
const Logs = @import("../logs.zig");
const core = @import("../../async/async_core.zig");
const yojson = @import("../../compat/yojson.zig");

/// `random_bytes ()`: the n-th call fills with byte n.
const Counting = struct {
    next: u8 = 0,
    now: i64 = 0,
    always: bool = true,

    fn from(ctx: *anyopaque) *Counting {
        return @ptrCast(@alignCast(ctx));
    }
    fn enabled(ctx: *anyopaque, _: O.Level, _: O.Event) bool {
        return from(ctx).always;
    }
    fn emit(_: *anyopaque, _: *const O.Entry) void {}
    fn nowNs(ctx: *anyopaque) i64 {
        return from(ctx).now;
    }
    fn randomBytes(ctx: *anyopaque, out: []u8) void {
        const self = from(ctx);
        self.next +%= 1;
        @memset(out, self.next);
    }
    const vtable: O.Observer.VTable = .{ .enabled = enabled, .emit = emit, .now_ns = nowNs, .random_bytes = randomBytes };

    fn observer(self: *Counting) O.Observer {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

/// `recorder ()`: the n-th call fills with n little-endian.
const Distinct = struct {
    next: u64 = 0,
    fn randomBytes(ctx: *anyopaque, out: []u8) void {
        const self: *Distinct = @ptrCast(@alignCast(ctx));
        self.next += 1;
        for (out, 0..) |*b, i| b.* = if (i < 8) @truncate(self.next >> @intCast(8 * i)) else 0;
    }
    fn enabled(_: *anyopaque, _: O.Level, _: O.Event) bool {
        return true;
    }
    fn emit(_: *anyopaque, _: *const O.Entry) void {}
    fn nowNs(_: *anyopaque) i64 {
        return 0;
    }
    const vtable: O.Observer.VTable = .{ .enabled = enabled, .emit = emit, .now_ns = nowNs, .random_bytes = randomBytes };
    fn observer(self: *Distinct) O.Observer {
        return .{ .ctx = self, .vtable = &vtable };
    }
};

const Unexpected = struct {
    var dummy: u8 = 0;
    fn enabled(_: *anyopaque, _: O.Level, _: O.Event) bool {
        return false;
    }
    fn emit(_: *anyopaque, _: *const O.Entry) void {
        @panic("disabled instrumentation performed work");
    }
    fn nowNs(_: *anyopaque) i64 {
        @panic("disabled instrumentation performed work");
    }
    fn randomBytes(_: *anyopaque, _: []u8) void {
        @panic("disabled instrumentation performed work");
    }
    const vtable: O.Observer.VTable = .{ .enabled = enabled, .emit = emit, .now_ns = nowNs, .random_bytes = randomBytes };
};

fn unexpectedFields(_: void) O.Fields {
    @panic("disabled instrumentation performed work");
}

fn passThrough(_: void, context: Context) Result(i64, void) {
    std.debug.assert(context.spanId() == null);
    return .{ .ok = 42 };
}

test "observability disabled" {
    const unexpected: O.Observer = .{ .ctx = &Unexpected.dummy, .vtable = &Unexpected.vtable };
    for ([_]O.Observer{ unexpected, O.noop }) |observer| {
        O.log(observer, .debug, .gateway_receive, .empty, {}, unexpectedFields);
        const r = O.withSpan(observer, .debug, .gateway_receive, .empty, {}, passThrough);
        try testing.expectEqual(@as(i64, 42), r.ok);
    }
}

const Cancel = error{Canceled};

fn inner(source: *Counting, _: Context) Cancel!Result(void, void) {
    source.now = 9;
    return error.Canceled;
}

const Outer = struct { source: *Counting, observer: O.Observer };

fn outer(s: Outer, parent: Context) Cancel!Result(void, void) {
    s.source.now = 4;
    return O.withSpan(s.observer, .debug, .uplink_commit, parent, s.source, inner);
}

fn succeeded(_: void) O.Fields {
    return .{ .outcome = .succeeded };
}

test "observability spans" {
    var source: Counting = .{};
    var memory = try O.Memory.init(testing.allocator, 2, source.observer());
    defer memory.deinit();
    const observer = memory.observer();
    O.log(observer, .info, .gateway_receive, .empty, {}, succeeded);
    // A Zig error (OCaml: Cancelled) propagates unchanged and is recorded as raised.
    try testing.expectError(error.Canceled, O.withSpan(observer, .debug, .uplink_route, .empty, Outer{ .source = &source, .observer = observer }, outer));
    const entries = memory.snapshot();
    try testing.expectEqual(@as(usize, 2), entries.len);
    const child = entries[0];
    const root = entries[1];
    try testing.expect(child.event == .uplink_commit);
    try testing.expectEqual(O.Fields{ .outcome = .raised, .duration_ns = 5 }, child.fields);
    try testing.expect(root.event == .uplink_route);
    try testing.expectEqual(O.Fields{ .outcome = .raised, .duration_ns = 9 }, root.fields);
    try testing.expectEqualStrings(root.context.spanId().?, child.parent.spanId().?);
    try testing.expectEqualStrings(root.context.traceId().?, child.context.traceId().?);
    try testing.expect(!std.mem.eql(u8, child.context.spanId().?, root.context.spanId().?));
    try testing.expect(root.parent.spanId() == null);
}

fn remote(sampled: bool) Context {
    const tp = if (sampled) "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01" else "00-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-00";
    return .ofTrace(O.TraceContext.decode(tp, "vendor=opaque").ok);
}

fn echo(_: void, c: Context) Result(Context, void) {
    return .{ .ok = c };
}

fn unit(_: void, _: Context) Result(void, void) {
    return .{ .ok = {} };
}

fn optEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

test "observability links" {
    var source: Distinct = .{};
    var memory = try O.Memory.init(testing.allocator, 16, source.observer());
    defer memory.deinit();
    const observer = memory.observer();
    const a = O.withSpan(observer, .debug, .gateway_resolve, .empty, {}, echo).ok;
    const b = O.withSpan(observer, .debug, .gateway_resolve, .empty, {}, echo).ok;
    const logical = O.recordSpan(observer, .debug, .uplink_deduplicate, &.{ a, .empty, b, a }, 7, .succeeded, .empty);
    {
        const entries = memory.snapshot();
        const entry = entries[entries.len - 1];
        try testing.expectEqual(@as(usize, 2), entry.links.len);
        try testing.expect(entry.links[0].eql(a) and entry.links[1].eql(b));
        try testing.expectEqual(O.Fields{ .outcome = .succeeded, .duration_ns = 7 }, entry.fields);
        try testing.expect(entry.context.eql(logical) and entry.parent.eql(.empty));
        try testing.expect(!optEql(a.traceId(), b.traceId()) and !optEql(logical.traceId(), a.traceId()));
    }
    var many: [O.max_links + 10]Context = undefined;
    for (&many) |*c| c.* = O.withSpan(observer, .debug, .gateway_resolve, .empty, {}, echo).ok;
    _ = O.withSpanLinks(observer, .debug, .uplink_route, &many, logical, {}, unit);
    {
        const entries = memory.snapshot();
        const entry = entries[entries.len - 1];
        try testing.expectEqual(@as(usize, O.max_links), entry.links.len);
        try testing.expect(entry.parent.eql(logical));
    }
    // Disabled record_span returns the parent without allocating a context.
    try testing.expect(O.recordSpan(O.noop, .debug, .uplink_deduplicate, &.{a}, 1, .succeeded, b).eql(b));
}

test "observability sampling" {
    var source: Distinct = .{};
    var memory = try O.Memory.init(testing.allocator, 16, source.observer());
    defer memory.deinit();
    const observer = memory.observer();
    try testing.expect(!Context.empty.sampled());
    try testing.expect(O.withSpan(observer, .debug, .uplink_route, .empty, {}, echo).ok.sampled());
    for ([_]bool{ true, false }) |sampled| {
        const parent = remote(sampled);
        const child = O.withSpan(observer, .debug, .uplink_route, parent, {}, echo).ok;
        try testing.expectEqualStrings(parent.traceId().?, child.traceId().?);
        try testing.expect(!std.mem.eql(u8, child.spanId().?, parent.spanId().?));
        try testing.expectEqual(sampled, child.sampled());
        try testing.expectEqualStrings("vendor=opaque", child.trace.?.tracestate.?);
    }
}

test "observability metrics observer" {
    var metrics = O.Metrics.init(testing.allocator);
    defer metrics.deinit();
    var mo: O.MetricsObserver = .{ .metrics = &metrics };
    var source: Counting = .{};
    var memory = try O.Memory.init(testing.allocator, 4, source.observer());
    defer memory.deinit();
    const observers = [_]O.Observer{ memory.observer(), mo.observer() };
    var combined: O.Combined = .{ .observers = &observers };
    _ = O.recordSpan(combined.observer(), .debug, .uplink_route, &.{}, 20_000_000, .succeeded, .empty);
    const text = try metrics.render(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "lorawan_uplinks_total{result=\"success\",protocol_version=\"1.0.4\"} 1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "lorawan_uplink_duration_seconds_bucket{result=\"success\",le=\"0.025\"} 1") != null);
    try testing.expectEqual(@as(usize, 1), memory.snapshot().len);
}

// --- json (observability_logs) ---------------------------------------------

const Lines = struct {
    buf: [8][Logs.max_line]u8 = undefined,
    lens: [8]usize = @splat(0),
    n: usize = 0,
    taken: usize = 0,
    fn write(ctx: ?*anyopaque, line: []const u8) void {
        const self: *Lines = @ptrCast(@alignCast(ctx.?));
        @memcpy(self.buf[self.n][0..line.len], line);
        self.lens[self.n] = line.len;
        self.n += 1;
    }
    fn isEmpty(self: *const Lines) bool {
        return self.taken == self.n;
    }
    fn take(self: *Lines) []const u8 {
        defer self.taken += 1;
        return self.buf[self.taken][0..self.lens[self.taken]];
    }
};

fn fortyTwo(_: ?*anyopaque) f64 {
    return 42;
}

fn failingFields(_: void) O.Fields {
    @panic("disabled Logs level evaluated the fields");
}

fn secretError(_: void, _: Context) Result(void, []const u8) {
    return .{ .err = "secret payload" };
}

fn expectMember(v: yojson.Value, name: []const u8, want: yojson.Value) !void {
    const got = v.member(name) orelse return error.MissingField;
    try testing.expect(std.meta.activeTag(got) == std.meta.activeTag(want));
    switch (want) {
        .string => |x| try testing.expectEqualStrings(x, got.string),
        .int => |x| try testing.expectEqual(x, got.int),
        .float => |x| try testing.expectEqual(x, got.float),
        else => unreachable,
    }
}

test "observability json" {
    var lines: Lines = .{};
    var reporter: Logs.Reporter = .{
        .service = "lns",
        .now = .{ .now = fortyTwo },
        .output = .{ .context = &lines, .write = Lines.write },
    };
    reporter.setLevel(.info);
    var source: Counting = .{ .now = 11 };
    var adapter: Logs.Adapter = .{ .reporter = &reporter, .clock = source.observer() };
    const observer = adapter.observer();
    O.log(observer, .debug, .join, .empty, {}, failingFields);
    try testing.expect(lines.isEmpty());
    reporter.setLevel(.debug);
    const result = O.withSpan(observer, .debug, .join, .empty, {}, secretError);
    try testing.expectEqualStrings("secret payload", result.err);
    reporter.message("lns.untrusted", .warning, "secret PHYPayload: \"raw payload\"");

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const line = lines.take();
    try testing.expect(std.mem.endsWith(u8, line, "\n"));
    const entry = try yojson.fromString(arena.allocator(), line);
    try expectMember(entry, "timestamp", .{ .float = 42 });
    try expectMember(entry, "level", .{ .string = "debug" });
    try expectMember(entry, "service", .{ .string = "lns" });
    try expectMember(entry, "component", .{ .string = "lns.join.pipeline" });
    try expectMember(entry, "event", .{ .string = "join.process" });
    try expectMember(entry, "direction", .{ .string = "uplink" });
    try expectMember(entry, "result", .{ .string = "rejected" });
    try expectMember(entry, "protocol_version", .{ .string = "1.0" });
    try expectMember(entry, "duration_ns", .{ .int = 0 });
    try expectMember(entry, "trace_id", .{ .string = "01010101010101010101010101010101" });
    try expectMember(entry, "span_id", .{ .string = "0202020202020202" });
    try testing.expectEqual(@as(usize, 11), entry.assoc.len);
    try testing.expectEqualStrings(
        "{\"timestamp\":42.0,\"level\":\"warning\",\"service\":\"lns\",\"component\":\"lns.untrusted\",\"event\":\"log.message\"}\n",
        lines.take(),
    );
    try testing.expect(lines.isEmpty());
    // A trusted component keeps its text.
    reporter.trusted_messages = &.{"lns.untrusted"};
    reporter.message("lns.untrusted", .info, "listening");
    try testing.expect(std.mem.endsWith(u8, lines.take(), ",\"message\":\"listening\"}\n"));
}

// --- fibers ----------------------------------------------------------------

/// One OCaml fiber of `fibers`: a root span and five child spans, yielding
/// (reposting its task) between steps so the two runs interleave.
const Run = struct {
    task: core.Task = .{ .run = step },
    queue: *core.RunQueue,
    observer: O.Observer,
    root: Context = .empty,
    steps: usize = 0,
    lost_trace: bool = false,

    fn child(self: *Run, c: Context) Result(void, void) {
        if (!optEql(c.traceId(), self.root.traceId())) self.lost_trace = true;
        return .{ .ok = {} };
    }
    fn step(task: *core.Task) void {
        const self: *Run = @fieldParentPtr("task", task);
        if (self.steps == 5) return;
        self.steps += 1;
        _ = O.withSpan(self.observer, .debug, .gateway_resolve, self.root, self, child);
        self.queue.post(&self.task);
    }
};

test "observability fibers" {
    var source: Distinct = .{};
    var memory = try O.Memory.init(testing.allocator, 64, source.observer());
    defer memory.deinit();
    const observer = memory.observer();
    var queue: core.RunQueue = .{};
    // The root spans complete at once here: a Zig callback cannot suspend.
    var a: Run = .{ .queue = &queue, .observer = observer, .root = O.recordSpan(observer, .debug, .gateway_receive, &.{}, 0, .succeeded, .empty) };
    var b: Run = .{ .queue = &queue, .observer = observer, .root = O.recordSpan(observer, .debug, .gateway_receive, &.{}, 0, .succeeded, .empty) };
    queue.post(&a.task);
    queue.post(&b.task);
    while (queue.drain() > 0) {}
    try testing.expect(!a.lost_trace and !b.lost_trace);
    try testing.expect(!optEql(a.root.traceId(), b.root.traceId()));
    const entries = memory.snapshot();
    try testing.expectEqual(@as(usize, 12), entries.len);
    var parents: [2]usize = .{ 0, 0 };
    var last: ?usize = null;
    var switches: usize = 0;
    for (entries) |e| if (e.event == .gateway_resolve) {
        const which: usize = if (e.parent.eql(a.root)) 0 else if (e.parent.eql(b.root)) 1 else return error.ForeignParent;
        parents[which] += 1;
        if (last) |l| if (l != which) {
            switches += 1;
        };
        last = which;
        try testing.expect(optEql(e.context.traceId(), e.parent.traceId()));
    };
    try testing.expectEqual([2]usize{ 5, 5 }, parents);
    try testing.expect(switches >= 5);
}
