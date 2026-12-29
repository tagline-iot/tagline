const builtin = @import("builtin");
const std = @import("std");
const os = @import("os").process;

const app_mod = @import("../../app.zig");
const db_mod = @import("../../lib/db.zig");
const dbstore_mod = @import("../../lib/db/dbstore.zig");
const time_mod = @import("../../lib/time.zig");
const fs = @import("os").fs;
const uv_mod = @import("uv");
const outbox = @import("../repository/impl/outbox_repository.zig");
const relay_mod = @import("relay.zig");
const transport_mod = @import("transport.zig");

pub const Config = struct {
    duration_ms: u64 = 2_000,
    warmup_ms: u64 = 200,
    tenants: usize = 4,
    writers: usize = 4,
    batch_size: usize = 25,
    enqueue_rate: usize = 200,
    payload_bytes: usize = 128,
    queue_limit: usize = 1_000,
    output_path: ?[]const u8 = null,
};

const Metrics = struct {
    generated: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    writer_errors: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    busy_errors: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    commit_ns: []u64,
    commit_index: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
    enqueue_ns: []std.atomic.Value(u64),
    generated_by_tenant: []std.atomic.Value(u64),
    delivered_by_tenant: []std.atomic.Value(u64),
    latency_ns: []u64,
    latency_index: std.atomic.Value(usize) = std.atomic.Value(usize).init(0),
};

const WriterContext = struct {
    allocator: std.mem.Allocator,
    path: []const u8,
    writer: usize,
    events: usize,
    tenants: usize,
    payload: []const u8,
    relays: []relay_mod.Relay,
    metrics: *Metrics,
    events_per_writer: usize,
    measurement_start_ns: u64,
    enqueue_rate: usize,
    failure_point: ?WriterFailurePoint = null,
};

const WriterFailurePoint = enum {
    before_begin,
    before_step,
    before_commit,
};

const Publisher = struct {
    metrics: *Metrics,
    tenants: usize,
    events_per_writer: usize,

    fn transport(self: *Publisher) transport_mod.Transport {
        return .{ .context = self, .publish_fn = publish };
    }

    fn publish(context: *anyopaque, event: outbox.Event) transport_mod.PublishResult {
        const self: *Publisher = @ptrCast(@alignCast(context));
        if (tenantFromAggregate(event.aggregate_id, self.tenants)) |tenant| {
            _ = self.metrics.delivered_by_tenant[tenant].fetchAdd(1, .release);
        }
        if ((eventIndex(event.event_id, self.events_per_writer) catch null)) |event_index| {
            const enqueued = self.metrics.enqueue_ns[event_index].load(.acquire);
            _ = recordSample(self.metrics.latency_ns, &self.metrics.latency_index, if (enqueued == 0) 0 else time_mod.monotonicNs() - enqueued);
        }
        return .acknowledged;
    }
};

/// Removes one of the benchmark's database files from /tmp. A file SQLite
/// never created (no `-wal` or `-shm`) is fine; any other failure leaves
/// it behind, so it is reported for the operator to remove.
fn removeDatabaseFile(path: []const u8) void {
    fs.unlink(path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.debug.print("warning: cannot remove {s}: {s}\n", .{ path, @errorName(err) }),
    };
}

fn tenantFromAggregate(aggregate: []const u8, tenants: usize) ?usize {
    if (tenants == 0 or !std.mem.startsWith(u8, aggregate, "tenant-")) return null;
    var parts = std.mem.splitScalar(u8, aggregate[7..], '-');
    const tenant = std.fmt.parseInt(usize, parts.next() orelse return null, 10) catch return null;
    if (!std.mem.eql(u8, parts.next() orelse return null, "event")) return null;
    _ = std.fmt.parseInt(usize, parts.next() orelse return null, 10) catch return null;
    if (parts.next() != null or tenant >= tenants) return null;
    return tenant;
}

