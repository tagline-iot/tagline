//! Bounded, batched, deadline-limited telemetry export (ADR-0008).
//!
//! `observer` turns observability entries into pending span and log records
//! and only appends them to a bounded `ExportBuffer`: it never runs the
//! worker, performs no I/O, encodes nothing and never fails, so packet
//! processing is never blocked or failed by export. A single worker (a state
//! machine on the run queue) takes batches of at most `batch_size` records,
//! encodes them as OTLP/JSON and hands them to `Sender` under an
//! `export_timeout` deadline.
//!
//! Drop policy. Records are dropped, never retried:
//! - when the buffer is full, by the policy of `ExportBuffer` (DEBUG first,
//!   then INFO, then WARN; ERROR last, and a span that raised counts as at
//!   least WARN) with reason `queue_full`;
//! - when a batch fails, every record in it with reason `export_error`, or
//!   `deadline` when the deadline expired;
//! - on shutdown, records still pending after `shutdown_timeout`, and
//!   records emitted after `stop` finished, with reason `deadline`.
//!
//! Every dropped record increments `lorawan_observability_dropped_total`
//! with its signal and reason, every failed batch increments
//! `lorawan_export_failures_total` with its signal, and the worker keeps
//! `lorawan_queue_depth{queue="telemetry"}` up to date. After a failed batch
//! the worker waits `flush_interval` before the next attempt. The first
//! failure after a success is logged at WARN and the recovery at INFO on
//! `log_source`, never once per batch.
//!
//! Single thread: everything runs on the thread that drains `queue`.
//!
//! Port of lib/observability/export/exporter.ml.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../../async/async_core.zig");
const O = @import("../../observability.zig");
const Metrics = O.Metrics;
const Result = @import("../../result.zig").Result;
const ocaml_fmt = @import("../../compat/ocaml_fmt.zig");
const logger = @import("../../logger.zig");
const ExportBuffer = @import("export_buffer.zig").ExportBuffer;
const otlp_json = @import("otlp_json.zig");
const otlp_http = @import("otlp_http.zig");
const Signal = otlp_json.Signal;

/// "lns.telemetry": export failure and recovery messages, which contain
/// only the error kind, never header values or record contents.
pub const log_source = "lns.telemetry";

pub const Config = struct {
    /// Pending records, from 1 to `max_queue_capacity`.
    queue_capacity: usize,
    /// Records per request, from 1 to `queue_capacity`.
    batch_size: usize,
    /// Seconds a partial batch may wait, and the back-off after a failure;
    /// positive and at most `max_flush_interval`.
    flush_interval: f64,
    /// Deadline in seconds for one request; positive and at most
    /// `max_export_timeout`.
    export_timeout: f64,
    /// Seconds allowed to flush on shutdown, from 0 to
    /// `max_shutdown_timeout`.
    shutdown_timeout: f64,
    /// Export sampled spans; the ratio from 0 to 1 of successful traces
    /// kept, decided from the trace ID so that a trace is kept or dropped
    /// whole. Rejected and raised spans are always kept. Null disables.
    traces: ?f64,
    /// Export log records at this level or more severe; null disables.
    logs: ?O.Level,
};

pub const max_queue_capacity: usize = 65_536;
pub const max_flush_interval: f64 = 60;
pub const max_export_timeout: f64 = 10;
pub const max_shutdown_timeout: f64 = 30;

fn seconds(comptime name: []const u8, value: f64, comptime min_inclusive: bool, comptime max: f64) ?[]const u8 {
    const above_min = if (min_inclusive) value >= 0 else value > 0;
    if (std.math.isFinite(value) and above_min and value <= max) return null;
    return std.fmt.comptimePrint("{s} must be in {s}0, {d}] seconds", .{ name, if (min_inclusive) "[" else "(", max });
}

