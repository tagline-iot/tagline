//! Process isolation for function invocations (ADR-0007).
//!
//! A binary that hosts sandboxes calls `main` first thing with its argv:
//!
//!     if (functions.sandbox.main(argv)) |status| return status;
//!
//! A worker owns a `Supervisor`, which runs invocations in a confined
//! child process of that same binary.

const std = @import("std");
pub const protocol = @import("sandbox/protocol.zig");
pub const confine = @import("sandbox/confine.zig");
pub const child = @import("sandbox/child.zig");
pub const supervisor = @import("sandbox/supervisor.zig");

pub const Supervisor = supervisor.Supervisor;
pub const Config = supervisor.Config;
pub const NamespacePolicy = confine.NamespacePolicy;
pub const marker = supervisor.marker;
pub const selftest = supervisor.selftest;

/// Run the sandbox role this process was started for, or return null when
/// it was started normally. The returned value is the exit status.
pub fn main(args: []const [*:0]const u8) ?u8 {
    if (args.len < 2) return null;
    const role = std.mem.span(args[1]);
    if (std.mem.eql(u8, role, supervisor.marker)) return child.main(args);
    if (std.mem.eql(u8, role, supervisor.selftest_marker)) return child.selftest(args);
    return null;
}

test {
    _ = protocol;
    _ = confine;
    _ = child;
    _ = supervisor;
}

// End-to-end tests of process isolation. They execute the `tagline-fn`
// binary built alongside the tests, which dispatches the sandbox markers.
const linux = std.os.linux;
const os = @import("os");
const kvstore = @import("kvstore");
const options = @import("sandbox_options");
const host_mod = @import("host.zig");
const runtime = @import("runtime.zig");
const testing = std.testing;
const debug_run = @import("debug/run.zig");
const debug_channel = @import("debug/channel.zig");

const executable: [:0]const u8 = options.executable ++ "";

fn config() supervisor.Config {
    return .{ .executable = executable, .kill_grace_ns = 500 * std.time.ns_per_ms };
}

const Fixture = struct {
    tmp: testing.TmpDir,
    path: []u8,
    store: kvstore.Store,

    fn open() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const directory = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(directory);
        const path = try std.fs.path.join(testing.allocator, &.{ directory, "tenant.db" });
        errdefer testing.allocator.free(path);
        return .{ .tmp = tmp, .path = path, .store = try kvstore.Store.open(testing.allocator, path, &.{}) };
    }

    fn outboxCount(self: *Fixture) !i64 {
        const connection = try self.store.connection();
        const statement = try connection.prepare("SELECT COUNT(*) FROM outbox;");
        defer statement.deinit();
        _ = try statement.next();
        return statement.readInt64(0);
    }

    fn close(self: *Fixture) void {
        self.store.close();
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }
};

fn request(store: ?*kvstore.Store, source: []const u8) runtime.Request {
    return .{
        .source = source,
        .context = .{ .invocation_id = "inv", .function_name = "fn", .tenant = "acme", .trigger = "test" },
        .limits = .{ .timeout_ns = 2 * std.time.ns_per_s },
        .store = store,
        .grants = .{
            .kv_read = true,
            .kv_write = true,
            .publish = &.{"alerts"},
            .documents = &.{.{ .collection = "orders", .read = true, .write = true }},
        },
    };
}

fn expectBody(outcome: *runtime.Outcome, expected: []const u8) !void {
    defer outcome.deinit();
    if (outcome.failure) |kind| {
        std.debug.print("unexpected {s}: {s}\n", .{ @tagName(kind), outcome.body });
        return error.TestUnexpectedResult;
    }
    try testing.expectEqualStrings(expected, outcome.body);
}

fn expectFailure(outcome: *runtime.Outcome, kind: runtime.FailureKind, fragment: []const u8) !void {
    defer outcome.deinit();
    try testing.expectEqual(kind, outcome.failure orelse return error.TestUnexpectedResult);
    if (std.mem.indexOf(u8, outcome.body, fragment) == null) {
        std.debug.print("message: {s}\n", .{outcome.body});
        return error.TestUnexpectedResult;
    }
}

test "the confinement policy holds inside the process" {
    try supervisor.selftest(config());
}

