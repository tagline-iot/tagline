//! Invokes one function: loads an ES-module bundle into a fresh QuickJS
//! runtime, calls its exported handler with a JSON event and a context
//! object, drives the job queue until the result settles, and returns the
//! result as JSON.
//!
//! Scripts can import only the `tagline:` host modules:
//!
//! - `tagline:data` exports `kv` (Promise-returning get/put/delete/increment/
//!   scan) and `transaction(fn)`, which runs `fn(tx)` synchronously inside a
//!   SQLite write transaction.
//! - `tagline:events` exports `publish(destination, type, payload)`, which
//!   enqueues an outbox event to a destination granted by the manifest.
//! - `tagline:log` exports `log` (and `debug`/`info`/`warn`/`error`);
//!   `console` logs to the same sink.
//!
//! Storage calls run synchronously on the calling thread, which owns the
//! store; the `kv` API returns Promises so storage can move off-thread later
//! without changing scripts. Nothing is outstanding when `invoke` returns, so
//! the runtime is freed immediately.

const std = @import("std");
const quickjs = @import("quickjs");
const kvstore = @import("kvstore");
const envelope = @import("envelope.zig");
const manifest_mod = @import("manifest.zig");
const qjs = quickjs.c_api;

pub const Limits = struct {
    memory_bytes: usize = 32 * 1024 * 1024,
    stack_bytes: usize = 1024 * 1024,
    /// CPU time for each execution step (the handler call and each job).
    cpu_time_ns: ?u64 = 100 * std.time.ns_per_ms,
    /// Wall-clock bound on the whole invocation.
    timeout_ns: u64 = 5 * std.time.ns_per_s,
    max_source_bytes: usize = 1024 * 1024,
    max_event_bytes: usize = 1024 * 1024,
    max_result_bytes: usize = 1024 * 1024,
    max_log_bytes: usize = 64 * 1024,
    max_published_events: usize = 64,
    max_key_bytes: usize = 1024,
    max_value_bytes: usize = 256 * 1024,
    max_payload_bytes: usize = 256 * 1024,
    max_scan_limit: usize = 1000,
};

pub const Grants = struct {
    kv_read: bool = false,
    kv_write: bool = false,
    /// Destinations `publish` may target, matched exactly.
    publish: []const []const u8 = &.{},

    fn allowsPublish(self: Grants, destination: []const u8) bool {
        for (self.publish) |granted| if (std.mem.eql(u8, granted, destination)) return true;
        return false;
    }
};

/// Fields of the `context` argument. Borrowed for the invocation.
pub const Context = struct {
    invocation_id: []const u8,
    function_name: []const u8,
    version: i64 = 1,
    tenant: []const u8,
    /// `http`, `schedule`, `event`, `cli`, ...
    trigger: []const u8,
    attempt: i64 = 1,
    /// The authenticated caller, when there is one.
    identity: ?[]const u8 = null,
};

pub const LogLevel = enum { debug, info, warn, @"error" };

/// Receives log lines on the invoking thread. The message is borrowed.
pub const LogSink = struct {
    context: ?*anyopaque = null,
    write: *const fn (context: ?*anyopaque, level: LogLevel, invocation: *const Context, message: []const u8) void,
};

/// Resolves the active version of another function of the same tenant, so
/// a `function:<name>` event pins the version at enqueue time. Called on the
/// invoking thread.
pub const FunctionResolver = struct {
    context: ?*anyopaque = null,
    resolve: *const fn (context: ?*anyopaque, tenant: []const u8, name: []const u8) ?i64,
};

pub const Request = struct {
    /// ES module source. It is copied before evaluation.
    source: []const u8,
    /// Module name used in stack traces.
    filename: []const u8 = "handler.js",
    /// Name of the exported handler function.
    handler: []const u8 = "handler",
    /// The event, as JSON.
    event_json: []const u8 = "null",
    context: Context,
    limits: Limits = .{},
    grants: Grants = .{},
    /// The tenant store `tagline:data` and `tagline:events` use. It must be
    /// owned by the invoking thread. Without one, those calls throw.
    store: ?*kvstore.Store = null,
    log: ?LogSink = null,
    resolver: ?FunctionResolver = null,
};

pub const FailureKind = enum {
    /// The event is not valid JSON or is too large.
    invalid_input,
    /// The module failed to compile or evaluate, imports something that is
    /// not available, or has no such handler export.
    load_failed,
    /// The handler threw or its Promise rejected.
    exception,
    /// The invocation ran past its wall-clock timeout.
    timeout,
    /// One execution step used more CPU time than allowed.
    cpu_time,
    out_of_memory,
    /// The result Promise is pending and nothing can settle it.
    never_settled,
    /// The result cannot be serialized as JSON or is too large.
    invalid_result,
    /// The invocation was dropped before it ran (shutdown).
    cancelled,
    internal,

    /// Whether running the same invocation again could succeed.
    pub fn retryable(self: FailureKind) bool {
        return switch (self) {
            .invalid_input, .load_failed, .invalid_result => false,
            else => true,
        };
    }
};

pub const Outcome = struct {
    allocator: std.mem.Allocator,
    /// Null on success.
    failure: ?FailureKind,
    /// The JSON result on success; a diagnostic message on failure.
    body: []u8,
    duration_ns: u64 = 0,

    pub fn deinit(self: *Outcome) void {
        self.allocator.free(self.body);
        self.* = undefined;
    }

    pub fn fail(allocator: std.mem.Allocator, kind: FailureKind, message: []const u8) Outcome {
        const body = allocator.dupe(u8, message) catch @constCast(@as([]const u8, &.{}));
        return .{ .allocator = allocator, .failure = kind, .body = body };
    }
};

/// The key prefix of the function KV namespace in a tenant store.
pub const kv_prefix = "fn.kv/";

const max_message_bytes = 4096;

/// Run one invocation to completion on the calling thread.
pub fn invoke(allocator: std.mem.Allocator, request: Request) Outcome {
    const started = quickjs.monotonicNs();
    var outcome = invokeInner(allocator, request);
    outcome.duration_ns = quickjs.monotonicNs() -| started;
    return outcome;
}