fn waitUntil(deadline_ns: u64) void {
    while (true) {
        const now = time_mod.monotonicNs();
        if (now >= deadline_ns) return;
        const remaining = deadline_ns - now;
        time_mod.sleepNs(@min(remaining, 100 * std.time.ns_per_us));
    }
}

fn scheduledOffsetNs(event_index: usize, enqueue_rate: usize) u64 {
    return checkedScheduledOffsetNs(event_index, enqueue_rate) catch 0;
}

fn checkedScheduledOffsetNs(event_index: usize, enqueue_rate: usize) !u64 {
    if (enqueue_rate == 0) return error.InvalidArgument;
    const numerator = std.math.mul(u64, @as(u64, @intCast(event_index)), std.time.ns_per_s) catch return error.ArithmeticOverflow;
    return numerator / @as(u64, @intCast(enqueue_rate));
}

fn checkedDurationNs(milliseconds: u64) !u64 {
    return std.math.mul(u64, milliseconds, std.time.ns_per_ms) catch error.ArithmeticOverflow;
}

fn checkedDeadline(start_ns: u64, duration_ns: u64) !u64 {
    return std.math.add(u64, start_ns, duration_ns) catch error.ArithmeticOverflow;
}

fn checkedEventIndex(writer: usize, events_per_writer: usize, event_number: usize) !usize {
    const offset = try std.math.mul(usize, writer, events_per_writer);
    return try std.math.add(usize, offset, event_number);
}

fn eventIndex(event_id: []const u8, events_per_writer: usize) !?usize {
    if (!std.mem.startsWith(u8, event_id, "bench-")) return null;
    var parts = std.mem.splitScalar(u8, event_id[6..], '-');
    const writer = std.fmt.parseInt(usize, parts.next() orelse return null, 10) catch return null;
    const number = std.fmt.parseInt(usize, parts.next() orelse return null, 10) catch return null;
    if (parts.next() != null) return null;
    const offset = try std.math.mul(usize, writer, events_per_writer);
    return try std.math.add(usize, offset, number);
}

fn recordSample(samples: []u64, index: *std.atomic.Value(usize), value: u64) bool {
    while (true) {
        const current = index.load(.acquire);
        if (current >= samples.len) return false;
        if (index.cmpxchgWeak(current, current + 1, .acq_rel, .acquire) == null) {
            samples[current] = value;
            return true;
        }
    }
}

fn bindEvent(statement: db_mod.Statement, tenant_id: []const u8, event_id: []const u8, aggregate_id: []const u8, payload: []const u8, created_at_ms: i64) !void {
    try statement.bindText(1, tenant_id);
    try statement.bindText(2, event_id);
    try statement.bindText(3, aggregate_id);
    try statement.bindText(4, payload);
    try statement.bindInt64(5, created_at_ms);
    try statement.bindInt64(6, created_at_ms);
}

fn recordWriterFailure(metrics: *Metrics, err: anyerror) void {
    _ = metrics.writer_errors.fetchAdd(1, .release);
    if (err == error.SqliteBeginFailed) _ = metrics.busy_errors.fetchAdd(1, .release);
}

pub fn percentile(samples: []u64, fraction: f64) !u64 {
    if (samples.len == 0 or fraction <= 0 or fraction > 1) return error.InsufficientSamples;
    std.sort.heap(u64, samples, {}, std.sort.asc(u64));
    const index = @min(samples.len - 1, @as(usize, @intFromFloat(@ceil(fraction * @as(f64, @floatFromInt(samples.len))) - 1.0)));
    return samples[index];
}

fn parsePositive(value: []const u8, option: []const u8) !usize {
    const parsed = std.fmt.parseInt(usize, value, 10) catch return error.InvalidArgument;
    if (parsed == 0) {
        std.debug.print("{s} must be positive\n", .{option});
        return error.InvalidArgument;
    }
    return parsed;
}

