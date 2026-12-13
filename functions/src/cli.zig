//! tagline-fn: run one function handler locally, or manage functions on a
//! running server.
//!
//!     tagline-fn run handler.js '{"name":"World"}'
//!     tagline-fn run handler.js --event-file event.json --data dev.db --kv rw
//!
//!     tagline-fn run handler.js --isolate      (in a confined child process)
//!     tagline-fn sandbox-check                 (verify the sandbox policy)
//!
//!     tagline-fn deploy acme hello handler.js --kv rw   (register a function)
//!     tagline-fn list acme
//!     tagline-fn invoke acme hello '{"name":"World"}'
//!     tagline-fn worker deploy acme ingest ingest.js --kv rw \
//!         --source mqtt://broker:1883 --topic 'sensors/#'   (feed a function)
//!     tagline-fn worker deploy acme nightly report.js --cron '0 3 * * *'
//!
//! Prints the JSON result on stdout and exits 0, or prints the failure on
//! stderr and exits 1. Logs go to stderr.

const std = @import("std");
const functions = @import("functions");
const kvstore = @import("kvstore");
const remote = @import("remote.zig");

const usage =
    \\usage: tagline-fn run <handler.js> [event-json] [options]
    \\       tagline-fn sandbox-check
    \\       tagline-fn deploy | list | invoke | worker | stream | secret | asset | logs ...   (see tagline-fn deploy --help)
    \\
    \\options:
    \\  --event-file <path>    read the event JSON from a file
    \\  --handler <name>       exported handler name (default: handler)
    \\  --manifest <path>      take handler, limits, and grants from a manifest
    \\  --data <path>          SQLite file for tagline:data and tagline:events
    \\  --kv <none|r|rw>       kv grant when no manifest is given (default: rw with --data)
    \\  --publish <dest>       allow publish to <dest>; repeatable
    \\  --secret <name>=<value>  a tenant secret for tagline:secrets (granted unless a
    \\                         manifest is given, which must grant it); repeatable
    \\  --jwks <url>           allow jwt.verify to fetch keys from <url> when no manifest
    \\                         is given; fetched for real; repeatable
    \\  --tenant <id>          context.tenant (default: local)
    \\  --timeout-ms <n>       wall-clock limit (default: 5000)
    \\  --cpu-ms <n>           CPU limit per execution step (default: 100)
    \\  --memory-mb <n>        heap limit (default: 32)
    \\  --isolate              run in a confined child process (ADR-0007)
    \\
;

const Options = struct {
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

    fn deinit(self: *Options, allocator: std.mem.Allocator) void {
        self.publish.deinit(allocator);
        self.secrets.deinit(allocator);
        self.jwks.deinit(allocator);
    }
};