fn invokeInner(allocator: std.mem.Allocator, request: Request) Outcome {
    if (request.source.len > request.limits.max_source_bytes) return Outcome.fail(allocator, .load_failed, "bundle is too large");
    if (request.event_json.len > request.limits.max_event_bytes) return Outcome.fail(allocator, .invalid_input, "event is too large");
    const handler_z = allocator.dupeSentinel(u8, request.handler, 0) catch return oom(allocator);
    defer allocator.free(handler_z);
    const filename_z = allocator.dupeSentinel(u8, request.filename, 0) catch return oom(allocator);
    defer allocator.free(filename_z);
    const source_z = allocator.dupeSentinel(u8, request.source, 0) catch return oom(allocator);
    defer allocator.free(source_z);
    const event_z = allocator.dupeSentinel(u8, request.event_json, 0) catch return oom(allocator);
    defer allocator.free(event_z);

    var owner = quickjs.OwnedRuntime.initWithLimits(.{
        .memory_bytes = request.limits.memory_bytes,
        .stack_bytes = request.limits.stack_bytes,
        .cpu_time_ns = request.limits.cpu_time_ns,
    }) catch return oom(allocator);
    defer owner.deinit();
    const deadline_ns = quickjs.monotonicNs() +| request.limits.timeout_ns;
    owner.setDeadline(deadline_ns);

    var invocation = Invocation{
        .allocator = allocator,
        .request = &request,
        .owner = &owner,
        .deadline_unix_ms = unixMs() +| @as(i64, @intCast(request.limits.timeout_ns / std.time.ns_per_ms)),
    };
    defer invocation.finish();
    const ctx = owner.context();
    qjs.JS_SetContextOpaque(ctx, &invocation);
    qjs.JS_SetModuleLoaderFunc(owner.runtime(), null, &loadModule, &invocation);
    if (!installConsole(ctx)) return invocation.failFromException(.internal);

    // Compile and evaluate the module, then resolve the handler export.
    const compiled = qjs.JS_Eval(ctx, source_z.ptr, request.source.len, filename_z.ptr, qjs.JS_EVAL_TYPE_MODULE | qjs.JS_EVAL_FLAG_COMPILE_ONLY);
    if (qjs.JS_IsException(compiled)) return invocation.failFromException(.load_failed);
    const module = quickjs.moduleDef(compiled) orelse {
        qjs.JS_FreeValue(ctx, compiled);
        return Outcome.fail(allocator, .load_failed, "bundle is not an ES module");
    };
    owner.armCpuBudget();
    const evaluated = qjs.JS_EvalFunction(ctx, compiled);
    if (qjs.JS_IsException(evaluated)) return invocation.failFromException(.load_failed);
    if (invocation.settle(evaluated, .load_failed)) |failure| return failure;
    qjs.JS_FreeValue(ctx, evaluated);

    const namespace = qjs.JS_GetModuleNamespace(ctx, module);
    if (qjs.JS_IsException(namespace)) return invocation.failFromException(.load_failed);
    const handler = qjs.JS_GetPropertyStr(ctx, namespace, handler_z.ptr);
    qjs.JS_FreeValue(ctx, namespace);
    if (qjs.JS_IsException(handler)) return invocation.failFromException(.load_failed);
    defer qjs.JS_FreeValue(ctx, handler);
    if (!qjs.JS_IsFunction(ctx, handler)) {
        return Outcome.fail(allocator, .load_failed, "the bundle does not export the configured handler function");
    }

    const event = qjs.JS_ParseJSON(ctx, event_z.ptr, request.event_json.len, "event");
    if (qjs.JS_IsException(event)) return invocation.failFromException(.invalid_input);
    const context_object = invocation.contextObject() orelse {
        qjs.JS_FreeValue(ctx, event);
        return invocation.failFromException(.internal);
    };
    var args = [_]qjs.JSValue{ event, context_object };
    owner.armCpuBudget();
    const returned = qjs.JS_Call(ctx, handler, quickjs.undefinedValue(), args.len, &args);
    qjs.JS_FreeValue(ctx, event);
    qjs.JS_FreeValue(ctx, context_object);
    if (qjs.JS_IsException(returned)) return invocation.failFromException(.exception);
    if (invocation.settle(returned, .exception)) |failure| return failure;
    defer qjs.JS_FreeValue(ctx, returned);

    const result = if (qjs.JS_IsPromise(returned)) qjs.JS_PromiseResult(ctx, returned) else qjs.JS_DupValue(ctx, returned);
    defer qjs.JS_FreeValue(ctx, result);
    return invocation.serializeResult(result);
}

fn oom(allocator: std.mem.Allocator) Outcome {
    return Outcome.fail(allocator, .out_of_memory, "out of memory");
}

const Invocation = struct {
    allocator: std.mem.Allocator,
    request: *const Request,
    owner: *quickjs.OwnedRuntime,
    deadline_unix_ms: i64,
    log_bytes: usize = 0,
    log_truncated: bool = false,
    published: usize = 0,
    tx: ?kvstore.Transaction = null,
    /// Identifies the transaction a `tx` object belongs to; a `tx` object
    /// used after its transaction ended throws.
    tx_generation: i32 = 0,

    fn finish(self: *Invocation) void {
        if (self.tx) |*tx| tx.rollback() catch {};
        self.tx = null;
    }

    fn ctx(self: *Invocation) *qjs.JSContext {
        return self.owner.context();
    }

    /// Drive the job queue until `value` (when it is a Promise) settles.
    /// Returns a failure outcome, or null when the value is settled and
    /// fulfilled. A rejected Promise fails with `rejected_kind`.
    fn settle(self: *Invocation, value: qjs.JSValue, rejected_kind: FailureKind) ?Outcome {
        const context = self.ctx();
        if (!qjs.JS_IsPromise(value)) return null;
        const runtime_ptr = self.owner.runtime();
        while (qjs.JS_PromiseState(context, value) == qjs.JS_PROMISE_PENDING) {
            if (self.interrupted()) |failure| return self.release(value, failure);
            if (self.owner.deadlineExpired()) return self.release(value, self.timeoutOutcome());
            if (!qjs.JS_IsJobPending(runtime_ptr)) {
                return self.release(value, Outcome.fail(self.allocator, .never_settled, "the handler's Promise never settled: nothing is left that could resolve it"));
            }
            self.owner.armCpuBudget();
            var job_context: ?*qjs.JSContext = null;
            if (qjs.JS_ExecutePendingJob(runtime_ptr, &job_context) < 0) {
                qjs.JS_FreeValue(context, value);
                return self.failFromException(rejected_kind);
            }
        }
        if (self.interrupted()) |failure| return self.release(value, failure);
        if (qjs.JS_PromiseState(context, value) == qjs.JS_PROMISE_REJECTED) {
            const reason = qjs.JS_PromiseResult(context, value);
            qjs.JS_FreeValue(context, value);
            return self.failFromValue(reason, rejected_kind);
        }
        return null;
    }

    fn release(self: *Invocation, value: qjs.JSValue, outcome: Outcome) Outcome {
        qjs.JS_FreeValue(self.ctx(), value);
        return outcome;
    }

    fn interrupted(self: *Invocation) ?Outcome {
        return switch (self.owner.lastInterrupt()) {
            .none => null,
            .deadline => self.timeoutOutcome(),
            .cpu_time => self.cpuOutcome(),
        };
    }

    fn timeoutOutcome(self: *Invocation) Outcome {
        const message = std.fmt.allocPrint(self.allocator, "the invocation exceeded its timeout of {d} ms", .{self.request.limits.timeout_ns / std.time.ns_per_ms}) catch return oom(self.allocator);
        return .{ .allocator = self.allocator, .failure = .timeout, .body = message };
    }

    fn cpuOutcome(self: *Invocation) Outcome {
        const limit_ms = (self.request.limits.cpu_time_ns orelse 0) / std.time.ns_per_ms;
        const message = std.fmt.allocPrint(self.allocator, "an execution step exceeded its CPU budget of {d} ms", .{limit_ms}) catch return oom(self.allocator);
        return .{ .allocator = self.allocator, .failure = .cpu_time, .body = message };
    }

    /// Take the pending exception and classify it.
    fn failFromException(self: *Invocation, kind: FailureKind) Outcome {
        if (self.interrupted()) |failure| {
            qjs.JS_FreeValue(self.ctx(), qjs.JS_GetException(self.ctx()));
            return failure;
        }
        return self.failFromValue(qjs.JS_GetException(self.ctx()), kind);
    }

    /// Consumes `reason`.
    fn failFromValue(self: *Invocation, reason: qjs.JSValue, kind: FailureKind) Outcome {
        defer qjs.JS_FreeValue(self.ctx(), reason);
        const message = describe(self.allocator, self.ctx(), reason) catch return oom(self.allocator);
        const actual: FailureKind = if (std.mem.find(u8, message, "out of memory") != null) .out_of_memory else kind;
        return .{ .allocator = self.allocator, .failure = actual, .body = message };
    }

    fn serializeResult(self: *Invocation, result: qjs.JSValue) Outcome {
        const context = self.ctx();
        self.owner.armCpuBudget();
        const json = qjs.JS_JSONStringify(context, result, quickjs.undefinedValue(), quickjs.undefinedValue());
        if (qjs.JS_IsException(json)) return self.failFromException(.invalid_result);
        defer qjs.JS_FreeValue(context, json);
        if (qjs.JS_IsUndefined(json)) {
            const body = self.allocator.dupe(u8, "null") catch return oom(self.allocator);
            return .{ .allocator = self.allocator, .failure = null, .body = body };
        }
        var len: usize = 0;
        const text = qjs.JS_ToCStringLen2(context, &len, json, false) orelse return self.failFromException(.invalid_result);
        defer qjs.JS_FreeCString(context, text);
        if (len > self.request.limits.max_result_bytes) return Outcome.fail(self.allocator, .invalid_result, "the result is too large");
        const body = self.allocator.dupe(u8, text[0..len]) catch return oom(self.allocator);
        return .{ .allocator = self.allocator, .failure = null, .body = body };
    }

    fn contextObject(self: *Invocation) ?qjs.JSValue {
        const context = self.ctx();
        const info = self.request.context;
        const object = qjs.JS_NewObject(context);
        if (qjs.JS_IsException(object)) return null;
        const ok = setString(context, object, "invocationId", info.invocation_id) and
            setString(context, object, "functionName", info.function_name) and
            qjs.JS_SetPropertyStr(context, object, "version", qjs.JS_NewInt64(context, info.version)) >= 0 and
            setString(context, object, "tenant", info.tenant) and
            setString(context, object, "trigger", info.trigger) and
            qjs.JS_SetPropertyStr(context, object, "attempt", qjs.JS_NewInt64(context, info.attempt)) >= 0 and
            qjs.JS_SetPropertyStr(context, object, "deadlineMs", qjs.JS_NewInt64(context, self.deadline_unix_ms)) >= 0 and
            (if (info.identity) |identity| setString(context, object, "identity", identity) else qjs.JS_SetPropertyStr(context, object, "identity", quickjs.nullValue()) >= 0);
        if (!ok) {
            qjs.JS_FreeValue(context, object);
            return null;
        }
        return object;
    }

    fn writeLog(self: *Invocation, level: LogLevel, message: []const u8) void {
        const sink = self.request.log orelse return;
        if (self.log_truncated) return;
        if (self.log_bytes + message.len > self.request.limits.max_log_bytes) {
            self.log_truncated = true;
            sink.write(sink.context, .warn, &self.request.context, "log limit reached; further output from this invocation is dropped");
            return;
        }
        self.log_bytes += message.len;
        sink.write(sink.context, level, &self.request.context, message);
    }
};