fn parseArgs(args_value: std.process.Args) !Config {
    var config = Config{};
    var args = std.process.Args.Iterator.init(args_value);
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help")) {
            std.debug.print("usage: outbox-benchmark [--duration-ms N] [--warmup-ms N] [--tenants N] [--writers N] [--batch-size N] [--enqueue-rate N] [--payload-bytes N] [--queue-limit N] [--output PATH]\n", .{});
            std.process.exit(0);
        }
        const value = if (std.mem.indexOfScalar(u8, arg, '=')) |equal| arg[equal + 1 ..] else args.next() orelse return error.InvalidArgument;
        const name = if (std.mem.indexOfScalar(u8, arg, '=')) |equal| arg[0..equal] else arg;
        if (std.mem.eql(u8, name, "--output")) config.output_path = value else if (std.mem.eql(u8, name, "--duration-ms")) config.duration_ms = try parsePositive(value, name) else if (std.mem.eql(u8, name, "--warmup-ms")) config.warmup_ms = try parsePositive(value, name) else if (std.mem.eql(u8, name, "--tenants")) config.tenants = try parsePositive(value, name) else if (std.mem.eql(u8, name, "--writers")) config.writers = try parsePositive(value, name) else if (std.mem.eql(u8, name, "--batch-size")) config.batch_size = try parsePositive(value, name) else if (std.mem.eql(u8, name, "--enqueue-rate")) config.enqueue_rate = try parsePositive(value, name) else if (std.mem.eql(u8, name, "--payload-bytes")) config.payload_bytes = try parsePositive(value, name) else if (std.mem.eql(u8, name, "--queue-limit")) config.queue_limit = try parsePositive(value, name) else return error.InvalidArgument;
    }
    if (config.batch_size > outbox.max_batch_size) return error.InvalidArgument;
    return config;
}

fn writerMain(context: WriterContext) void {
    writerMainWithFailure(context, context.failure_point);
}

fn writerMainWithFailure(context: WriterContext, failure_point: ?WriterFailurePoint) void {
    const database = dbstore_mod.create(context.allocator, context.path) catch {
        _ = context.metrics.writer_errors.fetchAdd(1, .release);
        return;
    };
    defer database.destroy();
    database.exec("PRAGMA journal_mode = WAL; PRAGMA synchronous = FULL;") catch {
        _ = context.metrics.writer_errors.fetchAdd(1, .release);
        return;
    };
    for (0..context.events) |event_number| {
        const event_index = checkedEventIndex(context.writer, context.events_per_writer, event_number) catch {
            recordWriterFailure(context.metrics, error.ArithmeticOverflow);
            break;
        };
        const offset = checkedScheduledOffsetNs(event_index, context.enqueue_rate) catch {
            recordWriterFailure(context.metrics, error.ArithmeticOverflow);
            break;
        };
        const deadline = checkedDeadline(context.measurement_start_ns, offset) catch {
            recordWriterFailure(context.metrics, error.ArithmeticOverflow);
            break;
        };
        waitUntil(deadline);
        const tenant = (context.writer + event_number) % context.tenants;
        var event_id: [96]u8 = undefined;
        var aggregate: [96]u8 = undefined;
        const event_id_text = std.fmt.bufPrint(&event_id, "bench-{d}-{d}", .{ context.writer, event_number }) catch break;
        const aggregate_text = std.fmt.bufPrint(&aggregate, "tenant-{d}-event-{d}", .{ tenant, event_number }) catch break;
        const started = time_mod.monotonicNs();
        context.metrics.enqueue_ns[event_index].store(started, .release);
        var transaction = database.beginTransaction() catch |err| {
            recordWriterFailure(context.metrics, err);
            continue;
        };
        var committed = false;
        defer if (!committed) transaction.rollback();
        if (failure_point == .before_begin) {
            recordWriterFailure(context.metrics, error.SqliteBeginFailed);
            continue;
        }
        const statement = transaction.db().prepare("INSERT INTO outbox(tenant_id, event_id, destination, event_type, aggregate_id, payload, available_at_ms, created_at_ms) VALUES(?, ?, 'bench', 'load', ?, ?, ?, ?);") catch {
            recordWriterFailure(context.metrics, error.SqlitePrepareFailed);
            continue;
        };
        defer statement.deinit();
        var tenant_text: [32]u8 = undefined;
        const tenant_id_text = std.fmt.bufPrint(&tenant_text, "tenant-{d}", .{tenant}) catch break;
        bindEvent(statement, tenant_id_text, event_id_text, aggregate_text, context.payload, time_mod.milliTimestamp()) catch |err| {
            recordWriterFailure(context.metrics, err);
            continue;
        };
        if (failure_point == .before_step) {
            recordWriterFailure(context.metrics, error.SqliteStepFailed);
            continue;
        }
        statement.expectDone() catch {
            recordWriterFailure(context.metrics, error.SqliteStepFailed);
            continue;
        };
        if (failure_point == .before_commit) {
            recordWriterFailure(context.metrics, error.SqliteBusy);
            continue;
        }
        transaction.commit() catch {
            recordWriterFailure(context.metrics, error.SqliteBusy);
            continue;
        };
        committed = true;
        _ = recordSample(context.metrics.commit_ns, &context.metrics.commit_index, time_mod.monotonicNs() - started);
        _ = context.metrics.generated.fetchAdd(1, .release);
        _ = context.metrics.generated_by_tenant[tenant].fetchAdd(1, .release);
        for (context.relays) |*relay| relay.wake();
    }
}

