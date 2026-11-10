const std = @import("std");
const async_kvstore = @import("kvstore_async");
const quickjs_kvstore = @import("kvstore_quickjs");
const qjs = quickjs_kvstore.c_api;
extern fn kvstore_js_undefined() qjs.JSValue;

const script = @import("build_options").script;
const expected =
    "profile {\"name\":\"Ada\",\"active\":true}\n" ++
    "missing null\n" ++
    "scan [{\"key\":{\"0\":112,\"1\":114,\"2\":111,\"3\":102,\"4\":105,\"5\":108,\"6\":101},\"value\":{\"name\":\"Ada\",\"active\":true}}]\n" ++
    "deleted true\n" ++
    "after-delete null\n" ++
    "undefined undefined\n";

var console_class_id: qjs.JSClassID = 0;
const console_class_def = qjs.JSClassDef{ .class_name = "ExampleConsole", .finalizer = null, .gc_mark = null, .call = null, .exotic = null };

const Poster = struct {
    allocator: std.mem.Allocator,
    mutex: std.atomic.Mutex = .unlocked,
    completions: std.ArrayListUnmanaged(async_kvstore.Completion) = .empty,

    fn post(context: ?*anyopaque, item: async_kvstore.Completion) bool {
        const self: *@This() = @ptrCast(@alignCast(context.?));
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();
        self.completions.append(self.allocator, item) catch return false;
        return true;
    }

    fn drain(self: *@This()) void {
        while (true) {
            while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
            if (self.completions.items.len == 0) {
                self.mutex.unlock();
                return;
            }
            const item = self.completions.orderedRemove(0);
            self.mutex.unlock();
            var completion = item;
            completion.deliver();
        }
    }

    fn deinit(self: *@This()) void {
        self.drain();
        self.completions.deinit(self.allocator);
    }
};

const Logs = struct {
    allocator: std.mem.Allocator,
    lines: std.ArrayListUnmanaged([]u8) = .empty,
    failed: bool = false,

    fn deinit(self: *@This()) void {
        for (self.lines.items) |line| self.allocator.free(line);
        self.lines.deinit(self.allocator);
    }
};

fn appendValue(ctx: *qjs.JSContext, output: *std.ArrayListUnmanaged(u8), allocator: std.mem.Allocator, value: qjs.JSValueConst) !void {
    if (qjs.JS_IsUndefined(value)) return output.appendSlice(allocator, "undefined");
    if (qjs.JS_IsNull(value)) return output.appendSlice(allocator, "null");
    if (qjs.JS_IsString(value)) {
        var len: usize = 0;
        const text = qjs.JS_ToCStringLen2(ctx, &len, value, false) orelse return error.InvalidValue;
        defer qjs.JS_FreeCString(ctx, text);
        return output.appendSlice(allocator, text[0..len]);
    }
    const undefined_value = kvstore_js_undefined();
    const json = qjs.JS_JSONStringify(ctx, value, undefined_value, undefined_value);
    if (qjs.JS_IsException(json)) return error.InvalidValue;
    defer qjs.JS_FreeValue(ctx, json);
    var len: usize = 0;
    const text = qjs.JS_ToCStringLen2(ctx, &len, json, false) orelse return error.InvalidValue;
    defer qjs.JS_FreeCString(ctx, text);
    return output.appendSlice(allocator, text[0..len]);
}

fn consoleLog(maybe_ctx: ?*qjs.JSContext, this_val: qjs.JSValue, argc: c_int, argv: [*c]qjs.JSValue, _: c_int, data: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
    const ctx = maybe_ctx.?;
    const logs: *Logs = @ptrCast(@alignCast(qjs.JS_GetOpaque(data[0], console_class_id).?));
    var line: std.ArrayListUnmanaged(u8) = .empty;
    defer line.deinit(logs.allocator);
    for (0..@intCast(argc)) |index| {
        if (index != 0) line.append(logs.allocator, ' ') catch {
            logs.failed = true;
            return qjs.JS_ThrowOutOfMemory(ctx);
        };
        appendValue(ctx, &line, logs.allocator, argv[index]) catch {
            logs.failed = true;
            return qjs.JS_ThrowTypeError(ctx, "console value cannot be formatted");
        };
    }
    line.append(logs.allocator, '\n') catch {
        logs.failed = true;
        return qjs.JS_ThrowOutOfMemory(ctx);
    };
    const owned = logs.allocator.dupe(u8, line.items) catch {
        logs.failed = true;
        return qjs.JS_ThrowOutOfMemory(ctx);
    };
    logs.lines.append(logs.allocator, owned) catch {
        logs.allocator.free(owned);
        logs.failed = true;
        return qjs.JS_ThrowOutOfMemory(ctx);
    };
    _ = this_val;
    return kvstore_js_undefined();
}

