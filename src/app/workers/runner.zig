//! A worker's runner thread (ADR-0008): connects its source, batches what
//! it receives into the tenant outbox, acknowledges only stored messages,
//! and reconnects with backoff.
//!
//! The thread owns the source. Other threads read the runner's status
//! through `snapshot` and stop it with `stop`.

const std = @import("std");
const functions = @import("functions");

const db_mod = @import("../../lib/db.zig");
const time_mod = @import("../../lib/time.zig");
const logger_mod = @import("../../lib/logger.zig");
const outbox = @import("../repository/impl/outbox_repository.zig");
const functions_repo = @import("../repository/impl/functions_repository.zig");
const relay_mod = @import("../outbox/relay.zig");
const source_mod = @import("source.zig");

const Db = db_mod.Db;
const Spec = functions.worker.Spec;

/// The outbox event type and invocation trigger of worker batches.
pub const trigger_name = "worker";

pub const State = enum { connecting, running, throttled, backoff, stopped };

pub const Options = struct {
    /// Longest a blocking call waits before the runner checks for a stop.
    poll_ms: u32 = 250,
    backoff_base_ms: u32 = 1_000,
    backoff_max_ms: u32 = 60_000,
    /// How often the outbox is counted for backpressure.
    pending_check_ms: u32 = 500,
    /// Flush a batch holding unacknowledged messages once the source is
    /// quiet this long. Brokers stop sending when too many messages await
    /// acknowledgement (mosquitto: 20), so waiting for `max_wait_ms` would
    /// only stall the stream.
    idle_flush_ms: u32 = 20,
};

/// What a runner writes to. All borrowed; they outlive the runner.
pub const Deps = struct {
    control: *Db,
    /// The tenant's database, holding its outbox.
    db: *Db,
    relay: *relay_mod.Relay,
    factory: source_mod.Factory,
};

/// A copy of a runner's status.
pub const Snapshot = struct {
    state: State,
    since_ms: i64,
    received: u64,
    batches: u64,
    dropped: u64,
    reconnects: u64,
    pending: usize,
    last_message_at_ms: ?i64,
    error_buffer: [max_error_bytes]u8 = undefined,
    error_len: usize = 0,

    pub fn lastError(self: *const Snapshot) ?[]const u8 {
        return if (self.error_len == 0) null else self.error_buffer[0..self.error_len];
    }
};

const max_error_bytes = 200;