fn setString(context: *qjs.JSContext, object: qjs.JSValue, name: [*:0]const u8, value: []const u8) bool {
    const string = qjs.JS_NewStringLen(context, value.ptr, value.len);
    if (qjs.JS_IsException(string)) return false;
    return qjs.JS_SetPropertyStr(context, object, name, string) >= 0;
}

/// "Name: message" plus the stack for Error values; String(value) otherwise.
fn describe(allocator: std.mem.Allocator, context: *qjs.JSContext, value: qjs.JSValue) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try appendString(allocator, &out, context, value);
    if (qjs.JS_IsError(value)) {
        const stack = qjs.JS_GetPropertyStr(context, value, "stack");
        defer qjs.JS_FreeValue(context, stack);
        if (qjs.JS_IsString(stack)) {
            try out.append(allocator, '\n');
            try appendString(allocator, &out, context, stack);
        } else clearException(context);
    }
    while (out.items.len > 0 and (out.items[out.items.len - 1] == '\n' or out.items[out.items.len - 1] == ' ')) out.items.len -= 1;
    if (out.items.len > max_message_bytes) out.items.len = max_message_bytes;
    return out.toOwnedSlice(allocator);
}

fn appendString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), context: *qjs.JSContext, value: qjs.JSValue) !void {
    var len: usize = 0;
    const text = qjs.JS_ToCStringLen2(context, &len, value, false) orelse {
        clearException(context);
        try out.appendSlice(allocator, "<unprintable value>");
        return;
    };
    defer qjs.JS_FreeCString(context, text);
    try out.appendSlice(allocator, text[0..len]);
}

fn clearException(context: *qjs.JSContext) void {
    qjs.JS_FreeValue(context, qjs.JS_GetException(context));
}

fn invocationOf(context: *qjs.JSContext) *Invocation {
    return @ptrCast(@alignCast(qjs.JS_GetContextOpaque(context).?));
}

