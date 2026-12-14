//! A debug run (ADR-0013 Debug runs): one invocation under a debugger
//! client, against a copy of the tenant's data, on the calling thread or in
//! a sandbox process of its own.
//!
//! - **Nothing is kept:** the run reads the tenant database through an
//!   in-memory snapshot taken when it starts. KV and document writes,
//!   transactions and published events go to the snapshot, which is
//!   dropped at the end.
//! - **Console:** the function's log lines also reach the client as
//!   `Runtime.consoleAPICalled`.
//! - **End:** the client gets `Tagline.runFinished` with the result or the
//!   error. Closing the connection is the caller's.
//!
//! The caller runs it on a thread of its own, never on the shared pool: a
//! paused run holds its thread for as long as the client wants.

const std = @import("std");
const kvstore = @import("kvstore");
const runtime = @import("../runtime.zig");
const pool = @import("../pool.zig");
const sandbox = @import("../sandbox.zig");
const session_mod = @import("session.zig");
const channel_mod = @import("channel.zig");

pub const Channel = channel_mod.Channel;

pub const default_snapshot_limit_bytes: u64 = 64 * 1024 * 1024;

pub const Options = struct {
    isolation: pool.Isolation = .thread,
    /// Used with `.process` isolation.
    sandbox: sandbox.Config = .{},
    /// The tenant database the run reads; null for a run without data.
    database_path: ?[]const u8 = null,
    /// A larger database is refused.
    snapshot_limit_bytes: u64 = default_snapshot_limit_bytes,
    /// What the client is told the function's script is called, such as
    /// the `file://` URL of the developer's copy (`Session.source_url`).
    source_url: ?[]const u8 = null,
};

/// Run `request` under the debugger client on `client`. `request.store`,
/// `request.host` and `request.debug` are replaced.
pub fn run(allocator: std.mem.Allocator, client: Channel, request: runtime.Request, options: Options) runtime.Outcome {
    var console = Console{ .allocator = allocator, .client = client, .forward = request.log };
    var outcome = runDebugged(allocator, client, request, options, &console);
    sendFinished(allocator, client, &outcome);
    return outcome;
}

fn runDebugged(allocator: std.mem.Allocator, client: Channel, request: runtime.Request, options: Options, console: *Console) runtime.Outcome {
    const started = monotonicNs();
    var debugged = request;
    debugged.host = null;
    debugged.store = null;
    debugged.debug = null;
    debugged.log = console.sink();

    var snapshot: kvstore.Store = undefined;
    if (options.database_path) |path| {
        snapshot = kvstore.Store.openSnapshot(allocator, path, options.snapshot_limit_bytes) catch |err| {
            var outcome = switch (err) {
                error.TooLarge => tooLarge(allocator, options.snapshot_limit_bytes),
                else => runtime.Outcome.fail(allocator, .internal, "the tenant data could not be copied for the debug run"),
            };
            outcome.duration_ns = monotonicNs() -| started;
            return outcome;
        };
        debugged.store = &snapshot;
    }
    defer if (options.database_path != null) snapshot.close();

    switch (options.isolation) {
        .thread => {
            var session = session_mod.Session.init(allocator, client);
            defer session.deinit();
            session.source_url = options.source_url;
            debugged.debug = &session;
            return runtime.invoke(allocator, debugged);
        },
        .process => {
            var supervisor = sandbox.Supervisor.init(allocator, options.sandbox);
            defer supervisor.deinit();
            return supervisor.invokeDebug(debugged, client, options.source_url);
        },
    }
}

fn tooLarge(allocator: std.mem.Allocator, limit: u64) runtime.Outcome {
    const message = std.fmt.allocPrint(allocator, "the tenant database is larger than the debug snapshot limit of {d} MiB; debug a copy locally with `tagline-fn replay --data`", .{limit / (1024 * 1024)}) catch
        return runtime.Outcome.fail(allocator, .out_of_memory, "out of memory");
    return .{ .allocator = allocator, .failure = .invalid_input, .body = message };
}

/// Log lines to the client as console messages, and on to `forward`.
const Console = struct {
    allocator: std.mem.Allocator,
    client: Channel,
    forward: ?runtime.LogSink,

    fn sink(self: *Console) runtime.LogSink {
        return .{ .context = self, .write = write };
    }

    fn write(context: ?*anyopaque, level: runtime.LogLevel, invocation: *const runtime.Context, message: []const u8, fields: []const u8) void {
        const self: *Console = @ptrCast(@alignCast(context.?));
        if (self.forward) |forward| forward.write(forward.context, level, invocation, message, fields);
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        writeConsole(&out.writer, level, message, fields, unixMs()) catch return;
        // A client that is gone is the run's concern, not the log's.
        self.client.send(out.written()) catch {};
    }
};

fn writeConsole(w: *std.Io.Writer, level: runtime.LogLevel, message: []const u8, fields: []const u8, now_ms: i64) !void {
    try w.writeAll("{\"method\":\"Runtime.consoleAPICalled\",\"params\":{\"type\":");
    try std.json.Stringify.encodeJsonString(switch (level) {
        .debug => "debug",
        .info => "log",
        .warn => "warning",
        .@"error" => "error",
    }, .{}, w);
    try w.writeAll(",\"args\":[{\"type\":\"string\",\"value\":");
    try std.json.Stringify.encodeJsonString(message, .{}, w);
    try w.writeByte('}');
    if (fields.len > 0) {
        try w.writeAll(",{\"type\":\"string\",\"value\":");
        try std.json.Stringify.encodeJsonString(fields, .{}, w);
        try w.writeByte('}');
    }
    try w.print("],\"executionContextId\":1,\"timestamp\":{d}}}}}", .{now_ms});
}

