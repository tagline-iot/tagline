//! Pure OTLP/HTTP JSON encoding (OpenTelemetry protocol 1.x,
//! `ExportTraceServiceRequest` and `ExportLogsServiceRequest`) of
//! observability entries.
//!
//! Only the closed fields of an entry are encoded: event name, outcome,
//! duration, trace and span IDs, parent and links. Entries carry no keys,
//! payloads or exception text, so neither do exported records. Trace and span
//! IDs are lowercase hex, and 64-bit integers are decimal strings, as the
//! OTLP/JSON mapping requires. Output is byte-identical to
//! `Yojson.Safe.to_string` of the OCaml values.
//!
//! Port of lib/observability/export/otlp_json.ml.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const O = @import("../../observability.zig");
const yojson = @import("../../compat/yojson.zig");

pub const Signal = enum {
    traces,
    logs,

    /// "/v1/traces" or "/v1/logs".
    pub fn path(self: Signal) []const u8 {
        return switch (self) {
            .traces => "/v1/traces",
            .logs => "/v1/logs",
        };
    }

    /// "traces" or "logs".
    pub fn name(self: Signal) []const u8 {
        return @tagName(self);
    }
};

/// An entry and the wall-clock time at which it was emitted: the end of a
/// span or the time of a log record.
pub const Record = struct { entry: O.Entry, end_unix_ns: i64 };

/// Has a trace context and a duration, so can be encoded as a span.
pub fn isSpan(entry: *const O.Entry) bool {
    return entry.context.traceId() != null and entry.fields.duration_ns != null;
}

fn string(w: *Writer, s: []const u8) Writer.Error!void {
    return yojson.writeString(w, s);
}

fn int64(w: *Writer, value: i64) Writer.Error!void {
    return w.print("\"{d}\"", .{value});
}

fn attribute(w: *Writer, first: *bool, key: []const u8, value: []const u8) Writer.Error!void {
    try sep(w, first);
    try w.writeAll("{\"key\":");
    try string(w, key);
    try w.writeAll(",\"value\":{\"stringValue\":");
    try string(w, value);
    try w.writeAll("}}");
}

fn intAttribute(w: *Writer, first: *bool, key: []const u8, value: i64) Writer.Error!void {
    try sep(w, first);
    try w.writeAll("{\"key\":");
    try string(w, key);
    try w.print(",\"value\":{{\"intValue\":\"{d}\"}}}}", .{value});
}

fn sep(w: *Writer, first: *bool) Writer.Error!void {
    if (!first.*) try w.writeByte(',');
    first.* = false;
}

fn outcomeName(outcome: O.Outcome) []const u8 {
    return switch (outcome) {
        .succeeded => "success",
        .rejected => "rejected",
        .raised => "exception",
    };
}

/// OTLP SpanKind: INTERNAL = 1, SERVER = 2, CLIENT = 3.
fn spanKind(event: O.Event) u8 {
    return switch (event) {
        .rpc_request, .join_handle, .join_service => 2,
        .join_exchange, .join_commission => 3,
        .gateway_receive, .gateway_resolve, .uplink_deduplicate, .uplink_route, .phy_decode, .device_lookup, .uplink_authenticate, .frame_counter_validate, .mac_commands_stopped, .uplink_commit, .downlink_schedule, .join, .storage_read, .storage_write => 1,
    };
}

/// OTLP StatusCode: UNSET = 0, ERROR = 2. A rejection is an expected
/// protocol outcome, recorded in `lorawan.result`, not a span error.
fn statusCode(outcome: O.Outcome) u8 {
    return switch (outcome) {
        .succeeded, .rejected => 0,
        .raised => 2,
    };
}

fn resource(w: *Writer, service: []const u8) Writer.Error!void {
    var first = true;
    try w.writeAll("{\"attributes\":[");
    try attribute(w, &first, "service.name", service);
    try w.writeAll("]}");
}

const scope = "{\"name\":\"lns\"}";

fn commonAttributes(w: *Writer, first: *bool, entry: *const O.Entry) Writer.Error!void {
    try attribute(w, first, "event.name", entry.event.name());
    try attribute(w, first, "lorawan.result", outcomeName(entry.fields.outcome));
}

fn macAttributes(w: *Writer, first: *bool, event: O.Event) Writer.Error!void {
    switch (event) {
        .mac_commands_stopped => |s| {
            try intAttribute(w, first, "cid", s.cid);
            try intAttribute(w, first, "offset", s.offset);
            try attribute(w, first, "source", switch (s.source) {
                .fopts => "fopts",
                .port0 => "port0",
            });
            try attribute(w, first, "protocol_version", switch (s.version) {
                .v1_0_4 => "1.0.4",
                .v1_1 => "1.1",
            });
        },
        .gateway_receive, .gateway_resolve, .uplink_deduplicate, .uplink_route, .phy_decode, .device_lookup, .uplink_authenticate, .frame_counter_validate, .uplink_commit, .downlink_schedule, .join, .join_exchange, .join_handle, .join_commission, .join_service, .rpc_request, .storage_read, .storage_write => {},
    }
}

fn logAttributes(w: *Writer, first: *bool, entry: *const O.Entry) Writer.Error!void {
    switch (entry.event) {
        .mac_commands_stopped => |s| {
            try macAttributes(w, first, entry.event);
            try attribute(w, first, "tenant", s.tenant);
            try attribute(w, first, "dev_eui", s.dev_eui);
        },
        else => {},
    }
}

