//! Running a function on this machine: `tagline-fn run` and `tagline-fn
//! replay`. With `trace`, each host call is printed to stderr as it
//! happens, and the host-call totals after the run (ADR-0012 Replay).

const std = @import("std");
const functions = @import("functions");
const kvstore = @import("kvstore");

pub const Options = struct {
    path: []const u8,
    event: ?[]const u8 = null,
    event_file: ?[]const u8 = null,
    handler: ?[]const u8 = null,
    manifest: ?[]const u8 = null,
    data: ?[]const u8 = null,
    kv: ?[]const u8 = null,
    publish: std.ArrayList([]const u8) = .empty,
    secrets: std.ArrayList([]const u8) = .empty,
    jwks: std.ArrayList([]const u8) = .empty,
    tenant: []const u8 = "local",
    timeout_ms: ?u32 = null,
    cpu_ms: ?u32 = null,
    memory_mb: ?u32 = null,
    isolate: bool = false,
    trace: bool = false,

    pub fn deinit(self: *Options, allocator: std.mem.Allocator) void {
        self.publish.deinit(allocator);
        self.secrets.deinit(allocator);
        self.jwks.deinit(allocator);
    }
};

/// What to run; the options say how.
pub const Input = struct {
    source: []const u8,
    filename: []const u8,
    function_name: []const u8,
    event_json: []const u8,
    /// A manifest's JSON; its handler, limits and grants apply.
    manifest_json: ?[]const u8 = null,
    /// Names the manifest in errors.
    manifest_name: []const u8 = "",
    trigger: []const u8 = "cli",
    version: i64 = 1,
    trace_id: ?[]const u8 = null,
};

/// Run once and print the result to stdout. Returns the exit status.
pub fn run(allocator: std.mem.Allocator, io: std.Io, options: *const Options, input: Input) !u8 {
    if (options.trace and options.isolate) return fail("--trace runs in this process; leave out --isolate", .{});
    var manifest: ?functions.Manifest = null;
    defer if (manifest) |*value| value.deinit();
    if (input.manifest_json) |json| {
        manifest = functions.manifest.parse(allocator, json) catch |err| return fail("invalid manifest {s}: {s}", .{ input.manifest_name, @errorName(err) });
    }

    var request = functions.Request{
        .source = input.source,
        .filename = input.filename,
        .event_json = input.event_json,
        .context = .{
            .invocation_id = "local",
            .function_name = input.function_name,
            .version = input.version,
            .tenant = options.tenant,
            .trigger = input.trigger,
            .trace_id = input.trace_id,
        },
        .log = .{ .write = writeLog },
    };
    if (manifest) |*value| {
        request.handler = value.handler;
        request.limits = value.runtimeLimits();
        request.grants = value.grants();
    } else {
        const kv = options.kv orelse (if (options.data != null) "rw" else "none");
        request.grants = .{
            .kv_read = !std.mem.eql(u8, kv, "none"),
            .kv_write = std.mem.eql(u8, kv, "rw"),
            .publish = options.publish.items,
            .key_sets = options.jwks.items,
        };
    }
    // Without a manifest, each --secret grants itself.
    var secret_names: std.ArrayList([]const u8) = .empty;
    defer secret_names.deinit(allocator);
    for (options.secrets.items) |pair| {
        const equals = std.mem.findScalar(u8, pair, '=') orelse return fail("--secret takes <name>=<value>", .{});
        if (!functions.runtime.validSecretName(pair[0..equals])) return fail("invalid secret name in --secret {s}", .{pair[0..equals]});
        try secret_names.append(allocator, pair[0..equals]);
    }
    if (manifest == null) request.grants.secrets = secret_names.items;
    request.secrets = .{ .context = @constCast(&options.secrets), .get = localSecret };
    var key_sets = functions.key_sets.Cache.init(allocator, io, .{}, functions.key_sets.http_fetcher);
    defer key_sets.deinit();
    request.key_sets = key_sets.source();
    if (options.handler) |handler| request.handler = handler;
    if (options.timeout_ms) |ms| request.limits.timeout_ns = @as(u64, ms) * std.time.ns_per_ms;
    if (options.cpu_ms) |ms| request.limits.cpu_time_ns = @as(u64, ms) * std.time.ns_per_ms;
    if (options.memory_mb) |mb| request.limits.memory_bytes = @as(usize, mb) * 1024 * 1024;

    var store: ?kvstore.Store = null;
    defer if (store) |*value| value.close();
    if (options.data) |path| {
        store = kvstore.Store.open(allocator, path, &.{}) catch |err| return fail("cannot open {s}: {s}", .{ path, @errorName(err) });
        request.store = &store.?;
    }

    // With --trace, the host the runtime would make is wrapped in one that
    // prints each call.
    var trace_buffer: [1024]u8 = undefined;
    var trace_out = std.Io.File.stderr().writerStreaming(io, &trace_buffer);
    var local_host = functions.host.LocalHost{
        .allocator = allocator,
        .store = request.store,
        .tenant = request.context.tenant,
        .function_name = request.context.function_name,
        .invocation_id = request.context.invocation_id,
        .trace_id = request.context.trace_id,
        .grants = request.grants,
        .limits = request.limits,
        .secrets = request.secrets,
        .key_sets = request.key_sets,
    };
    defer local_host.finish();
    var tracing = functions.trace_host.TracingHost{ .inner = local_host.host(), .out = &trace_out.interface };
    if (options.trace) request.host = tracing.host();

    var supervisor = functions.sandbox.Supervisor.init(allocator, .{});
    defer supervisor.deinit();
    var outcome = if (options.isolate) supervisor.invoke(request) else functions.runtime.invoke(allocator, request);
    defer outcome.deinit();
    if (options.trace) {
        if (tracing.output_failed) return error.WriteFailed;
        try printTotals(&trace_out.interface, outcome);
    }
    if (outcome.failure) |kind| {
        std.debug.print("{s}: {s}\n", .{ @tagName(kind), outcome.body });
        return 1;
    }
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    try stdout.interface.print("{s}\n", .{outcome.body});
    try stdout.interface.flush();
    return 0;
}

