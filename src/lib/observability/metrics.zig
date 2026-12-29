//! Bounded-cardinality Prometheus metrics for the LNS. All updates and
//! snapshots run on the creating loop thread and never yield.
//!
//! Port of lib/observability/metrics.ml.

const std = @import("std");
const Allocator = std.mem.Allocator;
const fmt = @import("compat").fmt;

const Metrics = @This();

pub const Result = enum { success, rejected, failure };
pub const ProtocolVersion = enum { v1_0_4, v1_1 };
pub const Transport = enum { semtech_udp, basic_station };
pub const DownlinkReason = enum { scheduled, no_window, gateway_unavailable, storage_failure };
pub const MacStopReason = enum { unknown_cid, proprietary_cid, truncated };
pub const MacSource = enum { fopts, port0 };
pub const Signal = enum { logs, metrics, traces };
/// `out_of_memory`: a metric update that needed a new series and could not
/// allocate it.
pub const DropReason = enum { queue_full, deadline, export_error, out_of_memory };
/// `telemetry`: records pending remote export.
pub const Queue = enum { uplink, downlink, rpc, telemetry };

const duration_buckets = [_]f64{ 0.001, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0, 10.0 };

const Histogram = struct {
    buckets: [duration_buckets.len + 1]i64 = @splat(0),
    count: i64 = 0,
    sum: f64 = 0,
};

gpa: Allocator,
/// Keys are `name{labels}`, owned.
counters: std.StringHashMapUnmanaged(i64) = .empty,
gauges: std.StringHashMapUnmanaged(i64) = .empty,
/// Keys are the label set `{…}` (or ""), owned.
histograms: std.StringHashMapUnmanaged(Histogram) = .empty,

pub fn init(gpa: Allocator) Metrics {
    return .{ .gpa = gpa };
}

pub fn deinit(self: *Metrics) void {
    inline for (.{ &self.counters, &self.gauges, &self.histograms }) |map| {
        var it = map.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        map.deinit(self.gpa);
    }
}

fn resultString(r: Result) []const u8 {
    return @tagName(r);
}

fn protocolVersionString(v: ProtocolVersion) []const u8 {
    return switch (v) {
        .v1_0_4 => "1.0.4",
        .v1_1 => "1.1",
    };
}

const Label = struct { []const u8, []const u8 };

/// `{k="v",…}`, or "" for no labels; written into `buf`.
fn labels(buf: []u8, pairs: []const Label) []const u8 {
    if (pairs.len == 0) return "";
    var w: std.Io.Writer = .fixed(buf);
    w.writeByte('{') catch unreachable;
    for (pairs, 0..) |p, i| {
        if (i != 0) w.writeByte(',') catch unreachable;
        w.print("{s}=\"{s}\"", .{ p[0], p[1] }) catch unreachable;
    }
    w.writeByte('}') catch unreachable;
    return w.buffered();
}

fn slot(self: *Metrics, map: anytype, key: []const u8) Allocator.Error!@TypeOf(map.getPtr("").?) {
    const gop = try map.getOrPut(self.gpa, key);
    if (!gop.found_existing) {
        gop.key_ptr.* = self.gpa.dupe(u8, key) catch |e| {
            map.removeByPtr(gop.key_ptr);
            return e;
        };
        const V = @TypeOf(gop.value_ptr.*);
        gop.value_ptr.* = if (V == i64) 0 else V{};
    }
    return gop.value_ptr;
}

fn increment(self: *Metrics, name: []const u8, pairs: []const Label) Allocator.Error!void {
    var buf: [256]u8 = undefined;
    @memcpy(buf[0..name.len], name);
    const key = buf[0 .. name.len + labels(buf[name.len..], pairs).len];
    (try self.slot(&self.counters, key)).* += 1;
}

pub fn uplink(self: *Metrics, result: Result, protocol_version: ProtocolVersion) Allocator.Error!void {
    try self.increment("lorawan_uplinks_total", &.{ .{ "result", resultString(result) }, .{ "protocol_version", protocolVersionString(protocol_version) } });
}

pub fn gatewayReception(self: *Metrics, transport: Transport, result: Result) Allocator.Error!void {
    try self.increment("lorawan_gateway_receptions_total", &.{ .{ "transport", @tagName(transport) }, .{ "result", resultString(result) } });
}

pub fn deduplicated(self: *Metrics, transport: Transport) Allocator.Error!void {
    try self.increment("lorawan_deduplicated_total", &.{.{ "transport", @tagName(transport) }});
}

pub fn micFailure(self: *Metrics, protocol_version: ProtocolVersion) Allocator.Error!void {
    try self.increment("lorawan_mic_failures_total", &.{.{ "protocol_version", protocolVersionString(protocol_version) }});
}