pub const Runner = struct {
    allocator: std.mem.Allocator,
    tenant_id: []u8,
    name: []u8,
    revision: i64,
    spec: Spec,
    deps: Deps,
    options: Options,
    thread: ?std.Thread = null,
    stopping: std.atomic.Value(bool) = .init(false),
    mutex: std.atomic.Mutex = .unlocked,
    /// Guarded by `mutex`.
    status: Snapshot,

    /// Parse the spec and prepare a runner; `start` runs it.
    pub fn create(allocator: std.mem.Allocator, tenant_id: []const u8, name: []const u8, revision: i64, spec_json: []const u8, deps: Deps, options: Options) !*Runner {
        const self = try allocator.create(Runner);
        errdefer allocator.destroy(self);
        var spec = try functions.worker.parse(allocator, spec_json);
        errdefer spec.deinit();
        const owned_tenant = try allocator.dupe(u8, tenant_id);
        errdefer allocator.free(owned_tenant);
        const owned_name = try allocator.dupe(u8, name);
        self.* = .{
            .allocator = allocator,
            .tenant_id = owned_tenant,
            .name = owned_name,
            .revision = revision,
            .spec = spec,
            .deps = deps,
            .options = options,
            .status = .{ .state = .connecting, .since_ms = time_mod.milliTimestamp(), .received = 0, .batches = 0, .dropped = 0, .reconnects = 0, .pending = 0, .last_message_at_ms = null },
        };
        return self;
    }

    pub fn start(self: *Runner) !void {
        self.thread = try std.Thread.spawn(.{}, main, .{self});
    }

    /// Ask the thread to stop and wait for it. The batch in progress is
    /// stored first. Waits at most one poll interval, or one connect attempt.
    pub fn stop(self: *Runner) void {
        self.stopping.store(true, .release);
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }

    pub fn destroy(self: *Runner) void {
        self.stop();
        self.spec.deinit();
        self.allocator.free(self.tenant_id);
        self.allocator.free(self.name);
        self.allocator.destroy(self);
    }

    pub fn snapshot(self: *Runner) Snapshot {
        self.lock();
        defer self.mutex.unlock();
        return self.status;
    }

    fn lock(self: *Runner) void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
    }

    fn stopRequested(self: *Runner) bool {
        return self.stopping.load(.acquire);
    }

    fn setState(self: *Runner, state: State) void {
        self.lock();
        defer self.mutex.unlock();
        if (self.status.state == state) return;
        self.status.state = state;
        self.status.since_ms = time_mod.milliTimestamp();
    }

    fn setError(self: *Runner, message: ?[]const u8) void {
        self.lock();
        defer self.mutex.unlock();
        const text = message orelse "";
        const len = @min(text.len, max_error_bytes);
        @memcpy(self.status.error_buffer[0..len], text[0..len]);
        self.status.error_len = len;
    }

    fn count(self: *Runner, comptime field: []const u8, amount: u64) void {
        self.lock();
        defer self.mutex.unlock();
        @field(self.status, field) += amount;
    }

    // --- thread -------------------------------------------------------------

    fn main(self: *Runner) void {
        var failures: u32 = 0;
        while (!self.stopRequested()) {
            self.setState(.connecting);
            self.session(&failures) catch |err| {
                self.setError(@errorName(err));
                if (self.stopRequested()) break;
                const delay = self.backoffMs(failures);
                failures +|= 1;
                self.count("reconnects", 1);
                logger_mod.warn("workers", "session_failed", "worker source failed; reconnecting after a delay", .{
                    .tenant_id = self.tenant_id,
                    .worker = self.name,
                    .error_name = @errorName(err),
                    .retry_in_ms = delay,
                });
                self.setState(.backoff);
                self.sleep(delay);
                continue;
            };
        }
        self.setState(.stopped);
    }

    fn backoffMs(self: *Runner, failures: u32) u32 {
        const shift: u5 = @intCast(@min(failures, 16));
        const base: u64 = self.options.backoff_base_ms;
        const delay = @min(base << shift, self.options.backoff_max_ms);
        // Up to 20% jitter so workers on one broker do not reconnect together.
        var jitter_bytes: [4]u8 = undefined;
        std.c.arc4random_buf(&jitter_bytes, jitter_bytes.len);
        const jitter = std.mem.readInt(u32, &jitter_bytes, .little) % (@as(u32, @intCast(delay)) / 5 + 1);
        return @as(u32, @intCast(delay)) + jitter;
    }

    /// Sleep in slices of at most `poll_ms` so a stop is noticed.
    fn sleep(self: *Runner, ms: u32) void {
        var remaining = ms;
        while (remaining > 0 and !self.stopRequested()) {
            const slice = @min(remaining, self.options.poll_ms);
            sleepMs(slice);
            remaining -= slice;
        }
    }

    /// One connection: returns when a stop is requested, or with the error
    /// that ended it.
    fn session(self: *Runner, failures: *u32) !void {
        const source = try self.deps.factory.create(self.deps.factory.context, self.allocator, .{
            .tenant_id = self.tenant_id,
            .worker = self.name,
            .spec = &self.spec,
        });
        defer source.destroy();
        try source.connect();
        failures.* = 0;
        self.setError(null);
        self.setState(.running);
        logger_mod.info("workers", "connected", "worker source connected", .{ .tenant_id = self.tenant_id, .worker = self.name, .source = self.spec.source.typeName() });

        var batch = Batch{};
        defer batch.deinit(self.allocator);
        // Store what was received before stopping; the source is still
        // connected, so the acknowledgements go out too.
        errdefer if (batch.count > 0) self.flush(source, &batch) catch {};
        var next_check_ms: i64 = 0;
        var throttled = false;
        while (!self.stopRequested()) {
            var now = monotonicMs();
            if (now >= next_check_ms) {
                const pending = try outbox.Repository.init(self.deps.db).queueDepthFor(self.tenant_id, trigger_name, self.name);
                next_check_ms = now + self.options.pending_check_ms;
                throttled = pending >= self.spec.max_pending_batches;
                self.lock();
                self.status.pending = pending;
                self.mutex.unlock();
                self.setState(if (throttled) .throttled else .running);
            }
            if (batch.count > 0 and now >= batch.deadline_ms) try self.flush(source, &batch);
            if (throttled) {
                try source.keepalive();
                self.sleep(@min(self.options.poll_ms, self.options.pending_check_ms));
                continue;
            }
            const awaiting_ack = batch.tokens.items.len > 0;
            const wait_limit = if (awaiting_ack) @min(self.options.idle_flush_ms, self.options.poll_ms) else self.options.poll_ms;
            const timeout: u32 = if (batch.count == 0) self.options.poll_ms else @intCast(std.math.clamp(batch.deadline_ms - now, 0, wait_limit));
            const message = (try source.next(timeout)) orelse {
                if (awaiting_ack) try self.flush(source, &batch);
                continue;
            };
            now = monotonicMs();
            self.lock();
            self.status.received += 1;
            self.status.last_message_at_ms = time_mod.milliTimestamp();
            self.mutex.unlock();
            try self.accept(source, &batch, message, now);
        }
        if (batch.count > 0) try self.flush(source, &batch);
    }

    fn accept(self: *Runner, source: source_mod.Source, batch: *Batch, message: source_mod.Message, now_ms: i64) !void {
        const limits = self.spec.batch;
        var encoded: std.Io.Writer.Allocating = .init(self.allocator);
        defer encoded.deinit();
        try encodeMessage(&encoded.writer, message, time_mod.milliTimestamp());
        const item = encoded.written();
        if (item.len > limits.max_bytes) {
            // It could never be delivered; holding it would block the source.
            self.count("dropped", 1);
            logger_mod.err("workers", "message_dropped", "a message is larger than the worker's batch.max_bytes and was dropped", .{
                .tenant_id = self.tenant_id,
                .worker = self.name,
                .topic = message.topic,
                .bytes = item.len,
                .max_bytes = limits.max_bytes,
            });
            if (message.ack_token) |token| try source.ack(token);
            return;
        }
        if (batch.count > 0 and batch.json.items.len + 1 + item.len > limits.max_bytes) try self.flush(source, batch);
        try batch.add(self.allocator, item, message.ack_token, now_ms + limits.max_wait_ms);
        if (batch.count >= limits.max_messages or batch.json.items.len >= limits.max_bytes) try self.flush(source, batch);
    }

    /// Commit the batch as one outbox event, then acknowledge its messages.
    /// A crash in between redelivers them: at least once.
    fn flush(self: *Runner, source: source_mod.Source, batch: *Batch) !void {
        const allocator = self.allocator;
        const version = (try functions_repo.Repository.init(self.deps.control).activeVersion(self.tenant_id, self.spec.function)) orelse
            return error.FunctionNotFound;
        var event: std.Io.Writer.Allocating = .init(allocator);
        defer event.deinit();
        try event.writer.writeAll("{\"worker\":");
        try std.json.Stringify.value(self.name, .{}, &event.writer);
        try event.writer.writeAll(",\"messages\":[");
        try event.writer.writeAll(batch.json.items);
        try event.writer.writeAll("]}");
        // Each batch starts its own trace (ADR-0012 Traces).
        const trace_id = functions.trace.newTraceId();
        const payload = try functions.envelope.encode(allocator, version, trigger_name, event.written(), .{ .trace_id = &trace_id });
        defer allocator.free(payload);
        const destination = try std.fmt.allocPrint(allocator, "{s}{s}", .{ functions.manifest.function_destination_prefix, self.spec.function });
        defer allocator.free(destination);
        var random: [16]u8 = undefined;
        std.c.arc4random_buf(&random, random.len);
        const event_id = try std.fmt.allocPrint(allocator, "worker:{s}:{s}", .{ self.name, std.fmt.bytesToHex(random, .lower) });
        defer allocator.free(event_id);
        const now = time_mod.milliTimestamp();
        {
            var transaction = try self.deps.db.beginTransaction();
            errdefer transaction.rollback();
            try outbox.enqueueInTransaction(transaction.db(), .{
                .tenant_id = self.tenant_id,
                .event_id = event_id,
                .destination = destination,
                .event_type = trigger_name,
                .aggregate_id = self.name,
                .payload = payload,
                .available_at_ms = now,
                .created_at_ms = now,
            });
            try transaction.commit();
        }
        self.deps.relay.wake();
        self.count("batches", 1);
        const tokens = batch.tokens.items;
        batch.reset();
        for (tokens) |token| try source.ack(token);
        batch.tokens.clearRetainingCapacity();
    }
};