fn installConsole(ctx: *qjs.JSContext, logs: *Logs) !void {
    const runtime = qjs.JS_GetRuntime(ctx);
    // QuickJS class IDs belong to a runtime; do not reuse the ID from an
    // earlier isolated example run.
    console_class_id = 0;
    _ = qjs.JS_NewClassID(runtime, &console_class_id);
    if (qjs.JS_NewClass(runtime, console_class_id, &console_class_def) < 0) return error.OutOfMemory;
    const holder = qjs.JS_NewObjectClass(ctx, console_class_id);
    if (qjs.JS_IsException(holder)) return error.OutOfMemory;
    _ = qjs.JS_SetOpaque(holder, logs);
    var data = [_]qjs.JSValue{holder};
    const log = qjs.JS_NewCFunctionData(ctx, &consoleLog, 0, 0, 1, &data);
    qjs.JS_FreeValue(ctx, holder);
    if (qjs.JS_IsException(log)) return error.OutOfMemory;
    const console = qjs.JS_NewObject(ctx);
    if (qjs.JS_IsException(console) or qjs.JS_SetPropertyStr(ctx, console, "log", log) < 0) return error.OutOfMemory;
    const global = qjs.JS_GetGlobalObject(ctx);
    if (qjs.JS_SetPropertyStr(ctx, global, "console", console) < 0) return error.OutOfMemory;
    qjs.JS_FreeValue(ctx, global);
}

fn pump(ctx: *qjs.JSContext, poster: *Poster) void {
    poster.drain();
    while (true) {
        var job_ctx: ?*qjs.JSContext = null;
        if (qjs.JS_ExecutePendingJob(qjs.JS_GetRuntime(ctx), &job_ctx) <= 0) break;
    }
}

fn scriptDiagnostic(ctx: *qjs.JSContext, source_name: []const u8, exception: qjs.JSValue) ![]u8 {
    defer qjs.JS_FreeValue(ctx, exception);
    var length: usize = 0;
    const text = qjs.JS_ToCStringLen2(ctx, &length, exception, false) orelse return error.InvalidValue;
    defer qjs.JS_FreeCString(ctx, text);

    var diagnostic: std.ArrayListUnmanaged(u8) = .empty;
    errdefer diagnostic.deinit(std.testing.allocator);
    try diagnostic.appendSlice(std.testing.allocator, source_name);
    try diagnostic.appendSlice(std.testing.allocator, ": ");
    try diagnostic.appendSlice(std.testing.allocator, text[0..length]);
    return diagnostic.toOwnedSlice(std.testing.allocator);
}