fn unixMs() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * std.time.ms_per_s + @divFloor(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

// ---------------------------------------------------------------------------
// Host modules

fn loadModule(maybe_context: ?*qjs.JSContext, name_ptr: [*c]const u8, _: ?*anyopaque) callconv(.c) ?*qjs.JSModuleDef {
    const context = maybe_context.?;
    const name = std.mem.span(@as([*:0]const u8, @ptrCast(name_ptr)));
    const Module = struct { name: []const u8, init: *const fn (?*qjs.JSContext, ?*qjs.JSModuleDef) callconv(.c) c_int, exports: []const [*:0]const u8 };
    const modules = [_]Module{
        .{ .name = "tagline:data", .init = &initDataModule, .exports = &.{ "kv", "transaction" } },
        .{ .name = "tagline:events", .init = &initEventsModule, .exports = &.{"publish"} },
        .{ .name = "tagline:log", .init = &initLogModule, .exports = &.{ "log", "debug", "info", "warn", "error" } },
    };
    for (modules) |module| {
        if (!std.mem.eql(u8, name, module.name)) continue;
        const definition = qjs.JS_NewCModule(context, name_ptr, module.init) orelse return null;
        for (module.exports) |export_name| {
            if (qjs.JS_AddModuleExport(context, definition, export_name) < 0) return null;
        }
        return definition;
    }
    _ = qjs.JS_ThrowReferenceError(context, "cannot import '%s': only tagline: host modules are available", name_ptr);
    return null;
}

/// A native function: name, operation, and declared arity.
const Entry = struct { [*:0]const u8, Op, c_int };

const Op = enum(c_int) {
    kv_get,
    kv_put,
    kv_delete,
    kv_increment,
    kv_scan,
    publish,
    log_debug,
    log_info,
    log_warn,
    log_error,
    transaction,
    tx_get,
    tx_put,
    tx_delete,
    tx_increment,
    tx_publish,
};

fn nativeFunction(context: *qjs.JSContext, op: Op, name: [*:0]const u8, length: c_int, data: ?qjs.JSValue) qjs.JSValue {
    var data_values = [_]qjs.JSValue{data orelse quickjs.undefinedValue()};
    return qjs.JS_NewCFunctionData2(context, &native, name, length, @backingInt(op), if (data == null) 0 else 1, &data_values);
}

/// Build an object of native functions. Returns null with a pending
/// exception on failure.
fn nativeObject(context: *qjs.JSContext, entries: []const Entry, data: ?qjs.JSValue) ?qjs.JSValue {
    const object = qjs.JS_NewObject(context);
    if (qjs.JS_IsException(object)) return null;
    for (entries) |entry| {
        const function = nativeFunction(context, entry[1], entry[0], entry[2], data);
        if (qjs.JS_IsException(function) or qjs.JS_SetPropertyStr(context, object, entry[0], function) < 0) {
            qjs.JS_FreeValue(context, object);
            return null;
        }
    }
    return object;
}

/// Wraps the synchronous natives in async functions so errors become
/// rejections, and keeps the native object out of reach of scripts.
const kv_wrapper_source =
    \\(n) => Object.freeze({
    \\  get: async (key) => n.get(key),
    \\  put: async (key, value) => { n.put(key, value); },
    \\  delete: async (key) => n.delete(key),
    \\  increment: async (key, by = 1) => n.increment(key, by),
    \\  scan: async (prefix = "", limit = 100) => n.scan(prefix, limit),
    \\})
;

fn initDataModule(maybe_context: ?*qjs.JSContext, module: ?*qjs.JSModuleDef) callconv(.c) c_int {
    const context = maybe_context.?;
    const natives = nativeObject(context, &.{
        .{ "get", .kv_get, 1 },
        .{ "put", .kv_put, 2 },
        .{ "delete", .kv_delete, 1 },
        .{ "increment", .kv_increment, 2 },
        .{ "scan", .kv_scan, 2 },
    }, null) orelse return -1;
    const kv = callWrapper(context, kv_wrapper_source, natives) orelse return -1;
    if (qjs.JS_SetModuleExport(context, module, "kv", kv) < 0) return -1;
    const transaction_function = nativeFunction(context, .transaction, "transaction", 1, null);
    if (qjs.JS_IsException(transaction_function)) return -1;
    return qjs.JS_SetModuleExport(context, module, "transaction", transaction_function);
}

fn initEventsModule(maybe_context: ?*qjs.JSContext, module: ?*qjs.JSModuleDef) callconv(.c) c_int {
    const context = maybe_context.?;
    const publish_function = nativeFunction(context, .publish, "publish", 3, null);
    if (qjs.JS_IsException(publish_function)) return -1;
    return qjs.JS_SetModuleExport(context, module, "publish", publish_function);
}

const log_entries = [_]Entry{
    .{ "debug", .log_debug, 1 },
    .{ "info", .log_info, 1 },
    .{ "warn", .log_warn, 1 },
    .{ "error", .log_error, 1 },
};

fn initLogModule(maybe_context: ?*qjs.JSContext, module: ?*qjs.JSModuleDef) callconv(.c) c_int {
    const context = maybe_context.?;
    const log = nativeObject(context, &log_entries, null) orelse return -1;
    if (qjs.JS_SetModuleExport(context, module, "log", log) < 0) return -1;
    for (log_entries) |entry| {
        const function = nativeFunction(context, entry[1], entry[0], entry[2], null);
        if (qjs.JS_IsException(function) or qjs.JS_SetModuleExport(context, module, entry[0], function) < 0) return -1;
    }
    return 0;
}

/// `console.log` and friends write to the invocation's log sink.
fn installConsole(context: *qjs.JSContext) bool {
    const console = nativeObject(context, &(log_entries ++ [_]Entry{.{ "log", .log_info, 1 }}), null) orelse return false;
    const global = qjs.JS_GetGlobalObject(context);
    defer qjs.JS_FreeValue(context, global);
    return qjs.JS_SetPropertyStr(context, global, "console", console) >= 0;
}

/// Evaluate `source` (a function expression) and call it with `argument`.
/// Consumes `argument`.
fn callWrapper(context: *qjs.JSContext, comptime source: [:0]const u8, argument: qjs.JSValue) ?qjs.JSValue {
    defer qjs.JS_FreeValue(context, argument);
    const factory = qjs.JS_Eval(context, source.ptr, source.len, "<tagline>", qjs.JS_EVAL_TYPE_GLOBAL);
    if (qjs.JS_IsException(factory)) return null;
    defer qjs.JS_FreeValue(context, factory);
    var args = [_]qjs.JSValue{argument};
    const result = qjs.JS_Call(context, factory, quickjs.undefinedValue(), 1, &args);
    if (qjs.JS_IsException(result)) return null;
    return result;
}

fn native(maybe_context: ?*qjs.JSContext, _: qjs.JSValue, argc: c_int, argv: [*c]qjs.JSValue, magic: c_int, data: [*c]qjs.JSValue) callconv(.c) qjs.JSValue {
    const context = maybe_context.?;
    const self = invocationOf(context);
    const args = argv[0..@intCast(argc)];
    const op: Op = @fromBackingInt(magic);
    return switch (op) {
        .log_debug => logCall(self, .debug, args),
        .log_info => logCall(self, .info, args),
        .log_warn => logCall(self, .warn, args),
        .log_error => logCall(self, .@"error", args),
        .kv_get => kvGet(self, args),
        .kv_put => kvPut(self, args, false),
        .kv_delete => kvDelete(self, args, false),
        .kv_increment => kvIncrement(self, args, false),
        .kv_scan => kvScan(self, args),
        .publish => publish(self, args, false),
        .transaction => transaction(self, args),
        .tx_get, .tx_put, .tx_delete, .tx_increment, .tx_publish => txCall(self, op, args, data[0]),
    };
}

fn throwType(context: *qjs.JSContext, message: [*:0]const u8) qjs.JSValue {
    return qjs.JS_ThrowTypeError(context, "%s", message);
}

fn throwRange(context: *qjs.JSContext, message: [*:0]const u8) qjs.JSValue {
    return qjs.JS_ThrowRangeError(context, "%s", message);
}

fn throwStorage(context: *qjs.JSContext, err: anyerror) qjs.JSValue {
    return switch (err) {
        error.OutOfMemory => qjs.JS_ThrowOutOfMemory(context),
        error.Busy => qjs.JS_ThrowInternalError(context, "%s", "storage is busy"),
        error.TransactionActive => throwType(context, "a transaction is active; use the tx object inside transaction()"),
        error.TransactionClosed => throwType(context, "the transaction has failed and was rolled back"),
        error.Constraint => throwType(context, "storage constraint failed"),
        else => qjs.JS_ThrowInternalError(context, "storage failure: %s", @errorName(err).ptr),
    };
}

fn logCall(self: *Invocation, level: LogLevel, args: []const qjs.JSValue) qjs.JSValue {
    const context = self.ctx();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(self.allocator);
    for (args, 0..) |arg, index| {
        if (index != 0) out.append(self.allocator, ' ') catch return qjs.JS_ThrowOutOfMemory(context);
        appendDisplay(self.allocator, &out, context, arg) catch return qjs.JS_ThrowOutOfMemory(context);
        if (out.items.len > max_message_bytes) break;
    }
    self.writeLog(level, out.items);
    return quickjs.undefinedValue();
}

/// Strings as-is, other values as JSON where possible.
fn appendDisplay(allocator: std.mem.Allocator, out: *std.ArrayList(u8), context: *qjs.JSContext, value: qjs.JSValue) !void {
    if (qjs.JS_IsString(value) or qjs.JS_IsError(value)) return appendString(allocator, out, context, value);
    const json = qjs.JS_JSONStringify(context, value, quickjs.undefinedValue(), quickjs.undefinedValue());
    if (qjs.JS_IsException(json)) {
        clearException(context);
        return appendString(allocator, out, context, value);
    }
    defer qjs.JS_FreeValue(context, json);
    if (qjs.JS_IsUndefined(json)) return appendString(allocator, out, context, value);
    return appendString(allocator, out, context, json);
}

// --- kv ----------------------------------------------------------------------

const StoredValue = struct {
    /// Tag byte of the shared kvstore value encoding: 1 = JSON, 2 = bytes.
    const json_tag = 1;
    const bytes_tag = 2;
};

fn requireStore(self: *Invocation) ?*kvstore.Store {
    return self.request.store;
}

/// The scoped storage key for a script key, owned by the caller.
fn scopedKey(self: *Invocation, value: qjs.JSValue) error{ InvalidKey, KeyTooLarge, OutOfMemory }![]u8 {
    const context = self.ctx();
    if (!qjs.JS_IsString(value)) return error.InvalidKey;
    var len: usize = 0;
    const text = qjs.JS_ToCStringLen2(context, &len, value, false) orelse return error.OutOfMemory;
    defer qjs.JS_FreeCString(context, text);
    if (len > self.request.limits.max_key_bytes) return error.KeyTooLarge;
    const key = try self.allocator.alloc(u8, kv_prefix.len + len);
    @memcpy(key[0..kv_prefix.len], kv_prefix);
    @memcpy(key[kv_prefix.len..], text[0..len]);
    return key;
}

fn keyError(context: *qjs.JSContext, err: anyerror) qjs.JSValue {
    return switch (err) {
        error.InvalidKey => throwType(context, "key must be a string"),
        error.KeyTooLarge => throwRange(context, "key is too large"),
        else => qjs.JS_ThrowOutOfMemory(context),
    };
}

fn checkRead(self: *Invocation) ?qjs.JSValue {
    if (!self.request.grants.kv_read) return throwType(self.ctx(), "the function has no kv read grant");
    if (requireStore(self) == null) return throwType(self.ctx(), "no data store is available to this invocation");
    return null;
}

fn checkWrite(self: *Invocation) ?qjs.JSValue {
    if (!self.request.grants.kv_write) return throwType(self.ctx(), "the function has no kv write grant");
    if (requireStore(self) == null) return throwType(self.ctx(), "no data store is available to this invocation");
    return null;
}

/// JSON-encode a script value for storage; the caller owns the result.
fn encodeValue(self: *Invocation, value: qjs.JSValue) error{ InvalidValue, ValueTooLarge, OutOfMemory }![]u8 {
    const context = self.ctx();
    const json = qjs.JS_JSONStringify(context, value, quickjs.undefinedValue(), quickjs.undefinedValue());
    if (qjs.JS_IsException(json)) {
        clearException(context);
        return error.InvalidValue;
    }
    defer qjs.JS_FreeValue(context, json);
    if (qjs.JS_IsUndefined(json)) return error.InvalidValue;
    var len: usize = 0;
    const text = qjs.JS_ToCStringLen2(context, &len, json, false) orelse return error.OutOfMemory;
    defer qjs.JS_FreeCString(context, text);
    if (len > self.request.limits.max_value_bytes) return error.ValueTooLarge;
    const encoded = try self.allocator.alloc(u8, len + 1);
    encoded[0] = StoredValue.json_tag;
    @memcpy(encoded[1..], text[0..len]);
    return encoded;
}

fn valueError(context: *qjs.JSContext, err: anyerror) qjs.JSValue {
    return switch (err) {
        error.InvalidValue => throwType(context, "value must be JSON-serializable"),
        error.ValueTooLarge => throwRange(context, "value is too large"),
        else => qjs.JS_ThrowOutOfMemory(context),
    };
}

fn decodeValue(self: *Invocation, stored: []const u8) qjs.JSValue {
    const context = self.ctx();
    if (stored.len == 0) return throwType(context, "stored value has an unknown format");
    switch (stored[0]) {
        StoredValue.json_tag => {
            const text = self.allocator.dupeSentinel(u8, stored[1..], 0) catch return qjs.JS_ThrowOutOfMemory(context);
            defer self.allocator.free(text);
            return qjs.JS_ParseJSON(context, text.ptr, text.len, "kv");
        },
        StoredValue.bytes_tag => return qjs.JS_NewUint8ArrayCopy(context, stored[1..].ptr, stored.len - 1),
        else => return throwType(context, "stored value has an unknown format"),
    }
}

fn kvGet(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    if (checkRead(self)) |thrown| return thrown;
    if (args.len < 1) return throwType(self.ctx(), "get(key) needs a key");
    const key = scopedKey(self, args[0]) catch |err| return keyError(self.ctx(), err);
    defer self.allocator.free(key);
    const stored = self.request.store.?.getRaw(self.allocator, key) catch |err| return throwStorage(self.ctx(), err);
    const bytes = stored orelse return quickjs.nullValue();
    defer self.allocator.free(bytes);
    return decodeValue(self, bytes);
}

fn kvPut(self: *Invocation, args: []const qjs.JSValue, in_tx: bool) qjs.JSValue {
    if (checkWrite(self)) |thrown| return thrown;
    if (args.len < 2) return throwType(self.ctx(), "put(key, value) needs a key and a value");
    const key = scopedKey(self, args[0]) catch |err| return keyError(self.ctx(), err);
    defer self.allocator.free(key);
    const value = encodeValue(self, args[1]) catch |err| return valueError(self.ctx(), err);
    defer self.allocator.free(value);
    if (in_tx) {
        self.tx.?.putRaw(key, value) catch |err| return throwStorage(self.ctx(), err);
    } else {
        self.request.store.?.putRaw(key, value) catch |err| return throwStorage(self.ctx(), err);
    }
    return quickjs.undefinedValue();
}

fn kvDelete(self: *Invocation, args: []const qjs.JSValue, in_tx: bool) qjs.JSValue {
    if (checkWrite(self)) |thrown| return thrown;
    if (args.len < 1) return throwType(self.ctx(), "delete(key) needs a key");
    const key = scopedKey(self, args[0]) catch |err| return keyError(self.ctx(), err);
    defer self.allocator.free(key);
    const deleted = if (in_tx)
        self.tx.?.deleteRaw(key) catch |err| return throwStorage(self.ctx(), err)
    else
        self.request.store.?.deleteRaw(key) catch |err| return throwStorage(self.ctx(), err);
    return qjs.JS_NewBool(self.ctx(), deleted);
}

fn kvIncrement(self: *Invocation, args: []const qjs.JSValue, in_tx: bool) qjs.JSValue {
    const context = self.ctx();
    if (checkWrite(self)) |thrown| return thrown;
    if (args.len < 1) return throwType(context, "increment(key, by) needs a key");
    var by: i64 = 1;
    if (args.len >= 2 and !qjs.JS_IsUndefined(args[1])) {
        if (!qjs.JS_IsNumber(args[1])) return throwType(context, "increment amount must be an integer");
        var number: f64 = 0;
        if (qjs.JS_ToFloat64(context, &number, args[1]) < 0) return quickjs.exceptionValue();
        if (number != @trunc(number) or @abs(number) > 9007199254740991.0) return throwRange(context, "increment amount must be a safe integer");
        by = @intFromFloat(number);
    }
    const key = scopedKey(self, args[0]) catch |err| return keyError(context, err);
    defer self.allocator.free(key);

    const store = self.request.store.?;
    var own_tx: ?kvstore.Transaction = null;
    if (!in_tx) own_tx = store.beginTransaction() catch |err| return throwStorage(context, err);
    defer if (own_tx) |*tx| tx.rollback() catch {};
    const tx: *kvstore.Transaction = if (own_tx) |*tx| tx else &self.tx.?;

    const current = store.getRaw(self.allocator, key) catch |err| return throwStorage(context, err);
    defer if (current) |bytes| self.allocator.free(bytes);
    var value: i64 = 0;
    if (current) |bytes| {
        if (bytes.len < 2 or bytes[0] != StoredValue.json_tag) return throwType(context, "the stored value is not an integer");
        value = std.fmt.parseInt(i64, bytes[1..], 10) catch return throwType(context, "the stored value is not an integer");
    }
    const next = std.math.add(i64, value, by) catch return throwRange(context, "counter overflow");
    if (@abs(next) > 9007199254740991) return throwRange(context, "counter exceeds the safe integer range");
    var buffer: [24]u8 = undefined;
    buffer[0] = StoredValue.json_tag;
    const digits = std.fmt.bufPrint(buffer[1..], "{d}", .{next}) catch unreachable;
    tx.putRaw(key, buffer[0 .. digits.len + 1]) catch |err| {
        if (own_tx != null) own_tx = null;
        return throwStorage(context, err);
    };
    if (own_tx) |*owned| {
        owned.commit() catch |err| {
            own_tx = null;
            return throwStorage(context, err);
        };
        own_tx = null;
    }
    return qjs.JS_NewInt64(context, next);
}

fn kvScan(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    const context = self.ctx();
    if (checkRead(self)) |thrown| return thrown;
    const prefix_value = if (args.len >= 1) args[0] else quickjs.undefinedValue();
    const prefix = if (qjs.JS_IsUndefined(prefix_value))
        self.allocator.dupe(u8, kv_prefix) catch return qjs.JS_ThrowOutOfMemory(context)
    else
        scopedKey(self, prefix_value) catch |err| return keyError(context, err);
    defer self.allocator.free(prefix);
    var limit: usize = 100;
    if (args.len >= 2 and !qjs.JS_IsUndefined(args[1])) {
        var number: i64 = 0;
        if (qjs.JS_ToInt64(context, &number, args[1]) < 0) return quickjs.exceptionValue();
        if (number <= 0 or number > self.request.limits.max_scan_limit) return throwRange(context, "scan limit is out of range");
        limit = @intCast(number);
    }
    var page = self.request.store.?.scan(self.allocator, prefix, null, limit, unixMs()) catch |err| return throwStorage(context, err);
    defer page.deinit();
    const array = qjs.JS_NewArray(context);
    if (qjs.JS_IsException(array)) return array;
    for (page.entries, 0..) |entry, index| {
        const object = qjs.JS_NewObject(context);
        if (qjs.JS_IsException(object)) return releaseException(context, array);
        if (qjs.JS_SetPropertyUint32(context, array, @intCast(index), object) < 0) return releaseException(context, array);
        if (!setString(context, object, "key", entry.key[kv_prefix.len..])) return releaseException(context, array);
        const value = decodeValue(self, entry.value);
        if (qjs.JS_IsException(value) or qjs.JS_SetPropertyStr(context, object, "value", value) < 0) return releaseException(context, array);
    }
    return array;
}

fn releaseException(context: *qjs.JSContext, value: qjs.JSValue) qjs.JSValue {
    qjs.JS_FreeValue(context, value);
    return quickjs.exceptionValue();
}

// --- events --------------------------------------------------------------------

fn textArgument(self: *Invocation, value: qjs.JSValue, max: usize) ?[]u8 {
    const context = self.ctx();
    if (!qjs.JS_IsString(value)) return null;
    var len: usize = 0;
    const text = qjs.JS_ToCStringLen2(context, &len, value, false) orelse {
        clearException(context);
        return null;
    };
    defer qjs.JS_FreeCString(context, text);
    if (len == 0 or len > max or std.mem.findScalar(u8, text[0..len], 0) != null) return null;
    return self.allocator.dupe(u8, text[0..len]) catch null;
}

fn publish(self: *Invocation, args: []const qjs.JSValue, in_tx: bool) qjs.JSValue {
    const context = self.ctx();
    if (args.len < 3) return throwType(context, "publish(destination, type, payload) needs three arguments");
    const destination = textArgument(self, args[0], manifest_mod.max_destination_bytes) orelse return throwType(context, "destination must be a non-empty string");
    defer self.allocator.free(destination);
    if (!self.request.grants.allowsPublish(destination)) return throwType(context, "the function has no grant to publish to this destination");
    const event_type = textArgument(self, args[1], 128) orelse return throwType(context, "event type must be a non-empty string of at most 128 bytes");
    defer self.allocator.free(event_type);
    const store = requireStore(self) orelse return throwType(context, "no data store is available to this invocation");
    if (self.published >= self.request.limits.max_published_events) return throwRange(context, "too many events published by this invocation");

    const target = manifest_mod.functionTarget(destination);
    const payload = blk: {
        if (target) |name| {
            const resolver = self.request.resolver orelse return throwType(context, "function destinations are not available here");
            const version = resolver.resolve(resolver.context, self.request.context.tenant, name) orelse return throwType(context, "the target function does not exist");
            const event_json = payloadJson(self, args[2]) catch |err| return valueError(context, err);
            defer self.allocator.free(event_json);
            break :blk envelope.encode(self.allocator, version, "event", event_json) catch |err| switch (err) {
                error.OutOfMemory => return qjs.JS_ThrowOutOfMemory(context),
                error.InvalidEnvelope => return throwType(context, "invalid invocation envelope"),
            };
        }
        break :blk payloadBytes(self, args[2]) catch |err| return valueError(context, err);
    };
    defer self.allocator.free(payload);
    if (payload.len > self.request.limits.max_payload_bytes) return throwRange(context, "payload is too large");

    var id_bytes: [16]u8 = undefined;
    std.c.arc4random_buf(&id_bytes, id_bytes.len);
    const event_id = std.fmt.bytesToHex(id_bytes, .lower);
    const event: kvstore.OutboxEvent = .{
        .tenant_id = self.request.context.tenant,
        .event_id = &event_id,
        .destination = destination,
        .event_type = event_type,
        .aggregate_id = target orelse self.request.context.function_name,
        .payload = payload,
    };
    if (in_tx) {
        self.tx.?.enqueue(event) catch |err| return throwStorage(context, err);
    } else {
        var tx = store.beginTransaction() catch |err| return throwStorage(context, err);
        tx.enqueue(event) catch |err| return throwStorage(context, err);
        tx.commit() catch |err| return throwStorage(context, err);
    }
    self.published += 1;
    return qjs.JS_NewStringLen(context, &event_id, event_id.len);
}

/// Strings and Uint8Arrays are sent as their bytes; other values as JSON.
fn payloadBytes(self: *Invocation, value: qjs.JSValue) error{ InvalidValue, ValueTooLarge, OutOfMemory }![]u8 {
    const context = self.ctx();
    if (qjs.JS_IsString(value)) {
        var len: usize = 0;
        const text = qjs.JS_ToCStringLen2(context, &len, value, false) orelse return error.OutOfMemory;
        defer qjs.JS_FreeCString(context, text);
        return self.allocator.dupe(u8, text[0..len]);
    }
    var len: usize = 0;
    const bytes = qjs.JS_GetUint8Array(context, &len, value);
    if (bytes != null) return self.allocator.dupe(u8, bytes[0..len]);
    clearException(context);
    return payloadJson(self, value);
}

fn payloadJson(self: *Invocation, value: qjs.JSValue) error{ InvalidValue, ValueTooLarge, OutOfMemory }![]u8 {
    const encoded = try encodeValue(self, value);
    defer self.allocator.free(encoded);
    return self.allocator.dupe(u8, encoded[1..]);
}

// --- transactions -----------------------------------------------------------------

const tx_entries = [_]Entry{
    .{ "get", .tx_get, 1 },
    .{ "put", .tx_put, 2 },
    .{ "delete", .tx_delete, 1 },
    .{ "increment", .tx_increment, 2 },
    .{ "publish", .tx_publish, 3 },
};

/// `transaction(fn)`: run `fn(tx)` synchronously in a write transaction.
/// Commit when it returns, roll back when it throws. A callback that
/// returns a Promise or thenable is rolled back, because a SQLite write
/// transaction must not stay open across an `await`.
fn transaction(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    const context = self.ctx();
    if (args.len < 1 or !qjs.JS_IsFunction(context, args[0])) return throwType(context, "transaction(fn) needs a function");
    const store = requireStore(self) orelse return throwType(context, "no data store is available to this invocation");
    if (self.tx != null) return throwType(context, "transactions cannot be nested");

    self.tx = store.beginTransaction() catch |err| return throwStorage(context, err);
    self.tx_generation +%= 1;
    const generation = qjs.JS_NewInt32(context, self.tx_generation);
    const tx_object = nativeObject(context, &tx_entries, generation) orelse {
        endTransaction(self, false);
        return quickjs.exceptionValue();
    };
    var call_args = [_]qjs.JSValue{tx_object};
    const result = qjs.JS_Call(context, args[0], quickjs.undefinedValue(), 1, &call_args);
    qjs.JS_FreeValue(context, tx_object);
    if (qjs.JS_IsException(result)) {
        endTransaction(self, false);
        return result;
    }
    if (isThenable(context, result)) {
        qjs.JS_FreeValue(context, result);
        endTransaction(self, false);
        return throwType(context, "the transaction callback returned a Promise; it must be synchronous, so the transaction was rolled back");
    }
    if (self.tx == null or !self.tx.?.active) {
        qjs.JS_FreeValue(context, result);
        self.tx = null;
        return throwType(context, "the transaction failed and was rolled back");
    }
    self.tx.?.commit() catch |err| {
        qjs.JS_FreeValue(context, result);
        self.tx = null;
        return throwStorage(context, err);
    };
    self.tx = null;
    return result;
}

fn isThenable(context: *qjs.JSContext, value: qjs.JSValue) bool {
    if (qjs.JS_IsPromise(value)) return true;
    if (!qjs.JS_IsObject(value)) return false;
    const then = qjs.JS_GetPropertyStr(context, value, "then");
    defer qjs.JS_FreeValue(context, then);
    if (qjs.JS_IsException(then)) {
        clearException(context);
        return true;
    }
    return qjs.JS_IsFunction(context, then);
}

fn endTransaction(self: *Invocation, commit: bool) void {
    if (self.tx) |*tx| {
        if (commit) tx.commit() catch {} else tx.rollback() catch {};
    }
    self.tx = null;
}

fn txCall(self: *Invocation, op: Op, args: []const qjs.JSValue, generation: qjs.JSValue) qjs.JSValue {
    const context = self.ctx();
    var current: i32 = 0;
    _ = qjs.JS_ToInt32(context, &current, generation);
    if (self.tx == null or current != self.tx_generation) return throwType(context, "this transaction has ended");
    if (!self.tx.?.active) return throwType(context, "the transaction has failed and was rolled back");
    return switch (op) {
        .tx_get => kvGet(self, args),
        .tx_put => kvPut(self, args, true),
        .tx_delete => kvDelete(self, args, true),
        .tx_increment => kvIncrement(self, args, true),
        .tx_publish => publish(self, args, true),
        else => unreachable,
    };
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

const CapturedLog = struct {
    lines: std.ArrayList(u8) = .empty,

    fn sink(self: *CapturedLog) LogSink {
        return .{ .context = self, .write = write };
    }

    fn write(context: ?*anyopaque, level: LogLevel, _: *const Context, message: []const u8) void {
        const self: *CapturedLog = @ptrCast(@alignCast(context.?));
        self.lines.print(testing.allocator, "{s}:{s}\n", .{ @tagName(level), message }) catch {};
    }

    fn deinit(self: *CapturedLog) void {
        self.lines.deinit(testing.allocator);
    }
};

fn testRequest(source: []const u8) Request {
    return .{
        .source = source,
        .event_json = "{\"name\":\"World\"}",
        .context = .{ .invocation_id = "inv-1", .function_name = "hello", .tenant = "acme", .trigger = "cli" },
        .limits = .{ .timeout_ns = 2 * std.time.ns_per_s, .cpu_time_ns = 50 * std.time.ns_per_ms },
    };
}

fn expectSuccess(outcome: *Outcome, expected: []const u8) !void {
    defer outcome.deinit();
    if (outcome.failure) |kind| {
        std.debug.print("unexpected {s}: {s}\n", .{ @tagName(kind), outcome.body });
        return error.TestUnexpectedResult;
    }
    try testing.expectEqualStrings(expected, outcome.body);
}

fn expectFailure(outcome: *Outcome, kind: FailureKind, contains: []const u8) !void {
    defer outcome.deinit();
    if (outcome.failure != kind or std.mem.find(u8, outcome.body, contains) == null) {
        std.debug.print("expected {s} containing \"{s}\", got {?} \"{s}\"\n", .{ @tagName(kind), contains, outcome.failure, outcome.body });
        return error.TestUnexpectedResult;
    }
}

test "calls an async handler with the event and context and returns JSON" {
    var outcome = invoke(testing.allocator, testRequest(
        \\export async function handler(event, context) {
        \\  await null;
        \\  return { message: `Hello ${event.name}`, id: context.invocationId, tenant: context.tenant, attempt: context.attempt };
        \\}
    ));
    try expectSuccess(&outcome, "{\"message\":\"Hello World\",\"id\":\"inv-1\",\"tenant\":\"acme\",\"attempt\":1}");
}

test "a synchronous handler and an undefined result" {
    var outcome = invoke(testing.allocator, testRequest("export function handler() {}"));
    try expectSuccess(&outcome, "null");
}

test "an exported handler with another name" {
    var request = testRequest("export const run = (event) => event.name.length;");
    request.handler = "run";
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "5");
}

test "thrown errors and rejections report the message and stack" {
    var thrown = invoke(testing.allocator, testRequest("export function handler() { throw new TypeError('bad input'); }"));
    try expectFailure(&thrown, .exception, "TypeError: bad input");
    var rejected = invoke(testing.allocator, testRequest("export async function handler() { await 1; throw new Error('later'); }"));
    try expectFailure(&rejected, .exception, "Error: later");
}

test "load failures: syntax, missing export, and foreign imports" {
    var syntax = invoke(testing.allocator, testRequest("export function handler( {"));
    try expectFailure(&syntax, .load_failed, "SyntaxError");
    var missing = invoke(testing.allocator, testRequest("export const other = 1;"));
    try expectFailure(&missing, .load_failed, "does not export");
    var foreign = invoke(testing.allocator, testRequest("import fs from 'fs'; export function handler() {}"));
    try expectFailure(&foreign, .load_failed, "only tagline: host modules");
    var relative = invoke(testing.allocator, testRequest("import x from './x.js'; export function handler() {}"));
    try expectFailure(&relative, .load_failed, "only tagline: host modules");
}

test "invalid event JSON is invalid input" {
    var request = testRequest("export function handler() {}");
    request.event_json = "{nope";
    var outcome = invoke(testing.allocator, request);
    try expectFailure(&outcome, .invalid_input, "SyntaxError");
}

test "limits: CPU budget, wall-clock timeout, memory, never-settling Promise" {
    var cpu = invoke(testing.allocator, testRequest("export function handler() { for (;;) {} }"));
    try expectFailure(&cpu, .cpu_time, "CPU budget");

    // Each job stays under the CPU budget; only the deadline stops it.
    var request = testRequest(
        \\export async function handler() {
        \\  for (;;) { const t = Date.now(); while (Date.now() - t < 5) {} await null; }
        \\}
    );
    request.limits.timeout_ns = 100 * std.time.ns_per_ms;
    var deadline = invoke(testing.allocator, request);
    try expectFailure(&deadline, .timeout, "timeout of 100 ms");

    var memory_request = testRequest("export function handler() { const a = []; for (;;) a.push(new Array(4096).fill(1)); }");
    memory_request.limits.memory_bytes = 8 * 1024 * 1024;
    memory_request.limits.cpu_time_ns = null;
    var memory = invoke(testing.allocator, memory_request);
    try expectFailure(&memory, .out_of_memory, "out of memory");

    var never = invoke(testing.allocator, testRequest("export function handler() { return new Promise(() => {}); }"));
    try expectFailure(&never, .never_settled, "never settled");
}

test "results that cannot be serialized or are too large" {
    var cyclic = invoke(testing.allocator, testRequest("export function handler() { const a = {}; a.a = a; return a; }"));
    try expectFailure(&cyclic, .invalid_result, "circular");
    var request = testRequest("export function handler() { return 'x'.repeat(100); }");
    request.limits.max_result_bytes = 10;
    var large = invoke(testing.allocator, request);
    try expectFailure(&large, .invalid_result, "too large");
}

test "log and console write to the sink, bounded" {
    var captured = CapturedLog{};
    defer captured.deinit();
    var request = testRequest(
        \\import { log, warn } from "tagline:log";
        \\export function handler() { log.info("count", 3, { a: 1 }); warn("careful"); console.log("from console"); }
    );
    request.log = captured.sink();
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "null");
    try testing.expectEqualStrings("info:count 3 {\"a\":1}\nwarn:careful\ninfo:from console\n", captured.lines.items);

    captured.lines.clearRetainingCapacity();
    request.source = "export function handler() { for (let i = 0; i < 100; i++) console.log('0123456789'); }";
    request.limits.max_log_bytes = 25;
    var bounded = invoke(testing.allocator, request);
    try expectSuccess(&bounded, "null");
    try testing.expectEqualStrings("info:0123456789\ninfo:0123456789\nwarn:log limit reached; further output from this invocation is dropped\n", captured.lines.items);
}

