//! Port of lib/observability/logs/observability_logs.ml: log sources and
//! newline-delimited JSON output for the LNS.
//!
//! OCaml routes through the global `Logs` library (sources, levels, one
//! reporter). Zig has no such global: a `Reporter` value holds the service
//! name, clock, output sink, per-source levels and the trusted sources, and
//! `Adapter` turns it into an `Observer`. Untyped messages go through
//! `Reporter.message`; their text is written only for trusted sources, and
//! headers and tags do not exist, so they can never reach the output.

const std = @import("std");
const O = @import("../observability.zig");
const yojson = @import("../compat/yojson.zig");
const time = @import("../time.zig");

/// `Logs.Src` of the LNS.
pub const Source = enum {
    gateway,
    uplink,
    join,
    rpc,

    pub fn name(self: Source) []const u8 {
        return switch (self) {
            .gateway => "lns.ingress",
            .uplink => "lns.uplink",
            .join => "lns.join.pipeline",
            .rpc => "lns.rpc.request",
        };
    }
};

pub fn source(event: O.Event) Source {
    return switch (event) {
        .gateway_receive, .gateway_resolve => .gateway,
        .uplink_deduplicate, .uplink_route, .phy_decode, .device_lookup, .uplink_authenticate, .frame_counter_validate, .uplink_commit, .downlink_schedule, .mac_commands_stopped => .uplink,
        .join, .join_exchange, .join_handle, .join_commission, .join_service => .join,
        .rpc_request, .storage_read, .storage_write => .rpc,
    };
}

pub fn outcomeName(o: O.Outcome) []const u8 {
    return switch (o) {
        .succeeded => "success",
        .rejected => "rejected",
        .raised => "exception",
    };
}

/// `Logs.level_to_string`.
pub fn levelName(l: O.Level) []const u8 {
    return switch (l) {
        .err => "error",
        .warning => "warning",
        .info => "info",
        .debug => "debug",
    };
}

/// Severity order of `Logs.level` (Error < Warning < Info < Debug).
fn rank(l: O.Level) u2 {
    return switch (l) {
        .err => 0,
        .warning => 1,
        .info => 2,
        .debug => 3,
    };
}

/// One complete JSON line per call, newline included. Failures are the
/// sink's to swallow (OCaml ignores Sys_error/Unix_error).
pub const Output = struct {
    context: ?*anyopaque = null,
    write: *const fn (?*anyopaque, []const u8) void = stdoutWrite,

    fn stdoutWrite(_: ?*anyopaque, line: []const u8) void {
        var rest = line;
        while (rest.len > 0) {
            const n = std.c.write(std.posix.STDOUT_FILENO, rest.ptr, rest.len);
            if (n <= 0) return;
            rest = rest[@intCast(n)..];
        }
    }
};

pub const Clock = struct {
    context: ?*anyopaque = null,
    /// Unix seconds.
    now: *const fn (?*anyopaque) f64 = wallClock,

    fn wallClock(_: ?*anyopaque) f64 {
        const ns = time.nanoTimestamp();
        return @as(f64, @floatFromInt(ns)) / 1e9;
    }
};

pub const max_line = 4096;

pub const Reporter = struct {
    service: []const u8,
    /// Names of the sources (components) whose message text is safe.
    trusted_messages: []const []const u8 = &.{},
    now: Clock = .{},
    output: Output = .{},
    /// `Logs.Src.level` per typed source; null disables the source.
    /// Defaults to `Logs`' default level, Warning.
    levels: [4]?O.Level = @splat(.warning),
    /// Level for untyped messages (`Logs.level ()` for other sources).
    default_level: ?O.Level = .warning,

    /// `Logs.set_level`: every source.
    pub fn setLevel(self: *Reporter, level: ?O.Level) void {
        self.levels = @splat(level);
        self.default_level = level;
    }

    pub fn setSourceLevel(self: *Reporter, src: Source, level: ?O.Level) void {
        self.levels[@intFromEnum(src)] = level;
    }

    pub fn enabled(self: *const Reporter, severity: O.Level, event: O.Event) bool {
        const maximum = self.levels[@intFromEnum(source(event))] orelse return false;
        return rank(severity) <= rank(maximum);
    }

    fn header(self: *const Reporter, w: *std.Io.Writer, severity: O.Level, component: []const u8) std.Io.Writer.Error!void {
        try w.writeAll("{\"timestamp\":");
        yojson.writeFloat(w, self.now.now(self.now.context)) catch |e| switch (e) {
            error.NonStandardFloat => try w.writeAll("null"),
            else => |x| return x,
        };
        try w.writeAll(",\"level\":");
        try yojson.writeString(w, levelName(severity));
        try w.writeAll(",\"service\":");
        try yojson.writeString(w, self.service);
        try w.writeAll(",\"component\":");
        try yojson.writeString(w, component);
    }

    fn finish(self: *const Reporter, w: *std.Io.Writer) void {
        w.writeAll("}\n") catch return;
        self.output.write(self.output.context, w.buffered());
    }

    /// The record of one observability entry.
    pub fn report(self: *const Reporter, entry: *const O.Entry) void {
        var buf: [max_line]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        self.header(&w, entry.level, source(entry.event).name()) catch return;
        writeEventFields(&w, entry) catch return;
        self.finish(&w);
    }

    /// An untyped `Logs` message from `component`. Its text is written only
    /// when the component is trusted.
    pub fn message(self: *const Reporter, component: []const u8, severity: O.Level, text: []const u8) void {
        const maximum = self.default_level orelse return;
        if (rank(severity) > rank(maximum)) return;
        var buf: [max_line]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        self.header(&w, severity, component) catch return;
        w.writeAll(",\"event\":\"log.message\"") catch return;
        if (self.isTrusted(component)) {
            w.writeAll(",\"message\":") catch return;
            yojson.writeString(&w, text) catch return;
        }
        self.finish(&w);
    }

    fn isTrusted(self: *const Reporter, component: []const u8) bool {
        for (self.trusted_messages) |t| if (std.mem.eql(u8, t, component)) return true;
        return false;
    }
};