fn emitLine(io: std.Io, file: ?*std.Io.File, comptime format: []const u8, args: anytype) !void {
    var buffer: [1024]u8 = undefined;
    const line = try std.fmt.bufPrint(&buffer, format, args);
    std.debug.print("{s}", .{line});
    if (file) |output| try output.writeStreamingAll(io, line);
}

fn queuePeak(samples: []const usize) !usize {
    if (samples.len == 0) return error.InsufficientSamples;
    return std.mem.max(usize, samples);
}

fn reconcile(generated: u64, delivered: u64) !void {
    if (generated == 0) return error.NoWorkCompleted;
    if (generated != delivered) return error.DeliveryCountMismatch;
}

fn relayAcknowledgements(relays: []relay_mod.Relay) u64 {
    var total: u64 = 0;
    for (relays) |*relay| total += relay.metrics().acknowledgements;
    return total;
}

fn relayQueueRejections(relays: []relay_mod.Relay) u64 {
    var total: u64 = 0;
    for (relays) |*relay| total += relay.metrics().queue_limit_rejections;
    return total;
}

fn queueDepth(repository: outbox.Repository, tenants: usize) !usize {
    var total: usize = 0;
    for (0..tenants) |tenant| {
        var tenant_id: [32]u8 = undefined;
        const tenant_text = try std.fmt.bufPrint(&tenant_id, "tenant-{d}", .{tenant});
        total = try std.math.add(usize, total, try repository.queueDepth(tenant_text));
    }
    return total;
}