const TestStore = struct {
    tmp: std.testing.TmpDir,
    path: []u8,
    store: kvstore.Store,

    fn open() !TestStore {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const directory = try tmp.dir.realPathFileAlloc(std.testing.io, ".", testing.allocator);
        defer testing.allocator.free(directory);
        const path = try std.fs.path.join(testing.allocator, &.{ directory, "tenant.db" });
        errdefer testing.allocator.free(path);
        const store = try kvstore.Store.open(testing.allocator, path, &.{});
        return .{ .tmp = tmp, .path = path, .store = store };
    }

    fn close(self: *TestStore) void {
        self.store.close();
        testing.allocator.free(self.path);
        self.tmp.cleanup();
    }

    fn outboxCount(self: *TestStore) !i64 {
        const connection = try self.store.connection();
        const statement = try connection.prepare("SELECT COUNT(*) FROM outbox;");
        defer statement.deinit();
        _ = try statement.next();
        return statement.readInt64(0);
    }
};

fn dataRequest(store: *kvstore.Store, source: []const u8) Request {
    var request = testRequest(source);
    request.store = store;
    request.grants = .{ .kv_read = true, .kv_write = true, .publish = &.{ "alerts", "function:audit" } };
    return request;
}

test "kv: put, get, increment, delete, scan" {
    var fixture = try TestStore.open();
    defer fixture.close();
    var outcome = invoke(testing.allocator, dataRequest(&fixture.store,
        \\import { kv } from "tagline:data";
        \\export async function handler() {
        \\  await kv.put("user/1", { name: "Ada" });
        \\  await kv.put("user/2", { name: "Bob" });
        \\  const first = await kv.get("user/1");
        \\  const missing = await kv.get("nope");
        \\  const a = await kv.increment("hits");
        \\  const b = await kv.increment("hits", 41);
        \\  const users = await kv.scan("user/");
        \\  const deleted = await kv.delete("user/2");
        \\  const again = await kv.delete("user/2");
        \\  return { first, missing, a, b, users, deleted, again, after: (await kv.scan("user/")).length };
        \\}
    ));
    try expectSuccess(&outcome, "{\"first\":{\"name\":\"Ada\"},\"missing\":null,\"a\":1,\"b\":42," ++
        "\"users\":[{\"key\":\"user/1\",\"value\":{\"name\":\"Ada\"}},{\"key\":\"user/2\",\"value\":{\"name\":\"Bob\"}}]," ++
        "\"deleted\":true,\"again\":false,\"after\":1}");

    // State persists across invocations.
    var second = invoke(testing.allocator, dataRequest(&fixture.store,
        \\import { kv } from "tagline:data";
        \\export async function handler() { return kv.increment("hits"); }
    ));
    try expectSuccess(&second, "43");
}

