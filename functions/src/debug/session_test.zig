//! Debugger core tests (ADR-0013): a scripted client drives a real run
//! through `runtime.invoke` with `Request.debug`.

const std = @import("std");
const bundle_mod = @import("../bundle.zig");
const runtime = @import("../runtime.zig");
const session_mod = @import("session.zig");
const channel = @import("channel.zig");

const testing = std.testing;
const Step = channel.Script.Step;

const source =
    \\export function handler(event) {
    \\  const base = 10;
    \\  let total = add(base, event.n);
    \\  total = total * 2;
    \\  return { total };
    \\}
    \\function add(a, b) {
    \\  let sum = a + b;
    \\  return sum;
    \\}
;

const Run = struct {
    script: channel.Script,
    session: session_mod.Session,
    outcome: runtime.Outcome = undefined,

    fn start(self: *Run, steps: []const Step, run_request: runtime.Request) void {
        self.startShown(steps, run_request, null);
    }

    /// Like `start`, with the client shown `source_url` for the function.
    fn startShown(self: *Run, steps: []const Step, run_request: runtime.Request, source_url: ?[]const u8) void {
        self.script = channel.Script.init(testing.allocator, steps);
        self.session = session_mod.Session.init(testing.allocator, self.script.channel());
        self.session.source_url = source_url;
        var debugged = run_request;
        debugged.debug = &self.session;
        self.outcome = runtime.invoke(testing.allocator, debugged);
    }

    fn deinit(self: *Run) void {
        self.outcome.deinit();
        self.session.deinit();
        self.script.deinit();
    }

    fn expectResult(self: *Run, expected: []const u8) !void {
        if (self.script.failure) |step| {
            std.debug.print("the run never sent what this step waits for: {s}\nsent:\n{s}\n", .{ step, self.script.sent.items });
            return error.TestUnexpectedResult;
        }
        if (self.outcome.failure != null or !std.mem.eql(u8, self.outcome.body, expected)) {
            std.debug.print("expected {s}, got {?} {s}\nsent:\n{s}\n", .{ expected, self.outcome.failure, self.outcome.body, self.script.sent.items });
            return error.TestUnexpectedResult;
        }
    }

    fn expectSent(self: *const Run, needles: []const []const u8) !void {
        if (self.script.find(needles) == null) {
            std.debug.print("no message contains all of {any}; sent:\n{s}\n", .{ needles, self.script.sent.items });
            return error.TestUnexpectedResult;
        }
    }

    /// The 0-based line of the top frame of each pause, in order.
    fn pauseLines(self: *const Run, buffer: []i64) []i64 {
        var n: usize = 0;
        var lines = std.mem.splitScalar(u8, self.script.sent.items, '\n');
        while (lines.next()) |line| {
            if (!std.mem.startsWith(u8, line, "{\"method\":\"Debugger.paused\"")) continue;
            const key = "\"lineNumber\":";
            const at = (std.mem.find(u8, line, key) orelse continue) + key.len;
            var end = at;
            while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
            if (n < buffer.len) {
                buffer[n] = std.fmt.parseInt(i64, line[at..end], 10) catch -1;
                n += 1;
            }
        }
        return buffer[0..n];
    }
};

fn request(event_json: []const u8, script_source: []const u8) runtime.Request {
    return .{
        .source = script_source,
        .event_json = event_json,
        .context = .{ .invocation_id = "inv-1", .function_name = "hello", .tenant = "acme", .trigger = "debug" },
        .limits = .{ .timeout_ns = 2 * std.time.ns_per_s, .cpu_time_ns = 50 * std.time.ns_per_ms },
    };
}