/// Checks the bounds above and that at least one signal is enabled. The
/// error is a one-line message naming the field.
pub fn config(queue_capacity: i64, batch_size: i64, flush_interval: f64, export_timeout: f64, shutdown_timeout: f64, traces: ?f64, logs: ?O.Level) Result(Config, []const u8) {
    if (queue_capacity < 1 or queue_capacity > max_queue_capacity)
        return .{ .err = std.fmt.comptimePrint("queue capacity must be in [1, {d}]", .{max_queue_capacity}) };
    if (batch_size < 1 or batch_size > queue_capacity) return .{ .err = "batch size must be in [1, queue capacity]" };
    if (seconds("flush interval", flush_interval, false, max_flush_interval)) |m| return .{ .err = m };
    if (seconds("export timeout", export_timeout, false, max_export_timeout)) |m| return .{ .err = m };
    if (seconds("shutdown timeout", shutdown_timeout, true, max_shutdown_timeout)) |m| return .{ .err = m };
    if (traces) |ratio| if (!(std.math.isFinite(ratio) and ratio >= 0 and ratio <= 1)) return .{ .err = "trace sample ratio must be in [0, 1]" };
    if (traces == null and logs == null) return .{ .err = "at least one of traces and logs must be exported" };
    return .{ .ok = .{
        .queue_capacity = @intCast(queue_capacity),
        .batch_size = @intCast(batch_size),
        .flush_interval = flush_interval,
        .export_timeout = export_timeout,
        .shutdown_timeout = shutdown_timeout,
        .traces = traces,
        .logs = logs,
    } };
}

/// 2,048 records, batches of 256, 1 s flush interval, 2 s export timeout,
/// 2 s shutdown, every trace and logs at INFO or more severe.
pub const default_config: Config = .{
    .queue_capacity = 2048,
    .batch_size = 256,
    .flush_interval = 1,
    .export_timeout = 2,
    .shutdown_timeout = 2,
    .traces = 1,
    .logs = .info,
};

fn ns(secs: f64) u64 {
    return @intFromFloat(secs * 1e9);
}

/// One encoded batch handed to the `Sender`. Complete it once with
/// `complete`, or never after `cancel` fired (deadline or shutdown): the
/// sender must then let go of it.
pub const Request = struct {
    signal: Signal,
    /// Valid until completion or cancellation.
    body: []const u8,
    cancel: core.Cancel = .{},
    task: core.Task = .{ .run = Exporter.onComplete },
    outcome: Outcome = .{ .ok = {} },
    queue: *core.RunQueue,

    pub const Outcome = union(enum) {
        ok,
        http: otlp_http.Error,
        /// The sender failed for another reason (`Eio.Io`, `Failure`).
        transport,
    };

    /// Records the outcome; the exporter continues from the run queue,
    /// never inline.
    pub fn complete(self: *Request, outcome: Outcome) void {
        if (self.cancel.canceled) return;
        self.outcome = outcome;
        self.queue.post(&self.task);
    }
};

/// `send`: posts one encoded batch. `OtlpSender` in production.
pub const Sender = struct {
    ctx: *anyopaque,
    start: *const fn (ctx: *anyopaque, request: *Request) void,
};

/// `now_unix_ns`: wall-clock time for record timestamps.
pub const WallClock = struct {
    ctx: ?*anyopaque = null,
    now: *const fn (?*anyopaque) i64,
};

/// Where failure and recovery messages go (`Logs` source `log_source`).
pub const Log = struct {
    ctx: ?*anyopaque = null,
    write: *const fn (?*anyopaque, O.Level, []const u8) void = toLogger,

    fn toLogger(_: ?*anyopaque, level: O.Level, message: []const u8) void {
        switch (level) {
            .err => logger.err(log_source, "telemetry_export", message, .{}),
            .warning => logger.warn(log_source, "telemetry_export", message, .{}),
            .info => logger.info(log_source, "telemetry_export", message, .{}),
            .debug => logger.debug(log_source, "telemetry_export", message, .{}),
        }
    }
};

pub const Stats = struct {
    pending: usize,
    /// Records in batches the collector accepted.
    exported: usize,
    dropped: usize,
    failed_batches: usize,
};