pub fn main(init: std.process.Init) !void {
    const config = try parseArgs(init.minimal.args);
    var gpa = std.heap.DebugAllocator(.{ .enable_memory_limit = true }){};
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();
    const requested_events = try std.math.mul(usize, config.duration_ms, config.enqueue_rate);
    const total_events = @max(@as(usize, 1), requested_events / 1_000);
    const rounded_events = try std.math.add(usize, total_events, config.writers - 1);
    const events_per_writer = @max(@as(usize, 1), rounded_events / config.writers);
    const event_capacity = try std.math.mul(usize, events_per_writer, config.writers);
    const payload = try allocator.alloc(u8, config.payload_bytes);
    defer allocator.free(payload);
    @memset(payload, 'x');

    const database_path = try std.fmt.allocPrint(allocator, "/tmp/tagline-outbox-benchmark-{d}-{d}.db", .{ os.pid(), time_mod.monotonicNs() });
    defer allocator.free(database_path);
    defer {
        removeDatabaseFile(database_path);
        var suffix: [128]u8 = undefined;
        for ([_][]const u8{ "-wal", "-shm" }) |ending| {
            const suffix_path = std.fmt.bufPrint(&suffix, "{s}{s}", .{ database_path, ending }) catch continue;
            removeDatabaseFile(suffix_path);
        }
    }
    var app = try app_mod.App.init(allocator, database_path);
    defer app.deinit();
    var loop = try uv_mod.Loop.default();
    var latency = try allocator.alloc(u64, event_capacity);
    defer allocator.free(latency);
    const commits = try allocator.alloc(u64, event_capacity);
    defer allocator.free(commits);
    const enqueue_ns = try allocator.alloc(std.atomic.Value(u64), event_capacity);
    defer allocator.free(enqueue_ns);
    for (enqueue_ns) |*timestamp| timestamp.* = std.atomic.Value(u64).init(0);
    const generated_by_tenant = try allocator.alloc(std.atomic.Value(u64), config.tenants);
    defer allocator.free(generated_by_tenant);
    for (generated_by_tenant) |*counter| counter.* = std.atomic.Value(u64).init(0);
    const delivered = try allocator.alloc(std.atomic.Value(u64), config.tenants);
    defer allocator.free(delivered);
    for (delivered) |*counter| counter.* = std.atomic.Value(u64).init(0);
    var metrics = Metrics{ .commit_ns = commits, .enqueue_ns = enqueue_ns, .generated_by_tenant = generated_by_tenant, .delivered_by_tenant = delivered, .latency_ns = latency };
    var publisher = Publisher{ .metrics = &metrics, .tenants = config.tenants, .events_per_writer = events_per_writer };
    var tenant_ids = try allocator.alloc([32]u8, config.tenants);
    defer allocator.free(tenant_ids);
    var relays = try allocator.alloc(relay_mod.Relay, config.tenants);
    defer allocator.free(relays);
    var relay_count: usize = 0;
    defer {
        for (relays[0..relay_count]) |*relay| relay.deinit();
    }
    for (0..config.tenants) |tenant| {
        const tenant_text = try std.fmt.bufPrint(&tenant_ids[tenant], "tenant-{d}", .{tenant});
        relays[tenant] = try relay_mod.Relay.init(allocator, loop, app.db(), publisher.transport(), .{ .tenant_id = tenant_text, .scan_interval_ms = 2, .batch_limit = config.batch_size, .lease_duration_ms = 30_000, .max_queue_depth = config.queue_limit });
        relay_count += 1;
    }
    for (relays) |*relay| {
        try relay.start();
        relay.wake();
    }
    const warmup_deadline = try checkedDeadline(time_mod.monotonicNs(), try checkedDurationNs(config.warmup_ms));
    while (time_mod.monotonicNs() < warmup_deadline) loop.run(.nowait);

    var writers = try allocator.alloc(std.Thread, config.writers);
    defer allocator.free(writers);
    var contexts = try allocator.alloc(WriterContext, config.writers);
    defer allocator.free(contexts);
    var writer_count: usize = 0;
    var writers_joined = false;
    defer if (!writers_joined) for (writers[0..writer_count]) |writer| writer.join();
    const measurement_start_ns = time_mod.monotonicNs();
    for (0..config.writers) |writer| {
        contexts[writer] = .{ .allocator = allocator, .path = database_path, .writer = writer, .events = events_per_writer, .tenants = config.tenants, .payload = payload, .relays = relays, .metrics = &metrics, .events_per_writer = events_per_writer, .measurement_start_ns = measurement_start_ns, .enqueue_rate = config.enqueue_rate };
        writers[writer] = try std.Thread.spawn(.{}, writerMain, .{contexts[writer]});
        writer_count += 1;
    }
    var queue_samples = std.ArrayList(usize).empty;
    defer queue_samples.deinit(allocator);
    var peak_memory: usize = 0;
    const measurement_duration_ns = try checkedDurationNs(config.duration_ms);
    const measurement_deadline = try checkedDeadline(measurement_start_ns, measurement_duration_ns);
    const measurement_start_generated = metrics.generated.load(.acquire);
    const measurement_start_delivered = relayAcknowledgements(relays);
    while (time_mod.monotonicNs() < measurement_deadline) {
        loop.run(.nowait);
        const depth = try queueDepth(outbox.Repository.init(app.db()), config.tenants);
        try queue_samples.append(allocator, depth);
        peak_memory = @max(peak_memory, gpa.total_requested_bytes);
    }
    const measurement_elapsed_ns = @max(@as(u64, 1), time_mod.monotonicNs() - measurement_start_ns);
    const measurement_end_generated = metrics.generated.load(.acquire);
    const measurement_end_delivered = relayAcknowledgements(relays);
    for (writers) |writer| writer.join();
    writers_joined = true;
    const drain_deadline = try checkedDeadline(time_mod.monotonicNs(), 5 * std.time.ns_per_s);
    while (metrics.generated.load(.acquire) > relayAcknowledgements(relays) and time_mod.monotonicNs() < drain_deadline) {
        loop.run(.nowait);
    }
    for (relays) |*relay| relay.stop();
    const generated = metrics.generated.load(.acquire);
    const delivered_total = relayAcknowledgements(relays);
    const queue_rejections = relayQueueRejections(relays);
    const queue_limit_total = try std.math.mul(usize, config.queue_limit, config.tenants);
    const delivered_count = metrics.latency_index.load(.acquire);
    const p50 = if (delivered_count > 0) try percentile(latency[0..delivered_count], 0.50) else 0;
    const p95 = if (delivered_count > 0) try percentile(latency[0..delivered_count], 0.95) else 0;
    const p99 = if (delivered_count > 0) try percentile(latency[0..delivered_count], 0.99) else 0;
    const commit_count = metrics.commit_index.load(.acquire);
    const commit_p50 = if (commit_count > 0) try percentile(commits[0..commit_count], 0.50) else 0;
    const commit_p95 = if (commit_count > 0) try percentile(commits[0..commit_count], 0.95) else 0;
    const commit_p99 = if (commit_count > 0) try percentile(commits[0..commit_count], 0.99) else 0;
    if (!(p50 <= p95 and p95 <= p99)) return error.PercentileOrdering;
    var output_file: ?std.Io.File = null;
    var output_io = std.Io.Threaded.init(allocator, .{});
    defer output_io.deinit();
    defer if (output_file) |*file| file.close(output_io.io());
    if (config.output_path) |path| output_file = if (std.fs.path.isAbsolute(path)) try std.Io.Dir.createFileAbsolute(output_io.io(), path, .{}) else try std.Io.Dir.cwd().createFile(output_io.io(), path, .{});
    try emitLine(output_io.io(), if (output_file) |*file| file else null, "benchmark=outbox compiler={s} os={s} arch={s} build={s}\n", .{ builtin.zig_version_string, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch), @tagName(builtin.mode) });
    try emitLine(output_io.io(), if (output_file) |*file| file else null, "workload=duration_ms:{d} warmup_ms:{d} warmup_scope:relay_only tenants:{d} writers:{d} batch_size:{d} enqueue_rate:{d} payload_bytes:{d} queue_limit:{d} generated:{d}\n", .{ config.duration_ms, config.warmup_ms, config.tenants, config.writers, config.batch_size, config.enqueue_rate, config.payload_bytes, config.queue_limit, generated });
    const peak_queue = try queuePeak(queue_samples.items);
    try emitLine(output_io.io(), if (output_file) |*file| file else null, "queue_depth_samples={d} queue_depth_peak={d} queue_limit_rejections={d} queue_bound={s} writer_errors={d} writer_busy_errors={d}\n", .{ queue_samples.items.len, peak_queue, queue_rejections, if (peak_queue <= queue_limit_total) "within_limit" else "pending_backlog_exceeded_admission_limit", metrics.writer_errors.load(.acquire), metrics.busy_errors.load(.acquire) });
    try emitLine(output_io.io(), if (output_file) |*file| file else null, "reconciliation={s} generated={d} delivered={d} pending_or_processing={d}\n", .{ if (generated == delivered_total) "complete" else "bounded_partial", generated, delivered_total, try queueDepth(outbox.Repository.init(app.db()), config.tenants) });
    try emitLine(output_io.io(), if (output_file) |*file| file else null, "measurement_elapsed_ms={d} measurement_generated={d} measurement_delivered={d} delivered={d} delivery_rate_per_sec={d:.2} latency_samples={d} latency_p50_ns={d} latency_p95_ns={d} latency_p99_ns={d} commit_samples={d} commit_p50_ns={d} commit_p95_ns={d} commit_p99_ns={d} peak_allocator_bytes={d} latency_percentiles={s} commit_percentiles={s}\n", .{ measurement_elapsed_ns / std.time.ns_per_ms, measurement_end_generated - measurement_start_generated, measurement_end_delivered - measurement_start_delivered, delivered_total, @as(f64, @floatFromInt(measurement_end_delivered - measurement_start_delivered)) * @as(f64, @floatFromInt(std.time.ns_per_s)) / @as(f64, @floatFromInt(measurement_elapsed_ns)), delivered_count, p50, p95, p99, commit_count, commit_p50, commit_p95, commit_p99, peak_memory, if (delivered_count > 0) "available" else "unavailable", if (commit_count > 0) "available" else "unavailable" });
    for (delivered, 0..) |*counter, tenant| try emitLine(output_io.io(), if (output_file) |*file| file else null, "tenant={d} generated={d} delivered={d} service_share={d:.4}\n", .{ tenant, generated_by_tenant[tenant].load(.acquire), counter.load(.acquire), if (generated == 0) 0 else @as(f64, @floatFromInt(counter.load(.acquire))) / @as(f64, @floatFromInt(generated)) });
    if (generated == 0) return error.NoWorkCompleted;
    try reconcile(generated, delivered_total);
    if (commit_count != generated) return error.CommitCountMismatch;
}

