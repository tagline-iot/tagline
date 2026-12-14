//! tagline-fn: run one function handler locally, or manage functions on a
//! running server.
//!
//!     tagline-fn run handler.js '{"name":"World"}'
//!     tagline-fn run handler.js --event-file event.json --data dev.db --kv rw
//!
//!     tagline-fn run handler.js --isolate      (in a confined child process)
//!     tagline-fn run handler.js --trace        (print each host call)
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
const local = @import("local.zig");
const Options = local.Options;

const usage =
    \\usage: tagline-fn run <handler.js> [event-json] [options]
    \\       tagline-fn sandbox-check
    \\       tagline-fn deploy | list | invoke | worker | stream | secret | asset | logs | replay | debug ...   (see tagline-fn deploy --help)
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
    \\  --trace                print each host call (KV, documents, publish, ...) with its
    \\                         arguments and result size, then the totals, to stderr
    \\
;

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
    // The file and the local files it imports (ADR-0006 Bundles).
    var message: ?[]u8 = null;
    defer if (message) |text| allocator.free(text);
    var collected = functions.bundle.collect(allocator, io, options.path, 1024 * 1024, &message) catch |err| return switch (err) {
        error.CannotRead, error.InvalidBundle => fail("{s}", .{message orelse @errorName(err)}),
        else => fail("{s}: {s}", .{ options.path, @errorName(err) }),
    };
    defer collected.deinit();
    const source = collected.source(allocator) catch |err| return fail("{s}: {s}", .{ options.path, @errorName(err) });
    defer allocator.free(source);
    const event_owned: ?[]u8 = if (options.event_file) |path|
        cwd.readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch |err| return fail("cannot read {s}: {s}", .{ path, @errorName(err) })
    else
        null;
    defer if (event_owned) |bytes| allocator.free(bytes);

    var manifest_json: ?[]u8 = null;
    defer if (manifest_json) |json| allocator.free(json);
    if (options.manifest) |path| {
        manifest_json = cwd.readFileAlloc(io, path, allocator, .limited(64 * 1024)) catch |err| return fail("cannot read {s}: {s}", .{ path, @errorName(err) });
    }
    return local.run(allocator, io, &options, .{
        .source = source,
        .filename = std.fs.path.basename(options.path),
        .function_name = std.fs.path.stem(options.path),
        .event_json = event_owned orelse options.event orelse "{}",
        .manifest_json = manifest_json,
        .manifest_name = options.manifest orelse "",
    });
}

fn fail(comptime format: []const u8, args: anytype) u8 {
    std.debug.print("error: " ++ format ++ "\n", args);
    return 1;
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
        } else if (std.mem.eql(u8, argument, "--trace")) {
            options.trace = true;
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
    _ = local;
}