test "a handler in the sandbox reaches tenant data only through the supervisor" {
    var fixture = try Fixture.open();
    defer fixture.close();
    var sup = supervisor.Supervisor.init(testing.allocator, config());
    defer sup.deinit();

    var outcome = sup.invoke(request(&fixture.store,
        \\import { kv, db, transaction } from "tagline:data";
        \\import { publish } from "tagline:events";
        \\export async function handler(event) {
        \\  await kv.put("a", { n: 1 });
        \\  const n = await kv.increment("count", 5);
        \\  const created = await db.create("orders", "o1", { total: 7 });
        \\  await db.update("orders", "o1", { status: "paid" }, { version: created.version });
        \\  const page = await db.query("orders", { where: [["status", "==", "paid"]] });
        \\  const many = await db.getMany("orders", ["x", "o1"]);
        \\  await db.create("orders", "o2", { parentId: "o1" });
        \\  const child = await db.get("orders", "o2", { include: [{ field: "parentId", from: "orders" }] });
        \\  transaction((tx) => { tx.put("in-tx", 1); });
        \\  const id = await publish("alerts", "order.paid", { id: "o1" });
        \\  let denied = null;
        \\  try { await db.get("secrets", "x"); } catch (e) { denied = e.code; }
        \\  return { a: await kv.get("a"), n, docs: page.docs.map(d => d.data), many: many.map(d => d && d.id), parent: child.included.orders.o1.data.total, idLength: id.length, denied };
        \\}
    ));
    // The child counts its host calls and sends them with the outcome.
    const calls = outcome.host_calls;
    try testing.expectEqual(@as(u32, 1), calls.calls[@backingInt(host_mod.CallKind.publish)]);
    try testing.expect(calls.calls[@backingInt(host_mod.CallKind.kv)] >= 3);
    try testing.expect(calls.calls[@backingInt(host_mod.CallKind.documents)] >= 3);
    try testing.expect(calls.calls[@backingInt(host_mod.CallKind.transactions)] >= 2);
    try expectBody(&outcome, "{\"a\":{\"n\":1},\"n\":5,\"docs\":[{\"total\":7,\"status\":\"paid\"}],\"many\":[null,\"o1\"],\"parent\":7,\"idLength\":32,\"denied\":\"permission-denied\"}");

    // The writes went to the store the supervisor holds.
    var document = (try kvstore.documents.get(&fixture.store, testing.allocator, "orders", "o1", .{})).?;
    defer document.deinit();
    try testing.expectEqual(@as(i64, 2), document.version);

    // A workflow start crosses to the supervisor, which checks the grant
    // and queues it in the transaction.
    const Workflows = struct {
        fn exists(_: ?*anyopaque, _: []const u8, name: []const u8) error{Storage}!bool {
            return std.mem.eql(u8, name, "orders");
        }
    };
    var starts = request(&fixture.store,
        \\import { start } from "tagline:workflow";
        \\import { transaction } from "tagline:data";
        \\export function handler() {
        \\  transaction(() => { start("orders", { id: "o1" }, { runId: "run-o1" }); });
        \\  let denied = null;
        \\  try { start("refunds", {}); } catch (e) { denied = e.code; }
        \\  return denied;
        \\}
    );
    starts.grants.workflows = &.{"orders"};
    starts.workflows = .{ .exists = Workflows.exists };
    var started = sup.invoke(starts);
    try testing.expectEqual(@as(u32, 2), started.host_calls.calls[@backingInt(host_mod.CallKind.workflows)]);
    try expectBody(&started, "\"permission-denied\"");

    // The process is reused for the same tenant.
    var traced = request(&fixture.store, "export const handler = (e, ctx) => [ctx.tenant, ctx.traceId, ctx.parentInvocationId];");
    traced.context.trace_id = "4bf92f3577b34da6a3ce929d0e0e4736";
    traced.context.parent_id = "parent-1";
    var again = sup.invoke(traced);
    try expectBody(&again, "[\"acme\",\"4bf92f3577b34da6a3ce929d0e0e4736\",\"parent-1\"]");
    try testing.expectEqual(@as(u64, 1), sup.spawned);
    // The start went to the store the supervisor holds.
    try testing.expectEqual(@as(i64, 2), try fixture.outboxCount());

    // A workflow task's context, and a thrown error's code, cross the
    // process boundary.
    var workflow = request(&fixture.store, "export const handler = (e, ctx) => { throw Object.assign(new Error(ctx.workflow.state), { code: 'no-stock' }); };");
    workflow.context.workflow_json = "{\"name\":\"orders\",\"runId\":\"r1\",\"state\":\"reserve\",\"attempt\":2}";
    var thrown = sup.invoke(workflow);
    defer thrown.deinit();
    try testing.expectEqual(runtime.FailureKind.exception, thrown.failure.?);
    try testing.expectEqualStrings("no-stock", thrown.error_code.?);
    try testing.expect(std.mem.find(u8, thrown.body, "reserve") != null);

    // A new tenant gets a new process.
    var other = request(null, "export const handler = (e, ctx) => ctx.tenant;");
    other.context.tenant = "globex";
    var switched = sup.invoke(other);
    try expectBody(&switched, "\"globex\"");
    try testing.expectEqual(@as(u64, 2), sup.spawned);
}