test "percentile rejects empty samples and preserves ordering" {
    var empty: [0]u64 = .{};
    try std.testing.expectError(error.InsufficientSamples, percentile(&empty, 0.5));
    var samples = [_]u64{ 90, 10, 50, 20, 100 };
    const p50 = try percentile(&samples, 0.5);
    const p95 = try percentile(&samples, 0.95);
    const p99 = try percentile(&samples, 0.99);
    try std.testing.expect(p50 <= p95);
    try std.testing.expect(p95 <= p99);
}

test "event index matches benchmark ids and rejects malformed ids" {
    try std.testing.expectEqual(@as(?usize, 2 * 10 + 3), try eventIndex("bench-2-3", 10));
    try std.testing.expectEqual(@as(?usize, null), try eventIndex("other-2-3", 10));
    try std.testing.expectEqual(@as(?usize, null), try eventIndex("bench-2-invalid", 10));
    try std.testing.expectEqual(@as(?usize, null), try eventIndex("bench-2-3-extra", 10));
    var overflowing_id: [96]u8 = undefined;
    const overflowing_id_text = try std.fmt.bufPrint(&overflowing_id, "bench-{d}-3", .{std.math.maxInt(usize)});
    try std.testing.expectError(error.Overflow, eventIndex(overflowing_id_text, 2));
}