/// An owned copy of an entry: links and MAC identifiers are duplicated and
/// tracestates (unused by the encoding) are cleared.
const Rec = struct {
    record: otlp_json.Record,

    fn strip(context: O.Context) O.Context {
        var copy = context;
        if (copy.trace) |*t| t.tracestate = null;
        return copy;
    }

    fn create(gpa: Allocator, entry: *const O.Entry, end_unix_ns: i64) Allocator.Error!*Rec {
        const self = try gpa.create(Rec);
        errdefer gpa.destroy(self);
        const links = try gpa.alloc(O.Context, entry.links.len);
        errdefer gpa.free(links);
        for (links, entry.links) |*dst, src| dst.* = strip(src);
        var copy = entry.*;
        copy.context = strip(entry.context);
        copy.parent = strip(entry.parent);
        copy.links = links;
        switch (copy.event) {
            .mac_commands_stopped => |*s| {
                const tenant = try gpa.dupe(u8, s.tenant);
                errdefer gpa.free(tenant);
                s.dev_eui = try gpa.dupe(u8, s.dev_eui);
                s.tenant = tenant;
            },
            else => {},
        }
        self.* = .{ .record = .{ .entry = copy, .end_unix_ns = end_unix_ns } };
        return self;
    }

    fn destroy(self: *Rec, gpa: Allocator) void {
        gpa.free(self.record.entry.links);
        switch (self.record.entry.event) {
            .mac_commands_stopped => |s| {
                gpa.free(s.tenant);
                gpa.free(s.dev_eui);
            },
            else => {},
        }
        gpa.destroy(self);
    }
};

const Item = struct { signal: Signal, rec: *Rec };