test "a breakpoint pauses with frames and scopes; evaluate and set a variable" {
    var run: Run = undefined;
    run.start(&.{
        .{ .send = "{\"id\":1,\"method\":\"Debugger.enable\"}" },
        .{ .send = "{\"id\":2,\"method\":\"Runtime.enable\"}" },
        .{ .send = "{\"id\":3,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"handler.js\",\"lineNumber\":8}}" },
        .{ .send = "{\"id\":4,\"method\":\"Debugger.getScriptSource\",\"params\":{\"scriptId\":\"1\"}}" },
        .{ .send = "{\"id\":5,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":6,\"method\":\"Runtime.getProperties\",\"params\":{\"objectId\":\"1\",\"ownProperties\":true}}" },
        .{ .after = "\"id\":6", .send = "{\"id\":7,\"method\":\"Debugger.evaluateOnCallFrame\",\"params\":{\"callFrameId\":\"0\",\"expression\":\"sum * 100\"}}" },
        .{ .after = "\"id\":7", .send = "{\"id\":8,\"method\":\"Debugger.evaluateOnCallFrame\",\"params\":{\"callFrameId\":\"1\",\"expression\":\"base + event.n\"}}" },
        .{ .after = "\"id\":8", .send = "{\"id\":9,\"method\":\"Debugger.setVariableValue\",\"params\":{\"scopeNumber\":0,\"variableName\":\"sum\",\"newValue\":{\"value\":100},\"callFrameId\":\"0\"}}" },
        .{ .after = "\"id\":9", .send = "{\"id\":10,\"method\":\"Debugger.setVariableValue\",\"params\":{\"scopeNumber\":0,\"variableName\":\"nothing\",\"newValue\":{\"value\":1},\"callFrameId\":\"0\"}}" },
        .{ .after = "\"id\":10", .send = "{\"id\":11,\"method\":\"Runtime.getProperties\",\"params\":{\"objectId\":\"1\"}}" },
        .{ .after = "\"id\":11", .send = "{\"id\":12,\"method\":\"Debugger.resume\"}" },
    }, request("{\"n\":5}", source));
    defer run.deinit();
    try run.expectResult("{\"total\":200}");

    try run.expectSent(&.{ "\"Debugger.scriptParsed\"", "\"url\":\"handler.js\"", "\"scriptId\":\"1\"" });
    try run.expectSent(&.{"\"Runtime.executionContextCreated\""});
    try run.expectSent(&.{ "\"id\":3", "\"breakpointId\":\"1\"", "{\"scriptId\":\"1\",\"lineNumber\":8,\"columnNumber\":0}" });
    try run.expectSent(&.{ "\"id\":4", "\"scriptSource\":\"export function handler" });
    // Paused in add, called from handler at line 3.
    try run.expectSent(&.{ "\"Debugger.paused\"", "\"reason\":\"other\"", "\"hitBreakpoints\":[\"1\"]", "\"functionName\":\"add\",\"location\":{\"scriptId\":\"1\",\"lineNumber\":8", "\"functionName\":\"handler\",\"location\":{\"scriptId\":\"1\",\"lineNumber\":2", "\"type\":\"local\"", "\"type\":\"global\"" });
    try run.expectSent(&.{ "\"id\":6", "{\"name\":\"a\",\"value\":{\"type\":\"number\",\"value\":10", "{\"name\":\"sum\",\"value\":{\"type\":\"number\",\"value\":15" });
    try run.expectSent(&.{ "\"id\":7", "\"value\":1500" });
    try run.expectSent(&.{ "\"id\":8", "\"value\":15" });
    try run.expectSent(&.{ "\"id\":9", "\"result\":{}" });
    try run.expectSent(&.{ "\"id\":10", "\"error\"", "no such variable" });
    try run.expectSent(&.{ "\"id\":11", "{\"name\":\"sum\",\"value\":{\"type\":\"number\",\"value\":100" });
    try run.expectSent(&.{"\"Debugger.resumed\""});
}