fn testStreamToken(context: ?*anyopaque, allocator: std.mem.Allocator, tenant: []const u8, channels: []const []const u8, ttl_ms: i64, send: bool) error{ OutOfMemory, InvalidStreamToken }![]u8 {
    _ = context;
    return std.fmt.allocPrint(allocator, "{s}:{s}:{d}:{}", .{ tenant, channels[0], ttl_ms, send });
}

fn testStreamSubscribers(context: ?*anyopaque, allocator: std.mem.Allocator, tenant: []const u8, pattern: []const u8) error{OutOfMemory}![]u8 {
    _ = context;
    return std.fmt.allocPrint(allocator, "{{\"{s}/{s}\":1}}", .{ tenant, pattern });
}

test "streamToken and streamSubscribers in the sandbox are checked and answered by the supervisor" {
    var sup = supervisor.Supervisor.init(testing.allocator, config());
    defer sup.deinit();
    var token_request = request(null,
        \\import { streamSubscribers, streamToken } from "tagline:events";
        \\export function handler() {
        \\  let denied;
        \\  try { streamToken("other"); } catch (e) { denied = e.code; }
        \\  try { streamSubscribers("o*"); } catch (e) { denied += "," + e.code; }
        \\  return [streamToken("board", { ttlSeconds: 5, send: true }), streamSubscribers("board"), denied];
        \\}
    );
    token_request.grants.publish = &.{"stream:board"};
    token_request.stream_tokens = .{ .issue = testStreamToken };
    token_request.stream_subscribers = .{ .list = testStreamSubscribers };
    var outcome = sup.invoke(token_request);
    try expectBody(&outcome, "[\"acme:board:5000:true\",{\"acme/board\":1},\"permission-denied,permission-denied\"]");
}

test "failures in the sandbox: handler errors, timeouts, rollbacks, a dead process" {
    var fixture = try Fixture.open();
    defer fixture.close();
    var sup = supervisor.Supervisor.init(testing.allocator, config());
    defer sup.deinit();

    var thrown = sup.invoke(request(null, "export function handler() { throw new Error('boom'); }"));
    try expectFailure(&thrown, .exception, "boom");

    var spin = request(null, "export function handler() { for (;;) {} }");
    spin.limits.cpu_time_ns = null;
    spin.limits.timeout_ns = 100 * std.time.ns_per_ms;
    var timed_out = sup.invoke(spin);
    try expectFailure(&timed_out, .timeout, "");
    try testing.expectEqual(@as(u64, 1), sup.spawned);

    // A transaction whose callback throws is rolled back.
    var rolled_back = sup.invoke(request(&fixture.store,
        \\import { transaction } from "tagline:data";
        \\export function handler() { transaction((tx) => { tx.put("lost", 1); throw new Error("abort"); }); }
    ));
    try expectFailure(&rolled_back, .exception, "abort");
    var check = sup.invoke(request(&fixture.store,
        \\import { kv } from "tagline:data";
        \\export async function handler() { return await kv.get("lost"); }
    ));
    try expectBody(&check, "null");

    // A process that stops answering is killed at the deadline plus grace.
    try os.process.kill(sup.process.?.pid, .STOP);
    var frozen = request(null, "export const handler = () => 0;");
    frozen.limits.timeout_ns = 100 * std.time.ns_per_ms;
    var killed = sup.invoke(frozen);
    try expectFailure(&killed, .timeout, "killed");
    try testing.expect(sup.process == null);
    var restarted = sup.invoke(request(null, "export const handler = () => 3;"));
    try expectBody(&restarted, "3");

    // A process that dies is replaced on the next invocation.
    try os.process.kill(sup.process.?.pid, .KILL);
    var dead = sup.invoke(request(null, "export const handler = () => 1;"));
    try expectFailure(&dead, .internal, "killed");
    var replaced = sup.invoke(request(null, "export const handler = () => 2;"));
    try expectBody(&replaced, "2");
    try testing.expectEqual(@as(u64, 3), sup.spawned);
}