test "scheduled offsets spread events across the measurement interval" {
    try std.testing.expectEqual(@as(u64, 0), scheduledOffsetNs(0, 10));
    try std.testing.expectEqual(@as(u64, 100 * std.time.ns_per_ms), scheduledOffsetNs(1, 10));
    try std.testing.expect(scheduledOffsetNs(9, 10) < std.time.ns_per_s);
}

test "tenant labels round trip for arbitrary tenant counts" {
    try std.testing.expectEqual(@as(?usize, 2), tenantFromAggregate("tenant-2-event-17", 3));
    try std.testing.expectEqual(@as(?usize, 0), tenantFromAggregate("tenant-0-event-17", 3));
    try std.testing.expectEqual(@as(?usize, null), tenantFromAggregate("tenant-3-event-17", 3));
    try std.testing.expectEqual(@as(?usize, null), tenantFromAggregate("tenant-x-event-17", 3));
}

test "benchmark rejects empty queue samples and mismatched counters" {
    try std.testing.expectError(error.InsufficientSamples, queuePeak(&.{}));
    try std.testing.expectError(error.NoWorkCompleted, reconcile(0, 0));
    try std.testing.expectError(error.DeliveryCountMismatch, reconcile(2, 1));
    try reconcile(2, 2);
}

test "writer failure accounting excludes failed work and counts busy errors" {
    var commit_samples = [_]u64{0};
    var enqueue_samples = [_]std.atomic.Value(u64){std.atomic.Value(u64).init(0)};
    var generated = [_]std.atomic.Value(u64){std.atomic.Value(u64).init(0)};
    var delivered = [_]std.atomic.Value(u64){std.atomic.Value(u64).init(0)};
    var latency_samples = [_]u64{0};
    var metrics = Metrics{
        .commit_ns = &commit_samples,
        .enqueue_ns = &enqueue_samples,
        .generated_by_tenant = &generated,
        .delivered_by_tenant = &delivered,
        .latency_ns = &latency_samples,
    };

    recordWriterFailure(&metrics, error.SqliteBeginFailed);
    recordWriterFailure(&metrics, error.SqliteStepFailed);

    try std.testing.expectEqual(@as(u64, 2), metrics.writer_errors.load(.acquire));
    try std.testing.expectEqual(@as(u64, 1), metrics.busy_errors.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), metrics.generated.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), metrics.delivered_by_tenant[0].load(.acquire));
}