test "a client's own file: shown as the script's URL, and its breakpoints apply" {
    // VS Code sets breakpoints in a local file with a regex for its file
    // URL or path; the function was deployed under another name.
    var run: Run = undefined;
    run.startShown(&.{
        .{ .send = "{\"id\":1,\"method\":\"Debugger.enable\"}" },
        .{ .send = "{\"id\":2,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"urlRegex\":\"[fF][iI][lL][eE]:\\\\/\\\\/\\\\/home\\\\/me\\\\/app\\\\/todo\\\\.js|\\\\/home\\\\/me\\\\/app\\\\/todo\\\\.js\",\"lineNumber\":8}}" },
        .{ .send = "{\"id\":3,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":4,\"method\":\"Debugger.resume\"}" },
    }, request("{\"n\":5}", source), "file:///home/me/app/todo.js");
    defer run.deinit();
    try run.expectResult("{\"total\":30}");
    try run.expectSent(&.{ "\"Debugger.scriptParsed\"", "\"url\":\"file:///home/me/app/todo.js\"" });
    try run.expectSent(&.{ "\"id\":2", "{\"scriptId\":\"1\",\"lineNumber\":8,\"columnNumber\":0}" });
    try run.expectSent(&.{ "\"Debugger.paused\"", "\"functionName\":\"add\"", "\"url\":\"file:///home/me/app/todo.js\"" });
    // Errors keep the engine's name.
    try testing.expect(std.mem.find(u8, run.script.sent.items, "\"url\":\"handler.js\"") == null);
}

test "a function of several files: each is shown as its own file, and breakpoints in an imported one apply" {
    const files = [_]bundle_mod.File{
        .{ .path = "./todo.js", .source =
        \\import { add } from "./lib/math.js";
        \\export function handler(event) {
        \\  return { total: add(event.n, 1) };
        \\}
        },
        .{ .path = "./lib/math.js", .source =
        \\export function add(a, b) {
        \\  const sum = a + b;
        \\  return sum;
        \\}
        },
    };
    const blob = try bundle_mod.encode(testing.allocator, "./todo.js", &files);
    defer testing.allocator.free(blob);
    var run: Run = undefined;
    run.startShown(&.{
        .{ .send = "{\"id\":1,\"method\":\"Debugger.enable\"}" },
        .{ .send = "{\"id\":2,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"urlRegex\":\"^file:\\\\/\\\\/\\\\/home\\\\/me\\\\/app\\\\/lib\\\\/math\\\\.js($|\\\\?)\",\"lineNumber\":2}}" },
        .{ .send = "{\"id\":3,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":4,\"method\":\"Debugger.resume\"}" },
    }, request("{\"n\":5}", blob), "file:///home/me/app/todo.js");
    defer run.deinit();
    try run.expectResult("{\"total\":6}");
    try run.expectSent(&.{ "\"Debugger.scriptParsed\"", "\"url\":\"file:///home/me/app/todo.js\"" });
    try run.expectSent(&.{ "\"Debugger.scriptParsed\"", "\"url\":\"file:///home/me/app/lib/math.js\"" });
    try run.expectSent(&.{ "\"Debugger.paused\"", "\"functionName\":\"add\"", "\"url\":\"file:///home/me/app/lib/math.js\"", "\"lineNumber\":2", "\"functionName\":\"handler\"", "\"url\":\"file:///home/me/app/todo.js\"" });
}