pub fn join(self: *Metrics, result: Result, protocol_version: ProtocolVersion) Allocator.Error!void {
    try self.increment("lorawan_joins_total", &.{ .{ "result", resultString(result) }, .{ "protocol_version", protocolVersionString(protocol_version) } });
}

pub fn downlink(self: *Metrics, result: Result, reason: DownlinkReason) Allocator.Error!void {
    try self.increment("lorawan_downlinks_total", &.{ .{ "result", resultString(result) }, .{ "reason", @tagName(reason) } });
}

pub fn macCommandsStopped(self: *Metrics, reason: MacStopReason, source: MacSource) Allocator.Error!void {
    try self.increment("lns_mac_commands_stopped_total", &.{ .{ "reason", @tagName(reason) }, .{ "source", @tagName(source) } });
}

/// `error.InvalidArgument` for a negative or non-finite duration.
pub fn uplinkDuration(self: *Metrics, result: Result, seconds: f64) (Allocator.Error || error{InvalidArgument})!void {
    if (!std.math.isFinite(seconds) or seconds < 0) return error.InvalidArgument;
    var buf: [64]u8 = undefined;
    const h = try self.slot(&self.histograms, labels(&buf, &.{.{ "result", resultString(result) }}));
    for (duration_buckets, 0..) |bound, i| {
        if (seconds <= bound) h.buckets[i] += 1;
    }
    h.buckets[duration_buckets.len] += 1;
    h.count += 1;
    h.sum += seconds;
}

fn setGauge(self: *Metrics, name: []const u8, label: Label, value: i64) (Allocator.Error || error{InvalidArgument})!void {
    if (value < 0) return error.InvalidArgument;
    var buf: [128]u8 = undefined;
    @memcpy(buf[0..name.len], name);
    const key = buf[0 .. name.len + labels(buf[name.len..], &.{label}).len];
    (try self.slot(&self.gauges, key)).* = value;
}

pub fn gatewayConnections(self: *Metrics, transport: Transport, value: i64) (Allocator.Error || error{InvalidArgument})!void {
    try self.setGauge("lorawan_gateway_connections", .{ "transport", @tagName(transport) }, value);
}

pub fn queueDepth(self: *Metrics, queue: Queue, value: i64) (Allocator.Error || error{InvalidArgument})!void {
    try self.setGauge("lorawan_queue_depth", .{ "queue", @tagName(queue) }, value);
}

pub fn telemetryDropped(self: *Metrics, signal: Signal, reason: DropReason) Allocator.Error!void {
    try self.increment("lorawan_observability_dropped_total", &.{ .{ "signal", @tagName(signal) }, .{ "reason", @tagName(reason) } });
}

pub fn exportFailure(self: *Metrics, signal: Signal) Allocator.Error!void {
    try self.increment("lorawan_export_failures_total", &.{.{ "signal", @tagName(signal) }});
}

const Kind = enum { counter, gauge, histogram };

const families = [_]struct { []const u8, Kind, []const u8 }{
    .{ "lns_mac_commands_stopped_total", .counter, "Uplink MAC sequences stopped." },
    .{ "lorawan_uplinks_total", .counter, "Uplink processing outcomes." },
    .{ "lorawan_gateway_receptions_total", .counter, "Gateway receptions." },
    .{ "lorawan_deduplicated_total", .counter, "Duplicate receptions." },
    .{ "lorawan_mic_failures_total", .counter, "MIC verification failures." },
    .{ "lorawan_joins_total", .counter, "Join processing outcomes." },
    .{ "lorawan_downlinks_total", .counter, "Downlink scheduling outcomes." },
    .{ "lorawan_observability_dropped_total", .counter, "Telemetry events dropped." },
    .{ "lorawan_export_failures_total", .counter, "Telemetry export failures." },
    .{ "lorawan_gateway_connections", .gauge, "Active gateway connections." },
    .{ "lorawan_queue_depth", .gauge, "Pending work by queue." },
    .{ "lorawan_uplink_duration_seconds", .histogram, "Logical uplink processing duration." },
};

fn sortedKeys(gpa: Allocator, map: anytype) Allocator.Error![]const []const u8 {
    const keys = try gpa.alloc([]const u8, map.count());
    var it = map.keyIterator();
    var i: usize = 0;
    while (it.next()) |k| : (i += 1) keys[i] = k.*;
    std.mem.sort([]const u8, keys, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lt);
    return keys;
}