test "logs from the sandbox reach the sink" {
    var sup = supervisor.Supervisor.init(testing.allocator, config());
    defer sup.deinit();
    const Capture = struct {
        lines: std.ArrayList(u8) = .empty,
        fn write(context: ?*anyopaque, level: runtime.LogLevel, _: *const runtime.Context, message: []const u8, fields: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.lines.print(testing.allocator, "{s}:{s}", .{ @tagName(level), message }) catch {};
            if (fields.len != 0) self.lines.print(testing.allocator, " {s}", .{fields}) catch {};
            self.lines.append(testing.allocator, '\n') catch {};
        }
    };
    var capture = Capture{};
    defer capture.lines.deinit(testing.allocator);
    var logged = request(null, "import { log } from 'tagline:log'; export function handler() { console.log('hello'); console.warn('careful'); log.child({ a: 1 }).info('paid', { b: 2 }); return 0; }");
    logged.log = .{ .context = &capture, .write = Capture.write };
    var outcome = sup.invoke(logged);
    try expectBody(&outcome, "0");
    try testing.expectEqualStrings("info:hello\nwarn:careful\ninfo:paid {\"a\":1,\"b\":2}\n", capture.lines.items);
}

const debugged_source =
    \\export function handler(event) {
    \\  const n = 21;
    \\  return n * 2;
    \\}
;

test "a debug run in the sandbox relays the protocol; waiting stops the kill timer" {
    var fixture = try Fixture.open();
    defer fixture.close();
    var script = debug_channel.Script.init(testing.allocator, &.{
        .{ .send = "{\"id\":1,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"handler.js\",\"lineNumber\":2}}" },
        .{ .after = "\"id\":1", .send = "{\"id\":2,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
        // Paused well past the timeout plus the kill grace.
        .{ .after = "\"Debugger.paused\"", .delay_ms = 1200, .send = "{\"id\":3,\"method\":\"Debugger.evaluateOnCallFrame\",\"params\":{\"callFrameId\":\"0\",\"expression\":\"n + 1\"}}" },
        .{ .after = "\"id\":3", .send = "{\"id\":4,\"method\":\"Debugger.resume\"}" },
    });
    script.polled = true;
    defer script.deinit();
    var debugged = request(&fixture.store, debugged_source);
    debugged.limits.timeout_ns = 200 * std.time.ns_per_ms;
    var outcome = debug_run.run(testing.allocator, script.channel(), debugged, .{
        .isolation = .process,
        .sandbox = config(),
        .database_path = fixture.path,
    });
    try expectBody(&outcome, "42");
    try testing.expect(script.find(&.{ "\"id\":1", "\"breakpointId\":\"1\"" }) != null);
    try testing.expect(script.find(&.{ "\"Debugger.paused\"", "\"lineNumber\":2" }) != null);
    try testing.expect(script.find(&.{ "\"id\":3", "\"value\":22" }) != null);
    try testing.expect(script.find(&.{ "\"Tagline.runFinished\"", "\"result\":42" }) != null);
}

test "a debug client that leaves aborts the run in the sandbox; the client's file URL reaches the child" {
    // The breakpoint names the client's own copy of the file.
    var script = debug_channel.Script.init(testing.allocator, &.{
        .{ .send = "{\"id\":1,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"file:///work/todo.js\",\"lineNumber\":2}}" },
        .{ .after = "\"id\":1", .send = "{\"id\":2,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
        .{ .after = "\"Debugger.paused\"", .close = true, .send = "" },
    });
    script.polled = true;
    defer script.deinit();
    var outcome = debug_run.run(testing.allocator, script.channel(), request(null, debugged_source), .{ .isolation = .process, .sandbox = config(), .source_url = "file:///work/todo.js" });
    try expectFailure(&outcome, .exception, "aborted by debugger");
    try testing.expect(script.find(&.{ "\"Debugger.paused\"", "\"url\":\"file:///work/todo.js\"" }) != null);
}