pub const Exporter = struct {
    gpa: Allocator,
    config: Config,
    queue: *core.RunQueue,
    clock: core.Clock,
    wall: WallClock,
    metrics: *Metrics,
    service: []const u8,
    sender: Sender,
    log: Log,
    buffer: ExportBuffer(Item),
    /// The batch being exported, and its records of the current signal.
    batch: []Item,
    records: []otlp_json.Record,
    batch_len: usize = 0,
    /// Next signal of the batch to send (0 traces, 1 logs, 2 done).
    cursor: u2 = 0,
    in_flight: usize = 0,
    batch_ok: bool = true,
    request: Request,
    body: []u8 = &.{},
    timer: core.Clock.Timer = .{ .task = .{ .run = onTimer } },
    deadline: core.Clock.Timer = .{ .task = .{ .run = onDeadline } },
    shutdown_timer: core.Clock.Timer = .{ .task = .{ .run = onShutdownDeadline } },
    wake_task: core.Task = .{ .run = onWake },
    stop_task: core.Task = .{ .run = onStop },
    phase: enum { waiting, exporting, backoff, stopped } = .waiting,
    stopping: bool = false,
    flushing: bool = false,
    on_stopped: ?*const fn (*Exporter) void = null,
    closed: bool = false,
    /// Consecutive failed batches.
    failing: usize = 0,
    exported: usize = 0,
    dropped: usize = 0,
    failed_batches: usize = 0,

    pub const Options = struct {
        queue: *core.RunQueue,
        clock: core.Clock,
        wall: WallClock,
        metrics: *Metrics,
        /// Borrowed for the exporter's lifetime.
        service: []const u8,
        sender: Sender,
        log: Log = .{},
    };

    /// `run`: starts the worker. Call `stop` when the body is done, and
    /// `destroy` after `on_stopped` ran.
    pub fn start(gpa: Allocator, cfg: Config, options: Options) Allocator.Error!*Exporter {
        const self = try gpa.create(Exporter);
        errdefer gpa.destroy(self);
        var buffer = ExportBuffer(Item).init(gpa, @intCast(cfg.queue_capacity)) catch |e| switch (e) {
            error.InvalidArgument => unreachable, // `config` checked it
            error.OutOfMemory => return error.OutOfMemory,
        };
        errdefer buffer.deinit(gpa);
        const batch = try gpa.alloc(Item, cfg.batch_size);
        errdefer gpa.free(batch);
        const records = try gpa.alloc(otlp_json.Record, cfg.batch_size);
        self.* = .{
            .gpa = gpa,
            .config = cfg,
            .queue = options.queue,
            .clock = options.clock,
            .wall = options.wall,
            .metrics = options.metrics,
            .service = options.service,
            .sender = options.sender,
            .log = options.log,
            .buffer = buffer,
            .batch = batch,
            .records = records,
            .request = .{ .signal = .traces, .body = &.{}, .queue = options.queue },
        };
        self.top();
        return self;
    }

    pub fn destroy(self: *Exporter) void {
        std.debug.assert(self.phase == .stopped);
        self.buffer.deinit(self.gpa);
        self.gpa.free(self.batch);
        self.gpa.free(self.records);
        self.gpa.destroy(self);
    }

    pub fn stats(self: *const Exporter) Stats {
        return .{ .pending = self.buffer.len(), .exported = self.exported, .dropped = self.dropped, .failed_batches = self.failed_batches };
    }

    fn metricSignal(signal: Signal) Metrics.Signal {
        return switch (signal) {
            .traces => .traces,
            .logs => .logs,
        };
    }

    fn drop(self: *Exporter, signal: Signal, reason: Metrics.DropReason, count: usize) void {
        self.dropped += count;
        for (0..count) |_| self.metrics.telemetryDropped(metricSignal(signal), reason) catch {};
    }

    fn updateDepth(self: *Exporter) void {
        self.metrics.queueDepth(.telemetry, @intCast(self.buffer.len())) catch {};
    }

    fn message(self: *Exporter, level: O.Level, comptime fmt: []const u8, args: anytype) void {
        var buf: [256]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, fmt, args) catch buf[0..];
        self.log.write(self.log.ctx, level, text);
    }

    // ------------------------------------------------ enqueueing (emitter)

    fn enqueue(self: *Exporter, signal: Signal, priority: O.Level, entry: *const O.Entry, end_unix_ns: i64) void {
        if (self.closed) return self.drop(signal, .deadline, 1);
        // Allocation failure is a full queue: instrumentation never fails.
        const rec = Rec.create(self.gpa, entry, end_unix_ns) catch return self.drop(signal, .queue_full, 1);
        switch (self.buffer.push(priority, .{ .signal = signal, .rec = rec })) {
            .accepted => if (self.buffer.len() == self.config.batch_size and self.phase == .waiting and !self.stopping) {
                self.queue.post(&self.wake_task);
            },
            .evicted => |old| {
                self.drop(old.signal, .queue_full, 1);
                old.rec.destroy(self.gpa);
            },
            .rejected => {
                self.drop(signal, .queue_full, 1);
                rec.destroy(self.gpa);
            },
        }
    }

    fn levelRank(level: O.Level) u2 {
        return switch (level) {
            .err => 0,
            .warning => 1,
            .info => 2,
            .debug => 3,
        };
    }

    fn logsEnabled(self: *const Exporter, level: O.Level) bool {
        const threshold = self.config.logs orelse return false;
        return levelRank(level) <= levelRank(threshold);
    }

    /// Deterministic per trace: the low 56 bits of the random trace ID.
    const sample_threshold: f64 = 0x1p56;

    fn keepTrace(ratio: f64, entry: *const O.Entry) bool {
        switch (entry.fields.outcome) {
            .rejected, .raised => return true,
            .succeeded => {
                if (ratio >= 1) return true;
                const trace_id = entry.context.traceId() orelse return false;
                const low = std.fmt.parseInt(u64, trace_id[18..32], 16) catch return false;
                return @as(f64, @floatFromInt(low)) < ratio * sample_threshold;
            },
        }
    }

    fn wantsSpan(self: *const Exporter, entry: *const O.Entry) bool {
        const ratio = self.config.traces orelse return false;
        return otlp_json.isSpan(entry) and entry.context.sampled() and keepTrace(ratio, entry);
    }

    fn priorityOf(entry: *const O.Entry) O.Level {
        return switch (entry.fields.outcome) {
            .raised => switch (entry.level) {
                .err => .err,
                .warning, .info, .debug => .warning,
            },
            .succeeded, .rejected => entry.level,
        };
    }

    /// `observer t ~now_ns ~random_bytes`: an observer for `O.Combined`.
    /// Keep the value at a stable address while its observer is in use.
    pub const Source = struct {
        exporter: *Exporter,
        ctx: ?*anyopaque = null,
        now_ns: *const fn (?*anyopaque) i64,
        random_bytes: *const fn (?*anyopaque, []u8) void,

        pub fn observer(self: *Source) O.Observer {
            return .{ .ctx = self, .vtable = &vtable };
        }

        fn from(ctx: *anyopaque) *Source {
            return @ptrCast(@alignCast(ctx));
        }

        fn enabled(ctx: *anyopaque, level: O.Level, _: O.Event) bool {
            const t = from(ctx).exporter;
            return t.config.traces != null or t.logsEnabled(level);
        }

        fn emit(ctx: *anyopaque, entry: *const O.Entry) void {
            const t = from(ctx).exporter;
            const span = t.wantsSpan(entry);
            const log_it = t.logsEnabled(entry.level);
            if (!span and !log_it) return;
            const end = t.wall.now(t.wall.ctx);
            const priority = priorityOf(entry);
            if (span) t.enqueue(.traces, priority, entry, end);
            if (log_it) t.enqueue(.logs, priority, entry, end);
        }

        fn nowNs(ctx: *anyopaque) i64 {
            const s = from(ctx);
            return s.now_ns(s.ctx);
        }

        fn randomBytes(ctx: *anyopaque, out: []u8) void {
            const s = from(ctx);
            s.random_bytes(s.ctx, out);
        }

        const vtable: O.Observer.VTable = .{ .enabled = enabled, .emit = emit, .now_ns = nowNs, .random_bytes = randomBytes };
    };

    // ------------------------------------------------------------- worker

    fn failed(self: *Exporter, signal: Signal, reason: Metrics.DropReason, count: usize, err_buf: []const u8) void {
        self.failed_batches += 1;
        self.metrics.exportFailure(metricSignal(signal)) catch {};
        self.drop(signal, reason, count);
        if (self.failing == 0) self.message(.warning, "telemetry export failing ({s}): {s}; dropping failed batches", .{ signal.name(), err_buf });
        self.failing += 1;
    }

    fn succeeded(self: *Exporter, count: usize) void {
        self.exported += count;
        if (self.failing > 0) {
            self.message(.info, "telemetry export recovered after {d} failed batch(es)", .{self.failing});
            self.failing = 0;
        }
    }

    /// The head of the OCaml `worker` loop.
    fn top(self: *Exporter) void {
        self.updateDepth();
        if (self.stopping) return self.workerStopped();
        if (self.buffer.len() < self.config.batch_size) {
            self.phase = .waiting;
            self.clock.sleep(&self.timer, ns(self.config.flush_interval));
            return;
        }
        self.takeBatch();
    }

    fn takeBatch(self: *Exporter) void {
        self.batch_len = self.buffer.take(self.batch);
        self.updateDepth();
        if (self.batch_len == 0) {
            if (self.flushing) return self.finishShutdown();
            return self.top();
        }
        self.cursor = 0;
        self.batch_ok = true;
        self.phase = .exporting;
        self.sendNext();
    }

    /// Sends the batch's records of the next signal that has any; both
    /// signals are attempted even when one fails.
    fn sendNext(self: *Exporter) void {
        while (self.cursor < 2) : (self.cursor += 1) {
            const signal: Signal = if (self.cursor == 0) .traces else .logs;
            var n: usize = 0;
            for (self.batch[0..self.batch_len]) |item| if (item.signal == signal) {
                self.records[n] = item.rec.record;
                n += 1;
            };
            if (n == 0) continue;
            self.in_flight = n;
            const encoded = switch (signal) {
                .traces => otlp_json.traces(self.gpa, self.service, self.records[0..n]),
                .logs => otlp_json.logs(self.gpa, self.service, self.records[0..n]),
            };
            self.body = encoded catch {
                self.batch_ok = false;
                self.failed(signal, .export_error, n, "transport error");
                self.releaseSignal(signal);
                continue;
            };
            self.request.signal = signal;
            self.request.body = self.body;
            self.request.cancel = .{};
            self.clock.sleep(&self.deadline, ns(self.config.export_timeout));
            self.sender.start(self.sender.ctx, &self.request);
            return;
        }
        self.batchDone();
    }

    fn releaseSignal(self: *Exporter, signal: Signal) void {
        for (self.batch[0..self.batch_len]) |*item| if (item.signal == signal) item.rec.destroy(self.gpa);
        if (self.body.len != 0) self.gpa.free(self.body);
        self.body = &.{};
        self.in_flight = 0;
    }

    fn signalDone(self: *Exporter) void {
        self.releaseSignal(self.request.signal);
        self.cursor += 1;
        self.sendNext();
    }

    fn onComplete(task: *core.Task) void {
        const request: *Request = @fieldParentPtr("task", task);
        const self: *Exporter = @fieldParentPtr("request", request);
        if (self.phase != .exporting or self.in_flight == 0) return;
        self.clock.cancel(&self.deadline);
        const signal = request.signal;
        switch (request.outcome) {
            .ok => self.succeeded(self.in_flight),
            .http => |e| {
                self.batch_ok = false;
                var buf: [64]u8 = undefined;
                const text = std.fmt.bufPrint(&buf, "{f}", .{e}) catch unreachable;
                self.failed(signal, .export_error, self.in_flight, text);
            },
            .transport => {
                self.batch_ok = false;
                self.failed(signal, .export_error, self.in_flight, "transport error");
            },
        }
        self.signalDone();
    }

    fn onDeadline(task: *core.Task) void {
        const timer: *core.Clock.Timer = @fieldParentPtr("task", task);
        const self: *Exporter = @fieldParentPtr("deadline", timer);
        if (self.phase != .exporting or self.in_flight == 0) return;
        self.abandonRequest();
        self.batch_ok = false;
        var g: [32]u8 = undefined;
        var buf: [64]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, "no response within {s}s", .{ocaml_fmt.formatG(&g, self.config.export_timeout, 6)}) catch unreachable;
        self.failed(self.request.signal, .deadline, self.in_flight, text);
        self.signalDone();
    }

    /// Cancels the request in flight; its completion is ignored.
    fn abandonRequest(self: *Exporter) void {
        self.request.cancel.cancel();
        self.queue.withdraw(&self.request.task);
        self.clock.cancel(&self.deadline);
    }

    fn batchDone(self: *Exporter) void {
        self.batch_len = 0;
        if (self.flushing) return self.takeBatch();
        if (!self.batch_ok and !self.stopping) {
            self.phase = .backoff;
            self.clock.sleep(&self.timer, ns(self.config.flush_interval));
            return;
        }
        self.top();
    }

    fn onTimer(task: *core.Task) void {
        const timer: *core.Clock.Timer = @fieldParentPtr("task", task);
        const self: *Exporter = @fieldParentPtr("timer", timer);
        switch (self.phase) {
            .waiting => {
                self.queue.withdraw(&self.wake_task);
                if (self.stopping) return self.workerStopped();
                self.takeBatch();
            },
            .backoff => self.top(),
            .exporting, .stopped => {},
        }
    }

    fn onWake(task: *core.Task) void {
        const self: *Exporter = @fieldParentPtr("wake_task", task);
        if (self.phase != .waiting or self.stopping) return;
        self.clock.cancel(&self.timer);
        self.takeBatch();
    }

    // ----------------------------------------------------------- shutdown

    /// Stops the worker and flushes pending records for at most
    /// `shutdown_timeout`; the rest are dropped. `on_stopped` runs from the
    /// run queue once the exporter is closed.
    pub fn stop(self: *Exporter, on_stopped: ?*const fn (*Exporter) void) void {
        if (self.stopping) return;
        self.stopping = true;
        self.on_stopped = on_stopped;
        self.queue.post(&self.stop_task);
    }

    fn onStop(task: *core.Task) void {
        const self: *Exporter = @fieldParentPtr("stop_task", task);
        if (self.config.shutdown_timeout <= 0) {
            // No time to flush: the batch in flight is lost.
            if (self.phase == .exporting) self.dropInFlight();
            return self.finishShutdown();
        }
        self.clock.sleep(&self.shutdown_timer, ns(self.config.shutdown_timeout));
        switch (self.phase) {
            .waiting, .backoff => {
                self.clock.cancel(&self.timer);
                self.queue.withdraw(&self.wake_task);
                self.workerStopped();
            },
            // Finishes its batch first, then reaches `top`.
            .exporting, .stopped => {},
        }
    }

    fn workerStopped(self: *Exporter) void {
        if (self.flushing or self.phase == .stopped) return;
        self.flushing = true;
        self.takeBatch();
    }

    fn onShutdownDeadline(task: *core.Task) void {
        const timer: *core.Clock.Timer = @fieldParentPtr("task", task);
        const self: *Exporter = @fieldParentPtr("shutdown_timer", timer);
        if (self.phase == .exporting) self.dropInFlight();
        self.finishShutdown();
    }

    /// Cancellation of the batch in flight at the shutdown deadline: its
    /// records are dropped with reason `deadline` and are not a failure.
    fn dropInFlight(self: *Exporter) void {
        if (self.in_flight != 0) {
            self.abandonRequest();
            self.drop(self.request.signal, .deadline, self.in_flight);
            self.releaseSignal(self.request.signal);
            self.cursor += 1;
        }
        // Records of the batch not yet sent are still pending.
        while (self.cursor < 2) : (self.cursor += 1) {
            const signal: Signal = if (self.cursor == 0) .traces else .logs;
            var n: usize = 0;
            for (self.batch[0..self.batch_len]) |item| n += @intFromBool(item.signal == signal);
            self.drop(signal, .deadline, n);
            self.releaseSignal(signal);
        }
        self.batch_len = 0;
    }

    fn finishShutdown(self: *Exporter) void {
        self.clock.cancel(&self.shutdown_timer);
        self.clock.cancel(&self.timer);
        self.clock.cancel(&self.deadline);
        self.queue.withdraw(&self.wake_task);
        self.closed = true;
        while (self.buffer.takeOne()) |item| {
            self.drop(item.signal, .deadline, 1);
            item.rec.destroy(self.gpa);
        }
        self.updateDepth();
        self.phase = .stopped;
        if (self.on_stopped) |cb| cb(self);
    }
};

