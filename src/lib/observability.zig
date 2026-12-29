//! Backend-neutral, single-thread instrumentation. Contexts are immutable
//! values carried explicitly in messages between tasks; there is no ambient
//! current span.
//!
//! Port of lib/observability/observability.ml.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const TraceContext = @import("observability/trace_context.zig");
pub const Metrics = @import("observability/metrics.zig");

/// The current span, or none. Never stored in process-wide state.
pub const Context = struct {
    trace: ?TraceContext = null,

    pub const empty: Context = .{};

    pub fn traceId(self: *const Context) ?[]const u8 {
        return if (self.trace) |*t| &t.trace_id else null;
    }

    pub fn spanId(self: *const Context) ?[]const u8 {
        return if (self.trace) |*t| &t.span_id else null;
    }

    /// The W3C sampled flag; false for `empty`. A span started without a
    /// parent is a sampled root; children inherit the flag. Entries are
    /// emitted either way; trace exporters drop unsampled ones.
    pub fn sampled(self: Context) bool {
        return if (self.trace) |t| t.sampled else false;
    }

    /// A remote parent decoded at a service boundary.
    pub fn ofTrace(trace: TraceContext) Context {
        return .{ .trace = trace };
    }

    pub fn eql(a: Context, b: Context) bool {
        if (a.trace) |x| return if (b.trace) |y| TraceContext.eql(x, y) else false;
        return b.trace == null;
    }

    /// A remote parent from optional Thrift RequestContext fields. An absent
    /// or invalid traceparent gives `empty`: trace metadata is advisory.
    /// The result borrows `tracestate`.
    pub fn ofWire(traceparent_in: ?[]const u8, tracestate_in: ?[]const u8) Context {
        const tp = traceparent_in orelse return empty;
        return .{ .trace = TraceContext.decode(tp, tracestate_in) catch return empty };
    }

    /// Version-00 traceparent to send at an outgoing boundary.
    pub fn traceparent(self: *const Context) ?[55]u8 {
        return if (self.trace) |*t| t.traceparent() else null;
    }

    pub fn tracestate(self: Context) ?[]const u8 {
        return if (self.trace) |t| t.tracestate else null;
    }

    fn child(self: Context, observer: Observer) Context {
        var span_id: [8]u8 = undefined;
        if (self.trace) |t| {
            observer.randomBytes(&span_id);
            return .{ .trace = t.child(span_id) };
        }
        var trace_id: [16]u8 = undefined;
        observer.randomBytes(&trace_id);
        observer.randomBytes(&span_id);
        return .{ .trace = TraceContext.root(trace_id, span_id) };
    }
};

/// Create the context a span will carry, preserving the no-op fast path.
pub fn childContext(observer: Observer, level: Level, event: Event, parent: Context) Context {
    if (!observer.enabled(level, event)) return parent;
    return parent.child(observer);
}

/// Emit a span completion using a child context created earlier by
/// `childContext`; this lets callback-based operations retain one trace ID.
pub fn recordSpanContext(observer: Observer, level: Level, event: Event, child: Context, duration_ns: i64, outcome: Outcome, parent: Context) void {
    if (!observer.enabled(level, event)) return;
    const entry: Entry = .{
        .level = level,
        .event = event,
        .context = child,
        .parent = parent,
        .links = &.{},
        .fields = .{ .outcome = outcome, .duration_ns = duration_ns },
    };
    observer.emit(&entry);
}

pub const Level = enum { err, warning, info, debug };

pub const Event = union(enum) {
    gateway_receive,
    gateway_resolve,
    /// Logical uplink: a root span linked to each reception's span.
    uplink_deduplicate,
    uplink_route,
    phy_decode,
    /// DevAddr candidate lookup, including MIC verification in the storage job.
    device_lookup,
    uplink_authenticate,
    frame_counter_validate,
    uplink_commit,
    /// Device identifiers are log metadata. The trace exports CID, offset,
    /// source and version.
    mac_commands_stopped: struct {
        reason: Metrics.MacStopReason,
        source: Metrics.MacSource,
        cid: i64,
        offset: i64,
        version: Metrics.ProtocolVersion,
        tenant: []const u8,
        dev_eui: []const u8,
    },
    downlink_schedule,
    join,
    /// Thrift handoff to the join service (client side).
    join_exchange,
    /// JoinService handleJoinRequest in lns-join, continuing the caller's traceparent.
    join_handle,
    /// A commissioning call from the LNS RPC layer to lns-join (client side).
    join_commission,
    /// A JoinService commissioning or handoff method in lns-join.
    join_service,
    /// One public Thrift RPC in the LNS, from context validation to reply.
    rpc_request,
    /// A storage-service read job issued by an RPC handler.
    storage_read,
    /// A storage-service write job issued by an RPC handler.
    storage_write,

    /// Stable dotted span and log event name, e.g. "gateway.receive".
    pub fn name(self: Event) []const u8 {
        return switch (self) {
            .gateway_receive => "gateway.receive",
            .gateway_resolve => "gateway.resolve",
            .uplink_deduplicate => "uplink.deduplicate",
            .uplink_route => "uplink.route",
            .phy_decode => "phy.decode",
            .device_lookup => "device.lookup",
            .uplink_authenticate => "uplink.authenticate",
            .frame_counter_validate => "frame_counter.validate",
            .uplink_commit => "uplink.commit",
            .mac_commands_stopped => "uplink.mac_commands_stopped",
            .downlink_schedule => "downlink.schedule",
            .join => "join.process",
            .join_exchange => "join.exchange",
            .join_handle => "join.handle",
            .join_commission => "join.commission",
            .join_service => "join.service",
            .rpc_request => "rpc.request",
            .storage_read => "storage.read",
            .storage_write => "storage.write",
        };
    }
};