/// `[trace] ran 12.345 ms; host calls: kv 2 in 0.310 ms, passwords 1 in 139.000 ms`
fn printTotals(w: *std.Io.Writer, outcome: functions.Outcome) std.Io.Writer.Error!void {
    const us = outcome.duration_ns / std.time.ns_per_us;
    try w.print("[trace] ran {d}.{d:0>3} ms", .{ us / 1000, us % 1000 });
    var first = true;
    for (std.enums.values(functions.host.CallKind)) |kind| {
        const calls = outcome.host_calls.calls[@backingInt(kind)];
        if (calls == 0) continue;
        const kind_us = outcome.host_calls.ns[@backingInt(kind)] / std.time.ns_per_us;
        try w.print("{s} {s} {d} in {d}.{d:0>3} ms", .{ if (first) "; host calls:" else ",", @tagName(kind), calls, kind_us / 1000, kind_us % 1000 });
        first = false;
    }
    try w.writeAll("\n");
    try w.flush();
}

fn fail(comptime format: []const u8, args: anytype) u8 {
    std.debug.print("error: " ++ format ++ "\n", args);
    return 1;
}

/// A `--secret <name>=<value>` value.
fn localSecret(context: ?*anyopaque, allocator: std.mem.Allocator, tenant: []const u8, name: []const u8) error{ OutOfMemory, Storage }!?[]u8 {
    _ = tenant;
    const pairs: *const std.ArrayList([]const u8) = @ptrCast(@alignCast(context.?));
    for (pairs.items) |pair| {
        const equals = std.mem.findScalar(u8, pair, '=') orelse continue;
        if (std.mem.eql(u8, pair[0..equals], name)) return try allocator.dupe(u8, pair[equals + 1 ..]);
    }
    return null;
}

fn writeLog(_: ?*anyopaque, level: functions.runtime.LogLevel, _: *const functions.runtime.Context, message: []const u8, fields: []const u8) void {
    if (fields.len == 0) {
        std.debug.print("[{s}] {s}\n", .{ @tagName(level), message });
    } else {
        std.debug.print("[{s}] {s} {s}\n", .{ @tagName(level), message, fields });
    }
}