/// The production `Sender`: `Otlp_http.send` to a loopback collector on a
/// libuv loop.
pub const OtlpSender = struct {
    gpa: Allocator,
    loop: *@import("uv_c").uv_loop_t,
    endpoint: @import("otlp_config.zig").Endpoint,
    headers: []const @import("otlp_config.zig").Header,
    send: otlp_http.Send = .{ .on_done = onDone, .cancel = undefined },
    request: ?*Request = null,

    pub fn sender(self: *OtlpSender) Sender {
        return .{ .ctx = self, .start = startFn };
    }

    fn startFn(ctx: *anyopaque, request: *Request) void {
        const self: *OtlpSender = @ptrCast(@alignCast(ctx));
        self.request = request;
        self.send = .{ .on_done = onDone, .cancel = &request.cancel };
        otlp_http.start(self.gpa, self.loop, self.endpoint, self.headers, request.signal, request.body, &self.send) catch |e| switch (e) {
            error.Canceled => {},
            error.OutOfMemory, error.Uv => request.complete(.transport),
        };
    }

    fn onDone(send: *otlp_http.Send, outcome: Result(void, otlp_http.Error)) void {
        const self: *OtlpSender = @fieldParentPtr("send", send);
        const request = self.request orelse return;
        self.request = null;
        request.complete(switch (outcome) {
            .ok => .ok,
            .err => |e| .{ .http = e },
        });
    }
};

// PORT STATUS
// source: lib/observability/export/exporter.ml (+ .mli)
// status: complete
// divergences: `run ~clock … f` → `Exporter.start` + `stop(on_stopped)` +
//   `destroy` (no body callback; the raising-body path that skips the
//   flush has no counterpart); the worker fiber is a run-queue state
//   machine; `send` → `Sender` completing a `Request` (Eio.Time.Timeout →
//   a deadline timer that fires `Request.cancel`); `Logs` source →
//   `Log` sink (default: logger scope "lns.telemetry"); `now_unix_ns` →
//   `WallClock`; `observer` → `Source.observer()`; records are owned
//   copies of entries (an allocation failure drops with `queue_full`);
//   records of a batch still unsent at the shutdown deadline are counted
//   as `deadline` drops (OCaml loses them uncounted).