test "inside async functions: locals are shown, and evaluation and setting a variable work" {
    // Handlers and route callbacks are usually async; their frames hold an
    // async function, not a plain one.
    const async_source =
        \\export async function handler(event) {
        \\  const a = await Promise.resolve(2);
        \\  let b = a + event.n;
        \\  return b;
        \\}
    ;
    var run: Run = undefined;
    run.start(&.{
        .{ .send = "{\"id\":1,\"method\":\"Debugger.enable\"}" },
        .{ .send = "{\"id\":2,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"handler.js\",\"lineNumber\":3}}" },
        .{ .send = "{\"id\":3,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":4,\"method\":\"Runtime.getProperties\",\"params\":{\"objectId\":\"1\",\"ownProperties\":true}}" },
        .{ .after = "\"id\":4", .send = "{\"id\":5,\"method\":\"Debugger.evaluateOnCallFrame\",\"params\":{\"callFrameId\":\"0\",\"expression\":\"a * 10 + b\"}}" },
        .{ .after = "\"id\":5", .send = "{\"id\":6,\"method\":\"Debugger.setVariableValue\",\"params\":{\"scopeNumber\":0,\"variableName\":\"b\",\"newValue\":{\"value\":100},\"callFrameId\":\"0\"}}" },
        .{ .after = "\"id\":6", .send = "{\"id\":7,\"method\":\"Debugger.resume\"}" },
    }, request("{\"n\":5}", async_source));
    defer run.deinit();
    try run.expectResult("100");
    try run.expectSent(&.{ "\"id\":4", "{\"name\":\"a\",\"value\":{\"type\":\"number\",\"value\":2", "{\"name\":\"b\",\"value\":{\"type\":\"number\",\"value\":7" });
    try run.expectSent(&.{ "\"id\":5", "\"value\":27" });
    try run.expectSent(&.{ "\"id\":6", "\"result\":{}" });
}

test "step into, out and over" {
    var run: Run = undefined;
    run.start(&.{
        .{ .send = "{\"id\":1,\"method\":\"Debugger.enable\"}" },
        .{ .send = "{\"id\":2,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"urlRegex\":\"handler\\\\.js$\",\"lineNumber\":2}}" },
        .{ .send = "{\"id\":3,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":4,\"method\":\"Debugger.stepInto\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":5,\"method\":\"Debugger.stepOver\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":6,\"method\":\"Debugger.stepOut\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":7,\"method\":\"Debugger.stepOver\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":8,\"method\":\"Debugger.resume\"}" },
    }, request("{\"n\":1}", source));
    defer run.deinit();
    try run.expectResult("{\"total\":22}");
    try run.expectSent(&.{ "\"id\":2", "\"locations\":[{\"scriptId\":\"1\"" });
    var buffer: [8]i64 = undefined;
    // Breakpoint at line 3; into add at 8; over to 9; out to handler's
    // next statement at 4; over to 5.
    try testing.expectEqualSlices(i64, &.{ 2, 7, 8, 3, 4 }, run.pauseLines(&buffer));
    try testing.expectEqual(@as(usize, 4), run.script.count("\"reason\":\"step\""));
}

test "stepping does not stop in built-in modules, which show in the stack" {
    var run: Run = undefined;
    run.start(&.{
        .{ .send = "{\"id\":1,\"method\":\"Debugger.enable\"}" },
        .{ .send = "{\"id\":2,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"handler.js\",\"lineNumber\":7}}" },
        .{ .send = "{\"id\":3,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":4,\"method\":\"Debugger.stepInto\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":5,\"method\":\"Debugger.resume\"}" },
    }, request("{}",
        \\import { Router } from "tagline:http";
        \\const app = new Router();
        \\app.get("/users/:id", (req, res) => {
        \\  return res.json({ id: req.params.id });
        \\});
        \\const route = app.handler();
        \\export async function handler(event, context) {
        \\  const response = await route({ method: "GET", path: "/users/7", rawPath: "/", rawQueryString: "", query: {}, headers: {}, cookies: {}, body: null, isBase64Encoded: false, requestContext: {} }, context);
        \\  return response.statusCode;
        \\}
    ));
    defer run.deinit();
    try run.expectResult("200");
    var buffer: [4]i64 = undefined;
    // From the call into the router, the next stop is the route handler.
    try testing.expectEqualSlices(i64, &.{ 7, 3 }, run.pauseLines(&buffer));
    try run.expectSent(&.{ "\"Debugger.scriptParsed\"", "\"url\":\"tagline:http\"" });
    const step = run.script.find(&.{ "\"Debugger.paused\"", "\"reason\":\"step\"" }) orelse return error.TestUnexpectedResult;
    try testing.expect(std.mem.find(u8, step, "\"url\":\"tagline:http\"") != null);
}