pub const Outcome = enum { succeeded, rejected, raised };

/// Closed schema. Key material, credentials, payloads and error messages
/// have no representation in an event.
pub const Fields = struct { outcome: Outcome, duration_ns: ?i64 = null };

pub const Entry = struct {
    level: Level,
    event: Event,
    context: Context,
    parent: Context,
    /// Causally related spans that are not the parent. Distinct, non-empty
    /// and at most `max_links`. Borrowed for the duration of `emit`.
    links: []const Context,
    fields: Fields,
};

/// 128, the OpenTelemetry default link limit. Further links are dropped.
pub const max_links = 128;

/// Callbacks run on the caller's thread. They must not block or fail.
/// `now_ns` is monotonic. `random_bytes` fills the whole buffer; use a
/// secure generator in production.
pub const Observer = struct {
    ctx: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        enabled: *const fn (ctx: *anyopaque, level: Level, event: Event) bool,
        emit: *const fn (ctx: *anyopaque, entry: *const Entry) void,
        now_ns: *const fn (ctx: *anyopaque) i64,
        random_bytes: *const fn (ctx: *anyopaque, out: []u8) void,
    };

    pub fn enabled(self: Observer, level: Level, event: Event) bool {
        return self.vtable.enabled(self.ctx, level, event);
    }

    pub fn emit(self: Observer, entry: *const Entry) void {
        self.vtable.emit(self.ctx, entry);
    }

    pub fn nowNs(self: Observer) i64 {
        return self.vtable.now_ns(self.ctx);
    }

    pub fn randomBytes(self: Observer, out: []u8) void {
        self.vtable.random_bytes(self.ctx, out);
    }
};

const Noop = struct {
    var dummy: u8 = 0;
    fn enabled(_: *anyopaque, _: Level, _: Event) bool {
        return false;
    }
    fn emit(_: *anyopaque, _: *const Entry) void {}
    fn nowNs(_: *anyopaque) i64 {
        return 0;
    }
    fn randomBytes(_: *anyopaque, out: []u8) void {
        @memset(out, 0);
    }
    const vtable: Observer.VTable = .{ .enabled = enabled, .emit = emit, .now_ns = nowNs, .random_bytes = randomBytes };
};

pub const noop: Observer = .{ .ctx = &Noop.dummy, .vtable = &Noop.vtable };