/// `,"traceId":…,"spanId":…` for the IDs present (`first` controls the
/// leading comma).
fn ids(w: *Writer, context: *const O.Context, leading_comma: bool) Writer.Error!void {
    var first = !leading_comma;
    if (context.traceId()) |id| {
        try sep(w, &first);
        try w.writeAll("\"traceId\":");
        try string(w, id);
    }
    if (context.spanId()) |id| {
        try sep(w, &first);
        try w.writeAll("\"spanId\":");
        try string(w, id);
    }
}

fn span(w: *Writer, first: *bool, record: *const Record) Writer.Error!void {
    const entry = &record.entry;
    const trace_id = entry.context.traceId() orelse return;
    const span_id = entry.context.spanId() orelse return;
    const duration_ns = entry.fields.duration_ns orelse return;
    try sep(w, first);
    try w.writeAll("{\"traceId\":");
    try string(w, trace_id);
    try w.writeAll(",\"spanId\":");
    try string(w, span_id);
    if (entry.parent.traceId()) |parent_trace| if (entry.parent.spanId()) |parent_span| {
        if (std.mem.eql(u8, parent_trace, trace_id)) {
            try w.writeAll(",\"parentSpanId\":");
            try string(w, parent_span);
        }
    };
    try w.writeAll(",\"name\":");
    try string(w, entry.event.name());
    try w.print(",\"kind\":{d},\"startTimeUnixNano\":", .{spanKind(entry.event)});
    try int64(w, record.end_unix_ns -% duration_ns);
    try w.writeAll(",\"endTimeUnixNano\":");
    try int64(w, record.end_unix_ns);
    try w.writeAll(",\"attributes\":[");
    var attrs_first = true;
    try commonAttributes(w, &attrs_first, entry);
    try macAttributes(w, &attrs_first, entry.event);
    try w.writeByte(']');
    if (entry.links.len != 0) {
        try w.writeAll(",\"links\":[");
        for (entry.links, 0..) |*link, i| {
            if (i != 0) try w.writeByte(',');
            try w.writeByte('{');
            try ids(w, link, false);
            try w.writeByte('}');
        }
        try w.writeByte(']');
    }
    try w.print(",\"status\":{{\"code\":{d}}}}}", .{statusCode(entry.fields.outcome)});
}

/// One resource with `service.name` and one `lns` scope. Entries that are
/// not `isSpan` are skipped.
pub fn writeTraces(w: *Writer, service: []const u8, records: []const Record) Writer.Error!void {
    try w.writeAll("{\"resourceSpans\":[{\"resource\":");
    try resource(w, service);
    try w.writeAll(",\"scopeSpans\":[{\"scope\":" ++ scope ++ ",\"spans\":[");
    var first = true;
    for (records) |*r| try span(w, &first, r);
    try w.writeAll("]}]}]}");
}

/// OTLP SeverityNumber: DEBUG = 5, INFO = 9, WARN = 13, ERROR = 17.
fn severity(level: O.Level) struct { u8, []const u8 } {
    return switch (level) {
        .debug => .{ 5, "DEBUG" },
        .info => .{ 9, "INFO" },
        .warning => .{ 13, "WARN" },
        .err => .{ 17, "ERROR" },
    };
}

fn logRecord(w: *Writer, record: *const Record) Writer.Error!void {
    const entry = &record.entry;
    const number, const text = severity(entry.level);
    try w.writeAll("{\"timeUnixNano\":");
    try int64(w, record.end_unix_ns);
    try w.writeAll(",\"observedTimeUnixNano\":");
    try int64(w, record.end_unix_ns);
    try w.print(",\"severityNumber\":{d},\"severityText\":", .{number});
    try string(w, text);
    try w.writeAll(",\"body\":{\"stringValue\":");
    try string(w, entry.event.name());
    try w.writeAll("},\"attributes\":[");
    var first = true;
    try commonAttributes(w, &first, entry);
    try logAttributes(w, &first, entry);
    if (entry.fields.duration_ns) |ns| try intAttribute(w, &first, "duration_ns", ns);
    try w.writeByte(']');
    try ids(w, &entry.context, true);
    try w.writeByte('}');
}

pub fn writeLogs(w: *Writer, service: []const u8, records: []const Record) Writer.Error!void {
    try w.writeAll("{\"resourceLogs\":[{\"resource\":");
    try resource(w, service);
    try w.writeAll(",\"scopeLogs\":[{\"scope\":" ++ scope ++ ",\"logRecords\":[");
    for (records, 0..) |*r, i| {
        if (i != 0) try w.writeByte(',');
        try logRecord(w, r);
    }
    try w.writeAll("]}]}]}");
}

fn allocWith(gpa: Allocator, service: []const u8, records: []const Record, comptime f: anytype) Allocator.Error![]u8 {
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    f(&out.writer, service, records) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// `traces ~service records`; caller frees.
pub fn traces(gpa: Allocator, service: []const u8, records: []const Record) Allocator.Error![]u8 {
    return allocWith(gpa, service, records, writeTraces);
}

/// `logs ~service records`; caller frees.
pub fn logs(gpa: Allocator, service: []const u8, records: []const Record) Allocator.Error![]u8 {
    return allocWith(gpa, service, records, writeLogs);
}

// PORT STATUS
// source: lib/observability/export/otlp_json.ml (+ .mli)
// status: complete
// divergences: JSON is written directly instead of building a Yojson tree
//   (same bytes as `Yojson.Safe.to_string`); `traces`/`logs` allocate and
//   also have Writer variants; `signal_name`/`path` are `Signal` methods.