test "debugger statements, pause on exceptions, and Debugger.pause while running" {
    var run: Run = undefined;
    run.start(&.{
        .{ .send = "{\"id\":1,\"method\":\"Debugger.enable\"}" },
        .{ .send = "{\"id\":2,\"method\":\"Debugger.setPauseOnExceptions\",\"params\":{\"state\":\"all\"}}" },
        .{ .send = "{\"id\":3,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
        .{ .running = true, .send = "{\"id\":4,\"method\":\"Debugger.pause\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":5,\"method\":\"Debugger.resume\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":6,\"method\":\"Debugger.resume\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":7,\"method\":\"Debugger.resume\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":8,\"method\":\"Debugger.evaluateOnCallFrame\",\"params\":{\"callFrameId\":\"0\",\"expression\":\"x\"}}" },
        .{ .after = "\"id\":8", .send = "{\"id\":9,\"method\":\"Debugger.resume\"}" },
    }, request("{}",
        \\export function handler() {
        \\  let x = 1;
        \\  debugger;
        \\  try { JSON.parse("{"); } catch (e) { x = 2; }
        \\  throw new Error("bad " + x);
        \\}
    ));
    defer run.deinit();
    try testing.expectEqual(@as(?runtime.FailureKind, .exception), run.outcome.failure);
    try testing.expect(std.mem.find(u8, run.outcome.body, "Error: bad 2") != null);
    var buffer: [8]i64 = undefined;
    // Debugger.pause at the first statement, `debugger;`, the parse error,
    // the throw.
    try testing.expectEqualSlices(i64, &.{ 1, 2, 3, 4 }, run.pauseLines(&buffer));
    try testing.expectEqual(@as(usize, 2), run.script.count("\"reason\":\"exception\""));
    try run.expectSent(&.{ "\"reason\":\"exception\"", "\"data\":{\"type\":\"object\",\"subtype\":\"error\"", "SyntaxError" });
    try run.expectSent(&.{ "\"id\":8", "\"value\":2" });
}

test "pause on uncaught exceptions skips those a try block of the function catches" {
    var run: Run = undefined;
    run.start(&.{
        .{ .send = "{\"id\":1,\"method\":\"Debugger.enable\"}" },
        .{ .send = "{\"id\":2,\"method\":\"Debugger.setPauseOnExceptions\",\"params\":{\"state\":\"uncaught\"}}" },
        .{ .send = "{\"id\":3,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":4,\"method\":\"Debugger.resume\"}" },
    }, request("{}",
        \\function fail(m) { throw new Error(m); }
        \\export function handler() {
        \\  try { fail("caught by the caller"); } catch (e) {}
        \\  for (const v of [1]) { try { fail("in a loop"); } catch (e) {} }
        \\  try {
        \\    try { fail("through finally"); } finally {}
        \\  } catch (e) {}
        \\  try { JSON.parse("{"); } catch (e) {}
        \\  try { try { fail("x"); } catch (e) { fail("rethrown"); } } catch (e) {}
        \\  fail("uncaught");
        \\}
    ));
    defer run.deinit();
    try testing.expectEqual(@as(?runtime.FailureKind, .exception), run.outcome.failure);
    var buffer: [8]i64 = undefined;
    try testing.expectEqualSlices(i64, &.{0}, run.pauseLines(&buffer));
    try run.expectSent(&.{ "\"reason\":\"exception\"", "Error: uncaught" });
}

test "an error the router turns into a 500 is uncaught; the function's own catch is not" {
    var run: Run = undefined;
    run.start(&.{
        .{ .send = "{\"id\":1,\"method\":\"Debugger.enable\"}" },
        .{ .send = "{\"id\":2,\"method\":\"Debugger.setPauseOnExceptions\",\"params\":{\"state\":\"uncaught\"}}" },
        .{ .send = "{\"id\":3,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":4,\"method\":\"Debugger.resume\"}" },
    }, request("{}",
        \\import { Router } from "tagline:http";
        \\const app = new Router();
        \\app.get("/boom", async (req, res) => {
        \\  try { JSON.parse("{"); } catch (e) {}
        \\  throw new Error("boom");
        \\});
        \\const route = app.handler();
        \\export async function handler(event, context) {
        \\  const response = await route({ method: "GET", path: "/boom", rawPath: "/", rawQueryString: "", query: {}, headers: {}, cookies: {}, body: null, isBase64Encoded: false, requestContext: {} }, context);
        \\  return response.statusCode;
        \\}
    ));
    defer run.deinit();
    try run.expectResult("500");
    var buffer: [4]i64 = undefined;
    try testing.expectEqualSlices(i64, &.{4}, run.pauseLines(&buffer));
}

test "time stops while paused; evaluations have their own limit" {
    var limited = request("{\"n\":1}", source);
    limited.limits.timeout_ns = 150 * std.time.ns_per_ms;
    var run: Run = undefined;
    run.start(&.{
        .{ .send = "{\"id\":1,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"handler.js\",\"lineNumber\":3}}" },
        .{ .send = "{\"id\":2,\"method\":\"Runtime.evaluate\",\"params\":{\"expression\":\"1 + 1\"}}" },
        .{ .delay_ms = 200, .send = "{\"id\":3,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
        .{ .after = "\"Debugger.paused\"", .send = "{\"id\":4,\"method\":\"Debugger.evaluateOnCallFrame\",\"params\":{\"callFrameId\":\"0\",\"expression\":\"for (;;) {}\"}}" },
        .{ .after = "\"id\":4", .delay_ms = 200, .send = "{\"id\":5,\"method\":\"Debugger.resume\"}" },
    }, limited);
    defer run.deinit();
    try run.expectResult("{\"total\":22}");
    try run.expectSent(&.{ "\"id\":2", "\"value\":2" });
    try run.expectSent(&.{ "\"id\":4", "\"exceptionDetails\"", "interrupted" });
}

test "a client that disconnects aborts the run" {
    {
        var run: Run = undefined;
        run.start(&.{}, request("{\"n\":1}", source));
        defer run.deinit();
        try testing.expectEqual(@as(?runtime.FailureKind, .cancelled), run.outcome.failure);
    }
    {
        var run: Run = undefined;
        run.start(&.{
            .{ .send = "{\"id\":1,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"handler.js\",\"lineNumber\":8}}" },
            .{ .send = "{\"id\":2,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
        }, request("{\"n\":1}", source));
        defer run.deinit();
        try testing.expectEqual(@as(?runtime.FailureKind, .exception), run.outcome.failure);
        try testing.expect(std.mem.find(u8, run.outcome.body, "aborted by debugger") != null);
    }
}

test "unknown methods answer an empty result; bad requests an error" {
    var run: Run = undefined;
    run.start(&.{
        .{ .send = "{\"id\":1,\"method\":\"Profiler.enable\"}" },
        .{ .send = "not json" },
        .{ .send = "{\"id\":2,\"method\":\"Debugger.getScriptSource\",\"params\":{\"scriptId\":\"9\"}}" },
        .{ .send = "{\"id\":3,\"method\":\"Debugger.stepOver\"}" },
        .{ .send = "{\"id\":4,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
    }, request("{\"n\":1}", source));
    defer run.deinit();
    try run.expectResult("{\"total\":22}");
    try run.expectSent(&.{"{\"id\":1,\"result\":{}}"});
    try run.expectSent(&.{"{\"id\":2,\"error\":{\"code\":-32000,\"message\":\"no such script\"}}"});
    try run.expectSent(&.{ "\"id\":3", "not paused" });
}