/// Combines observers, calling only those enabled for each entry. Clock and
/// random bytes come from the first. `observers` must outlive the result.
pub const Combined = struct {
    observers: []const Observer,

    pub fn observer(self: *Combined) Observer {
        if (self.observers.len == 0) return noop;
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn from(ctx: *anyopaque) *Combined {
        return @ptrCast(@alignCast(ctx));
    }

    fn enabled(ctx: *anyopaque, level: Level, event: Event) bool {
        for (from(ctx).observers) |o| if (o.enabled(level, event)) return true;
        return false;
    }

    fn emit(ctx: *anyopaque, entry: *const Entry) void {
        for (from(ctx).observers) |o| if (o.enabled(entry.level, entry.event)) o.emit(entry);
    }

    fn nowNs(ctx: *anyopaque) i64 {
        return from(ctx).observers[0].nowNs();
    }

    fn randomBytes(ctx: *anyopaque, out: []u8) void {
        from(ctx).observers[0].randomBytes(out);
    }

    const vtable: Observer.VTable = .{ .enabled = enabled, .emit = emit, .now_ns = nowNs, .random_bytes = randomBytes };
};

/// Records bounded uplink, reception, join and duration metrics. Metric
/// updates that fail (allocation) are dropped: instrumentation never fails
/// the caller.
pub const MetricsObserver = struct {
    metrics: *Metrics,

    pub fn observer(self: *MetricsObserver) Observer {
        return .{ .ctx = self, .vtable = &vtable };
    }

    fn enabled(_: *anyopaque, _: Level, _: Event) bool {
        return true;
    }

    /// An observer must not fail the operation it observes, so a metric
    /// that cannot be recorded is counted as dropped telemetry instead. The
    /// only failure is out of memory for a new series; a duration from
    /// `duration_ns` is never negative or infinite. Should counting the
    /// drop need a new series too, nothing more can be done.
    fn record(m: *Metrics, result: (Allocator.Error || error{InvalidArgument})!void) void {
        result catch m.telemetryDropped(.metrics, .out_of_memory) catch {};
    }

    fn emit(ctx: *anyopaque, entry: *const Entry) void {
        const m: *Metrics = @as(*MetricsObserver, @ptrCast(@alignCast(ctx))).metrics;
        const outcome: Metrics.Result = switch (entry.fields.outcome) {
            .succeeded => .success,
            .rejected => .rejected,
            .raised => .failure,
        };
        switch (entry.event) {
            .gateway_receive => record(m, m.gatewayReception(.semtech_udp, outcome)),
            .uplink_route => {
                record(m, m.uplink(outcome, .v1_0_4));
                if (entry.fields.duration_ns) |ns| {
                    record(m, m.uplinkDuration(outcome, @as(f64, @floatFromInt(ns)) / 1_000_000_000.0));
                }
            },
            .join => record(m, m.join(outcome, .v1_0_4)),
            .mac_commands_stopped => |s| switch (entry.level) {
                .debug => record(m, m.macCommandsStopped(s.reason, s.source)),
                .warning, .info, .err => {},
            },
            .gateway_resolve, .uplink_deduplicate, .phy_decode, .device_lookup, .uplink_authenticate, .frame_counter_validate, .uplink_commit, .downlink_schedule, .join_exchange, .join_handle, .join_commission, .join_service, .rpc_request, .storage_read, .storage_write => {},
        }
    }

    fn nowNs(_: *anyopaque) i64 {
        return 0;
    }

    fn randomBytes(_: *anyopaque, out: []u8) void {
        @memset(out, 0);
    }

    const vtable: Observer.VTable = .{ .enabled = enabled, .emit = emit, .now_ns = nowNs, .random_bytes = randomBytes };
};

/// Evaluates `fields` (a `fn (@TypeOf(fields_ctx)) Fields`) only when the
/// event is enabled.
pub fn log(observer: Observer, level: Level, event: Event, context: Context, fields_ctx: anytype, comptime fields: anytype) void {
    if (!observer.enabled(level, event)) return;
    const entry: Entry = .{ .level = level, .event = event, .context = context, .parent = .empty, .links = &.{}, .fields = fields(fields_ctx) };
    observer.emit(&entry);
}

/// Distinct non-empty contexts, in order, at most `max_links`.
fn linksOf(buf: *[max_links]Context, contexts: []const Context) []const Context {
    var n: usize = 0;
    outer: for (contexts) |c| {
        if (n == max_links) break;
        if (c.trace == null) continue;
        for (buf[0..n]) |seen| if (seen.eql(c)) continue :outer;
        buf[n] = c;
        n += 1;
    }
    return buf[0..n];
}

fn ReturnOf(comptime f: anytype) type {
    return @typeInfo(@TypeOf(f)).@"fn".return_type.?;
}

/// The `Result` inside `R`, which is a `Result(T, E)` or an error union of one.
fn outcomeOf(result: anytype) Outcome {
    return switch (result) {
        .ok => .succeeded,
        .err => .rejected,
    };
}

/// `withSpan` that also records `links`. Empty contexts are ignored.
pub fn withSpanLinks(observer: Observer, level: Level, event: Event, links: []const Context, parent: Context, f_ctx: anytype, comptime f: anytype) ReturnOf(f) {
    if (!observer.enabled(level, event)) return f(f_ctx, parent);
    const context = parent.child(observer);
    var link_buf: [max_links]Context = undefined;
    const kept = linksOf(&link_buf, links);
    const started = observer.nowNs();
    const R = ReturnOf(f);
    const raw = f(f_ctx, context);
    const outcome: Outcome = switch (@typeInfo(R)) {
        .error_union => if (raw) |r| outcomeOf(r) else |_| .raised,
        else => outcomeOf(raw),
    };
    const entry: Entry = .{
        .level = level,
        .event = event,
        .context = context,
        .parent = parent,
        .links = kept,
        .fields = .{ .outcome = outcome, .duration_ns = observer.nowNs() - started },
    };
    observer.emit(&entry);
    return raw;
}

/// Passes a child context to `f(f_ctx, child)` and emits one completion with
/// duration and outcome: `.ok` succeeded, `.err` rejected, a Zig error
/// raised (and returned unchanged). For a disabled event it passes the input
/// context through and skips clock reads and ID allocation.
pub fn withSpan(observer: Observer, level: Level, event: Event, parent: Context, f_ctx: anytype, comptime f: anytype) ReturnOf(f) {
    return withSpanLinks(observer, level, event, &.{}, parent, f_ctx, f);
}

/// Emits an already completed span as a child of `parent` and returns its
/// context. Returns the parent unchanged when disabled.
pub fn recordSpan(observer: Observer, level: Level, event: Event, links: []const Context, duration_ns: i64, outcome: Outcome, parent: Context) Context {
    if (!observer.enabled(level, event)) return parent;
    const context = parent.child(observer);
    var link_buf: [max_links]Context = undefined;
    const entry: Entry = .{
        .level = level,
        .event = event,
        .context = context,
        .parent = parent,
        .links = linksOf(&link_buf, links),
        .fields = .{ .outcome = outcome, .duration_ns = duration_ns },
    };
    observer.emit(&entry);
    return context;
}

/// Retains the newest `capacity` entries, with owned copies of their links.
/// `source` supplies `enabled`, `now_ns` and `random_bytes`; its `emit` is
/// unused.
pub const Memory = struct {
    gpa: Allocator,
    capacity: usize,
    source: Observer,
    entries: std.ArrayList(Entry) = .empty,

    /// `error.InvalidArgument` for a non-positive capacity.
    pub fn init(gpa: Allocator, capacity: i64, source: Observer) error{InvalidArgument}!Memory {
        if (capacity <= 0) return error.InvalidArgument;
        return .{ .gpa = gpa, .capacity = @intCast(capacity), .source = source };
    }

    pub fn deinit(self: *Memory) void {
        for (self.entries.items) |e| self.gpa.free(e.links);
        self.entries.deinit(self.gpa);
    }

    pub fn observer(self: *Memory) Observer {
        return .{ .ctx = self, .vtable = &vtable };
    }

    /// Snapshot in emission order; valid until the next emit or deinit.
    pub fn snapshot(self: *const Memory) []const Entry {
        return self.entries.items;
    }

    fn from(ctx: *anyopaque) *Memory {
        return @ptrCast(@alignCast(ctx));
    }

    fn enabled(ctx: *anyopaque, level: Level, event: Event) bool {
        return from(ctx).source.enabled(level, event);
    }

    /// Drops the entry when memory runs out: instrumentation never fails.
    fn emit(ctx: *anyopaque, entry: *const Entry) void {
        const self = from(ctx);
        const links = self.gpa.dupe(Context, entry.links) catch return;
        if (self.entries.items.len == self.capacity) {
            self.gpa.free(self.entries.orderedRemove(0).links);
        }
        var copy = entry.*;
        copy.links = links;
        self.entries.append(self.gpa, copy) catch self.gpa.free(links);
    }

    fn nowNs(ctx: *anyopaque) i64 {
        return from(ctx).source.nowNs();
    }

    fn randomBytes(ctx: *anyopaque, out: []u8) void {
        from(ctx).source.randomBytes(out);
    }

    const vtable: Observer.VTable = .{ .enabled = enabled, .emit = emit, .now_ns = nowNs, .random_bytes = randomBytes };
};

// PORT STATUS
// source: lib/observability/observability.ml (+ .mli)
// status: complete
// divergences: `t` closures → `Observer{ctx, vtable}`; `make` → a caller
//   VTable; `combine` → `Combined`; `metrics_observer` → `MetricsObserver`
//   (dropped updates on allocation failure); `random_bytes n` fills a
//   buffer; `with_span` callbacks are `f(ctx, child)` returning `Result` or
//   an error union of one (a Zig error is `Raised` and propagates, as the
//   OCaml reraise); `Memory.entries` → `snapshot()`, emitted entries are
//   dropped on allocation failure; contexts borrow their tracestate.

test "a metric that cannot get memory for its series is counted as dropped" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var m = Metrics.init(failing.allocator());
    defer m.deinit();
    // The drop counter's series exists before memory runs out.
    try m.telemetryDropped(.metrics, .out_of_memory);
    failing.fail_index = failing.alloc_index;
    MetricsObserver.record(&m, m.uplink(.success, .v1_0_4));

    const text = try m.render(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "lorawan_observability_dropped_total{signal=\"metrics\",reason=\"out_of_memory\"} 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "lorawan_uplinks_total{") == null);
}