test "writer path accounts an injected SQLite step failure and rolls back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(directory);
    const path = try std.fs.path.join(std.testing.allocator, &.{ directory, "writer.db" });
    defer std.testing.allocator.free(path);

    var app = try app_mod.App.init(std.testing.allocator, path);
    app.deinit();

    var commit_samples = [_]u64{0};
    var enqueue_samples = [_]std.atomic.Value(u64){std.atomic.Value(u64).init(0)};
    var generated = [_]std.atomic.Value(u64){std.atomic.Value(u64).init(0)};
    var delivered = [_]std.atomic.Value(u64){std.atomic.Value(u64).init(0)};
    var latency_samples = [_]u64{0};
    var metrics = Metrics{
        .commit_ns = &commit_samples,
        .enqueue_ns = &enqueue_samples,
        .generated_by_tenant = &generated,
        .delivered_by_tenant = &delivered,
        .latency_ns = &latency_samples,
    };
    const payload = "payload";
    writerMainWithFailure(.{
        .allocator = std.testing.allocator,
        .path = path,
        .writer = 0,
        .events = 1,
        .tenants = 1,
        .payload = payload,
        .relays = &.{},
        .metrics = &metrics,
        .events_per_writer = 1,
        .measurement_start_ns = time_mod.monotonicNs(),
        .enqueue_rate = 1,
    }, .before_step);

    try std.testing.expectEqual(@as(u64, 1), metrics.writer_errors.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), metrics.busy_errors.load(.acquire));
    try std.testing.expectEqual(@as(u64, 0), metrics.generated.load(.acquire));

    var reopened = try app_mod.App.init(std.testing.allocator, path);
    defer reopened.deinit();
    const count = try reopened.db().prepare("SELECT COUNT(*) FROM outbox;");
    defer count.deinit();
    try count.expectRow();
    try std.testing.expectEqual(@as(i64, 0), count.readInt64(0));
}

test "benchmark arithmetic reports overflow instead of wrapping" {
    try std.testing.expectError(error.ArithmeticOverflow, checkedScheduledOffsetNs(std.math.maxInt(usize), 1));
    try std.testing.expectError(error.ArithmeticOverflow, checkedDurationNs(std.math.maxInt(u64)));
    try std.testing.expectError(error.ArithmeticOverflow, checkedDeadline(std.math.maxInt(u64), 1));
    try std.testing.expectError(error.Overflow, checkedEventIndex(std.math.maxInt(usize), 2, 0));
}