/// Messages encoded as JSON array items, with what acknowledges them.
const Batch = struct {
    json: std.ArrayList(u8) = .empty,
    tokens: std.ArrayList(u64) = .empty,
    count: u32 = 0,
    deadline_ms: i64 = 0,

    fn add(self: *Batch, allocator: std.mem.Allocator, item: []const u8, token: ?u64, deadline_ms: i64) !void {
        if (token) |value| try self.tokens.append(allocator, value);
        errdefer if (token != null) {
            _ = self.tokens.pop();
        };
        if (self.count > 0) try self.json.append(allocator, ',');
        try self.json.appendSlice(allocator, item);
        if (self.count == 0) self.deadline_ms = deadline_ms;
        self.count += 1;
    }

    /// Forget the messages; `tokens` is kept for the caller to acknowledge.
    fn reset(self: *Batch) void {
        self.json.clearRetainingCapacity();
        self.count = 0;
    }

    fn deinit(self: *Batch, allocator: std.mem.Allocator) void {
        self.json.deinit(allocator);
        self.tokens.deinit(allocator);
    }
};

/// One message as the function sees it. Payloads that are not UTF-8 are
/// base64.
pub fn encodeMessage(w: *std.Io.Writer, message: source_mod.Message, received_at_ms: i64) !void {
    try w.writeAll("{\"topic\":");
    try std.json.Stringify.value(message.topic, .{}, w);
    try w.writeAll(",\"payload\":");
    if (std.unicode.utf8ValidateSlice(message.payload)) {
        try std.json.Stringify.value(message.payload, .{}, w);
        try w.writeAll(",\"encoding\":\"utf8\"");
    } else {
        try w.writeByte('"');
        try std.base64.standard.Encoder.encodeWriter(w, message.payload);
        try w.writeAll("\",\"encoding\":\"base64\"");
    }
    try w.print(",\"qos\":{d},\"retained\":{},\"receivedAtMs\":{d}", .{ message.qos, message.retained, received_at_ms });
    if (message.scheduled_at_ms) |scheduled| try w.print(",\"scheduledAtMs\":{d}", .{scheduled});
    try w.writeByte('}');
}