test "kv: errors reject the Promise and grants are enforced" {
    var fixture = try TestStore.open();
    defer fixture.close();
    var request = dataRequest(&fixture.store,
        \\import { kv } from "tagline:data";
        \\export async function handler() {
        \\  const errors = [];
        \\  for (const f of [() => kv.put(1, "x"), () => kv.put("k", undefined), () => kv.get("k")]) {
        \\    try { await f(); } catch (e) { errors.push(e.message); }
        \\  }
        \\  return errors;
        \\}
    );
    request.grants.kv_read = false;
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "[\"key must be a string\",\"value must be JSON-serializable\",\"the function has no kv read grant\"]");

    request.grants = .{ .kv_read = true };
    request.source =
        \\import { kv } from "tagline:data";
        \\export async function handler() { await kv.put("k", 1); }
    ;
    var denied = invoke(testing.allocator, request);
    try expectFailure(&denied, .exception, "no kv write grant");
}

test "transaction commits, rolls back on throw, and rejects async callbacks" {
    var fixture = try TestStore.open();
    defer fixture.close();
    var outcome = invoke(testing.allocator, dataRequest(&fixture.store,
        \\import { kv, transaction } from "tagline:data";
        \\export async function handler() {
        \\  const returned = transaction((tx) => {
        \\    tx.put("balance/a", 90);
        \\    tx.put("balance/b", 10);
        \\    tx.publish("alerts", "transfer", { amount: 10 });
        \\    return tx.increment("transfers");
        \\  });
        \\  let thrown;
        \\  try { transaction((tx) => { tx.put("balance/a", 0); throw new Error("abort"); }); } catch (e) { thrown = e.message; }
        \\  let asyncRejected;
        \\  try { transaction(async (tx) => { tx.put("balance/b", 0); }); } catch (e) { asyncRejected = e.message; }
        \\  let stale;
        \\  let saved;
        \\  transaction((tx) => { saved = tx; });
        \\  try { saved.get("balance/a"); } catch (e) { stale = e.message; }
        \\  let nested;
        \\  try { transaction(() => transaction(() => 1)); } catch (e) { nested = e.message; }
        \\  return { returned, a: await kv.get("balance/a"), b: await kv.get("balance/b"), thrown, asyncRejected, stale, nested };
        \\}
    ));
    try expectSuccess(&outcome, "{\"returned\":1,\"a\":90,\"b\":10,\"thrown\":\"abort\"," ++
        "\"asyncRejected\":\"the transaction callback returned a Promise; it must be synchronous, so the transaction was rolled back\"," ++
        "\"stale\":\"this transaction has ended\",\"nested\":\"transactions cannot be nested\"}");
    try testing.expectEqual(@as(i64, 1), try fixture.outboxCount());
}