/// `Tagline.runFinished`: `{status, result}` on success, `{status,
/// failure, message}` on failure.
fn sendFinished(allocator: std.mem.Allocator, client: Channel, outcome: *const runtime.Outcome) void {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    writeFinished(&out.writer, outcome) catch return;
    client.send(out.written()) catch {};
}

fn writeFinished(w: *std.Io.Writer, outcome: *const runtime.Outcome) !void {
    try w.writeAll("{\"method\":\"Tagline.runFinished\",\"params\":{");
    if (outcome.failure) |kind| {
        try w.print("\"status\":\"failed\",\"failure\":\"{s}\",\"message\":", .{@tagName(kind)});
        try std.json.Stringify.encodeJsonString(outcome.body, .{}, w);
    } else {
        try w.writeAll("\"status\":\"succeeded\",\"result\":");
        try w.writeAll(outcome.body);
    }
    try w.print(",\"durationMs\":{d}}}}}", .{outcome.duration_ns / std.time.ns_per_ms});
}

fn monotonicNs() u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn unixMs() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.REALTIME, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * std.time.ms_per_s + @divFloor(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

// --- tests ------------------------------------------------------------------

const testing = std.testing;

const TempDatabase = struct {
    tmp: testing.TmpDir,
    path: []u8,
    store: kvstore.Store,

    fn open() !TempDatabase {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const directory = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(directory);
        const path = try std.fs.path.join(testing.allocator, &.{ directory, "tenant.db" });
        errdefer testing.allocator.free(path);
        return .{ .tmp = tmp, .path = path, .store = try kvstore.Store.open(testing.allocator, path, &.{}) };
    }

    fn close(self: *TempDatabase) void {
        self.store.close();
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }
};

fn testRequest(source: []const u8) runtime.Request {
    return .{
        .source = source,
        .context = .{ .invocation_id = "inv-debug", .function_name = "fn", .tenant = "acme", .trigger = "debug" },
        .limits = .{ .timeout_ns = 2 * std.time.ns_per_s },
        .grants = .{ .kv_read = true, .kv_write = true, .publish = &.{"alerts"} },
    };
}

test "a debug run reads real data, writes to a snapshot, and reports logs and the result" {
    var database = try TempDatabase.open();
    defer database.close();
    {
        var seed = testRequest("import { kv } from \"tagline:data\"; export async function handler() { return kv.increment(\"count\", 41); }");
        seed.store = &database.store;
        var seeded = runtime.invoke(testing.allocator, seed);
        defer seeded.deinit();
        try testing.expectEqualStrings("41", seeded.body);
    }

    var script = channel_mod.Script.init(testing.allocator, &.{
        .{ .send = "{\"id\":1,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
    });
    defer script.deinit();
    var outcome = run(testing.allocator, script.channel(), testRequest(
        \\import { kv } from "tagline:data";
        \\import { publish } from "tagline:events";
        \\export async function handler() {
        \\  const count = await kv.increment("count", 1);
        \\  await kv.put("written", "by the debug run");
        \\  await publish("alerts", "seen", { count });
        \\  console.log("count is", count);
        \\  return { count };
        \\}
    ), .{ .database_path = database.path });
    defer outcome.deinit();
    if (outcome.failure != null) std.debug.print("{s}\n", .{outcome.body});
    try testing.expectEqualStrings("{\"count\":42}", outcome.body);

    // The real database is as it was.
    var check = testRequest("import { kv } from \"tagline:data\"; export async function handler() { return [await kv.get(\"count\"), await kv.get(\"written\")]; }");
    check.store = &database.store;
    var checked = runtime.invoke(testing.allocator, check);
    defer checked.deinit();
    try testing.expectEqualStrings("[41,null]", checked.body);

    try testing.expect(script.find(&.{ "\"Runtime.consoleAPICalled\"", "\"type\":\"log\"", "count is 42" }) != null);
    try testing.expect(script.find(&.{ "\"Tagline.runFinished\"", "\"status\":\"succeeded\",\"result\":{\"count\":42}" }) != null);
}

test "a tenant database over the snapshot limit is refused" {
    var database = try TempDatabase.open();
    defer database.close();
    var script = channel_mod.Script.init(testing.allocator, &.{});
    defer script.deinit();
    var outcome = run(testing.allocator, script.channel(), testRequest("export function handler() { return 1; }"), .{ .database_path = database.path, .snapshot_limit_bytes = 1024 });
    defer outcome.deinit();
    try testing.expectEqual(@as(?runtime.FailureKind, .invalid_input), outcome.failure);
    try testing.expect(std.mem.find(u8, outcome.body, "snapshot limit") != null);
    try testing.expect(script.find(&.{ "\"Tagline.runFinished\"", "\"status\":\"failed\",\"failure\":\"invalid_input\"" }) != null);
}