pub fn main(init: std.process.Init) !u8 {
    if (functions.sandbox.main(init.minimal.args.vector)) |status| return status;
    const allocator = init.gpa;
    const io = init.io;
    if (init.minimal.args.vector.len == 2 and std.mem.eql(u8, std.mem.span(init.minimal.args.vector[1]), "sandbox-check")) {
        functions.sandbox.selftest(.{}) catch |err| return fail("the sandbox policy is not enforced: {s}", .{@errorName(err)});
        std.debug.print("ok: file and socket calls are refused, other system calls are fatal\n", .{});
        return 0;
    }
    var arguments = std.process.Args.Iterator.init(init.minimal.args);
    _ = arguments.next();
    if (init.minimal.args.vector.len >= 2) {
        if (std.meta.stringToEnum(remote.Command, std.mem.span(init.minimal.args.vector[1]))) |command| {
            _ = arguments.next();
            return remote.main(init, command, &arguments);
        }
    }
    var options = parseArgs(allocator, &arguments) catch |err| {
        if (err != error.Help) std.debug.print("error: {s}\n\n", .{@errorName(err)});
        std.debug.print("{s}", .{usage});
        return if (err == error.Help) 0 else 2;
    };
    defer options.deinit(allocator);

    const cwd = std.Io.Dir.cwd();
    const source = cwd.readFileAlloc(io, options.path, allocator, .limited(1024 * 1024)) catch |err| return fail("cannot read {s}: {s}", .{ options.path, @errorName(err) });
    defer allocator.free(source);
    const event_owned: ?[]u8 = if (options.event_file) |path|
        cwd.readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch |err| return fail("cannot read {s}: {s}", .{ path, @errorName(err) })
    else
        null;
    defer if (event_owned) |bytes| allocator.free(bytes);

    var manifest: ?functions.Manifest = null;
    defer if (manifest) |*value| value.deinit();
    if (options.manifest) |path| {
        const json = cwd.readFileAlloc(io, path, allocator, .limited(64 * 1024)) catch |err| return fail("cannot read {s}: {s}", .{ path, @errorName(err) });
        defer allocator.free(json);
        manifest = functions.manifest.parse(allocator, json) catch |err| return fail("invalid manifest {s}: {s}", .{ path, @errorName(err) });
    }

    var request = functions.Request{
        .source = source,
        .filename = std.fs.path.basename(options.path),
        .event_json = event_owned orelse options.event orelse "{}",
        .context = .{ .invocation_id = "local", .function_name = std.fs.path.stem(options.path), .tenant = options.tenant, .trigger = "cli" },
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
    request.secrets = .{ .context = &options.secrets, .get = localSecret };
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

    var supervisor = functions.sandbox.Supervisor.init(allocator, .{});
    defer supervisor.deinit();
    var outcome = if (options.isolate) supervisor.invoke(request) else functions.runtime.invoke(allocator, request);
    defer outcome.deinit();
    if (outcome.failure) |kind| {
        std.debug.print("{s}: {s}\n", .{ @tagName(kind), outcome.body });
        return 1;
    }
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(io, &buffer);
    try stdout.interface.print("{s}\n", .{outcome.body});
    try stdout.interface.flush();
    return 0;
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

fn parseArgs(allocator: std.mem.Allocator, arguments: *std.process.Args.Iterator) !Options {
    const command = arguments.next() orelse return error.Help;
    if (std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) return error.Help;
    if (!std.mem.eql(u8, command, "run")) return error.UnknownCommand;
    var options = Options{ .path = "" };
    errdefer options.deinit(allocator);
    while (arguments.next()) |argument| {
        if (std.mem.eql(u8, argument, "--help") or std.mem.eql(u8, argument, "-h")) return error.Help;
        if (std.mem.eql(u8, argument, "--isolate")) {
            options.isolate = true;
        } else if (std.mem.startsWith(u8, argument, "--")) {
            const value = arguments.next() orelse return error.MissingOptionValue;
            if (std.mem.eql(u8, argument, "--event-file")) {
                options.event_file = value;
            } else if (std.mem.eql(u8, argument, "--handler")) {
                options.handler = value;
            } else if (std.mem.eql(u8, argument, "--manifest")) {
                options.manifest = value;
            } else if (std.mem.eql(u8, argument, "--data")) {
                options.data = value;
            } else if (std.mem.eql(u8, argument, "--kv")) {
                if (!std.mem.eql(u8, value, "none") and !std.mem.eql(u8, value, "r") and !std.mem.eql(u8, value, "rw")) return error.InvalidKvGrant;
                options.kv = value;
            } else if (std.mem.eql(u8, argument, "--publish")) {
                try options.publish.append(allocator, value);
            } else if (std.mem.eql(u8, argument, "--secret")) {
                try options.secrets.append(allocator, value);
            } else if (std.mem.eql(u8, argument, "--jwks")) {
                try options.jwks.append(allocator, value);
            } else if (std.mem.eql(u8, argument, "--tenant")) {
                options.tenant = value;
            } else if (std.mem.eql(u8, argument, "--timeout-ms")) {
                options.timeout_ms = try parsePositive(value);
            } else if (std.mem.eql(u8, argument, "--cpu-ms")) {
                options.cpu_ms = try parsePositive(value);
            } else if (std.mem.eql(u8, argument, "--memory-mb")) {
                options.memory_mb = try parsePositive(value);
            } else return error.UnknownOption;
        } else if (options.path.len == 0) {
            options.path = argument;
        } else if (options.event == null) {
            options.event = argument;
        } else return error.UnexpectedArgument;
    }
    if (options.path.len == 0) return error.MissingHandlerPath;
    if (options.event != null and options.event_file != null) return error.EventGivenTwice;
    return options;
}

fn parsePositive(value: []const u8) !u32 {
    const parsed = std.fmt.parseInt(u32, value, 10) catch return error.InvalidNumber;
    if (parsed == 0) return error.InvalidNumber;
    return parsed;
}

test {
    _ = remote;
}