fn runExample() !void {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(path);
    const db_path = try std.fs.path.join(allocator, &.{ path, "example.db" });
    defer allocator.free(db_path);

    var poster = Poster{ .allocator = allocator };
    defer poster.deinit();
    var logs = Logs{ .allocator = allocator };
    defer logs.deinit();
    var store = try async_kvstore.AsyncStore.init(allocator, db_path, &.{}, Poster.post, &poster, 4);
    // The fallback covers failures before the QuickJS binding is initialized.
    // Once the binding exists, the lifecycle defer below owns the complete
    // close/drain/store/binding teardown sequence.
    var store_released = false;
    defer {
        if (!store_released) {
            store.deinit();
            store_released = true;
        }
    }
    const runtime = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    defer qjs.JS_FreeRuntime(runtime);
    const ctx = qjs.JS_NewContext(runtime) orelse return error.OutOfMemory;
    defer qjs.JS_FreeContext(ctx);
    try installConsole(ctx, &logs);
    var binding = try quickjs_kvstore.Runtime.init(allocator, ctx, store, try quickjs_kvstore.Capability.init("example-tenant", "host-token", "examples"));
    defer {
        binding.close();
        poster.drain();
        store.drainDropped();
        store.deinit();
        store_released = true;
        binding.deinit();
    }
    const collection = binding.collection();
    const global = qjs.JS_GetGlobalObject(ctx);
    try std.testing.expect(qjs.JS_SetPropertyStr(ctx, global, "collection", collection) >= 0);
    qjs.JS_FreeValue(ctx, global);
    const result = qjs.JS_Eval(ctx, script.ptr, script.len, "storage.js", qjs.JS_EVAL_TYPE_GLOBAL);
    if (qjs.JS_IsException(result)) {
        const diagnostic = try scriptDiagnostic(ctx, "storage.js", qjs.JS_GetException(ctx));
        defer allocator.free(diagnostic);
        std.debug.print("QuickJS script evaluation failed: {s}\n", .{diagnostic});
        return error.ScriptEvaluation;
    }
    // The evaluated top-level Promise is owned on every path after a
    // successful evaluation, including rejection, timeout, and assertion
    // failures below.
    defer qjs.JS_FreeValue(ctx, result);
    var spins: usize = 0;
    while (qjs.JS_PromiseState(ctx, result) == qjs.JS_PROMISE_PENDING) : (spins += 1) {
        if (spins == 100000) return error.PromiseDidNotSettle;
        pump(ctx, &poster);
        std.Thread.yield() catch {};
    }
    pump(ctx, &poster);
    const state = qjs.JS_PromiseState(ctx, result);
    if (state == qjs.JS_PROMISE_REJECTED) {
        const diagnostic = try scriptDiagnostic(ctx, "storage.js", qjs.JS_PromiseResult(ctx, result));
        defer allocator.free(diagnostic);
        std.debug.print("QuickJS script Promise rejected: {s}\n", .{diagnostic});
        return error.ScriptRejected;
    }
    try std.testing.expectEqual(@as(c_uint, qjs.JS_PROMISE_FULFILLED), state);
    try std.testing.expect(!logs.failed);
    var transcript: std.ArrayListUnmanaged(u8) = .empty;
    defer transcript.deinit(allocator);
    for (logs.lines.items) |line| try transcript.appendSlice(allocator, line);
    std.debug.print("QuickJS storage example transcript:\n{s}", .{transcript.items});
    try std.testing.expectEqualStrings(expected, transcript.items);
    const cleanup = qjs.JS_GetGlobalObject(ctx);
    _ = qjs.JS_SetPropertyStr(ctx, cleanup, "collection", kvstore_js_undefined());
    _ = qjs.JS_SetPropertyStr(ctx, cleanup, "console", kvstore_js_undefined());
    qjs.JS_FreeValue(ctx, cleanup);
    qjs.JS_RunGC(runtime);
}

test "checked-in QuickJS storage example prints its transcript" {
    try runExample();
}

test "checked-in QuickJS storage example is isolated across runs" {
    try runExample();
    try runExample();
}

test "QuickJS example diagnostics retain the script source name" {
    const runtime = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
    defer qjs.JS_FreeRuntime(runtime);
    const ctx = qjs.JS_NewContext(runtime) orelse return error.OutOfMemory;
    defer qjs.JS_FreeContext(ctx);

    const parse_result = qjs.JS_Eval(ctx, "(() => {".ptr, "(() => {".len, "storage.js", qjs.JS_EVAL_TYPE_GLOBAL);
    try std.testing.expect(qjs.JS_IsException(parse_result));
    const parse_diagnostic = try scriptDiagnostic(ctx, "storage.js", qjs.JS_GetException(ctx));
    defer std.testing.allocator.free(parse_diagnostic);
    try std.testing.expect(std.mem.startsWith(u8, parse_diagnostic, "storage.js: "));

    const rejected = qjs.JS_Eval(ctx, "Promise.reject(new Error('boom'))".ptr, "Promise.reject(new Error('boom'))".len, "storage.js", qjs.JS_EVAL_TYPE_GLOBAL);
    defer qjs.JS_FreeValue(ctx, rejected);
    try std.testing.expectEqual(@as(c_uint, qjs.JS_PROMISE_REJECTED), qjs.JS_PromiseState(ctx, rejected));
    const rejection_diagnostic = try scriptDiagnostic(ctx, "storage.js", qjs.JS_PromiseResult(ctx, rejected));
    defer std.testing.allocator.free(rejection_diagnostic);
    try std.testing.expect(std.mem.startsWith(u8, rejection_diagnostic, "storage.js: "));
}