test "an interrupted transaction is rolled back" {
    var fixture = try TestStore.open();
    defer fixture.close();
    var outcome = invoke(testing.allocator, dataRequest(&fixture.store,
        \\import { transaction } from "tagline:data";
        \\export function handler() { transaction((tx) => { tx.put("k", 1); for (;;) {} }); }
    ));
    try expectFailure(&outcome, .cpu_time, "CPU budget");
    var check = invoke(testing.allocator, dataRequest(&fixture.store,
        \\import { kv } from "tagline:data";
        \\export function handler() { return kv.get("k"); }
    ));
    try expectSuccess(&check, "null");
}

const TestResolver = struct {
    fn resolve(_: ?*anyopaque, tenant: []const u8, name: []const u8) ?i64 {
        if (std.mem.eql(u8, tenant, "acme") and std.mem.eql(u8, name, "audit")) return 3;
        return null;
    }
};

test "publish enqueues granted events and pins function versions" {
    var fixture = try TestStore.open();
    defer fixture.close();
    var request = dataRequest(&fixture.store,
        \\import { publish } from "tagline:events";
        \\export function handler() {
        \\  const id = publish("alerts", "temperature", { celsius: 40 });
        \\  publish("function:audit", "audit", { who: "x" });
        \\  let denied;
        \\  try { publish("elsewhere", "t", 1); } catch (e) { denied = e.message; }
        \\  return { idLength: id.length, denied };
        \\}
    );
    request.resolver = .{ .resolve = TestResolver.resolve };
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "{\"idLength\":32,\"denied\":\"the function has no grant to publish to this destination\"}");
    try testing.expectEqual(@as(i64, 2), try fixture.outboxCount());

    const connection = try fixture.store.connection();
    const statement = try connection.prepare("SELECT tenant_id, aggregate_id, event_type, payload FROM outbox WHERE destination = 'function:audit';");
    defer statement.deinit();
    try testing.expect(try statement.next());
    try testing.expectEqualStrings("acme", statement.readText(0).?);
    try testing.expectEqualStrings("audit", statement.readText(1).?);
    var decoded = try envelope.decode(testing.allocator, statement.readBlob(3).?);
    defer decoded.deinit();
    try testing.expectEqual(@as(i64, 3), decoded.version);
    try testing.expectEqualStrings("{\"who\":\"x\"}", decoded.event_json);
}
