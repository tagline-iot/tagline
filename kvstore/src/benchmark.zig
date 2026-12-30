const builtin = @import("builtin");
const std = @import("std");
const kvstore = @import("kvstore");

const allocator = std.heap.page_allocator;
const default_iterations: usize = 2_000;
const default_warmup: usize = 100;
const representative_payload = "representative-payload";
const binary_payload = [_]u8{ 0, 0xff, 1, 2, 0x80 };

const Config = struct { iterations: usize = default_iterations, warmup: usize = default_warmup };
const Workload = struct { name: []const u8, payload: []const u8, transactional: bool };

/// Monotonic nanoseconds (the clock does not jump with the wall time).
fn nowNs(io: std.Io) u64 {
    return @intCast(std.Io.Clock.awake.now(io).nanoseconds);
}

fn percentile(samples: []u64, fraction: f64) u64 {
    std.sort.heap(u64, samples, {}, std.sort.asc(u64));
    const index = @min(samples.len - 1, @as(usize, @intFromFloat(@ceil(fraction * @as(f64, @floatFromInt(samples.len))) - 1.0)));
    return samples[index];
}

fn parsePositive(value: []const u8, option: []const u8) !usize {
    const parsed = std.fmt.parseInt(usize, value, 10) catch {
        std.debug.print("{s} must be a positive integer\n", .{option});
        return error.InvalidArgument;
    };
    if (parsed == 0) return error.InvalidArgument;
    return parsed;
}

fn parseArgs(args_value: std.process.Args) !Config {
    var config = Config{};
    var args = std.process.Args.Iterator.init(args_value);
    _ = args.next();
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help")) {
            std.debug.print("usage: kvstore-benchmark [--iterations N] [--warmup N]\n", .{});
            std.process.exit(0);
        }
        if (std.mem.startsWith(u8, arg, "--iterations=")) {
            config.iterations = try parsePositive(arg[13..], "--iterations");
        } else if (std.mem.startsWith(u8, arg, "--warmup=")) {
            config.warmup = try parsePositive(arg[9..], "--warmup");
        } else if (std.mem.eql(u8, arg, "--iterations") or std.mem.eql(u8, arg, "--warmup")) {
            const value = args.next() orelse return error.InvalidArgument;
            if (std.mem.eql(u8, arg, "--iterations")) {
                config.iterations = try parsePositive(value, "--iterations");
            } else {
                config.warmup = try parsePositive(value, "--warmup");
            }
        } else {
            std.debug.print("unknown argument: {s}\n", .{arg});
            return error.InvalidArgument;
        }
    }
    return config;
}

fn runWorkload(io: std.Io, store: *kvstore.Store, workload: Workload, config: Config, samples: []u64) !u64 {
    for (0..config.warmup) |i| {
        var key: [32]u8 = undefined;
        const key_slice = try std.fmt.bufPrint(&key, "warmup-{s}-{d:0>8}", .{ workload.name, i });
        if (workload.transactional) {
            try store.applyBatch(&.{
                .{ .put = .{ .key = key_slice, .value = workload.payload } },
                .{ .put = .{ .key = "transaction-marker", .value = workload.payload } },
            });
        } else {
            try store.putRaw(key_slice, workload.payload);
            const value = (try store.getRaw(allocator, key_slice)) orelse return error.TestUnexpectedResult;
            allocator.free(value);
        }
    }

    const started = nowNs(io);
    for (0..config.iterations) |i| {
        var key: [32]u8 = undefined;
        const key_slice = try std.fmt.bufPrint(&key, "key-{s}-{d:0>8}", .{ workload.name, i });
        const op_started = nowNs(io);
        if (workload.transactional) {
            try store.applyBatch(&.{
                .{ .put = .{ .key = key_slice, .value = workload.payload } },
                .{ .put = .{ .key = "transaction-marker", .value = workload.payload } },
            });
        } else {
            try store.putRaw(key_slice, workload.payload);
            const value = (try store.getRaw(allocator, key_slice)) orelse return error.TestUnexpectedResult;
            allocator.free(value);
        }
        samples[i] = nowNs(io) - op_started;
    }
    return nowNs(io) - started;
}

pub fn main(init: std.process.Init) !void {
    const config = try parseArgs(init.minimal.args);
    const workloads = [_]Workload{
        .{ .name = "empty", .payload = "", .transactional = false },
        .{ .name = "binary", .payload = &binary_payload, .transactional = false },
        .{ .name = "representative", .payload = representative_payload, .transactional = false },
        .{ .name = "transactional", .payload = representative_payload, .transactional = true },
    };
    const io = init.io;
    // A fresh directory for the database and its sidecars, removed at exit.
    var random: [8]u8 = undefined;
    io.random(&random);
    const dir = try std.fmt.allocPrint(allocator, "/tmp/zig-kvstore-benchmark-{x}", .{random});
    defer allocator.free(dir);
    try std.Io.Dir.cwd().createDir(io, dir, .fromMode(0o700));
    defer std.Io.Dir.cwd().deleteTree(io, dir) catch |err|
        std.debug.print("warning: cannot remove {s}: {s}\n", .{ dir, @errorName(err) });
    const path = try std.fmt.allocPrint(allocator, "{s}/benchmark.db", .{dir});
    defer allocator.free(path);

    var store = try kvstore.Store.open(allocator, path, &.{});
    defer store.close();
    const samples = try allocator.alloc(u64, config.iterations);
    defer allocator.free(samples);

    std.debug.print("benchmark=kvstore compiler={s} os={s} arch={s} build={s} date=2026-11-10 iterations={d} warmup={d}\n", .{
        builtin.zig_version_string, @tagName(builtin.os.tag), @tagName(builtin.cpu.arch), @tagName(builtin.mode), config.iterations, config.warmup,
    });
    for (workloads) |workload| {
        const elapsed = try runWorkload(io, &store, workload, config, samples);
        const p50 = percentile(samples, 0.50);
        const p95 = percentile(samples, 0.95);
        const p99 = percentile(samples, 0.99);
        const throughput = @as(f64, @floatFromInt(config.iterations)) * @as(f64, @floatFromInt(std.time.ns_per_s)) / @as(f64, @floatFromInt(elapsed));
        std.debug.print("workload={s} payload_bytes={d} transactional={s} samples={d} throughput_ops_per_sec={d:.2} p50_ns={d} p95_ns={d} p99_ns={d}\n", .{
            workload.name, workload.payload.len, if (workload.transactional) "true" else "false", samples.len, throughput, p50, p95, p99,
        });
        try std.testing.expect(throughput > 0);
        try std.testing.expect(p50 <= p95);
        try std.testing.expect(p95 <= p99);
    }
}