/// Prometheus text exposition format, ending in a newline. Series within a
/// family are sorted by label set.
pub fn render(self: *const Metrics, gpa: Allocator) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    self.writeTo(gpa, &out.writer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeTo(self: *const Metrics, gpa: Allocator, w: *std.Io.Writer) (Allocator.Error || std.Io.Writer.Error)!void {
    for (families) |f| {
        const name, const kind, const help = f;
        try w.print("# HELP {s} {s}\n# TYPE {s} {s}\n", .{ name, help, name, @tagName(kind) });
        switch (kind) {
            .counter, .gauge => {
                const map = if (kind == .counter) &self.counters else &self.gauges;
                const keys = try sortedKeys(gpa, map);
                defer gpa.free(keys);
                for (keys) |key| if (std.mem.startsWith(u8, key, name)) {
                    try w.print("{s}{s} {d}\n", .{ name, key[name.len..], map.get(key).? });
                };
            },
            .histogram => {
                const keys = try sortedKeys(gpa, &self.histograms);
                defer gpa.free(keys);
                for (keys) |label_set| {
                    const h = self.histograms.get(label_set).?;
                    for (h.buckets, 0..) |count, index| {
                        var le_buf: [32]u8 = undefined;
                        const le = if (index == duration_buckets.len) "+Inf" else fmt.formatG(&le_buf, duration_buckets[index], 6);
                        try w.print("{s}_bucket", .{name});
                        if (label_set.len == 0) {
                            try w.print("{{le=\"{s}\"}}", .{le});
                        } else {
                            try w.print("{{{s},le=\"{s}\"}}", .{ label_set[1 .. label_set.len - 1], le });
                        }
                        try w.print(" {d}\n", .{count});
                    }
                    try w.print("{s}_count{s} {d}\n", .{ name, label_set, h.count });
                    try w.print("{s}_sum{s} ", .{ name, label_set });
                    try fmt.writeG(w, h.sum, 17);
                    try w.writeByte('\n');
                }
            },
        }
    }
}

// PORT STATUS
// source: lib/observability/metrics.ml (+ .mli)
// status: complete
// divergences: create → init(gpa)/deinit; updates return Allocator.Error;
//   Invalid_argument → error.InvalidArgument; render sorts series by label
//   set (OCaml Hashtbl.iter order is unspecified).

// Port of test/observability/metrics_test.ml.
const testing = std.testing;

fn check(text: []const u8, fragment: []const u8) !void {
    if (std.mem.indexOf(u8, text, fragment) == null) {
        std.debug.print("missing {s} in:\n{s}\n", .{ fragment, text });
        return error.TestUnexpectedResult;
    }
}

test "metrics bounded labels" {
    var m = init(testing.allocator);
    defer m.deinit();
    try m.uplink(.success, .v1_0_4);
    try m.uplink(.rejected, .v1_1);
    try m.gatewayReception(.semtech_udp, .success);
    try m.deduplicated(.basic_station);
    try m.micFailure(.v1_0_4);
    try m.join(.failure, .v1_1);
    try m.downlink(.rejected, .no_window);
    try m.macCommandsStopped(.proprietary_cid, .fopts);
    const text = try m.render(testing.allocator);
    defer testing.allocator.free(text);
    try check(text, "lorawan_uplinks_total{result=\"success\",protocol_version=\"1.0.4\"} 1");
    try check(text, "lorawan_gateway_receptions_total{transport=\"semtech_udp\",result=\"success\"} 1");
    try check(text, "lorawan_downlinks_total{result=\"rejected\",reason=\"no_window\"} 1");
    try check(text, "lns_mac_commands_stopped_total{reason=\"proprietary_cid\",source=\"fopts\"} 1");
    // Metric labels never contain unbounded identifiers.
    try testing.expect(std.mem.indexOf(u8, text, "dev_eui") == null and std.mem.indexOf(u8, text, "gateway_id") == null);
}

test "metrics histograms and gauges" {
    var m = init(testing.allocator);
    defer m.deinit();
    try m.uplinkDuration(.success, 0.02);
    try m.uplinkDuration(.success, 0.3);
    try m.gatewayConnections(.semtech_udp, 4);
    try m.queueDepth(.uplink, 12);
    try m.telemetryDropped(.traces, .queue_full);
    try m.exportFailure(.traces);
    const text = try m.render(testing.allocator);
    defer testing.allocator.free(text);
    try check(text, "lorawan_uplink_duration_seconds_bucket{result=\"success\",le=\"0.025\"} 1");
    try check(text, "lorawan_uplink_duration_seconds_count{result=\"success\"} 2");
    try check(text, "lorawan_uplink_duration_seconds_sum{result=\"success\"} 0.32000000000000001");
    try check(text, "lorawan_gateway_connections{transport=\"semtech_udp\"} 4");
    try check(text, "lorawan_observability_dropped_total{signal=\"traces\",reason=\"queue_full\"} 1");
    try testing.expect(std.mem.endsWith(u8, text, "\n"));
    // Documented Invalid_argument cases.
    try testing.expectError(error.InvalidArgument, m.uplinkDuration(.success, -1));
    try testing.expectError(error.InvalidArgument, m.queueDepth(.rpc, -1));
}