fn field(w: *std.Io.Writer, name: []const u8, value: []const u8) std.Io.Writer.Error!void {
    try w.writeByte(',');
    try yojson.writeString(w, name);
    try w.writeByte(':');
    try yojson.writeString(w, value);
}

fn intField(w: *std.Io.Writer, name: []const u8, value: i64) std.Io.Writer.Error!void {
    try w.writeByte(',');
    try yojson.writeString(w, name);
    try w.print(":{d}", .{value});
}

/// `event_fields`, in the OCaml order.
fn writeEventFields(w: *std.Io.Writer, e: *const O.Entry) std.Io.Writer.Error!void {
    try field(w, "event", e.event.name());
    try field(w, "result", outcomeName(e.fields.outcome));
    switch (e.event) {
        .join_commission, .join_service, .rpc_request, .storage_read, .storage_write, .mac_commands_stopped => {},
        else => try field(w, "direction", "uplink"),
    }
    switch (e.event) {
        .uplink_authenticate, .uplink_commit, .join, .join_exchange, .join_handle => try field(w, "protocol_version", "1.0"),
        else => {},
    }
    switch (e.event) {
        .mac_commands_stopped => |m| {
            try intField(w, "cid", m.cid);
            try intField(w, "offset", m.offset);
            try field(w, "source", switch (m.source) {
                .fopts => "fopts",
                .port0 => "port0",
            });
            try field(w, "protocol_version", switch (m.version) {
                .v1_0_4 => "1.0.4",
                .v1_1 => "1.1",
            });
            try field(w, "tenant", m.tenant);
            try field(w, "dev_eui", m.dev_eui);
        },
        else => {},
    }
    if (e.context.traceId()) |t| try field(w, "trace_id", t);
    if (e.context.spanId()) |s| try field(w, "span_id", s);
    if (e.parent.spanId()) |s| try field(w, "parent_span_id", s);
    if (e.links.len > 0) {
        try w.writeAll(",\"links\":[");
        for (e.links, 0..) |*l, i| {
            if (i > 0) try w.writeByte(',');
            try w.writeByte('{');
            var first = true;
            if (l.traceId()) |t| {
                try w.writeAll("\"trace_id\":");
                try yojson.writeString(w, t);
                first = false;
            }
            if (l.spanId()) |s| {
                if (!first) try w.writeByte(',');
                try w.writeAll("\"span_id\":");
                try yojson.writeString(w, s);
            }
            try w.writeByte('}');
        }
        try w.writeByte(']');
    }
    if (e.fields.duration_ns) |ns| try intField(w, "duration_ns", ns);
}

/// `adapter ~now_ns ~random_bytes`: an `Observer` that writes enabled
/// entries through `reporter`. Clock and randomness come from `source`
/// (its `enabled` and `emit` are not used).
pub const Adapter = struct {
    reporter: *const Reporter,
    clock: O.Observer,

    pub fn observer(self: *Adapter) O.Observer {
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn from(ctx: *anyopaque) *Adapter {
        return @ptrCast(@alignCast(ctx));
    }
    fn enabledFn(ctx: *anyopaque, level: O.Level, event: O.Event) bool {
        return from(ctx).reporter.enabled(level, event);
    }
    fn emitFn(ctx: *anyopaque, entry: *const O.Entry) void {
        const self = from(ctx);
        // `Logs.msg` re-checks the source level.
        if (self.reporter.enabled(entry.level, entry.event)) self.reporter.report(entry);
    }
    fn nowNs(ctx: *anyopaque) i64 {
        return from(ctx).clock.nowNs();
    }
    fn randomBytes(ctx: *anyopaque, out: []u8) void {
        from(ctx).clock.randomBytes(out);
    }
    const vtable: O.Observer.VTable = .{ .enabled = enabledFn, .emit = emitFn, .now_ns = nowNs, .random_bytes = randomBytes };
};

// PORT STATUS
// source: lib/observability/logs/observability_logs.ml
// status: complete
// deviations: no global `Logs`: an explicit `Reporter` (levels per source,
//   trusted components, clock, sink) and `Adapter`; untyped messages are
//   `Reporter.message(component, level, text)` with no header or tags;
//   records longer than `max_line` bytes are dropped.