fn monotonicMs() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * std.time.ms_per_s + @divFloor(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

fn sleepMs(ms: u32) void {
    var request: std.c.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast(@as(u64, ms % 1000) * std.time.ns_per_ms) };
    _ = std.c.nanosleep(&request, null);
}

test "messages encode as UTF-8 text or base64" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try encodeMessage(&out.writer, .{ .topic = "a/b", .payload = "{\"t\":1}", .qos = 1 }, 5);
    try std.testing.expectEqualStrings("{\"topic\":\"a/b\",\"payload\":\"{\\\"t\\\":1}\",\"encoding\":\"utf8\",\"qos\":1,\"retained\":false,\"receivedAtMs\":5}", out.written());
    out.clearRetainingCapacity();
    try encodeMessage(&out.writer, .{ .topic = "bin", .payload = "\xff\x00", .retained = true }, 6);
    try std.testing.expectEqualStrings("{\"topic\":\"bin\",\"payload\":\"/wA=\",\"encoding\":\"base64\",\"qos\":0,\"retained\":true,\"receivedAtMs\":6}", out.written());
    out.clearRetainingCapacity();
    try encodeMessage(&out.writer, .{ .topic = "@hourly", .payload = "", .scheduled_at_ms = 3_600_000 }, 3_600_004);
    try std.testing.expectEqualStrings("{\"topic\":\"@hourly\",\"payload\":\"\",\"encoding\":\"utf8\",\"qos\":0,\"retained\":false,\"receivedAtMs\":3600004,\"scheduledAtMs\":3600000}", out.written());
}
