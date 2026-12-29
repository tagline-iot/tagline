//! Invokes one function: loads an ES-module bundle into a fresh QuickJS
//! runtime, calls its exported handler with a JSON event and a context
//! object, drives the job queue until the result settles, and returns the
//! result as JSON.
//!
//! Scripts can import only the `tagline:` host modules:
//!
//! - `tagline:data` exports `kv` (Promise-returning get/put/delete/increment/
//!   scan), `db` (Promise-returning document get/create/set/update/delete/
//!   query, ADR-0005), and `transaction(fn)`, which runs `fn(tx)`
//!   synchronously inside a SQLite write transaction; `tx` offers the KV
//!   operations, `publish`, and `tx.db`.
//! - `tagline:events` exports `publish(destination, type, payload)`, which
//!   enqueues an outbox event to a destination granted by the manifest.
//! - `tagline:log` exports `log` (and `debug`/`info`/`warn`/`error`);
//!   `console` logs to the same sink.
//! - `tagline:http` is JavaScript (`js/http.js`): an Express-style `Router`
//!   for functions that receive the whole HTTP request, with authentication
//!   middleware.
//! - `tagline:secrets` exports `secrets.get(name)` for granted secrets.
//! - `tagline:workflow` exports `start(name, input, {runId})`, which starts
//!   a run of a granted workflow (ADR-0016) and returns its run ID. Inside
//!   `transaction()` it joins the transaction: the run starts if and only
//!   if the transaction commits.
//! - `tagline:crypto` is JavaScript (`js/crypto.js`) over the natives in
//!   `tagline:crypto/core` (`crypto.zig`): random bytes, hashes, HMAC,
//!   passwords and JSON Web Tokens, with JWKS fetched through the host.
//!
//! Storage goes through a `Host` (see host.zig), which enforces grants and
//! the tenant binding. Calls are synchronous on the calling thread; the
//! `kv` and `db` APIs return Promises so storage can move elsewhere without
//! changing scripts. Nothing is outstanding when `invoke` returns, so the
//! runtime is freed immediately.

const std = @import("std");
const os = @import("os");
const unixMs = @import("clock.zig").unixMs;
const quickjs = @import("quickjs");
const builtin_modules = @import("builtin_modules");
const htmx_assets = @import("htmx_assets.zig");
const kvstore = @import("kvstore");
const envelope = @import("envelope.zig");
const host_mod = @import("host.zig");
const crypto_mod = @import("crypto.zig");
const debug = @import("debug.zig");
const bundle_mod = @import("bundle.zig");
const module_cache_mod = @import("module_cache.zig");
const qjs = quickjs.c_api;

const documents = kvstore.documents;

pub const Limits = host_mod.Limits;
pub const Grants = host_mod.Grants;
pub const CollectionGrant = host_mod.CollectionGrant;
pub const FunctionResolver = host_mod.FunctionResolver;
pub const SecretSource = host_mod.SecretSource;
pub const validSecretName = host_mod.validSecretName;
pub const max_secret_value_bytes = host_mod.max_secret_value_bytes;
pub const KeySetSource = host_mod.KeySetSource;
pub const StreamTokenSource = host_mod.StreamTokenSource;
pub const StreamSubscriberSource = host_mod.StreamSubscriberSource;
pub const WorkflowSource = host_mod.WorkflowSource;
pub const Host = host_mod.Host;

/// Host supplied LNS RPC transport. The runtime binds tenant_id to the
/// invocation context; scripts only select a service, method, and JSON args.
pub const RpcSource = struct {
    pub const Reply = union(enum) {
        /// The JSON result.
        ok: []u8,
        /// A JSON object that `rpc.call` throws: `kind` and its fields.
        failure: []u8,
    };

    context: ?*anyopaque = null,
    call: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, tenant_id: []const u8, service: []const u8, method: []const u8, args_json: []const u8) anyerror!Reply,
};

/// The key prefix of the function KV namespace in a tenant store.
pub const kv_prefix = host_mod.kv_prefix;

/// Fields of the `context` argument. Borrowed for the invocation.
pub const Context = struct {
    invocation_id: []const u8,
    function_name: []const u8,
    version: i64 = 1,
    tenant: []const u8,
    /// `http`, `schedule`, `event`, `document`, `cli`, ...
    trigger: []const u8,
    attempt: i64 = 1,
    /// The authenticated caller, when there is one.
    identity: ?[]const u8 = null,
    /// The trace this invocation belongs to, and the invocation that
    /// started it (ADR-0012 Traces).
    trace_id: ?[]const u8 = null,
    parent_id: ?[]const u8 = null,
    /// For a workflow task (ADR-0016): `{"name","runId","state","attempt"}`
    /// as JSON, which the handler sees as `context.workflow`.
    workflow_json: ?[]const u8 = null,
};

pub const LogLevel = enum { debug, info, warn, @"error" };

/// Receives log lines on the invoking thread. The message and fields are
/// borrowed. `fields` is a JSON object from `log.<level>(..., fields)` or
/// `log.child(fields)`, or empty (ADR-0012 Structured logs).
pub const LogSink = struct {
    context: ?*anyopaque = null,
    write: *const fn (context: ?*anyopaque, level: LogLevel, invocation: *const Context, message: []const u8, fields: []const u8) void,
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
    /// The services storage calls go to. When null, a `LocalHost` over
    /// `store` (with `grants`, `limits` and `resolver`) serves them.
    host: ?Host = null,
    /// The tenant store, owned by the invoking thread. Without a host or a
    /// store, storage calls throw.
    store: ?*kvstore.Store = null,
    log: ?LogSink = null,
    resolver: ?FunctionResolver = null,
    /// Where `tagline:secrets` reads granted secrets; null throws.
    secrets: ?SecretSource = null,
    /// Where `tagline:crypto` fetches granted JWKS URLs; null throws.
    key_sets: ?KeySetSource = null,
    /// Where `streamToken` in `tagline:events` gets tokens; null throws.
    stream_tokens: ?StreamTokenSource = null,
    /// Where `streamSubscribers` in `tagline:events` looks; null throws.
    stream_subscribers: ?StreamSubscriberSource = null,
    /// Where `tagline:workflow` checks that a workflow exists; null throws.
    workflows: ?WorkflowSource = null,
    /// Optional host-mediated LNS RPC. The tenant comes from `context`, never
    /// from JavaScript arguments.
    lns_rpc: ?RpcSource = null,
    /// Private OrchestratorService transport, exposed only to `_default`.
    admin_rpc: ?RpcSource = null,
    /// A debugger client for this run (ADR-0013). The run waits before its
    /// first statement until the client starts it; its time limits stop
    /// while it is paused. Borrowed for the invocation.
    debug: ?*debug.Session = null,
    /// Compiled modules of earlier invocations. Null compiles the source,
    /// as a debug run always does.
    module_cache: ?*module_cache_mod.ModuleCache = null,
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
    /// Host calls by kind, with the time spent in them (ADR-0012).
    host_calls: host_mod.CallTimings = .{},
    /// On an exception, the thrown value's `code` when it is a short string
    /// (`throw Object.assign(new Error("..."), {code: "out-of-stock"})`).
    /// Owned.
    error_code: ?[]u8 = null,

    pub fn deinit(self: *Outcome) void {
        self.allocator.free(self.body);
        if (self.error_code) |code| self.allocator.free(code);
        self.* = undefined;
    }

    pub fn fail(allocator: std.mem.Allocator, kind: FailureKind, message: []const u8) Outcome {
        const body = allocator.dupe(u8, message) catch @constCast(@as([]const u8, &.{}));
        return .{ .allocator = allocator, .failure = kind, .body = body };
    }
};

const max_message_bytes = 4096;

/// The longest a debugger's evaluation may run while the run is paused.
const max_debug_evaluation_ns = 5 * std.time.ns_per_s;

/// A failure's text split into its parts (ADR-0012 Errors). All three
/// borrow from the text.
pub const ErrorParts = struct {
    /// The error's name, such as `TypeError`, or empty when the thrown value
    /// was not an Error (`throw "text"`).
    name: []const u8,
    message: []const u8,
    /// The `    at ...` lines, or empty.
    stack: []const u8,
};

/// Split an outcome body of the form "Name: message\n    at f (file.js:1:2)..."
/// as `describe` writes it for Error values. Any other text is all message.
pub fn splitError(text: []const u8) ErrorParts {
    var head = text;
    var stack: []const u8 = "";
    var search: usize = 0;
    while (std.mem.findPos(u8, text, search, "\n")) |newline| : (search = newline + 1) {
        const rest = text[newline + 1 ..];
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, rest, " "), "at ")) {
            head = text[0..newline];
            stack = rest;
            break;
        }
    }
    const colon = std.mem.find(u8, head, ": ") orelse return .{ .name = "", .message = head, .stack = stack };
    const name = head[0..colon];
    const identifier = name.len > 0 and for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '$') break false;
    } else true;
    if (!identifier) return .{ .name = "", .message = head, .stack = stack };
    return .{ .name = name, .message = head[colon + 2 ..], .stack = stack };
}

test "splitError separates name, message and stack" {
    const parts = splitError("TypeError: cannot read property 'x' of undefined\n    at inner (h.js:2:20)\n    at handler (h.js:5:16)");
    try std.testing.expectEqualStrings("TypeError", parts.name);
    try std.testing.expectEqualStrings("cannot read property 'x' of undefined", parts.message);
    try std.testing.expectEqualStrings("    at inner (h.js:2:20)\n    at handler (h.js:5:16)", parts.stack);
    const multi = splitError("Error: line one\nline two\n    at handler (h.js:1:1)");
    try std.testing.expectEqualStrings("line one\nline two", multi.message);
    const plain = splitError("just text: with a colon");
    try std.testing.expectEqualStrings("", plain.name);
    try std.testing.expectEqualStrings("just text: with a colon", plain.message);
    try std.testing.expectEqualStrings("", plain.stack);
    try std.testing.expectEqualStrings("invocation timed out", splitError("invocation timed out").message);
}

/// Run one invocation to completion on the calling thread.
pub fn invoke(allocator: std.mem.Allocator, request: Request) Outcome {
    const started = quickjs.monotonicNs();
    var host_calls: host_mod.CallTimings = .{};
    var outcome = invokeInner(allocator, request, &host_calls);
    outcome.duration_ns = quickjs.monotonicNs() -| started;
    outcome.host_calls = host_calls;
    return outcome;
}

fn invokeInner(allocator: std.mem.Allocator, request: Request, host_calls: *host_mod.CallTimings) Outcome {
    if (request.source.len > request.limits.max_source_bytes) return Outcome.fail(allocator, .load_failed, "bundle is too large");
    if (request.event_json.len > request.limits.max_event_bytes) return Outcome.fail(allocator, .invalid_input, "event is too large");
    // A function of several files: its entry runs, the others load when
    // imported (ADR-0006 Bundles).
    // Compiled by an earlier invocation, it need not even be parsed.
    const cache = if (request.debug == null) request.module_cache else null;
    const cached = if (cache) |modules| modules.acquire(request.filename, request.source) else null;
    defer if (cached) |entry| cache.?.release(entry);
    var bundle: ?bundle_mod.Bundle = if (cached == null and bundle_mod.isBundle(request.source)) bundle_mod.parse(allocator, request.source) catch |err| return switch (err) {
        error.OutOfMemory => oom(allocator),
        else => Outcome.fail(allocator, .load_failed, "the bundle is malformed"),
    } else null;
    // The invocation frees it, once there is one.
    var bundle_handed_over = false;
    defer if (!bundle_handed_over) if (bundle) |*parsed| parsed.deinit();
    const entry_name = if (cached) |entry| entry.main else if (bundle) |*parsed| parsed.entry else request.filename;
    const entry_source = if (cached != null) "" else if (bundle) |*parsed| parsed.entrySource() else request.source;
    const handler_z = allocator.dupeSentinel(u8, request.handler, 0) catch return oom(allocator);
    defer allocator.free(handler_z);
    const filename_z = allocator.dupeSentinel(u8, entry_name, 0) catch return oom(allocator);
    defer allocator.free(filename_z);
    const source_z = allocator.dupeSentinel(u8, entry_source, 0) catch return oom(allocator);
    defer allocator.free(source_z);
    const event_z = allocator.dupeSentinel(u8, request.event_json, 0) catch return oom(allocator);
    defer allocator.free(event_z);

    var owner = quickjs.OwnedRuntime.initWithLimits(.{
        .memory_bytes = request.limits.memory_bytes,
        .stack_bytes = request.limits.stack_bytes,
        .cpu_time_ns = request.limits.cpu_time_ns,
    }) catch return oom(allocator);
    defer owner.deinit();

    var local = host_mod.LocalHost{
        .allocator = allocator,
        .store = request.store,
        .tenant = request.context.tenant,
        .function_name = request.context.function_name,
        .invocation_id = request.context.invocation_id,
        .trace_id = request.context.trace_id,
        .grants = request.grants,
        .limits = request.limits,
        .resolver = request.resolver,
        .secrets = request.secrets,
        .key_sets = request.key_sets,
        .stream_tokens = request.stream_tokens,
        .stream_subscribers = request.stream_subscribers,
        .workflows = request.workflows,
    };
    defer local.finish();
    var host = request.host orelse local.host();
    host.timings = host_calls;
    var invocation = Invocation{
        .allocator = allocator,
        .request = &request,
        .owner = &owner,
        .host = host,
        .bundle = bundle,
        .cached = cached,
        .recording = if (cache != null and cached == null) .{ .cache = cache.? } else null,
    };
    bundle_handed_over = true;
    defer invocation.finish();
    const ctx = owner.context();
    qjs.JS_SetContextOpaque(ctx, &invocation);
    qjs.JS_SetModuleLoaderFunc(owner.runtime(), &bundle_mod.quickjsNormalize, &loadModule, &invocation);
    if (!installConsole(ctx)) return invocation.failFromException(.internal);
    // Before any code is parsed, so that all of it can stop; released
    // before the runtime.
    defer if (request.debug) |session| session.detach();
    if (request.debug) |session| {
        session.attach(ctx, entry_name, entry_source) catch return oom(allocator);
        session.clock = invocation.debugClock();
        session.waitForStart() catch return Outcome.fail(allocator, .cancelled, "the debugger disconnected before the run started");
    }
    invocation.startClock();

    // Compile and evaluate the module, then resolve the handler export.
    const compiled = invocation.compile(ctx, entry_name, filename_z, source_z[0..entry_source.len :0]);
    if (qjs.JS_IsException(compiled)) return invocation.failFromException(.load_failed);
    // Everything the function imports statically has been loaded by now.
    if (invocation.recording) |*recording| recording.cache.insert(request.filename, request.source, recording);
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
    /// The function's files, when it has several; see `files`.
    bundle: ?bundle_mod.Bundle = null,
    /// The function's modules as an earlier invocation compiled them, or
    /// what this one compiles, for later ones.
    cached: ?*module_cache_mod.Entry = null,
    recording: ?module_cache_mod.Recording = null,
    /// The wall-clock deadline, as `monotonicNs` and as Unix milliseconds
    /// for the context object; set by `startClock`.
    deadline_ns: u64 = std.math.maxInt(u64),
    deadline_unix_ms: i64 = 0,
    log_bytes: usize = 0,
    log_truncated: bool = false,
    host: host_mod.Host,
    /// A `transaction()` callback is running.
    tx_open: bool = false,
    /// Identifies the transaction a `tx` object belongs to; a `tx` object
    /// used after its transaction ended throws.
    tx_generation: i32 = 0,

    fn finish(self: *Invocation) void {
        if (self.tx_open) self.host.rollback();
        self.tx_open = false;
        if (self.recording) |*recording| recording.deinit();
        if (self.bundle) |*parsed| parsed.deinit();
    }

    /// The function's files, or null when it is a single one. After a cached
    /// start they are parsed when a file is asked for that was not loaded
    /// then: by `import()`.
    fn files(self: *Invocation) error{OutOfMemory}!?*const bundle_mod.Bundle {
        if (self.bundle == null and self.cached != null and bundle_mod.isBundle(self.request.source))
            self.bundle = bundle_mod.parse(self.allocator, self.request.source) catch return error.OutOfMemory;
        return if (self.bundle) |*parsed| parsed else null;
    }

    /// A module of the function, with what it imports: read from the cache,
    /// or compiled from source. An exception when it cannot be loaded.
    fn compile(self: *Invocation, context: *qjs.JSContext, name: []const u8, name_z: [*c]const u8, source: [:0]const u8) qjs.JSValue {
        if (self.cached) |entry| if (entry.find(name)) |bytecode| {
            // Reading a module loads what it imports, as compiling does. Do
            // not call `JS_ResolveModule` here: when files import each other,
            // it would walk into one that is only partly read.
            return qjs.JS_ReadObject(context, bytecode.ptr, bytecode.len, qjs.JS_READ_OBJ_BYTECODE);
        };
        const compiled = qjs.JS_Eval(context, source.ptr, source.len, name_z, qjs.JS_EVAL_TYPE_MODULE | qjs.JS_EVAL_FLAG_COMPILE_ONLY);
        if (qjs.JS_IsException(compiled)) return compiled;
        if (self.recording) |*recording| {
            var len: usize = 0;
            if (qjs.JS_WriteObject(context, &len, compiled, qjs.JS_WRITE_OBJ_BYTECODE)) |bytecode| {
                defer qjs.js_free(context, bytecode);
                recording.add(name, bytecode[0..len]);
            } else {
                // Such as no memory left for it: this run goes on without.
                clearException(context);
                recording.failed = true;
            }
        }
        return compiled;
    }

    fn startClock(self: *Invocation) void {
        const timeout_ns = self.request.limits.timeout_ns;
        self.deadline_ns = quickjs.monotonicNs() +| timeout_ns;
        self.owner.setDeadline(self.deadline_ns);
        self.deadline_unix_ms = unixMs() +| @as(i64, @intCast(timeout_ns / std.time.ns_per_ms));
    }

    /// The run's limits under a debugger (ADR-0013 Debug runs): stopped
    /// while paused, moved on by the time paused. An evaluation while
    /// paused gets the CPU budget and at most `max_debug_evaluation_ns`.
    fn debugClock(self: *Invocation) debug.Clock {
        const clock = struct {
            fn of(context: ?*anyopaque) *Invocation {
                return @ptrCast(@alignCast(context.?));
            }
            fn stop(owner: *quickjs.OwnedRuntime) void {
                owner.setDeadline(null);
                owner.excludeCpu(std.math.maxInt(u64));
            }
            fn pause(context: ?*anyopaque) void {
                stop(of(context).owner);
            }
            fn beginEvaluation(context: ?*anyopaque) void {
                const self_ = of(context);
                const limit = @min(self_.request.limits.timeout_ns, max_debug_evaluation_ns);
                self_.owner.setDeadline(quickjs.monotonicNs() +| limit);
                self_.owner.armCpuBudget();
            }
            fn endEvaluation(context: ?*anyopaque) void {
                const owner = of(context).owner;
                stop(owner);
                owner.clearInterrupt();
            }
            fn @"resume"(context: ?*anyopaque, paused_ns: u64) void {
                const self_ = of(context);
                self_.deadline_ns +|= paused_ns;
                self_.owner.setDeadline(self_.deadline_ns);
                self_.owner.armCpuBudget();
            }
            fn interrupted(context: ?*anyopaque) bool {
                return of(context).owner.lastInterrupt() != .none;
            }
        };
        return .{
            .context = self,
            .pause = clock.pause,
            .begin_evaluation = clock.beginEvaluation,
            .end_evaluation = clock.endEvaluation,
            .@"resume" = clock.@"resume",
            .interrupted = clock.interrupted,
        };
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
        const code = if (actual == .exception) errorCode(self.allocator, self.ctx(), reason) else null;
        return .{ .allocator = self.allocator, .failure = actual, .body = message, .error_code = code };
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
            setOptionalString(context, object, "traceId", info.trace_id) and
            setOptionalString(context, object, "parentInvocationId", info.parent_id) and
            (if (info.identity) |identity| setString(context, object, "identity", identity) else qjs.JS_SetPropertyStr(context, object, "identity", quickjs.nullValue()) >= 0) and
            (if (info.workflow_json) |json| self.setParsed(object, "workflow", json) else true);
        if (!ok) {
            qjs.JS_FreeValue(context, object);
            return null;
        }
        return object;
    }

    fn setParsed(self: *Invocation, object: qjs.JSValue, name: [*:0]const u8, json: []const u8) bool {
        const value = parseJson(self, json, name);
        if (qjs.JS_IsException(value)) return false;
        return qjs.JS_SetPropertyStr(self.ctx(), object, name, value) >= 0;
    }

    fn logEnabled(self: *const Invocation, level: LogLevel) bool {
        return @backingInt(level) >= self.request.limits.min_log_level;
    }

    fn writeLog(self: *Invocation, level: LogLevel, message: []const u8, fields: []const u8) void {
        if (self.request.log == null and self.request.debug == null) return;
        if (self.log_truncated or !self.logEnabled(level)) return;
        if (self.log_bytes + message.len + fields.len > self.request.limits.max_log_bytes) {
            self.log_truncated = true;
            self.emitLog(.warn, "log limit reached; further output from this invocation is dropped", "");
            return;
        }
        self.log_bytes += message.len + fields.len;
        self.emitLog(level, message, fields);
    }

    /// To the sink, and to the debugger client as a console message.
    fn emitLog(self: *Invocation, level: LogLevel, message: []const u8, fields: []const u8) void {
        if (self.request.log) |sink| sink.write(sink.context, level, &self.request.context, message, fields);
        if (self.request.debug) |session| session.console(self.ctx(), switch (level) {
            .debug => "debug",
            .info => "log",
            .warn => "warning",
            .@"error" => "error",
        }, message, fields);
    }
};

/// The longest `e.code` kept from a thrown value.
pub const max_error_code_bytes = 128;

/// `value.code` when `value` is an object whose `code` is a string of 1 to
/// `max_error_code_bytes` bytes; anything else gives null.
fn errorCode(allocator: std.mem.Allocator, context: *qjs.JSContext, value: qjs.JSValue) ?[]u8 {
    if (!qjs.JS_IsObject(value)) return null;
    const code = qjs.JS_GetPropertyStr(context, value, "code");
    defer qjs.JS_FreeValue(context, code);
    if (qjs.JS_IsException(code)) {
        clearException(context);
        return null;
    }
    if (!qjs.JS_IsString(code)) return null;
    var len: usize = 0;
    const text = qjs.JS_ToCStringLen2(context, &len, code, false) orelse {
        clearException(context);
        return null;
    };
    defer qjs.JS_FreeCString(context, text);
    if (len == 0 or len > max_error_code_bytes) return null;
    return allocator.dupe(u8, text[0..len]) catch null;
}

fn setOptionalString(context: *qjs.JSContext, object: qjs.JSValue, name: [*:0]const u8, value: ?[]const u8) bool {
    if (value) |text| return setString(context, object, name, text);
    return qjs.JS_SetPropertyStr(context, object, name, quickjs.nullValue()) >= 0;
}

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

// ---------------------------------------------------------------------------
// Host modules

fn loadModule(maybe_context: ?*qjs.JSContext, name_ptr: [*c]const u8, _: ?*anyopaque) callconv(.c) ?*qjs.JSModuleDef {
    const context = maybe_context.?;
    const name = std.mem.span(@as([*:0]const u8, @ptrCast(name_ptr)));
    const Module = struct { name: []const u8, init: *const fn (?*qjs.JSContext, ?*qjs.JSModuleDef) callconv(.c) c_int, exports: []const [*:0]const u8 };
    const modules = [_]Module{
        .{ .name = "tagline:data", .init = &initDataModule, .exports = &.{ "kv", "db", "transaction" } },
        .{ .name = "tagline:events", .init = &initEventsModule, .exports = &.{ "publish", "streamToken", "streamSubscribers" } },
        .{ .name = "tagline:log", .init = &initLogModule, .exports = &.{ "log", "debug", "info", "warn", "error" } },
        .{ .name = "tagline:secrets", .init = &initSecretsModule, .exports = &.{"secrets"} },
        .{ .name = "tagline:workflow", .init = &initWorkflowModule, .exports = &.{"start"} },
        .{ .name = "tagline:crypto/core", .init = &initCryptoCoreModule, .exports = &.{"core"} },
        .{ .name = "tagline:lns/rpc", .init = &initLnsRpcModule, .exports = &.{"rpc"} },
        .{ .name = "tagline:lns/admin-rpc", .init = &initAdminRpcModule, .exports = &.{"rpc"} },
    };
    comptime for (modules, native_module_names) |module, known| std.debug.assert(std.mem.eql(u8, module.name, known));
    // Modules written in JavaScript, precompiled to bytecode by the build
    // (functions/build.zig); the source is the fallback.
    for (builtin_modules.modules) |module| {
        if (!std.mem.eql(u8, name, module.name)) continue;
        if (isAdminOnlyModule(module.name) and !std.mem.eql(u8, invocationOf(context).request.context.tenant, "_default")) {
            _ = qjs.JS_ThrowReferenceError(context, "cannot import '%s': this module is available only to the _default admin tenant", name_ptr);
            return null;
        }
        // Shown in a debugger's stacks; never stepped into.
        if (invocationOf(context).request.debug) |session| _ = session.addScript(module.name, module.source, true) catch {
            _ = qjs.JS_ThrowOutOfMemory(context);
            return null;
        };
        return builtinModule(context, module, name_ptr);
    }
    for (modules) |module| {
        if (!std.mem.eql(u8, name, module.name)) continue;
        if (isAdminOnlyModule(module.name) and !std.mem.eql(u8, invocationOf(context).request.context.tenant, "_default")) {
            _ = qjs.JS_ThrowReferenceError(context, "cannot import '%s': this module is available only to the _default admin tenant", name_ptr);
            return null;
        }
        const definition = qjs.JS_NewCModule(context, name_ptr, module.init) orelse return null;
        for (module.exports) |export_name| {
            if (qjs.JS_AddModuleExport(context, definition, export_name) < 0) return null;
        }
        return definition;
    }
    const invocation = invocationOf(context);
    if (invocation.cached) |entry| if (entry.find(name) != null) return bundleModule(context, invocation, name, name_ptr, "");
    const files = invocation.files() catch {
        _ = qjs.JS_ThrowOutOfMemory(context);
        return null;
    };
    if (files) |bundle| {
        if (bundle.get(name)) |source| return bundleModule(context, invocation, name, name_ptr, source);
    }
    if (bundle_mod.validPath(name)) {
        _ = qjs.JS_ThrowReferenceError(context, "cannot import '%s': not a file of this function (tagline-fn deploy includes the files a function imports)", name_ptr);
    } else {
        _ = qjs.JS_ThrowReferenceError(context, "cannot import '%s': only tagline: host modules and the function's own files are available", name_ptr);
    }
    return null;
}

/// Load one of the function's files, with what it imports in turn. `source`
/// is not used when the cache has the module.
fn bundleModule(context: *qjs.JSContext, invocation: *Invocation, name: []const u8, name_ptr: [*c]const u8, source: []const u8) ?*qjs.JSModuleDef {
    // Registered before it is parsed, so that its breakpoints apply: a
    // debug run that cannot register it stops rather than skip them.
    if (invocation.request.debug) |session| _ = session.addModule(name, source) catch {
        _ = qjs.JS_ThrowOutOfMemory(context);
        return null;
    };
    const source_z = invocation.allocator.dupeSentinel(u8, source, 0) catch {
        _ = qjs.JS_ThrowOutOfMemory(context);
        return null;
    };
    defer invocation.allocator.free(source_z);
    const compiled = invocation.compile(context, name, name_ptr, source_z);
    if (qjs.JS_IsException(compiled)) return null;
    const definition = quickjs.moduleDef(compiled);
    // The context keeps the module; only this reference goes.
    qjs.JS_FreeValue(context, compiled);
    return definition;
}

/// The modules written in Zig; `loadModule` defines them.
const native_module_names = [_][]const u8{ "tagline:data", "tagline:events", "tagline:log", "tagline:secrets", "tagline:workflow", "tagline:crypto/core", "tagline:lns/rpc", "tagline:lns/admin-rpc" };

/// Whether a function can import `name`: a module the runtime provides.
pub fn isHostModule(name: []const u8) bool {
    for (native_module_names) |known| if (std.mem.eql(u8, name, known)) return true;
    for (builtin_modules.modules) |module| if (std.mem.eql(u8, name, module.name)) return true;
    return false;
}

fn isAdminOnlyModule(name: []const u8) bool {
    return std.mem.eql(u8, name, "tagline:sdk-admin") or std.mem.eql(u8, name, "tagline:lns-admin") or std.mem.eql(u8, name, "tagline:lns/admin-rpc");
}

test "the runtime's own modules are known by name" {
    for ([_][]const u8{ "tagline:data", "tagline:log", "tagline:http", "tagline:crypto", "tagline:underscore", "tagline:lns", "tagline:lns-admin" }) |name| try testing.expect(isHostModule(name));
    try testing.expect(!isHostModule("tagline:dta"));
    try testing.expect(!isHostModule("./x.js"));
}

/// Counts built-in module loads that fell back to compiling source; the
/// tests expect none.
pub var builtin_source_fallbacks = std.atomic.Value(u32).init(0);

fn builtinModule(context: *qjs.JSContext, module: builtin_modules.Module, name_ptr: [*c]const u8) ?*qjs.JSModuleDef {
    const read = qjs.JS_ReadObject(context, module.bytecode.ptr, module.bytecode.len, qjs.JS_READ_OBJ_BYTECODE);
    if (!qjs.JS_IsException(read)) {
        if (quickjs.moduleDef(read)) |definition| {
            qjs.JS_FreeValue(context, read);
            return definition;
        }
        qjs.JS_FreeValue(context, read);
    } else {
        // Bytecode from another QuickJS build: compile the source instead.
        qjs.JS_FreeValue(context, qjs.JS_GetException(context));
    }
    _ = builtin_source_fallbacks.fetchAdd(1, .monotonic);
    const compiled = qjs.JS_Eval(context, module.source.ptr, module.source.len, name_ptr, qjs.JS_EVAL_TYPE_MODULE | qjs.JS_EVAL_FLAG_COMPILE_ONLY);
    if (qjs.JS_IsException(compiled)) return null;
    const definition = quickjs.moduleDef(compiled);
    // The runtime keeps the module; this reference is not needed.
    qjs.JS_FreeValue(context, compiled);
    return definition;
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
    log_write,
    db_get,
    db_create,
    db_set,
    db_update,
    db_delete,
    db_query,
    db_get_many,
    transaction,
    tx_get,
    tx_put,
    tx_delete,
    tx_increment,
    tx_publish,
    tx_db_get,
    tx_db_create,
    tx_db_set,
    tx_db_update,
    tx_db_delete,
    tx_db_query,
    tx_db_get_many,
    secret_get,
    workflow_start,
    key_set,
    stream_token,
    stream_subscribers,
    crypto_random,
    crypto_digest,
    crypto_hmac,
    crypto_equal,
    crypto_hash_password,
    crypto_verify_password,
    crypto_verify,
    crypto_sign,
    lns_rpc_call,
    admin_rpc_call,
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
    const db_natives = nativeObject(context, &db_entries, null) orelse return -1;
    const db = callWrapper(context, db_wrapper_source, db_natives) orelse return -1;
    if (qjs.JS_SetModuleExport(context, module, "db", db) < 0) return -1;
    const transaction_function = nativeFunction(context, .transaction, "transaction", 1, null);
    if (qjs.JS_IsException(transaction_function)) return -1;
    return qjs.JS_SetModuleExport(context, module, "transaction", transaction_function);
}

const secrets_wrapper_source =
    \\(n) => Object.freeze({
    \\  get: async (name) => n.get(name),
    \\  require: async (name) => {
    \\    const value = n.get(name);
    \\    if (value == null) { const e = new Error(`secret ${name} is not set`); e.code = "not-found"; throw e; }
    \\    return value;
    \\  },
    \\})
;

fn initSecretsModule(maybe_context: ?*qjs.JSContext, module: ?*qjs.JSModuleDef) callconv(.c) c_int {
    const context = maybe_context.?;
    const natives = nativeObject(context, &.{.{ "get", .secret_get, 1 }}, null) orelse return -1;
    const secrets = callWrapper(context, secrets_wrapper_source, natives) orelse return -1;
    return qjs.JS_SetModuleExport(context, module, "secrets", secrets);
}

const workflow_start_wrapper_source =
    \\(n) => function start(name, input = {}, { runId } = {}) {
    \\  if (typeof name !== "string" || name === "") throw new TypeError("start(name, input) needs a workflow name");
    \\  if (runId !== undefined && (typeof runId !== "string" || runId === "")) throw new TypeError("runId must be a non-empty string");
    \\  return n(name, input === undefined ? {} : input, runId ?? "");
    \\}
;

fn initWorkflowModule(maybe_context: ?*qjs.JSContext, module: ?*qjs.JSModuleDef) callconv(.c) c_int {
    const context = maybe_context.?;
    const native_start = nativeFunction(context, .workflow_start, "start", 3, null);
    if (qjs.JS_IsException(native_start)) return -1;
    const start = callWrapper(context, workflow_start_wrapper_source, native_start) orelse return -1;
    return qjs.JS_SetModuleExport(context, module, "start", start);
}

const lns_rpc_wrapper_source =
    \\(nativeCall) => Object.freeze({ rpc: Object.freeze({
    \\  call: (service, method, args = {}) => nativeCall(service, method, JSON.stringify(args)),
    \\}) })
;

fn initLnsRpcModule(maybe_context: ?*qjs.JSContext, module: ?*qjs.JSModuleDef) callconv(.c) c_int {
    const context = maybe_context.?;
    const native_call = nativeFunction(context, .lns_rpc_call, "call", 3, null);
    if (qjs.JS_IsException(native_call)) return -1;
    const value = callWrapper(context, lns_rpc_wrapper_source, native_call) orelse return -1;
    const rpc = qjs.JS_GetPropertyStr(context, value, "rpc");
    qjs.JS_FreeValue(context, value);
    if (qjs.JS_IsException(rpc)) return -1;
    return qjs.JS_SetModuleExport(context, module, "rpc", rpc);
}

fn initAdminRpcModule(maybe_context: ?*qjs.JSContext, module: ?*qjs.JSModuleDef) callconv(.c) c_int {
    const context = maybe_context.?;
    const native_call = nativeFunction(context, .admin_rpc_call, "call", 3, null);
    if (qjs.JS_IsException(native_call)) return -1;
    const value = callWrapper(context, lns_rpc_wrapper_source, native_call) orelse return -1;
    const rpc = qjs.JS_GetPropertyStr(context, value, "rpc");
    qjs.JS_FreeValue(context, value);
    if (qjs.JS_IsException(rpc)) return -1;
    return qjs.JS_SetModuleExport(context, module, "rpc", rpc);
}

fn initCryptoCoreModule(maybe_context: ?*qjs.JSContext, module: ?*qjs.JSModuleDef) callconv(.c) c_int {
    const context = maybe_context.?;
    const core = nativeObject(context, &.{
        .{ "randomBytes", .crypto_random, 1 },
        .{ "digest", .crypto_digest, 2 },
        .{ "hmac", .crypto_hmac, 3 },
        .{ "timingSafeEqual", .crypto_equal, 2 },
        .{ "hashPassword", .crypto_hash_password, 1 },
        .{ "verifyPassword", .crypto_verify_password, 2 },
        .{ "verify", .crypto_verify, 4 },
        .{ "sign", .crypto_sign, 3 },
        .{ "keySet", .key_set, 2 },
    }, null) orelse return -1;
    return qjs.JS_SetModuleExport(context, module, "core", core);
}

const stream_token_wrapper_source =
    \\(n) => function streamToken(channels, { ttlSeconds = 3600, send = false } = {}) {
    \\  const list = typeof channels === "string" ? [channels] : channels;
    \\  if (!Array.isArray(list) || list.length === 0 || list.some((c) => typeof c !== "string" || c === "" || c.includes(","))) {
    \\    throw new TypeError("streamToken(channels) needs a channel name or an array of them");
    \\  }
    \\  if (typeof ttlSeconds !== "number" || !Number.isFinite(ttlSeconds)) throw new TypeError("ttlSeconds must be a number");
    \\  return n(list.join(","), Math.round(ttlSeconds * 1000), send === true);
    \\}
;

fn initEventsModule(maybe_context: ?*qjs.JSContext, module: ?*qjs.JSModuleDef) callconv(.c) c_int {
    const context = maybe_context.?;
    const publish_function = nativeFunction(context, .publish, "publish", 3, null);
    if (qjs.JS_IsException(publish_function)) return -1;
    if (qjs.JS_SetModuleExport(context, module, "publish", publish_function) < 0) return -1;
    const native_token = nativeFunction(context, .stream_token, "streamToken", 3, null);
    if (qjs.JS_IsException(native_token)) return -1;
    const stream_token = callWrapper(context, stream_token_wrapper_source, native_token) orelse return -1;
    if (qjs.JS_SetModuleExport(context, module, "streamToken", stream_token) < 0) return -1;
    const subscribers = nativeFunction(context, .stream_subscribers, "streamSubscribers", 1, null);
    if (qjs.JS_IsException(subscribers)) return -1;
    return qjs.JS_SetModuleExport(context, module, "streamSubscribers", subscribers);
}

const log_entries = [_]Entry{
    .{ "debug", .log_debug, 1 },
    .{ "info", .log_info, 1 },
    .{ "warn", .log_warn, 1 },
    .{ "error", .log_error, 1 },
};

/// `tagline:log`: `log.<level>(...args, fields?)` and `log.child(fields)`.
/// A trailing plain object, after at least one other argument, becomes the
/// line's fields; children merge theirs underneath. Levels below the
/// function's `log_level` return before anything is formatted.
const log_wrapper_source =
    \\(n) => {
    \\  const min = n.minLevel;
    \\  const plain = (v) => v !== null && typeof v === "object" && !Array.isArray(v) &&
    \\    (Object.getPrototypeOf(v) === Object.prototype || Object.getPrototypeOf(v) === null);
    \\  const encode = (fields) => {
    \\    try { return JSON.stringify(fields); } catch { return '{"fields":"[unserializable]"}'; }
    \\  };
    \\  const make = (base) => {
    \\    const logger = {};
    \\    ["debug", "info", "warn", "error"].forEach((name, level) => {
    \\      logger[name] = function (...args) {
    \\        if (level < min) return;
    \\        let fields = base;
    \\        if (args.length > 1 && plain(args[args.length - 1])) {
    \\          const own = args.pop();
    \\          fields = base ? { ...base, ...own } : own;
    \\        }
    \\        n(level, fields ? encode(fields) : undefined, ...args);
    \\      };
    \\    });
    \\    logger.child = (fields) => {
    \\      if (!plain(fields)) throw new TypeError("log.child(fields) needs a plain object");
    \\      return make({ ...(base ?? {}), ...fields });
    \\    };
    \\    return Object.freeze(logger);
    \\  };
    \\  return make(null);
    \\}
;

fn initLogModule(maybe_context: ?*qjs.JSContext, module: ?*qjs.JSModuleDef) callconv(.c) c_int {
    const context = maybe_context.?;
    const write = nativeFunction(context, .log_write, "write", 2, null);
    if (qjs.JS_IsException(write)) return -1;
    const min_level = invocationOf(context).request.limits.min_log_level;
    if (qjs.JS_SetPropertyStr(context, write, "minLevel", qjs.JS_NewInt32(context, min_level)) < 0) {
        qjs.JS_FreeValue(context, write);
        return -1;
    }
    const log = callWrapper(context, log_wrapper_source, write) orelse return -1;
    defer qjs.JS_FreeValue(context, log);
    if (qjs.JS_SetModuleExport(context, module, "log", qjs.JS_DupValue(context, log)) < 0) return -1;
    for (log_entries) |entry| {
        const function = qjs.JS_GetPropertyStr(context, log, entry[0]);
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
/// Consumes `argument`. The debugger counts the wrappers as built-in: it
/// does not step into them, and a log line's place is its caller's.
fn callWrapper(context: *qjs.JSContext, comptime source: [:0]const u8, argument: qjs.JSValue) ?qjs.JSValue {
    defer qjs.JS_FreeValue(context, argument);
    if (invocationOf(context).request.debug) |session| _ = session.addScript("<tagline>", source, true) catch {
        _ = qjs.JS_ThrowOutOfMemory(context);
        return null;
    };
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
        .log_write => logWrite(self, args),
        .kv_get => kvGet(self, args),
        .kv_put => kvPut(self, args, false),
        .kv_delete => kvDelete(self, args, false),
        .kv_increment => kvIncrement(self, args, false),
        .kv_scan => kvScan(self, args),
        .publish => publish(self, args, false),
        .db_get => dbGet(self, args),
        .db_create => dbWrite(self, .create, args, false),
        .db_set => dbWrite(self, .set, args, false),
        .db_update => dbWrite(self, .update, args, false),
        .db_delete => dbWrite(self, .delete, args, false),
        .db_query => dbQuery(self, args),
        .db_get_many => dbGetMany(self, args),
        .secret_get => secretGet(self, args),
        .key_set => keySet(self, args),
        .stream_token => streamToken(self, args),
        .stream_subscribers => streamSubscribers(self, args),
        .workflow_start => workflowStart(self, args),
        .crypto_random => cryptoRandom(self, args),
        .crypto_digest => cryptoDigest(self, args, false),
        .crypto_hmac => cryptoDigest(self, args, true),
        .crypto_equal => cryptoEqual(self, args),
        .crypto_hash_password => cryptoPassword(self, args, false),
        .crypto_verify_password => cryptoPassword(self, args, true),
        .crypto_verify => cryptoVerify(self, args),
        .crypto_sign => cryptoSign(self, args),
        .lns_rpc_call => rpcCall(self, args, self.request.lns_rpc, false),
        .admin_rpc_call => rpcCall(self, args, self.request.admin_rpc, true),
        .transaction => transaction(self, args),
        .tx_get,
        .tx_put,
        .tx_delete,
        .tx_increment,
        .tx_publish,
        .tx_db_get,
        .tx_db_create,
        .tx_db_set,
        .tx_db_update,
        .tx_db_delete,
        .tx_db_query,
        .tx_db_get_many,
        => txCall(self, op, args, data[0]),
    };
}

fn rpcCall(self: *Invocation, args: []const qjs.JSValue, optional_source: ?RpcSource, admin_only: bool) qjs.JSValue {
    const context = self.ctx();
    if (admin_only and !std.mem.eql(u8, self.request.context.tenant, "_default")) return qjs.JS_ThrowReferenceError(context, "OrchestratorService is available only to the _default admin tenant");
    if (args.len != 3 or !qjs.JS_IsString(args[0]) or !qjs.JS_IsString(args[1]) or !qjs.JS_IsString(args[2])) return throwType(context, "rpc.call expects service, method, and JSON arguments");
    const source = optional_source orelse return throwType(context, "RPC service is unavailable in this Lambda runtime");
    const allocator = self.allocator;
    const get = struct {
        fn string(a: std.mem.Allocator, ctx: *qjs.JSContext, value: qjs.JSValue) ![]u8 {
            var len: usize = 0;
            const text = qjs.JS_ToCStringLen2(ctx, &len, value, false) orelse return error.InvalidString;
            defer qjs.JS_FreeCString(ctx, text);
            return try a.dupe(u8, text[0..len]);
        }
    }.string;
    const service = get(allocator, context, args[0]) catch return throwType(context, "invalid RPC service");
    defer allocator.free(service);
    const method = get(allocator, context, args[1]) catch return throwType(context, "invalid RPC method");
    defer allocator.free(method);
    const json_args = get(allocator, context, args[2]) catch return throwType(context, "invalid RPC arguments");
    defer allocator.free(json_args);
    const reply = source.call(source.context, allocator, self.request.context.tenant, service, method, json_args) catch |err| return throwType(context, @errorName(err));
    const result = switch (reply) {
        inline else => |json| json,
    };
    defer allocator.free(result);
    const terminated_result = allocator.alloc(u8, result.len + 1) catch return throwType(context, "out of memory while decoding RPC response");
    defer allocator.free(terminated_result);
    @memcpy(terminated_result[0..result.len], result);
    terminated_result[result.len] = 0;
    // QuickJS documents that JS_ParseJSON requires buf[buf_len] == '\0'.
    const parsed = qjs.JS_ParseJSON(context, terminated_result.ptr, result.len, "lns-rpc-result");
    if (qjs.JS_IsException(parsed)) return parsed;
    return if (reply == .failure) qjs.JS_Throw(context, parsed) else parsed;
}

fn throwType(context: *qjs.JSContext, message: [*:0]const u8) qjs.JSValue {
    return qjs.JS_ThrowTypeError(context, "%s", message);
}

fn throwRange(context: *qjs.JSContext, message: [*:0]const u8) qjs.JSValue {
    return qjs.JS_ThrowRangeError(context, "%s", message);
}

/// The most bytes of fields a line keeps; larger fields are replaced.
const max_fields_bytes = 4096;

/// `tagline:log`'s native: `(level, fieldsJson | undefined, ...args)`.
fn logWrite(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    const context = self.ctx();
    if (args.len < 2) return throwType(context, "log: expected a level and fields");
    var level_number: i32 = 0;
    if (qjs.JS_ToInt32(context, &level_number, args[0]) < 0) return quickjs.exceptionValue();
    const level = std.enums.fromInt(LogLevel, level_number) orelse return throwRange(context, "log: unknown level");
    if (!self.logEnabled(level)) return quickjs.undefinedValue();
    var fields: []const u8 = "";
    var fields_text: ?[*:0]const u8 = null;
    defer if (fields_text) |text| qjs.JS_FreeCString(context, text);
    if (qjs.JS_IsString(args[1])) {
        var len: usize = 0;
        fields_text = qjs.JS_ToCStringLen2(context, &len, args[1], false) orelse return quickjs.exceptionValue();
        fields = fields_text.?[0..len];
        if (fields.len > max_fields_bytes) fields = "{\"fields\":\"[too large]\"}";
    }
    return logLine(self, level, args[2..], fields);
}

fn logCall(self: *Invocation, level: LogLevel, args: []const qjs.JSValue) qjs.JSValue {
    if (!self.logEnabled(level)) return quickjs.undefinedValue();
    return logLine(self, level, args, "");
}

fn logLine(self: *Invocation, level: LogLevel, args: []const qjs.JSValue, fields: []const u8) qjs.JSValue {
    const context = self.ctx();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(self.allocator);
    for (args, 0..) |arg, index| {
        if (index != 0) out.append(self.allocator, ' ') catch return qjs.JS_ThrowOutOfMemory(context);
        appendDisplay(self.allocator, &out, context, arg) catch return qjs.JS_ThrowOutOfMemory(context);
        if (out.items.len > max_message_bytes) break;
    }
    self.writeLog(level, out.items, fields);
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

// --- host errors -----------------------------------------------------------------

/// Throw an Error whose `code` property names the failure, for failures a
/// script is expected to handle (conflicts, missing documents, ...).
fn throwCoded(context: *qjs.JSContext, code: [:0]const u8, message: [:0]const u8) qjs.JSValue {
    const err = qjs.JS_NewError(context);
    if (qjs.JS_IsException(err)) return err;
    if (!setString(context, err, "message", message) or !setString(context, err, "code", code)) {
        qjs.JS_FreeValue(context, err);
        return quickjs.exceptionValue();
    }
    return qjs.JS_Throw(context, err);
}

fn throwHost(context: *qjs.JSContext, err: host_mod.Error) qjs.JSValue {
    return switch (err) {
        error.OutOfMemory => qjs.JS_ThrowOutOfMemory(context),
        error.NoStore => throwType(context, "no data store is available to this invocation"),
        error.KvReadDenied => throwType(context, "the function has no kv read grant"),
        error.KvWriteDenied => throwType(context, "the function has no kv write grant"),
        error.PublishDenied => throwType(context, "the function has no grant to publish to this destination"),
        error.DocumentReadDenied => throwCoded(context, "permission-denied", "the function has no read grant for this collection"),
        error.DocumentWriteDenied => throwCoded(context, "permission-denied", "the function has no write grant for this collection"),
        error.InvalidKey => throwType(context, "key must be a string"),
        error.KeyTooLarge => throwRange(context, "key is too large"),
        error.ValueTooLarge => throwRange(context, "value is too large"),
        error.PayloadTooLarge => throwRange(context, "payload is too large"),
        error.InvalidDestination => throwType(context, "destination is not valid, or is reserved (workflow:, links:)"),
        error.InvalidEventType => throwType(context, "event type must be a non-empty string of at most 128 bytes; for stream: destinations, 1-64 of A-Z a-z 0-9 - _ . not starting with _"),
        error.InvalidPayload => throwType(context, "stream events must be JSON or UTF-8 text"),
        error.TooManyEvents => throwRange(context, "too many events published by this invocation"),
        error.UnknownFunction => throwType(context, "the target function does not exist"),
        error.FunctionDestinationsUnavailable => throwType(context, "function destinations are not available here"),
        error.NestedTransaction => throwType(context, "transactions cannot be nested"),
        error.NoTransaction => throwType(context, "no transaction is active"),
        error.TransactionFailed => throwType(context, "the transaction has failed and was rolled back"),
        error.NotAnInteger => throwType(context, "the stored value is not an integer"),
        error.CounterOverflow => throwRange(context, "counter exceeds the safe integer range"),
        error.InvalidLimit => throwRange(context, "limit is out of range"),
        error.NotFound => throwCoded(context, "not-found", "the document does not exist"),
        error.AlreadyExists => throwCoded(context, "already-exists", "the document already exists"),
        error.Conflict => throwCoded(context, "conflict", "the document's version does not match"),
        error.InvalidCollection => throwCoded(context, "invalid-argument", "invalid collection name"),
        error.InvalidDocumentId => throwCoded(context, "invalid-argument", "invalid document id"),
        error.InvalidDocument => throwCoded(context, "invalid-argument", "a document must be a JSON object"),
        error.DocumentTooLarge => throwCoded(context, "invalid-argument", "the document is too large"),
        error.InvalidQuery => throwCoded(context, "invalid-argument", "invalid query"),
        error.InvalidField => throwCoded(context, "invalid-argument", "invalid field path"),
        error.InvalidCursor => throwCoded(context, "invalid-argument", "invalid cursor"),
        error.QueryTooExpensive => throwCoded(context, "resource-exhausted", "the query scanned too much data; add an index"),
        error.IndexRequired => throwCoded(context, "failed-precondition", "the query needs an index on every queried field"),
        error.TooManyIds => throwCoded(context, "resource-exhausted", "too many document ids in one call"),
        error.Referenced => throwCoded(context, "failed-precondition", "the document is still referenced through a link with onDelete restrict"),
        error.UnknownLink => throwCoded(context, "invalid-argument", "an include without from needs a declared link on the field"),
        error.LinkActionsUnavailable => throwCoded(context, "failed-precondition", "the delete needs nullify or cascade work that only a server runs; this host cannot queue it"),
        error.Busy => qjs.JS_ThrowInternalError(context, "%s", "storage is busy"),
        error.Storage => qjs.JS_ThrowInternalError(context, "%s", "storage failure"),
        error.HostUnavailable => qjs.JS_ThrowInternalError(context, "%s", "the host is unavailable"),
        error.SecretDenied => throwCoded(context, "permission-denied", "the function has no grant for this secret"),
        error.SecretsUnavailable => throwCoded(context, "unavailable", "secrets are not available here"),
        error.KeySetDenied => throwCoded(context, "permission-denied", "the function has no grant for this JWKS URL"),
        error.KeySetUnavailable => throwCoded(context, "unavailable", "the JWKS could not be fetched or is not a JSON Web Key Set"),
        error.InvalidStreamToken => throwRange(context, "streamToken needs 1-16 channel names and a lifetime of 1 s to 24 h"),
        error.InvalidStreamPattern => throwRange(context, "streamSubscribers needs a channel name, or a prefix followed by *"),
        error.StreamSubscribersUnavailable => throwCoded(context, "unavailable", "stream subscribers are not known here"),
        error.StreamTokensUnavailable => throwCoded(context, "unavailable", "stream tokens are not available here"),
        error.WorkflowDenied => throwCoded(context, "permission-denied", "the function has no grant to start this workflow"),
        error.WorkflowNotFound => throwCoded(context, "not-found", "the workflow does not exist"),
        error.WorkflowsUnavailable => throwCoded(context, "unavailable", "workflows are not available here"),
        error.InvalidRunId => throwCoded(context, "invalid-argument", "a run ID is 1-64 letters, digits, -, _ or ."),
    };
}

/// Writes outside the `tx` object are refused while a transaction runs:
/// they would silently join it.
fn checkOutsideTransaction(self: *Invocation, in_tx: bool) ?qjs.JSValue {
    if (self.tx_open and !in_tx) return throwType(self.ctx(), "a transaction is active; use the tx object inside transaction()");
    return null;
}

// --- workflows -------------------------------------------------------------------

fn workflowStart(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    const context = self.ctx();
    if (args.len < 3) return throwType(context, "start needs a name, an input and a run ID");
    const name = stringArgument(self, args[0]) catch return throwType(context, "start(name, input) needs a workflow name");
    defer self.allocator.free(name);
    const given = stringArgument(self, args[2]) catch return throwType(context, "runId must be a string");
    defer self.allocator.free(given);
    const input = jsonValue(self, args[1], host_mod.max_workflow_input_bytes) catch |err| return switch (err) {
        error.ValueTooLarge => throwCoded(context, "invalid-argument", "a run's input is at most 256 KiB"),
        else => valueError(context, err),
    };
    defer self.allocator.free(input);
    var generated: [32]u8 = undefined;
    const run_id: []const u8 = if (given.len > 0) given else blk: {
        var bytes: [16]u8 = undefined;
        os.randomBytes(&bytes);
        generated = std.fmt.bytesToHex(bytes, .lower);
        break :blk &generated;
    };
    self.host.workflowStart(name, run_id, input) catch |err| return throwHost(context, err);
    return qjs.JS_NewStringLen(context, run_id.ptr, run_id.len);
}

// --- secrets and crypto ----------------------------------------------------------

fn secretGet(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    const name = stringArgument(self, if (args.len > 0) args[0] else quickjs.undefinedValue()) catch |err| return switch (err) {
        error.NotString => throwType(self.ctx(), "get(name) needs a secret name"),
        error.OutOfMemory => qjs.JS_ThrowOutOfMemory(self.ctx()),
    };
    defer self.allocator.free(name);
    const value = (self.host.secretGet(self.allocator, name) catch |err| return throwHost(self.ctx(), err)) orelse return quickjs.nullValue();
    defer self.allocator.free(value);
    return qjs.JS_NewStringLen(self.ctx(), value.ptr, value.len);
}

fn keySet(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    const uri = stringArgument(self, if (args.len > 0) args[0] else quickjs.undefinedValue()) catch |err| return switch (err) {
        error.NotString => throwType(self.ctx(), "keySet(uri) needs a URL"),
        error.OutOfMemory => qjs.JS_ThrowOutOfMemory(self.ctx()),
    };
    defer self.allocator.free(uri);
    const refresh = args.len > 1 and qjs.JS_ToBool(self.ctx(), args[1]) == 1;
    // Fetching waits on the network, not on the script.
    const started = quickjs.threadCpuNs();
    const json = self.host.keySet(self.allocator, uri, refresh) catch |err| return throwHost(self.ctx(), err);
    self.owner.excludeCpu(quickjs.threadCpuNs() -| started);
    defer self.allocator.free(json);
    return qjs.JS_NewStringLen(self.ctx(), json.ptr, json.len);
}

fn streamToken(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    const context = self.ctx();
    if (args.len < 3) return throwType(context, "streamToken needs channels, a lifetime and send");
    const channels = stringArgument(self, args[0]) catch |err| return switch (err) {
        error.NotString => throwType(context, "streamToken(channels) needs channel names"),
        error.OutOfMemory => qjs.JS_ThrowOutOfMemory(context),
    };
    defer self.allocator.free(channels);
    var ttl_ms: i64 = 0;
    if (qjs.JS_ToInt64(context, &ttl_ms, args[1]) < 0) return quickjs.exceptionValue();
    const send = qjs.JS_ToBool(context, args[2]) == 1;
    const token = self.host.streamToken(self.allocator, channels, ttl_ms, send) catch |err| return switch (err) {
        error.PublishDenied => throwCoded(context, "permission-denied", "streamToken needs a stream:<channel> publish grant for each channel"),
        else => throwHost(context, err),
    };
    defer self.allocator.free(token);
    return qjs.JS_NewStringLen(context, token.ptr, token.len);
}

fn streamSubscribers(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    const context = self.ctx();
    if (args.len < 1) return throwType(context, "streamSubscribers(channel) needs a channel name");
    const pattern = stringArgument(self, args[0]) catch |err| return switch (err) {
        error.NotString => throwType(context, "streamSubscribers(channel) needs a channel name"),
        error.OutOfMemory => qjs.JS_ThrowOutOfMemory(context),
    };
    defer self.allocator.free(pattern);
    const json = self.host.streamSubscribers(self.allocator, pattern) catch |err| return switch (err) {
        error.PublishDenied => throwCoded(context, "permission-denied", "streamSubscribers needs a publish grant for the channels"),
        else => throwHost(context, err),
    };
    defer self.allocator.free(json);
    return parseJson(self, json, "streamSubscribers");
}

const max_crypto_input = 4 * 1024 * 1024;

/// A string (as UTF-8), Uint8Array or ArrayBuffer argument, owned by the caller.
fn bytesArgument(self: *Invocation, value: qjs.JSValue) error{ NotBytes, TooLarge, OutOfMemory }![]u8 {
    const context = self.ctx();
    if (qjs.JS_IsString(value)) {
        var len: usize = 0;
        const text = qjs.JS_ToCStringLen2(context, &len, value, false) orelse return error.OutOfMemory;
        defer qjs.JS_FreeCString(context, text);
        if (len > max_crypto_input) return error.TooLarge;
        return self.allocator.dupe(u8, text[0..len]);
    }
    var size: usize = 0;
    if (qjs.JS_GetTypedArrayType(value) == qjs.JS_TYPED_ARRAY_UINT8) {
        const data = qjs.JS_GetUint8Array(context, &size, value) orelse return error.NotBytes;
        if (size > max_crypto_input) return error.TooLarge;
        return self.allocator.dupe(u8, data[0..size]);
    }
    if (qjs.JS_IsArrayBuffer(value)) {
        const data = qjs.JS_GetArrayBuffer(context, &size, value) orelse return error.NotBytes;
        if (size > max_crypto_input) return error.TooLarge;
        return self.allocator.dupe(u8, data[0..size]);
    }
    return error.NotBytes;
}

fn bytesError(self: *Invocation, err: error{ NotBytes, TooLarge, OutOfMemory }, what: [:0]const u8) qjs.JSValue {
    return switch (err) {
        error.NotBytes => qjs.JS_ThrowTypeError(self.ctx(), "%s must be a string, Uint8Array or ArrayBuffer", what.ptr),
        error.TooLarge => throwRange(self.ctx(), "crypto input is larger than 4 MiB"),
        error.OutOfMemory => qjs.JS_ThrowOutOfMemory(self.ctx()),
    };
}

fn newBytes(self: *Invocation, bytes: []const u8) qjs.JSValue {
    return qjs.JS_NewUint8ArrayCopy(self.ctx(), bytes.ptr, bytes.len);
}

fn enumArgument(comptime E: type, self: *Invocation, value: qjs.JSValue) ?E {
    const text = stringArgument(self, value) catch return null;
    defer self.allocator.free(text);
    return std.meta.stringToEnum(E, text);
}

fn cryptoRandom(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    var length: i64 = 0;
    if (args.len < 1 or qjs.JS_ToInt64(self.ctx(), &length, args[0]) < 0 or length < 0 or length > 65536)
        return throwRange(self.ctx(), "randomBytes(n) takes 0 to 65536");
    const bytes = self.allocator.alloc(u8, @intCast(length)) catch return qjs.JS_ThrowOutOfMemory(self.ctx());
    defer self.allocator.free(bytes);
    os.randomBytes(bytes);
    return newBytes(self, bytes);
}

fn cryptoDigest(self: *Invocation, args: []const qjs.JSValue, keyed: bool) qjs.JSValue {
    const needed: usize = if (keyed) 3 else 2;
    if (args.len < needed) return throwType(self.ctx(), if (keyed) "hmac(algorithm, key, data)" else "digest(algorithm, data)");
    const hash = enumArgument(crypto_mod.Hash, self, args[0]) orelse return throwType(self.ctx(), "algorithm must be sha1, sha256, sha384 or sha512");
    const data = bytesArgument(self, args[needed - 1]) catch |err| return bytesError(self, err, "data");
    defer self.allocator.free(data);
    var out: [crypto_mod.max_digest_length]u8 = undefined;
    if (!keyed) return newBytes(self, crypto_mod.digest(hash, data, &out));
    const key = bytesArgument(self, args[1]) catch |err| return bytesError(self, err, "key");
    defer self.allocator.free(key);
    return newBytes(self, crypto_mod.hmac(hash, key, data, &out));
}

fn cryptoEqual(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    if (args.len < 2) return throwType(self.ctx(), "timingSafeEqual(a, b)");
    const a = bytesArgument(self, args[0]) catch |err| return bytesError(self, err, "a");
    defer self.allocator.free(a);
    const b = bytesArgument(self, args[1]) catch |err| return bytesError(self, err, "b");
    defer self.allocator.free(b);
    return qjs.JS_NewBool(self.ctx(), crypto_mod.timingSafeEqual(a, b));
}

fn cryptoPassword(self: *Invocation, args: []const qjs.JSValue, check: bool) qjs.JSValue {
    if (args.len < @as(usize, if (check) 2 else 1)) return throwType(self.ctx(), if (check) "verifyPassword(password, hash)" else "hashPassword(password)");
    const password = stringArgument(self, args[0]) catch return throwType(self.ctx(), "the password must be a string");
    defer {
        std.crypto.secureZero(u8, password);
        self.allocator.free(password);
    }
    // Hashing is deliberately slow; it is bounded by the wall-clock limit
    // rather than the script's CPU budget.
    const started = quickjs.threadCpuNs();
    defer self.owner.excludeCpu(quickjs.threadCpuNs() -| started);
    const call = host_mod.CallTimings.start(self.host.timings, .passwords);
    defer call.end();
    if (check) {
        const hash = stringArgument(self, args[1]) catch return throwType(self.ctx(), "the hash must be a string");
        defer self.allocator.free(hash);
        const matches = crypto_mod.verifyPassword(self.allocator, password, hash) catch |err| return switch (err) {
            error.OutOfMemory => qjs.JS_ThrowOutOfMemory(self.ctx()),
            error.PasswordTooLong => throwRange(self.ctx(), "the password is longer than 4096 bytes"),
            error.InvalidHash => throwCoded(self.ctx(), "invalid-argument", "not an Argon2 password hash, or its cost is too high"),
        };
        return qjs.JS_NewBool(self.ctx(), matches);
    }
    var out: [crypto_mod.max_password_hash_bytes]u8 = undefined;
    const hash = crypto_mod.hashPassword(self.allocator, password, &out) catch |err| return switch (err) {
        error.OutOfMemory => qjs.JS_ThrowOutOfMemory(self.ctx()),
        error.PasswordTooLong => throwRange(self.ctx(), "the password is longer than 4096 bytes"),
        error.InvalidHash => qjs.JS_ThrowInternalError(self.ctx(), "%s", "password hashing failed"),
    };
    return qjs.JS_NewStringLen(self.ctx(), hash.ptr, hash.len);
}

fn jwkError(context: *qjs.JSContext, err: crypto_mod.KeyError) qjs.JSValue {
    return switch (err) {
        error.OutOfMemory => qjs.JS_ThrowOutOfMemory(context),
        error.InvalidKey => throwCoded(context, "invalid-key", "the key is not a JWK for this algorithm"),
        error.UnsupportedKey => throwCoded(context, "unsupported-key", "this key size or algorithm is not supported"),
        error.InvalidSignature => throwCoded(context, "invalid-signature", "invalid signature"),
    };
}

/// verify(algorithm, jwkJson, data, signature) -> boolean
fn cryptoVerify(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    if (args.len < 4) return throwType(self.ctx(), "verify(algorithm, jwk, data, signature)");
    const algorithm = enumArgument(crypto_mod.Algorithm, self, args[0]) orelse return throwCoded(self.ctx(), "unsupported-algorithm", "algorithm must be RS256, RS384, RS512, PS256, PS384, PS512, ES256, ES384 or EdDSA");
    const jwk = stringArgument(self, args[1]) catch return throwType(self.ctx(), "the key must be a JWK as JSON");
    defer self.allocator.free(jwk);
    const data = bytesArgument(self, args[2]) catch |err| return bytesError(self, err, "data");
    defer self.allocator.free(data);
    const signature = bytesArgument(self, args[3]) catch |err| return bytesError(self, err, "signature");
    defer self.allocator.free(signature);
    const valid = crypto_mod.verify(self.allocator, algorithm, jwk, data, signature) catch |err| return jwkError(self.ctx(), err);
    return qjs.JS_NewBool(self.ctx(), valid);
}

/// sign(algorithm, jwkJson, data) -> Uint8Array
fn cryptoSign(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    if (args.len < 3) return throwType(self.ctx(), "sign(algorithm, jwk, data)");
    const algorithm = enumArgument(crypto_mod.Algorithm, self, args[0]) orelse return throwCoded(self.ctx(), "unsupported-algorithm", "algorithm must be ES256, ES384 or EdDSA");
    const jwk = stringArgument(self, args[1]) catch return throwType(self.ctx(), "the key must be a JWK as JSON");
    defer {
        std.crypto.secureZero(u8, jwk);
        self.allocator.free(jwk);
    }
    const data = bytesArgument(self, args[2]) catch |err| return bytesError(self, err, "data");
    defer self.allocator.free(data);
    var noise: [64]u8 = undefined;
    os.randomBytes(&noise);
    var out: [crypto_mod.max_signature_length]u8 = undefined;
    const signature = crypto_mod.sign(self.allocator, algorithm, jwk, data, noise, &out) catch |err| return jwkError(self.ctx(), err);
    return newBytes(self, signature);
}

// --- kv ----------------------------------------------------------------------

/// A string argument's bytes, owned by the caller; null when the value is
/// not a string.
fn stringArgument(self: *Invocation, value: qjs.JSValue) error{ NotString, OutOfMemory }![]u8 {
    const context = self.ctx();
    if (!qjs.JS_IsString(value)) return error.NotString;
    var len: usize = 0;
    const text = qjs.JS_ToCStringLen2(context, &len, value, false) orelse return error.OutOfMemory;
    defer qjs.JS_FreeCString(context, text);
    return self.allocator.dupe(u8, text[0..len]);
}

fn keyArgument(self: *Invocation, value: qjs.JSValue) error{ InvalidKey, KeyTooLarge, OutOfMemory }![]u8 {
    const key = stringArgument(self, value) catch |err| return switch (err) {
        error.NotString => error.InvalidKey,
        error.OutOfMemory => error.OutOfMemory,
    };
    if (key.len > self.request.limits.max_key_bytes) {
        self.allocator.free(key);
        return error.KeyTooLarge;
    }
    return key;
}

fn keyError(context: *qjs.JSContext, err: anyerror) qjs.JSValue {
    return switch (err) {
        error.InvalidKey => throwType(context, "key must be a string"),
        error.KeyTooLarge => throwRange(context, "key is too large"),
        else => qjs.JS_ThrowOutOfMemory(context),
    };
}

/// JSON-encode a script value; the caller owns the result.
fn jsonValue(self: *Invocation, value: qjs.JSValue, max: usize) error{ InvalidValue, ValueTooLarge, OutOfMemory }![]u8 {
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
    if (len > max) return error.ValueTooLarge;
    return self.allocator.dupe(u8, text[0..len]);
}

/// A tagged KV value for storage; the caller owns the result.
fn encodeValue(self: *Invocation, value: qjs.JSValue) error{ InvalidValue, ValueTooLarge, OutOfMemory }![]u8 {
    const json = try jsonValue(self, value, self.request.limits.max_value_bytes);
    defer self.allocator.free(json);
    const encoded = try self.allocator.alloc(u8, json.len + 1);
    encoded[0] = host_mod.ValueTag.json;
    @memcpy(encoded[1..], json);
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
        host_mod.ValueTag.json => return parseJson(self, stored[1..], "kv"),
        host_mod.ValueTag.bytes => return qjs.JS_NewUint8ArrayCopy(context, stored[1..].ptr, stored.len - 1),
        else => return throwType(context, "stored value has an unknown format"),
    }
}

fn parseJson(self: *Invocation, json: []const u8, name: [*:0]const u8) qjs.JSValue {
    const text = self.allocator.dupeSentinel(u8, json, 0) catch return qjs.JS_ThrowOutOfMemory(self.ctx());
    defer self.allocator.free(text);
    return qjs.JS_ParseJSON(self.ctx(), text.ptr, text.len, name);
}

fn kvGet(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    if (args.len < 1) return throwType(self.ctx(), "get(key) needs a key");
    const key = keyArgument(self, args[0]) catch |err| return keyError(self.ctx(), err);
    defer self.allocator.free(key);
    const stored = self.host.kvGet(self.allocator, key) catch |err| return throwHost(self.ctx(), err);
    const bytes = stored orelse return quickjs.nullValue();
    defer self.allocator.free(bytes);
    return decodeValue(self, bytes);
}

fn kvPut(self: *Invocation, args: []const qjs.JSValue, in_tx: bool) qjs.JSValue {
    if (checkOutsideTransaction(self, in_tx)) |thrown| return thrown;
    if (args.len < 2) return throwType(self.ctx(), "put(key, value) needs a key and a value");
    const key = keyArgument(self, args[0]) catch |err| return keyError(self.ctx(), err);
    defer self.allocator.free(key);
    const value = encodeValue(self, args[1]) catch |err| return valueError(self.ctx(), err);
    defer self.allocator.free(value);
    self.host.kvPut(key, value) catch |err| return throwHost(self.ctx(), err);
    return quickjs.undefinedValue();
}

fn kvDelete(self: *Invocation, args: []const qjs.JSValue, in_tx: bool) qjs.JSValue {
    if (checkOutsideTransaction(self, in_tx)) |thrown| return thrown;
    if (args.len < 1) return throwType(self.ctx(), "delete(key) needs a key");
    const key = keyArgument(self, args[0]) catch |err| return keyError(self.ctx(), err);
    defer self.allocator.free(key);
    const deleted = self.host.kvDelete(key) catch |err| return throwHost(self.ctx(), err);
    return qjs.JS_NewBool(self.ctx(), deleted);
}

fn kvIncrement(self: *Invocation, args: []const qjs.JSValue, in_tx: bool) qjs.JSValue {
    const context = self.ctx();
    if (checkOutsideTransaction(self, in_tx)) |thrown| return thrown;
    if (args.len < 1) return throwType(context, "increment(key, by) needs a key");
    var by: i64 = 1;
    if (args.len >= 2 and !qjs.JS_IsUndefined(args[1])) {
        if (!qjs.JS_IsNumber(args[1])) return throwType(context, "increment amount must be an integer");
        var number: f64 = 0;
        if (qjs.JS_ToFloat64(context, &number, args[1]) < 0) return quickjs.exceptionValue();
        if (number != @trunc(number) or @abs(number) > 9007199254740991.0) return throwRange(context, "increment amount must be a safe integer");
        by = @intFromFloat(number);
    }
    const key = keyArgument(self, args[0]) catch |err| return keyError(context, err);
    defer self.allocator.free(key);
    const next = self.host.kvIncrement(key, by) catch |err| return throwHost(context, err);
    return qjs.JS_NewInt64(context, next);
}

fn kvScan(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    const context = self.ctx();
    const prefix_value = if (args.len >= 1) args[0] else quickjs.undefinedValue();
    const prefix = if (qjs.JS_IsUndefined(prefix_value))
        self.allocator.dupe(u8, "") catch return qjs.JS_ThrowOutOfMemory(context)
    else
        keyArgument(self, prefix_value) catch |err| return keyError(context, err);
    defer self.allocator.free(prefix);
    var limit: usize = 100;
    if (args.len >= 2 and !qjs.JS_IsUndefined(args[1])) {
        var number: i64 = 0;
        if (qjs.JS_ToInt64(context, &number, args[1]) < 0) return quickjs.exceptionValue();
        if (number <= 0 or number > self.request.limits.max_scan_limit) return throwRange(context, "scan limit is out of range");
        limit = @intCast(number);
    }
    const entries = self.host.kvScan(self.allocator, prefix, limit) catch |err| return throwHost(context, err);
    defer host_mod.freeScan(self.allocator, entries);
    const array = qjs.JS_NewArray(context);
    if (qjs.JS_IsException(array)) return array;
    for (entries, 0..) |entry, index| {
        const object = qjs.JS_NewObject(context);
        if (qjs.JS_IsException(object)) return releaseException(context, array);
        if (qjs.JS_SetPropertyUint32(context, array, @intCast(index), object) < 0) return releaseException(context, array);
        if (!setString(context, object, "key", entry.key)) return releaseException(context, array);
        const value = decodeValue(self, entry.value);
        if (qjs.JS_IsException(value) or qjs.JS_SetPropertyStr(context, object, "value", value) < 0) return releaseException(context, array);
    }
    return array;
}

fn releaseException(context: *qjs.JSContext, value: qjs.JSValue) qjs.JSValue {
    qjs.JS_FreeValue(context, value);
    return quickjs.exceptionValue();
}

// --- documents -------------------------------------------------------------------

const db_entries = [_]Entry{
    .{ "get", .db_get, 3 },
    .{ "create", .db_create, 3 },
    .{ "set", .db_set, 4 },
    .{ "update", .db_update, 4 },
    .{ "delete", .db_delete, 3 },
    .{ "query", .db_query, 2 },
    .{ "getMany", .db_get_many, 2 },
};

const tx_db_entries = [_]Entry{
    .{ "get", .tx_db_get, 3 },
    .{ "create", .tx_db_create, 3 },
    .{ "set", .tx_db_set, 4 },
    .{ "update", .tx_db_update, 4 },
    .{ "delete", .tx_db_delete, 3 },
    .{ "query", .tx_db_query, 2 },
    .{ "getMany", .tx_db_get_many, 2 },
};

/// The async document API over the synchronous natives.
const db_wrapper_source =
    \\(n) => Object.freeze({
    \\  get: async (collection, id, options) => n.get(collection, id, options),
    \\  create: async (collection, id, data) => n.create(collection, id, data),
    \\  set: async (collection, id, data, options) => n.set(collection, id, data, options),
    \\  update: async (collection, id, patch, options) => n.update(collection, id, patch, options),
    \\  delete: async (collection, id, options) => n.delete(collection, id, options),
    \\  query: async (collection, spec) => n.query(collection, spec),
    \\  getMany: async (collection, ids) => n.getMany(collection, ids),
    \\})
;

const DocumentArgs = struct {
    collection: []u8,
    id: []u8,

    fn deinit(self: DocumentArgs, allocator: std.mem.Allocator) void {
        allocator.free(self.collection);
        allocator.free(self.id);
    }
};

fn documentArgs(self: *Invocation, args: []const qjs.JSValue, name: [:0]const u8) union(enum) { ok: DocumentArgs, thrown: qjs.JSValue } {
    const context = self.ctx();
    if (args.len < 2) return .{ .thrown = qjs.JS_ThrowTypeError(context, "%s needs a collection and an id", name.ptr) };
    const collection = stringArgument(self, args[0]) catch |err| return .{ .thrown = switch (err) {
        error.NotString => throwType(context, "collection must be a string"),
        error.OutOfMemory => qjs.JS_ThrowOutOfMemory(context),
    } };
    const id = stringArgument(self, args[1]) catch |err| {
        self.allocator.free(collection);
        return .{ .thrown = switch (err) {
            error.NotString => throwType(context, "document id must be a string"),
            error.OutOfMemory => qjs.JS_ThrowOutOfMemory(context),
        } };
    };
    return .{ .ok = .{ .collection = collection, .id = id } };
}

/// An expected version: a number, `{ version }`, or nothing.
fn versionArgument(self: *Invocation, args: []const qjs.JSValue, index: usize) error{ Invalid, Exception }!?i64 {
    const context = self.ctx();
    if (args.len <= index) return null;
    var value = args[index];
    var owned: ?qjs.JSValue = null;
    defer if (owned) |v| qjs.JS_FreeValue(context, v);
    if (qjs.JS_IsUndefined(value) or qjs.JS_IsNull(value)) return null;
    if (qjs.JS_IsObject(value)) {
        owned = qjs.JS_GetPropertyStr(context, value, "version");
        value = owned.?;
        if (qjs.JS_IsException(value)) return error.Exception;
        if (qjs.JS_IsUndefined(value) or qjs.JS_IsNull(value)) return null;
    }
    if (!qjs.JS_IsNumber(value)) return error.Invalid;
    var number: f64 = 0;
    if (qjs.JS_ToFloat64(context, &number, value) < 0) return error.Exception;
    if (number != @trunc(number) or number < 0 or number > 9007199254740991.0) return error.Invalid;
    return @intFromFloat(number);
}

fn dbGet(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    const names = switch (documentArgs(self, args, "get(collection, id)")) {
        .ok => |value| value,
        .thrown => |thrown| return thrown,
    };
    defer names.deinit(self.allocator);
    const context = self.ctx();
    // `{ include: [{ field, from }] }` resolves references (ADR-0014).
    var include: []u8 = "";
    defer if (include.len > 0) self.allocator.free(include);
    if (args.len > 2 and qjs.JS_IsObject(args[2])) {
        const value = qjs.JS_GetPropertyStr(context, args[2], "include");
        if (qjs.JS_IsException(value)) return value;
        defer qjs.JS_FreeValue(context, value);
        if (!qjs.JS_IsUndefined(value) and !qjs.JS_IsNull(value)) {
            include = jsonValue(self, value, 16 * 1024) catch |err| return switch (err) {
                error.InvalidValue, error.ValueTooLarge => throwCoded(context, "invalid-argument", "include must be a list of { field, from }"),
                error.OutOfMemory => qjs.JS_ThrowOutOfMemory(context),
            };
        }
    }
    const json = self.host.docGet(self.allocator, names.collection, names.id, include) catch |err| return throwHost(context, err);
    const text = json orelse return quickjs.nullValue();
    defer self.allocator.free(text);
    return parseJson(self, text, "document");
}

fn dbWrite(self: *Invocation, comptime kind: std.meta.Tag(documents.WriteOp), args: []const qjs.JSValue, in_tx: bool) qjs.JSValue {
    const context = self.ctx();
    if (checkOutsideTransaction(self, in_tx)) |thrown| return thrown;
    const names = switch (documentArgs(self, args, @tagName(kind) ++ "(collection, id, ...)")) {
        .ok => |value| value,
        .thrown => |thrown| return thrown,
    };
    defer names.deinit(self.allocator);
    const body_index: usize = 2;
    const version_index: usize = if (kind == .delete) 2 else 3;
    var body: ?[]u8 = null;
    defer if (body) |bytes| self.allocator.free(bytes);
    if (kind != .delete) {
        if (args.len <= body_index) return throwType(context, "the document body is missing");
        body = jsonValue(self, args[body_index], self.request.limits.documents.max_document_bytes) catch |err| return switch (err) {
            error.InvalidValue => throwCoded(context, "invalid-argument", "a document must be a JSON object"),
            error.ValueTooLarge => throwCoded(context, "invalid-argument", "the document is too large"),
            error.OutOfMemory => qjs.JS_ThrowOutOfMemory(context),
        };
    }
    const expected: ?i64 = if (kind == .create) null else versionArgument(self, args, version_index) catch |err| return switch (err) {
        error.Invalid => throwType(context, "version must be a non-negative integer"),
        error.Exception => quickjs.exceptionValue(),
    };
    const op: documents.WriteOp = switch (kind) {
        .create => .{ .create = .{ .collection = names.collection, .id = names.id, .data = body.? } },
        .set => .{ .set = .{ .collection = names.collection, .id = names.id, .data = body.?, .expected_version = expected } },
        .update => .{ .update = .{ .collection = names.collection, .id = names.id, .patch = body.?, .expected_version = expected } },
        .delete => .{ .delete = .{ .collection = names.collection, .id = names.id, .expected_version = expected } },
    };
    const written = self.host.docWrite(op) catch |err| return throwHost(context, err);
    if (kind == .delete) return qjs.JS_NewBool(context, written != null);
    const object = qjs.JS_NewObject(context);
    if (qjs.JS_IsException(object)) return object;
    if (qjs.JS_SetPropertyStr(context, object, "version", qjs.JS_NewInt64(context, written.?.version)) < 0) return releaseException(context, object);
    return object;
}

fn dbQuery(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    const context = self.ctx();
    if (args.len < 1) return throwType(context, "query(collection, spec) needs a collection");
    const collection = stringArgument(self, args[0]) catch |err| return switch (err) {
        error.NotString => throwType(context, "collection must be a string"),
        error.OutOfMemory => qjs.JS_ThrowOutOfMemory(context),
    };
    defer self.allocator.free(collection);
    const spec = if (args.len < 2 or qjs.JS_IsUndefined(args[1]))
        self.allocator.dupe(u8, "{}") catch return qjs.JS_ThrowOutOfMemory(context)
    else
        jsonValue(self, args[1], 64 * 1024) catch |err| return switch (err) {
            error.InvalidValue, error.ValueTooLarge => throwCoded(context, "invalid-argument", "invalid query"),
            error.OutOfMemory => qjs.JS_ThrowOutOfMemory(context),
        };
    defer self.allocator.free(spec);
    const json = self.host.docQuery(self.allocator, collection, spec) catch |err| return throwHost(context, err);
    defer self.allocator.free(json);
    return parseJson(self, json, "query");
}

/// `getMany(collection, ids)`: the documents with these ids, in their
/// order, null for a missing one; one host call for the batch.
fn dbGetMany(self: *Invocation, args: []const qjs.JSValue) qjs.JSValue {
    const context = self.ctx();
    if (args.len < 2) return throwType(context, "getMany(collection, ids) needs a collection and an array of ids");
    const collection = stringArgument(self, args[0]) catch |err| return switch (err) {
        error.NotString => throwType(context, "collection must be a string"),
        error.OutOfMemory => qjs.JS_ThrowOutOfMemory(context),
    };
    defer self.allocator.free(collection);
    if (!qjs.JS_IsArray(args[1])) return throwType(context, "ids must be an array of document ids");
    const ids = jsonValue(self, args[1], 64 * 1024) catch |err| return switch (err) {
        error.InvalidValue => throwType(context, "ids must be an array of document ids"),
        error.ValueTooLarge => throwCoded(context, "resource-exhausted", "too many document ids"),
        error.OutOfMemory => qjs.JS_ThrowOutOfMemory(context),
    };
    defer self.allocator.free(ids);
    const json = self.host.docGetMany(self.allocator, collection, ids) catch |err| return throwHost(context, err);
    defer self.allocator.free(json);
    return parseJson(self, json, "documents");
}

// --- events --------------------------------------------------------------------

fn publish(self: *Invocation, args: []const qjs.JSValue, in_tx: bool) qjs.JSValue {
    const context = self.ctx();
    if (checkOutsideTransaction(self, in_tx)) |thrown| return thrown;
    if (args.len < 3) return throwType(context, "publish(destination, type, payload) needs three arguments");
    const destination = stringArgument(self, args[0]) catch return throwType(context, "destination must be a non-empty string");
    defer self.allocator.free(destination);
    const event_type = stringArgument(self, args[1]) catch return throwType(context, "event type must be a non-empty string of at most 128 bytes");
    defer self.allocator.free(event_type);

    const json = jsonValue(self, args[2], self.request.limits.max_payload_bytes) catch |err| return switch (err) {
        error.ValueTooLarge => throwRange(context, "payload is too large"),
        else => valueError(context, err),
    };
    defer self.allocator.free(json);
    var raw: ?[]u8 = null;
    defer if (raw) |bytes| self.allocator.free(bytes);
    if (qjs.JS_IsString(args[2])) {
        raw = stringArgument(self, args[2]) catch return qjs.JS_ThrowOutOfMemory(context);
    } else {
        var len: usize = 0;
        const bytes = qjs.JS_GetUint8Array(context, &len, args[2]);
        if (bytes != null) {
            raw = self.allocator.dupe(u8, bytes[0..len]) catch return qjs.JS_ThrowOutOfMemory(context);
        } else clearException(context);
    }
    const event_id = self.host.publish(destination, event_type, .{ .json = json, .raw = raw }) catch |err| return throwHost(context, err);
    return qjs.JS_NewStringLen(context, &event_id, event_id.len);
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
    if (self.tx_open) return throwType(context, "transactions cannot be nested");

    self.host.begin() catch |err| return throwHost(context, err);
    self.tx_open = true;
    self.tx_generation +%= 1;
    const tx_object = transactionObject(self) orelse {
        endTransaction(self);
        return quickjs.exceptionValue();
    };
    var call_args = [_]qjs.JSValue{tx_object};
    const result = qjs.JS_Call(context, args[0], quickjs.undefinedValue(), 1, &call_args);
    qjs.JS_FreeValue(context, tx_object);
    if (qjs.JS_IsException(result)) {
        endTransaction(self);
        return result;
    }
    if (isThenable(context, result)) {
        qjs.JS_FreeValue(context, result);
        endTransaction(self);
        return throwType(context, "the transaction callback returned a Promise; it must be synchronous, so the transaction was rolled back");
    }
    self.tx_open = false;
    self.host.commit() catch |err| {
        qjs.JS_FreeValue(context, result);
        return throwHost(context, err);
    };
    return result;
}

/// The `tx` object: KV and publish natives plus `tx.db`, each tagged with
/// the transaction's generation.
fn transactionObject(self: *Invocation) ?qjs.JSValue {
    const context = self.ctx();
    const tx_object = nativeObject(context, &tx_entries, qjs.JS_NewInt32(context, self.tx_generation)) orelse return null;
    const db_object = nativeObject(context, &tx_db_entries, qjs.JS_NewInt32(context, self.tx_generation)) orelse {
        qjs.JS_FreeValue(context, tx_object);
        return null;
    };
    if (qjs.JS_SetPropertyStr(context, tx_object, "db", db_object) < 0) {
        qjs.JS_FreeValue(context, tx_object);
        return null;
    }
    return tx_object;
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

fn endTransaction(self: *Invocation) void {
    if (self.tx_open) self.host.rollback();
    self.tx_open = false;
}

fn txCall(self: *Invocation, op: Op, args: []const qjs.JSValue, generation: qjs.JSValue) qjs.JSValue {
    const context = self.ctx();
    var current: i32 = 0;
    _ = qjs.JS_ToInt32(context, &current, generation);
    if (!self.tx_open or current != self.tx_generation) return throwType(context, "this transaction has ended");
    return switch (op) {
        .tx_get => kvGet(self, args),
        .tx_put => kvPut(self, args, true),
        .tx_delete => kvDelete(self, args, true),
        .tx_increment => kvIncrement(self, args, true),
        .tx_publish => publish(self, args, true),
        .tx_db_get => dbGet(self, args),
        .tx_db_create => dbWrite(self, .create, args, true),
        .tx_db_set => dbWrite(self, .set, args, true),
        .tx_db_update => dbWrite(self, .update, args, true),
        .tx_db_delete => dbWrite(self, .delete, args, true),
        .tx_db_query => dbQuery(self, args),
        .tx_db_get_many => dbGetMany(self, args),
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

    fn write(context: ?*anyopaque, level: LogLevel, _: *const Context, message: []const u8, fields: []const u8) void {
        const self: *CapturedLog = @ptrCast(@alignCast(context.?));
        self.capture(level, message, fields) catch @panic("out of memory capturing a log line");
    }

    fn capture(self: *CapturedLog, level: LogLevel, message: []const u8, fields: []const u8) !void {
        try self.lines.print(testing.allocator, "{s}:{s}", .{ @tagName(level), message });
        if (fields.len != 0) try self.lines.print(testing.allocator, " {s}", .{fields});
        try self.lines.append(testing.allocator, '\n');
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

const RpcCapture = struct {
    expected_tenant: []const u8,
    expected_service: []const u8,
    expected_method: []const u8,
    failure: ?[]const u8 = null,
    called: bool = false,

    fn call(raw: ?*anyopaque, allocator: std.mem.Allocator, tenant: []const u8, service: []const u8, method: []const u8, _: []const u8) anyerror!RpcSource.Reply {
        const self: *RpcCapture = @ptrCast(@alignCast(raw.?));
        self.called = std.mem.eql(u8, tenant, self.expected_tenant) and std.mem.eql(u8, service, self.expected_service) and std.mem.eql(u8, method, self.expected_method);
        if (self.failure) |json| return .{ .failure = try allocator.dupe(u8, json) };
        return .{ .ok = try allocator.dupe(u8, "{\"ok\":true}") };
    }
};

test "the native LNS RPC adapter binds the invoking tenant" {
    var capture = RpcCapture{ .expected_tenant = "acme", .expected_service = "GatewayService", .expected_method = "listGateways" };
    var request = testRequest(
        \\import { rpc } from 'tagline:lns/rpc';
        \\export async function handler() { return await rpc.call('GatewayService', 'listGateways', { page: {} }); }
    );
    request.lns_rpc = .{ .context = &capture, .call = RpcCapture.call };
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "{\"ok\":true}");
    try testing.expect(capture.called);
}

test "the LNS SDK has the methods and enums of the IDL" {
    var capture = RpcCapture{ .expected_tenant = "acme", .expected_service = "GatewayService", .expected_method = "listGateways" };
    var request = testRequest(
        \\import { Client, enums } from 'tagline:lns';
        \\export async function handler() {
        \\  const reply = await new Client().gateways.listGateways({ page: {} });
        \\  return [reply.ok, enums.GatewayTransport.BASIC_STATION];
        \\}
    );
    request.lns_rpc = .{ .context = &capture, .call = RpcCapture.call };
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "[true,2]");
    try testing.expect(capture.called);
}

test "the native OrchestratorService adapter is restricted to _default" {
    var denied = invoke(testing.allocator, testRequest(
        \\import { rpc } from 'tagline:lns/admin-rpc';
        \\export function handler() { return rpc; }
    ));
    try expectFailure(&denied, .load_failed, "available only to the _default admin tenant");

    var capture = RpcCapture{ .expected_tenant = "_default", .expected_service = "OrchestratorService", .expected_method = "getStatus" };
    var request = testRequest(
        \\import { rpc } from 'tagline:lns/admin-rpc';
        \\export async function handler() { return await rpc.call('OrchestratorService', 'getStatus', { tenant_id: 'acme' }); }
    );
    request.context.tenant = "_default";
    request.admin_rpc = .{ .context = &capture, .call = RpcCapture.call };
    var allowed = invoke(testing.allocator, request);
    try expectSuccess(&allowed, "{\"ok\":true}");
    try testing.expect(capture.called);
}

test "the admin SDK throws the typed error of a failed RPC" {
    const cases = [_]struct { failure: []const u8, message: []const u8 }{
        .{ .failure = "{\"kind\":\"conflict\",\"reason\":\"already_exists\"}", .message = "AdminConflictError conflict: already_exists" },
        .{ .failure = "{\"kind\":\"not_found\",\"resource\":\"tenant\",\"id\":\"acme\"}", .message = "AdminNotFoundError tenant not found: acme" },
        .{ .failure = "{\"kind\":\"resource_in_use\",\"dependents\":[{\"resource\":\"device\",\"id\":\"d1\"}]}", .message = "AdminResourceInUseError in use by: device d1" },
        .{ .failure = "{\"kind\":\"unavailable\",\"reason\":\"storage_unavailable\"}", .message = "AdminUnavailableError service unavailable: storage_unavailable" },
    };
    for (cases) |case| {
        var capture = RpcCapture{ .expected_tenant = "_default", .expected_service = "LnsAdminService", .expected_method = "TenantService.deleteTenant", .failure = case.failure };
        var request = testRequest(
            \\import { AdminClient } from 'tagline:lns-admin';
            \\export async function handler() {
            \\  try { await new AdminClient().deleteLnsTenant('acme'); } catch (error) { return `${error.name} ${error.message}`; }
            \\}
        );
        request.context.tenant = "_default";
        request.admin_rpc = .{ .context = &capture, .call = RpcCapture.call };
        var outcome = invoke(testing.allocator, request);
        const expected = try std.fmt.allocPrint(testing.allocator, "\"{s}\"", .{case.message});
        defer testing.allocator.free(expected);
        try expectSuccess(&outcome, expected);
        try testing.expect(capture.called);
    }
}

test "context.workflow for a workflow task; e.code kept from a thrown error" {
    var request = testRequest("export const handler = (e, ctx) => [ctx.workflow ?? null, ctx.trigger];");
    var plain = invoke(testing.allocator, request);
    try expectSuccess(&plain, "[null,\"cli\"]");
    request.context.workflow_json = "{\"name\":\"orders\",\"runId\":\"r1\",\"state\":\"price\",\"attempt\":1}";
    var workflow = invoke(testing.allocator, request);
    try expectSuccess(&workflow, "[{\"name\":\"orders\",\"runId\":\"r1\",\"state\":\"price\",\"attempt\":1},\"cli\"]");

    const Case = struct { source: []const u8, code: ?[]const u8 };
    const long_code: [129]u8 = @splat('x');
    for ([_]Case{
        .{ .source = "export function handler() { throw Object.assign(new Error('none left'), { code: 'out-of-stock' }); }", .code = "out-of-stock" },
        .{ .source = "export async function handler() { await null; throw { code: 'plain-object' }; }", .code = "plain-object" },
        .{ .source = "export function handler() { throw new Error('no code'); }", .code = null },
        .{ .source = "export function handler() { throw Object.assign(new Error('n'), { code: 42 }); }", .code = null },
        .{ .source = "export function handler() { throw Object.assign(new Error('n'), { code: '" ++ &long_code ++ "' }); }", .code = null },
        .{ .source = "export function handler() { throw 'text'; }", .code = null },
    }) |case| {
        var outcome = invoke(testing.allocator, testRequest(case.source));
        defer outcome.deinit();
        try testing.expectEqual(FailureKind.exception, outcome.failure.?);
        if (case.code) |code| try testing.expectEqualStrings(code, outcome.error_code.?) else try testing.expect(outcome.error_code == null);
    }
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

test "engine errors report the line and column that failed" {
    // ADR-0012: the patched quickjs-ng records positions of property reads,
    // element reads and return expressions.
    const cases = [_]struct { source: []const u8, at: []const u8 }{
        .{ .source = "function inner(x) {\n  return x.missing.deep;\n}\nexport function handler(event) {\n  return inner(event);\n}\n", .at = "at inner (handler.js:2:20)" },
        .{ .source = "export async function handler(event) {\n  await null;\n  const v = event.a.b;\n  return v;\n}\n", .at = "at handler (handler.js:3:21)" },
        // Element reads: the line is exact; the optimizer may move the
        // column to a neighbouring position on that line.
        .{ .source = "export function handler(event) {\n  const k = 'a';\n  return event[k][k];\n}\n", .at = "at handler (handler.js:3:" },
        .{ .source = "export function handler() {\n  const a = 1;\n  return missingName + a;\n}\n", .at = "at handler (handler.js:3:10)" },
    };
    for (cases) |case| {
        var outcome = invoke(testing.allocator, testRequest(case.source));
        defer outcome.deinit();
        if (std.mem.find(u8, outcome.body, case.at) == null) {
            std.debug.print("expected \"{s}\" in:\n{s}\n", .{ case.at, outcome.body });
            return error.TestUnexpectedResult;
        }
    }
}

test "thrown errors and rejections report the message and stack" {
    var thrown = invoke(testing.allocator, testRequest("export function handler() { throw new TypeError('bad input'); }"));
    try expectFailure(&thrown, .exception, "TypeError: bad input");
    var rejected = invoke(testing.allocator, testRequest("export async function handler() { await 1; throw new Error('later'); }"));
    try expectFailure(&rejected, .exception, "Error: later");
}

test "tagline:http routes a request event" {
    var request = testRequest(
        \\import { Router, HttpError } from "tagline:http";
        \\const app = new Router();
        \\app.get("/users/:id", (req, res) => res.cookie("seen", req.params.id).json({ id: req.params.id, q: req.query.q }));
        \\app.post("/users", (req, res) => res.status(201).json(req.body));
        \\app.get("/missing", () => { throw new HttpError(404, "no such thing"); });
        \\const handler1 = app.handler();
        \\export async function handler(event, context) {
        \\  const base = { rawPath: "/fn/acme/app", rawQueryString: "", headers: {}, cookies: {}, body: null, isBase64Encoded: false, requestContext: {} };
        \\  const get = await handler1({ ...base, method: "GET", path: "/users/7", query: { q: "x" } }, context);
        \\  const post = await handler1({ ...base, method: "POST", path: "/users", headers: { "content-type": "application/json" }, body: event.json }, context);
        \\  const missing = await handler1({ ...base, method: "GET", path: "/missing", query: {} }, context);
        \\  const wrong = await handler1({ ...base, method: "DELETE", path: "/users", query: {} }, context);
        \\  return [get, post, missing.statusCode, missing.body, wrong.statusCode, wrong.headers.allow];
        \\}
    );
    request.event_json = "{\"json\":\"{\\\"name\\\":\\\"Ada\\\"}\"}";
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "[{\"statusCode\":200,\"headers\":{\"content-type\":\"application/json\"},\"cookies\":[\"seen=7; Path=/\"],\"body\":\"{\\\"id\\\":\\\"7\\\",\\\"q\\\":\\\"x\\\"}\"}," ++
        "{\"statusCode\":201,\"headers\":{\"content-type\":\"application/json\"},\"body\":\"{\\\"name\\\":\\\"Ada\\\"}\"}," ++
        "404,\"{\\\"error\\\":\\\"no such thing\\\"}\",405,\"POST\"]");
}

const sample_jwks = "{\"keys\":[{\"kty\":\"RSA\",\"kid\":\"k1\",\"use\":\"sig\",\"alg\":\"RS256\",\"n\":\"xIjTGwvsWF1gJI8WFTCHWOj8aldVHNhopjQU2KYNkzbJU_pyPdDbunZRT8l5JXdR4LM0GlVKP9PKsNH1sc5y6nbbbPxqZej8pjLYJI0Yc30h1WFTRm8yMIG11gh87uPN7Crmv8D-etqbFPNQpVjp07Msqxf7IFkqkD0mZWsHsk79kx7mbCb1q0CBdcf8YuAB57tfxJRosAiic86YG6urbE87TXpWq1GDAp3-LZcUyP4lTIH4njc5HmeHb8RUcbFULjlQnEFEOWZdMXuA-lEDMY7UOCyojl1qaAo7_Gnp7Gm8TLGqydFoLqjsbF9wfEJcozfppoHLmUVPWVBaGPFw5w\",\"e\":\"AQAB\"}]}";
/// Signed by openssl with the RSA key of `sample_jwks`; expires in 2100.
const sample_rs256_token = "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCIsImtpZCI6ImsxIn0.eyJpc3MiOiJodHRwczovL2lkcC50ZXN0LyIsImF1ZCI6ImFwaSIsInN1YiI6InVzZXItMSIsInNjb3BlIjoicmVhZDpub3RlcyB3cml0ZTpub3RlcyIsInJvbGVzIjpbImVkaXRvciJdLCJpYXQiOjE3NjUwMDAwMDAsImV4cCI6NDEwMjQ0NDgwMH0.EaGaKz4bQIIG9cvg6qOsUUdF76pG74vQ7re5aD76NgkQrtEzlVP0eQvG2B_19aow_Y7MZKZgqkWuSysStXpUQm8IQzI9KpoJDTzKrsxKSfYsFKsj7IpNvAxg9wmp_Jq5IeaaCL-W-hYYwJfvZ1uLYdQogHyEwz_GEZSFX_Xp-uW1DXkTbC0lgxODB38Y3JfGOHgwKH6BWjtxpE9r06O2xjN01xZsPznqgPSGCRPdhw6tns-fYEr6xAdohDnzN32aOrZde_x9Gbj5QaeGHYcR7_yfgXIv3F7Du5iv0bHloL1Xt_O6_uPw5z0AKy4QHE57OVhJ01WRWsHkPF34eWStfQ";

const TestKeySets = struct {
    fetches: usize = 0,
    refreshes: usize = 0,

    fn fetch(context: ?*anyopaque, allocator: std.mem.Allocator, uri: []const u8, refresh: bool) error{ OutOfMemory, KeySetUnavailable }![]u8 {
        const self: *TestKeySets = @ptrCast(@alignCast(context.?));
        if (!std.mem.eql(u8, uri, "https://idp.test/jwks")) return error.KeySetUnavailable;
        self.fetches += 1;
        if (!refresh) return allocator.dupe(u8, "{\"keys\":[{\"kty\":\"RSA\",\"kid\":\"retired\",\"n\":\"AQAB\",\"e\":\"AQAB\"}]}");
        self.refreshes += 1;
        return allocator.dupe(u8, sample_jwks);
    }
};

fn testSecret(context: ?*anyopaque, allocator: std.mem.Allocator, tenant: []const u8, name: []const u8) error{ OutOfMemory, Storage }!?[]u8 {
    _ = context;
    if (!std.mem.eql(u8, tenant, "acme")) return null;
    if (std.mem.eql(u8, name, "jwt-key")) return try allocator.dupe(u8, "s3cret");
    return null;
}

test "tagline:crypto hashes and signs and verifies tokens" {
    var request = testRequest(
        \\import { digest, hmac, toHex, toBase64, fromBase64, utf8Decode, timingSafeEqual, randomBytes, randomUUID, jwt } from "tagline:crypto";
        \\const ec = {"kty":"EC","crv":"P-256","x":"dVVMi-8em8Ge11fQg522KSESod7pB0S-Co7O182wgxs","y":"HJmEC_rhoHYeqzgdLUVgxptzUOVyWUgZlEw-cV69uOA","d":"PWh_rHcIn2l13uvK6EPTdFHk-EtlBRvy_uePs5EIxxk"};
        \\const ed = {"kty":"OKP","crv":"Ed25519","d":"nWGxne_9WmC6hEr0kuwsxERJxWl7MmkZcDusAxyuf2A","x":"11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo"};
        \\async function code(promise) { try { await promise; return "ok"; } catch (e) { return e.code ?? String(e); } }
        \\export async function handler() {
        \\  const token = await jwt.sign({ sub: "u1" }, "secret", { expiresIn: 60, issuer: "me", audience: "api" });
        \\  const claims = await jwt.verify(token, { secret: "secret", issuer: "me", audience: ["api", "other"] });
        \\  const { d, ...ecPublic } = ec;
        \\  const es = await jwt.verify(await jwt.sign({ sub: "u2" }, ec, { expiresIn: 60 }), { key: ecPublic, algorithms: ["ES256"] });
        \\  const { d: edSecret, ...edPublic } = ed;
        \\  const edToken = await jwt.sign({ sub: "u3" }, ed, { expiresIn: 60 });
        \\  const edClaims = await jwt.verify(edToken, { key: { keys: [edPublic] }, algorithms: ["EdDSA"] });
        \\  const codes = await Promise.all([
        \\    code(jwt.verify(token, { secret: "other" })),
        \\    code(jwt.verify(token, { secret: "secret", issuer: "you" })),
        \\    code(jwt.verify(token, { secret: "secret", audience: "web" })),
        \\    code(jwt.verify(token, { key: ecPublic, algorithms: ["ES256"] })),
        \\    code(jwt.verify(token, { key: ecPublic, algorithms: ["HS256"] })),
        \\    code(jwt.verify(token.split(".").slice(0, 2).join("."), { secret: "secret" })),
        \\    code(jwt.verify(await jwt.sign({ exp: 1000 }, "secret"), { secret: "secret" })),
        \\    code(jwt.verify(await jwt.sign({}, "secret"), { secret: "secret" })),
        \\    code(jwt.verify(edToken, { key: ecPublic, algorithms: ["EdDSA"] })),
        \\    code(jwt.verify(edToken.slice(0, -4) + "AAAA", { key: edPublic, algorithms: ["EdDSA"] })),
        \\    code(jwt.verify("eyJhbGciOiJub25lIn0.e30.", { secret: "secret", algorithms: ["none", "HS256"] })),
        \\  ]);
        \\  return {
        \\    sha: digest("sha256", "abc", "hex"),
        \\    mac: hmac("sha256", "key", "The quick brown fox jumps over the lazy dog", "hex"),
        \\    b64: [toBase64("hi?"), utf8Decode(fromBase64("aGk_")), toHex(new Uint8Array([0, 255]))],
        \\    equal: [timingSafeEqual("a", "a"), timingSafeEqual("a", "b"), timingSafeEqual("a", "ab")],
        \\    random: [randomBytes(16).length, randomBytes(8, "hex").length, /^[0-9a-f-]{36}$/.test(randomUUID()) && randomUUID()[14]],
        \\    claims: [claims.sub, claims.iss, claims.aud, es.sub, edClaims.sub],
        \\    codes,
        \\  };
        \\}
    );
    request.limits.cpu_time_ns = 500 * std.time.ns_per_ms;
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "{\"sha\":\"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad\"," ++
        "\"mac\":\"f7bc83f430538424b13298e6aa6fb143ef4d59a14946175997479dbc2d1a3cd8\"," ++
        "\"b64\":[\"aGk/\",\"hi?\",\"00ff\"],\"equal\":[true,false,false],\"random\":[16,16,\"4\"]," ++
        "\"claims\":[\"u1\",\"me\",\"api\",\"u2\",\"u3\"]," ++
        "\"codes\":[\"invalid-signature\",\"issuer-mismatch\",\"audience-mismatch\",\"algorithm-not-allowed\",\"key-not-found\"," ++
        "\"malformed\",\"expired\",\"malformed\",\"key-not-found\",\"invalid-signature\",\"algorithm-not-allowed\"]}");
}

test "tagline:crypto verifies RS256 tokens with a granted JWKS, refreshing for a new key" {
    var key_sets = TestKeySets{};
    var request = testRequest(
        \\import { jwt } from "tagline:crypto";
        \\const options = { jwksUri: "https://idp.test/jwks", issuer: "https://idp.test/", audience: "api", now: 1765000100000 };
        \\export async function handler(event) {
        \\  const first = await jwt.verify(event.token, options);
        \\  const second = await jwt.verify(event.token, options);
        \\  let denied;
        \\  try { await jwt.verify(event.token, { ...options, jwksUri: "https://evil.test/jwks" }); } catch (e) { denied = e.code; }
        \\  return [first.sub, second.scope, denied];
        \\}
    );
    request.event_json = "{\"token\":\"" ++ sample_rs256_token ++ "\"}";
    request.grants = .{ .key_sets = &.{"https://idp.test/jwks"} };
    request.key_sets = .{ .context = &key_sets, .fetch = TestKeySets.fetch };
    request.limits.cpu_time_ns = 500 * std.time.ns_per_ms;
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "[\"user-1\",\"read:notes write:notes\",\"permission-denied\"]");
    // The stale copy, then one refresh; the second verify used the cached set.
    try testing.expectEqual(@as(usize, 2), key_sets.fetches);
    try testing.expectEqual(@as(usize, 1), key_sets.refreshes);
}

test "tagline:secrets reads granted secrets only" {
    var request = testRequest(
        \\import { secrets } from "tagline:secrets";
        \\async function code(promise) { try { return await promise; } catch (e) { return e.code; } }
        \\export async function handler() {
        \\  return [await secrets.get("jwt-key"), await secrets.get("unset"), await code(secrets.require("unset")), await code(secrets.get("db-password"))];
        \\}
    );
    request.grants = .{ .secrets = &.{ "jwt-key", "unset" } };
    request.secrets = .{ .get = testSecret };
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "[\"s3cret\",null,\"not-found\",\"permission-denied\"]");

    var unconfigured = testRequest(
        \\import { secrets } from "tagline:secrets";
        \\export async function handler() { try { await secrets.get("jwt-key"); } catch (e) { return e.code; } }
    );
    unconfigured.grants = .{ .secrets = &.{"jwt-key"} };
    var no_source = invoke(testing.allocator, unconfigured);
    try expectSuccess(&no_source, "\"unavailable\"");
}

fn testStreamToken(context: ?*anyopaque, allocator: std.mem.Allocator, tenant: []const u8, channels: []const []const u8, ttl_ms: i64, send: bool) error{ OutOfMemory, InvalidStreamToken }![]u8 {
    _ = context;
    const joined = try std.mem.join(allocator, "+", channels);
    defer allocator.free(joined);
    return std.fmt.allocPrint(allocator, "{s}|{s}|{d}|{}", .{ tenant, joined, ttl_ms, send });
}

test "tagline:events streamToken issues tokens for granted channels" {
    var request = testRequest(
        \\import { streamToken } from "tagline:events";
        \\const code = (f) => { try { return f(); } catch (e) { return e.code ?? e.name; } };
        \\export function handler() {
        \\  return [
        \\    streamToken("board"),
        \\    streamToken(["board", "chat"], { ttlSeconds: 60, send: true }),
        \\    code(() => streamToken("secret")),
        \\    code(() => streamToken("*")),
        \\    code(() => streamToken("Bad Name")),
        \\    code(() => streamToken([])),
        \\    code(() => streamToken("a,b")),
        \\    code(() => streamToken("board", { ttlSeconds: 0 })),
        \\    code(() => streamToken("board", { ttlSeconds: 86401 })),
        \\    code(() => streamToken(Array(17).fill("board"))),
        \\  ];
        \\}
    );
    request.grants = .{ .publish = &.{ "stream:board", "stream:chat" } };
    request.stream_tokens = .{ .issue = testStreamToken };
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "[\"" ++ "acme|board|3600000|false\",\"acme|board+chat|60000|true\"," ++
        "\"permission-denied\",\"RangeError\",\"RangeError\",\"TypeError\",\"TypeError\",\"RangeError\",\"RangeError\",\"RangeError\"]");

    // A stream:<prefix>* grant gives each user's page a token for its own channel.
    var by_prefix = testRequest(
        \\import { publish, streamToken } from "tagline:events";
        \\export function handler() {
        \\  try { publish("stream:other-7", "point", 1); } catch (e) { return [streamToken("player-7"), e.name]; }
        \\}
    );
    by_prefix.grants = .{ .publish = &.{"stream:player-*"} };
    by_prefix.stream_tokens = .{ .issue = testStreamToken };
    var prefixed = invoke(testing.allocator, by_prefix);
    try expectSuccess(&prefixed, "[\"acme|player-7|3600000|false\",\"TypeError\"]");

    var unconfigured = testRequest(
        \\import { streamToken } from "tagline:events";
        \\export function handler() { try { streamToken("board"); } catch (e) { return e.code; } }
    );
    unconfigured.grants = .{ .publish = &.{"stream:board"} };
    var no_source = invoke(testing.allocator, unconfigured);
    try expectSuccess(&no_source, "\"unavailable\"");
}

fn testStreamSubscribers(context: ?*anyopaque, allocator: std.mem.Allocator, tenant: []const u8, pattern: []const u8) error{OutOfMemory}![]u8 {
    _ = context;
    return std.fmt.allocPrint(allocator, "{{\"{s}/{s}\":2}}", .{ tenant, pattern });
}

test "tagline:events streamSubscribers answers for granted channels" {
    const source =
        \\import { streamSubscribers } from "tagline:events";
        \\const code = (f) => { try { return f(); } catch (e) { return e.code ?? e.name; } };
        \\export function handler() {
        \\  return ["player-*", "player-a*", "player-ann", "board", "*", "boa*", "world", "Bad", 7].map((c) => code(() => streamSubscribers(c)));
        \\}
    ;
    var request = testRequest(source);
    request.grants = .{ .publish = &.{ "stream:player-*", "stream:board" } };
    request.stream_subscribers = .{ .list = testStreamSubscribers };
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "[{\"acme/player-*\":2},{\"acme/player-a*\":2},{\"acme/player-ann\":2},{\"acme/board\":2}," ++
        "\"RangeError\",\"permission-denied\",\"permission-denied\",\"RangeError\",\"TypeError\"]");

    request.stream_subscribers = null;
    var no_source = invoke(testing.allocator, request);
    try expectSuccess(&no_source, "[\"unavailable\",\"unavailable\",\"unavailable\",\"unavailable\"," ++
        "\"RangeError\",\"permission-denied\",\"permission-denied\",\"RangeError\",\"TypeError\"]");
}

test "tagline:http authenticates and authorizes requests" {
    var key_sets = TestKeySets{};
    var request = testRequest(
        \\import { Router, jwtAuth, basicAuth, apiKey, requireScope, requireRole, requireClaim, authorize } from "tagline:http";
        \\import { secrets } from "tagline:secrets";
        \\import { jwt } from "tagline:crypto";
        \\const app = new Router();
        \\const idp = jwtAuth({ jwksUri: "https://idp.test/jwks", issuer: "https://idp.test/", audience: "api", now: 1765000100000 });
        \\app.get("/notes", idp, requireScope("read:notes"), (req) => ({ sub: req.auth.sub }));
        \\app.delete("/notes/:id", idp, requireScope("delete:notes"), () => "gone");
        \\app.get("/admin", idp, requireRole("admin", "owner"), () => "admin");
        \\app.get("/mine/:sub", idp, authorize((req) => req.params.sub === req.auth.sub, "not yours"), requireClaim("roles", "editor"), () => "mine");
        \\app.get("/internal", jwtAuth({ secret: () => secrets.require("jwt-key"), algorithms: ["HS256"] }), (req) => req.auth.svc);
        \\app.get("/basic", basicAuth({ realm: "ops", verify: (user, password) => user === "ada" && password === "pw:1" }), (req) => req.user.name);
        \\app.get("/key", apiKey({ verify: (key) => key === "k-1" && { client: "c1" } }), (req) => req.user.client);
        \\app.get("/open", jwtAuth({ secret: "s3cret", credentialsRequired: false }), (req) => req.auth?.svc ?? "anonymous");
        \\const handle = app.handler();
        \\export async function handler(event, context) {
        \\  const call = async (method, path, headers = {}) => {
        \\    const res = await handle({ method, path, rawPath: path, rawQueryString: "", query: {}, headers, cookies: {}, body: null, isBase64Encoded: false, requestContext: {} }, context);
        \\    return [res.statusCode, res.headers["www-authenticate"] ?? (res.headers["content-type"]?.includes("json") ? JSON.parse(res.body) : res.body)];
        \\  };
        \\  const bearer = { authorization: `Bearer ${event.token}` };
        \\  const internal = await jwt.sign({ svc: "billing" }, "s3cret", { expiresIn: 60 });
        \\  return [
        \\    await call("GET", "/notes", bearer),
        \\    await call("GET", "/notes"),
        \\    await call("GET", "/notes", { authorization: "Bearer x.y.z" }),
        \\    await call("DELETE", "/notes/1", bearer),
        \\    await call("GET", "/admin", bearer),
        \\    await call("GET", "/mine/user-1", bearer),
        \\    await call("GET", "/mine/user-2", bearer),
        \\    await call("GET", "/internal", { authorization: `Bearer ${internal}` }),
        \\    await call("GET", "/basic", { authorization: "Basic " + "YWRhOnB3OjE=" }),
        \\    await call("GET", "/basic", { authorization: "Basic " + "YWRhOm5v" }),
        \\    await call("GET", "/key", { "x-api-key": "k-1" }),
        \\    await call("GET", "/key", { "x-api-key": "k-2" }),
        \\    await call("GET", "/open"),
        \\    await call("GET", "/open", { authorization: `Bearer ${internal}` }),
        \\  ];
        \\}
    );
    request.event_json = "{\"token\":\"" ++ sample_rs256_token ++ "\"}";
    request.grants = .{ .key_sets = &.{"https://idp.test/jwks"}, .secrets = &.{"jwt-key"} };
    request.key_sets = .{ .context = &key_sets, .fetch = TestKeySets.fetch };
    request.secrets = .{ .get = testSecret };
    request.limits.cpu_time_ns = 500 * std.time.ns_per_ms;
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "[[200,{\"sub\":\"user-1\"}]," ++
        "[401,\"Bearer\"]," ++
        "[401,\"Bearer error=\\\"invalid_token\\\", error_description=\\\"the token's header is not base64url JSON\\\"\"]," ++
        "[403,\"Bearer error=\\\"insufficient_scope\\\", scope=\\\"delete:notes\\\"\"]," ++
        "[403,{\"error\":\"requires role: admin or owner\"}]," ++
        "[200,\"mine\"],[403,{\"error\":\"not yours\"}]," ++
        "[200,\"billing\"]," ++
        "[200,\"ada\"],[401,\"Basic realm=\\\"ops\\\", charset=\\\"UTF-8\\\"\"]," ++
        "[200,\"c1\"],[401,\"ApiKey header=\\\"x-api-key\\\"\"]," ++
        "[200,\"anonymous\"],[200,\"billing\"]]");
}

test "tagline:html escapes values and the router sends it as HTML" {
    const request = testRequest(
        \\import { Router } from "tagline:http";
        \\import { html, page } from "tagline:html";
        \\const app = new Router();
        \\const Item = (text) => html`<li>${text}</li>`;
        \\app.get("/", (req) => html`<ul>${req.query.items.split(",").map(Item)}</ul><a href="${req.query.next}">next</a>`);
        \\app.get("/page", (req, res) => res.send(page({ title: "T" }, html`<p>${req.query.items}</p>`)));
        \\const handle = app.handler();
        \\export async function handler(event, context) {
        \\  const call = (path) => handle({ method: "GET", path, rawPath: path, rawQueryString: "", query: { items: "a,<b>", next: "javascript:alert(1)" }, headers: {}, cookies: {}, body: null, isBase64Encoded: false, requestContext: {} }, context);
        \\  const list = await call("/");
        \\  const full = await call("/page");
        \\  return [list.headers["content-type"], list.body, full.body.startsWith("<!DOCTYPE html>"), full.body.includes("<title>T</title>")];
        \\}
    );
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "[\"text/html; charset=utf-8\",\"<ul><li>a</li><li>&lt;b&gt;</li></ul><a href=\\\"#\\\">next</a>\",true,true]");
}

test "tagline:html guards htmx attributes and builds them with hx()" {
    const request = testRequest(
        \\import { html, raw, attrs, hx } from "tagline:html";
        \\const bad = "javascript:alert(1)";
        \\const throws = (f) => { try { f(); return "no"; } catch (e) { return e instanceof TypeError ? "TypeError" : e.name; } };
        \\export function handler() {
        \\  return {
        \\    urls: String(html`<a hx-get="${bad}" data-hx-post=${bad} sse-connect="${"/s?a=1&b=2"}" hx-push-url="${true}" hx-target="${"#x"}">`),
        \\    numbers: String(html`<div hx-trigger="every ${5}s" hx-vals='${raw('{"a":1}')}'>${"text after the tag"}</div>`),
        \\    code: [
        \\      throws(() => html`<a hx-vals='{"id": "${"1"}"}'>`),
        \\      throws(() => html`<a hx-on:click="${"x"}">`),
        \\      throws(() => html`<a HX-On::after-request = ${"x"}>`),
        \\      throws(() => html`<a
        \\        data-hx-trigger="${"load"}">`),
        \\      throws(() => html`<a hx-headers="${{}}">`),
        \\      throws(() => attrs({ "hx-vals": "js:x" })),
        \\      throws(() => hx({ trigger: "click[ctrlKey]" })),
        \\      throws(() => hx({ on: "x" })),
        \\      throws(() => hx({ vals: [1] })),
        \\    ],
        \\    text: String(html`<p>hx-vals="${"just text"}</p>`),
        \\    built: String(html`<button ${hx({ post: "/items", get: bad, target: "#list", vals: { id: "</x>" }, pushUrl: true, ext: ["sse", "ws"], trigger: "click once" })}>add</button>`),
        \\  };
        \\}
    );
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "{\"urls\":\"<a hx-get=\\\"#\\\" data-hx-post=\\\"#\\\" sse-connect=\\\"/s?a=1&amp;b=2\\\" hx-push-url=\\\"true\\\" hx-target=\\\"#x\\\">\"," ++
        "\"numbers\":\"<div hx-trigger=\\\"every 5s\\\" hx-vals='{\\\"a\\\":1}'>text after the tag</div>\"," ++
        "\"code\":[\"TypeError\",\"TypeError\",\"TypeError\",\"TypeError\",\"TypeError\",\"TypeError\",\"TypeError\",\"TypeError\",\"TypeError\"]," ++
        "\"text\":\"<p>hx-vals=\\\"just text</p>\"," ++
        "\"built\":\"<button  hx-post=\\\"/items\\\" hx-get=\\\"#\\\" hx-target=\\\"#list\\\" hx-vals=\\\"{&quot;id&quot;:&quot;&lt;/x&gt;&quot;}\\\" hx-push-url=\\\"true\\\" hx-ext=\\\"sse, ws\\\" hx-trigger=\\\"click once\\\">add</button>\"}");
}

test "tagline:html page() loads htmx from the server's path" {
    const request = testRequest(
        \\import { html, page, HTMX_PATH } from "tagline:html";
        \\export function handler() {
        \\  const plain = String(page({ title: "T" }, html`<p>x</p>`));
        \\  const live = String(page({ htmx: { extensions: ["sse", "ws"] }, htmxConfig: { historyCacheSize: 3 } }, html`<p>x</p>`));
        \\  const config = JSON.parse(/name="htmx-config" content="([^"]*)"/.exec(live)[1].replaceAll("&quot;", '"'));
        \\  let unknown;
        \\  try { page({ htmx: { extensions: ["morph"] } }, ""); } catch (e) { unknown = e.name; }
        \\  return {
        \\    path: HTMX_PATH,
        \\    plain: !plain.includes("htmx") && !plain.includes("errors"),
        \\    scripts: [...live.matchAll(/<script src="([^"]*)"/g)].map((m) => m[1].slice(HTMX_PATH.length)),
        \\    config: [config.selfRequestsOnly, config.historyCacheSize, config.responseHandling.length],
        \\    errors: live.includes('<body>\n<div id="errors" role="alert"></div>\n<p>x</p>'),
        \\    noErrors: !String(page({ htmx: { errors: false } }, "")).includes('id="errors"'),
        \\    unknown,
        \\  };
        \\}
    );
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "{\"path\":\"" ++ htmx_assets.path_prefix ++ "\",\"plain\":true," ++
        "\"scripts\":[\"/htmx.min.js\",\"/sse.min.js\",\"/ws.min.js\",\"/" ++ htmx_assets.tagline_ws ++ "\"],\"config\":[true,3,4]," ++
        "\"errors\":true,\"noErrors\":true,\"unknown\":\"TypeError\"}");
}

test "tagline:http req.asset links to the tenant's static assets" {
    const request = testRequest(
        \\import { Request } from "tagline:http";
        \\export function handler(event, context) {
        \\  const req = new Request({ method: "GET", path: "/", rawPath: "/fn/acme/app" }, context);
        \\  let missing = null;
        \\  try { new Request({}, {}).asset("x.css"); } catch (error) { missing = error.message; }
        \\  return { css: req.asset("css/app.css"), slash: req.asset("/img/logo one.svg"), missing };
        \\}
    );
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "{\"css\":\"/static/acme/css/app.css\",\"slash\":\"/static/acme/img/logo%20one.svg\"," ++
        "\"missing\":\"req.asset needs the invocation's tenant\"}");
}

test "tagline:htmx reads htmx requests and shapes responses" {
    const request = testRequest(
        \\import { Router, HttpError } from "tagline:http";
        \\import { html, page } from "tagline:html";
        \\import { htmx, render } from "tagline:htmx";
        \\const app = new Router();
        \\app.use(htmx());
        \\const admin = new Router();
        \\admin.get("/where", (req) => ({ url: req.url("/x"), prefix: req.prefix, htmx: req.htmx }));
        \\app.use("/admin", admin);
        \\app.get("/list", (req, res) => render(req, res, { page: () => page({ title: "L", htmx: true }, html`<ul></ul>`), fragment: html`<li>a</li>` }));
        \\app.post("/save", (req, res) => { res.hx.trigger("saved").trigger({ toast: { text: "Gespeichert ✓" } }).trigger("done", { after: "settle" }).pushUrl("/fn/acme/app/list"); return html`<li>b</li>`; });
        \\app.post("/go", (req, res) => res.redirect(req.query.to));
        \\app.post("/fail", (req) => { throw new HttpError(Number(req.query.status), "bad <input>"); });
        \\app.post("/crash", () => { throw new Error("secret detail"); });
        \\app.get("/crlf", (req, res) => { res.hx.retarget("#a\r\nx-evil: 1"); return "no"; });
        \\const handle = app.handler();
        \\const call = (method, path, headers = {}, query = {}) => handle({ method, path, rawPath: "/fn/acme/app" + path, rawQueryString: "", query, headers: { host: "tag.example", ...headers }, cookies: {}, body: null, isBase64Encoded: false, requestContext: {} }, {});
        \\const hxh = { "hx-request": "true", "hx-target": "list", "hx-current-url": "https://tag.example/fn/acme/app/list" };
        \\const pick = (r, ...names) => [r.statusCode, ...names.map((n) => r.headers[n] ?? null), r.body?.slice(0, 40) ?? null];
        \\export async function handler() {
        \\  const where = JSON.parse((await call("GET", "/admin/where", hxh)).body);
        \\  return {
        \\    where: [where.url, where.prefix, where.htmx.request, where.htmx.target, where.htmx.boosted, where.htmx.currentUrl],
        \\    plain: pick(await call("GET", "/list"), "vary"),
        \\    fragment: pick(await call("GET", "/list", hxh), "vary"),
        \\    boosted: (await call("GET", "/list", { ...hxh, "hx-boosted": "true" })).body.startsWith("<!DOCTYPE"),
        \\    restore: (await call("GET", "/list", { ...hxh, "hx-history-restore-request": "true" })).body.startsWith("<!DOCTYPE"),
        \\    save: pick(await call("POST", "/save", hxh), "hx-trigger", "hx-trigger-after-settle", "hx-push-url"),
        \\    local: pick(await call("POST", "/go", hxh, { to: "/fn/acme/app/list" }), "hx-location", "hx-redirect", "location"),
        \\    sameHost: pick(await call("POST", "/go", hxh, { to: "https://TAG.example/x" }), "hx-location", "hx-redirect"),
        \\    foreign: pick(await call("POST", "/go", hxh, { to: "//elsewhere.example/x" }), "hx-location", "hx-redirect"),
        \\    browser: pick(await call("POST", "/go", {}, { to: "/x" }), "location", "hx-location"),
        \\    notFound: pick(await call("POST", "/fail", hxh, { status: "404" }), "hx-retarget", "hx-reswap", "content-type"),
        \\    invalid: pick(await call("POST", "/fail", hxh, { status: "422" }), "hx-retarget"),
        \\    crash: pick(await call("POST", "/crash", hxh), "hx-retarget"),
        \\    noRoute: pick(await call("GET", "/nope", hxh), "hx-retarget"),
        \\    jsonForBrowsers: pick(await call("GET", "/nope"), "content-type"),
        \\    crlf: (await call("GET", "/crlf", hxh)).statusCode,
        \\  };
        \\}
    );
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "{\"where\":[\"/fn/acme/app/admin/x\",\"/fn/acme/app\",true,\"list\",false,\"https://tag.example/fn/acme/app/list\"]," ++
        "\"plain\":[200,\"HX-Request\",\"<!DOCTYPE html>\\n<html lang=\\\"en\\\">\\n<head>\\n\"]," ++
        "\"fragment\":[200,\"HX-Request\",\"<li>a</li>\"],\"boosted\":true,\"restore\":true," ++
        "\"save\":[200,\"{\\\"saved\\\":null,\\\"toast\\\":{\\\"text\\\":\\\"Gespeichert \\\\u2713\\\"}}\",\"done\",\"/fn/acme/app/list\",\"<li>b</li>\"]," ++
        "\"local\":[200,\"/fn/acme/app/list\",null,null,null],\"sameHost\":[200,\"https://TAG.example/x\",null,null]," ++
        "\"foreign\":[200,null,\"//elsewhere.example/x\",null],\"browser\":[302,\"/x\",null,null]," ++
        "\"notFound\":[404,\"#errors\",\"innerHTML\",\"text/html; charset=utf-8\",\"<p class=\\\"error\\\">bad &lt;input&gt;</p>\"]," ++
        "\"invalid\":[422,null,\"<p class=\\\"error\\\">bad &lt;input&gt;</p>\"]," ++
        "\"crash\":[500,\"#errors\",\"<p class=\\\"error\\\">Internal Server Error</\"]," ++
        "\"noRoute\":[404,\"#errors\",\"<p class=\\\"error\\\">cannot GET /nope</p>\"]," ++
        "\"jsonForBrowsers\":[404,\"application/json\",\"{\\\"error\\\":\\\"cannot GET /nope\\\"}\"],\"crlf\":500}");
}

test "tagline:htmx csrf() checks origin and signed tokens" {
    const request = testRequest(
        \\import { Router } from "tagline:http";
        \\import { html, page } from "tagline:html";
        \\import { htmx, csrf, csrfField } from "tagline:htmx";
        \\const build = (secret) => {
        \\  const app = new Router();
        \\  app.use(htmx(), csrf({ secret: async () => secret }));
        \\  app.get("/", (req) => page({ htmx: true, csrf: req.csrfToken }, csrfField(req)));
        \\  app.get("/token", (req) => req.csrfToken);
        \\  app.post("/save", (req) => ({ ok: true, body: req.body }));
        \\  return app.handler();
        \\};
        \\const handle = build("k1");
        \\const other = build("k2");
        \\const event = (method, path, headers = {}, cookies = {}, body = null) => ({ method, path, rawPath: "/fn/acme/app" + path, rawQueryString: "", query: {}, headers: { host: "tag.example", ...headers }, cookies, body, isBase64Encoded: false, requestContext: {} });
        \\const form = { "content-type": "application/x-www-form-urlencoded" };
        \\export async function handler() {
        \\  const first = await handle(event("GET", "/token"), {});
        \\  const setCookie = first.cookies[0];
        \\  const nonce = /^tagline-csrf=([^;]+)/.exec(setCookie)[1];
        \\  const cookies = { "tagline-csrf": nonce };
        \\  const token = (await handle(event("GET", "/token", {}, cookies), {})).body;
        \\  const status = async (h, headers, c = cookies, body = null) => (await h(event("POST", "/save", headers, c, body), {})).statusCode;
        \\  const viaForm = await handle(event("POST", "/save", form, cookies, `a=1&_csrf=${encodeURIComponent(token)}`), {});
        \\  const secure = (await handle(event("GET", "/token", { "x-forwarded-proto": "https" }), {})).cookies[0];
        \\  const pageBody = (await handle(event("GET", "/", {}, cookies), {})).body;
        \\  const refused = await handle(event("POST", "/save", { "hx-request": "true" }, cookies), {});
        \\  let missing;
        \\  try { csrf({}); } catch (e) { missing = e.name; }
        \\  return {
        \\    cookie: setCookie.replace(nonce, "N"),
        \\    stable: token === first.body,
        \\    none: await status(handle, {}),
        \\    header: await status(handle, { "x-csrf-token": token }),
        \\    form: [viaForm.statusCode, JSON.parse(viaForm.body).body],
        \\    wrong: await status(handle, { "x-csrf-token": token.slice(0, -2) + "AA" }),
        \\    otherCookie: await status(handle, { "x-csrf-token": token }, { "tagline-csrf": "x" + nonce.slice(1) }),
        \\    noCookie: await status(handle, { "x-csrf-token": token }, {}),
        \\    otherSecret: await status(other, { "x-csrf-token": token }),
        \\    crossSite: await status(handle, { "x-csrf-token": token, "sec-fetch-site": "cross-site" }),
        \\    sameSite: await status(handle, { "x-csrf-token": token, "sec-fetch-site": "same-site" }),
        \\    sameOrigin: await status(handle, { "x-csrf-token": token, "sec-fetch-site": "same-origin" }),
        \\    foreignOrigin: await status(handle, { "x-csrf-token": token, origin: "https://evil.example" }),
        \\    ownOrigin: await status(handle, { "x-csrf-token": token, origin: "https://tag.example" }),
        \\    secure: secure.replace(/=[^;]+/, "=N"),
        \\    page: [pageBody.includes(`<body hx-headers="{&quot;X-CSRF-Token&quot;:&quot;${token}&quot;}">`), pageBody.includes(`<input type="hidden" name="_csrf" value="${token}">`)],
        \\    refused: [refused.statusCode, refused.headers["hx-retarget"], refused.body],
        \\    missing,
        \\  };
        \\}
    );
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "{\"cookie\":\"tagline-csrf=N; Path=/; HttpOnly; SameSite=Lax\",\"stable\":true,\"none\":403,\"header\":200," ++
        "\"form\":[200,{\"a\":\"1\"}],\"wrong\":403,\"otherCookie\":403,\"noCookie\":403,\"otherSecret\":403," ++
        "\"crossSite\":403,\"sameSite\":403,\"sameOrigin\":200,\"foreignOrigin\":403,\"ownOrigin\":200," ++
        "\"secure\":\"__Host-tagline-csrf=N; Path=/; HttpOnly; Secure; SameSite=Lax\",\"page\":[true,true]," ++
        "\"refused\":[403,\"#errors\",\"<p class=\\\"error\\\">missing or invalid CSRF token</p>\"],\"missing\":\"TypeError\"}");
}

test "built-in modules load from bytecode" {
    const before = builtin_source_fallbacks.load(.monotonic);
    const request = testRequest(
        \\import * as http from "tagline:http";
        \\import * as crypto from "tagline:crypto";
        \\import * as html from "tagline:html";
        \\import * as htmx from "tagline:htmx";
        \\import _ from "tagline:underscore";
        \\import Mustache from "tagline:mustache";
        \\import { marked } from "tagline:marked";
        \\export function handler() {
        \\  if (typeof Mustache.render !== "function" || typeof marked.parse !== "function") throw new Error("missing exports");
        \\  try { http.Router.prototype.use.call(null, () => {}); } catch (e) { var trace = String(e.stack); }
        \\  return [typeof http.Router, typeof crypto.jwt.verify, typeof html.html + typeof htmx.htmx, _.VERSION, trace.includes("tagline:http")];
        \\}
    );
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "[\"function\",\"function\",\"functionfunction\",\"1.13.8\",true]");
    try testing.expectEqual(before, builtin_source_fallbacks.load(.monotonic));
}

test "tagline:mustache and tagline:marked render templates and Markdown" {
    const request = testRequest(
        \\import Mustache from "tagline:mustache";
        \\import { marked } from "tagline:marked";
        \\import { html, raw } from "tagline:html";
        \\export function handler() {
        \\  const view = { name: "<Ada>", notes: [{ text: "one" }, { text: "two" }] };
        \\  const page = Mustache.render("<h1>{{name}}</h1><ul>{{#notes}}<li>{{text}}</li>{{/notes}}</ul>{{> footer}}", view, { footer: "<p>{{name}}</p>" });
        \\  const markdown = marked.parse("# Title\n\nSome *emphasis* and a [link](https://e.x).");
        \\  return { page, markdown, wrapped: String(html`<article>${raw(markdown)}</article>`).length > markdown.length };
        \\}
    );
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "{\"page\":\"<h1>&lt;Ada&gt;</h1><ul><li>one</li><li>two</li></ul><p>&lt;Ada&gt;</p>\"," ++
        "\"markdown\":\"<h1>Title</h1>\\n<p>Some <em>emphasis</em> and a <a href=\\\"https://e.x\\\">link</a>.</p>\\n\",\"wrapped\":true}");
}

test "the documented safe Markdown recipe escapes HTML and unsafe links" {
    const request = testRequest(
        \\import { Marked } from "tagline:marked";
        \\import { escape, safeUrl } from "tagline:html";
        \\const safeMarkdown = new Marked({
        \\  walkTokens(token) { if (token.type === "link" || token.type === "image") token.href = safeUrl(token.href); },
        \\  renderer: { html(token) { return escape(token.text); } },
        \\});
        \\export function handler() {
        \\  return safeMarkdown.parse("hi <script>x</script> [a](javascript:alert(1)) ![b](data:text/html,x) [c](/ok)");
        \\}
    );
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "\"<p>hi &lt;script&gt;x&lt;/script&gt; <a href=\\\"#\\\">a</a> <img src=\\\"#\\\" alt=\\\"b\\\"> <a href=\\\"/ok\\\">c</a></p>\\n\"");
}

test "tagline:underscore exports Underscore, default and named" {
    const request = testRequest(
        \\import _, { groupBy, pick, template } from "tagline:underscore";
        \\export function handler() {
        \\  const readings = [{ id: "a", t: 21 }, { id: "b", t: 19 }, { id: "a", t: 23 }];
        \\  let timers;
        \\  try { _.delay(() => {}, 1); } catch (e) { timers = e.name; }
        \\  return {
        \\    version: _.VERSION,
        \\    grouped: _.mapObject(groupBy(readings, "id"), (rows) => _.pluck(rows, "t")),
        \\    max: _.chain(readings).pluck("t").max().value(),
        \\    picked: pick({ a: 1, b: 2, c: 3 }, "a", "c"),
        \\    text: template("<%- name %> has <%= n %> readings")({ name: "<a>", n: 3 }),
        \\    timers,
        \\  };
        \\}
    );
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "{\"version\":\"1.13.8\",\"grouped\":{\"a\":[21,23],\"b\":[19]},\"max\":23," ++
        "\"picked\":{\"a\":1,\"c\":3},\"text\":\"&lt;a&gt; has 3 readings\",\"timers\":\"ReferenceError\"}");
}

test "load failures: syntax, missing export, and foreign imports" {
    var syntax = invoke(testing.allocator, testRequest("export function handler( {"));
    try expectFailure(&syntax, .load_failed, "SyntaxError");
    var missing = invoke(testing.allocator, testRequest("export const other = 1;"));
    try expectFailure(&missing, .load_failed, "does not export");
    var foreign = invoke(testing.allocator, testRequest("import fs from 'fs'; export function handler() {}"));
    try expectFailure(&foreign, .load_failed, "only tagline: host modules and the function's own files");
    var relative = invoke(testing.allocator, testRequest("import x from './x.js'; export function handler() {}"));
    try expectFailure(&relative, .load_failed, "cannot import './x.js': not a file of this function");
}

test "a function of several files: imports between them, shared state, and their failures" {
    const files = [_]bundle_mod.File{
        .{ .path = "./main.js", .source =
        \\import { kv } from "tagline:data";
        \\import { total, count } from "./lib/sum.js";
        \\import * as again from "./lib/sum.js";
        \\export async function handler(event) {
        \\    return { total: total(event.n), count: count(), same: again.count() };
        \\}
        },
        .{ .path = "./lib/sum.js", .source =
        \\import { step } from "../../shared/step.js";
        \\let calls = 0;
        \\export const total = (n) => { calls += 1; let t = 0; for (let i = 1; i <= n; i++) t += step(i); return t; };
        \\export const count = () => calls;
        },
        .{ .path = "../shared/step.js", .source = "export const step = (i) => i * 2;" },
    };
    const blob = try bundle_mod.encode(testing.allocator, "./main.js", &files);
    defer testing.allocator.free(blob);
    var request = testRequest(blob);
    request.event_json = "{\"n\":4}";
    var ok = invoke(testing.allocator, request);
    try expectSuccess(&ok, "{\"total\":20,\"count\":1,\"same\":1}");

    // A file that is not in the bundle, and a syntax error in an imported file.
    const missing = try bundle_mod.encode(testing.allocator, "./main.js", &.{.{ .path = "./main.js", .source = "import './gone.js'; export function handler() {}" }});
    defer testing.allocator.free(missing);
    var gone = invoke(testing.allocator, testRequest(missing));
    try expectFailure(&gone, .load_failed, "cannot import './gone.js': not a file of this function");
    const broken = try bundle_mod.encode(testing.allocator, "./main.js", &.{
        .{ .path = "./main.js", .source = "import './bad.js'; export function handler() {}" },
        .{ .path = "./bad.js", .source = "export const = ;" },
    });
    defer testing.allocator.free(broken);
    var bad = invoke(testing.allocator, testRequest(broken));
    try expectFailure(&bad, .load_failed, "SyntaxError");
    var malformed = invoke(testing.allocator, testRequest(bundle_mod.magic ++ "{}"));
    try expectFailure(&malformed, .load_failed, "the bundle is malformed");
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

test "tagline:log keeps fields, merges child fields and drops lines below the level" {
    var captured = CapturedLog{};
    defer captured.deinit();
    var request = testRequest(
        \\import { log, info, debug } from "tagline:log";
        \\export function handler() {
        \\  log.info("paid", { orderId: "o-1", amount: 5 });
        \\  const order = log.child({ orderId: "o-2" });
        \\  order.child({ step: "ship" }).warn("late", 2, { orderId: "o-3" });
        \\  info({ only: "an object" });
        \\  log.info("not fields", [1, 2]);
        \\  log.error("dated", new Date(0));
        \\  const big = {}; big.self = big;
        \\  log.info("cycle", big);
        \\  log.info("huge", { text: "x".repeat(5000) });
        \\  debug("hidden", { a: 1 });
        \\  console.debug("hidden too");
        \\  console.log("console", { kept: "in the message" });
        \\  let threw = false;
        \\  try { log.child([1]); } catch (e) { threw = e instanceof TypeError; }
        \\  return threw;
        \\}
    );
    request.log = captured.sink();
    request.limits.min_log_level = 1;
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "true");
    try testing.expectEqualStrings(
        \\info:paid {"orderId":"o-1","amount":5}
        \\warn:late 2 {"orderId":"o-3","step":"ship"}
        \\info:{"only":"an object"}
        \\info:not fields [1,2]
        \\error:dated "1970-01-01T00:00:00.000Z"
        \\info:cycle {"fields":"[unserializable]"}
        \\info:huge {"fields":"[too large]"}
        \\info:console {"kept":"in the message"}
        \\
    , captured.lines.items);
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

test "host calls are counted and timed by kind" {
    var fixture = try TestStore.open();
    defer fixture.close();
    var outcome = invoke(testing.allocator, dataRequest(&fixture.store,
        \\import { kv } from "tagline:data";
        \\import { hashPassword } from "tagline:crypto";
        \\export async function handler() {
        \\  await kv.put("a", 1);
        \\  await kv.get("missing-is-still-a-call");
        \\  hashPassword("pw");
        \\  return 1;
        \\}
    ));
    const calls = outcome.host_calls;
    const duration_ns = outcome.duration_ns;
    try expectSuccess(&outcome, "1");
    try testing.expectEqual(@as(u32, 2), calls.calls[@backingInt(host_mod.CallKind.kv)]);
    try testing.expectEqual(@as(u32, 1), calls.calls[@backingInt(host_mod.CallKind.passwords)]);
    try testing.expectEqual(@as(u32, 0), calls.calls[@backingInt(host_mod.CallKind.documents)]);
    try testing.expectEqual(@as(u64, 3), calls.totalCalls());
    // Argon2 takes milliseconds, so the password time is not zero.
    try testing.expect(calls.ns[@backingInt(host_mod.CallKind.passwords)] > 0);
    try testing.expect(calls.totalNs() <= duration_ns);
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

const TestWorkflows = struct {
    fn exists(_: ?*anyopaque, tenant: []const u8, name: []const u8) error{Storage}!bool {
        return std.mem.eql(u8, tenant, "acme") and (std.mem.eql(u8, name, "orders") or std.mem.eql(u8, name, "refunds"));
    }
};

test "tagline:workflow starts granted runs, in a transaction only if it commits" {
    var fixture = try TestStore.open();
    defer fixture.close();
    var request = dataRequest(&fixture.store,
        \\import { start } from "tagline:workflow";
        \\import { transaction } from "tagline:data";
        \\const code = (f) => { try { f(); return "ok"; } catch (e) { return e.code || e.name; } };
        \\export function handler() {
        \\  const generated = start("orders", { sku: "x1" });
        \\  const given = start("orders", undefined, { runId: "order-7" });
        \\  transaction(() => { start("orders", { n: 1 }, { runId: "kept" }); });
        \\  try { transaction(() => { start("orders", { n: 2 }, { runId: "dropped" }); throw new Error("no"); }); } catch (e) {}
        \\  return {
        \\    generated: generated.length, given,
        \\    errors: [
        \\      code(() => start("refunds", {})),
        \\      code(() => start("missing", {})),
        \\      code(() => start("orders", {}, { runId: "bad id" })),
        \\      code(() => start("orders", {}, { runId: "" })),
        \\      code(() => start("orders", "x".repeat(300000))),
        \\      code(() => start("", {})),
        \\    ],
        \\  };
        \\}
    );
    request.grants.workflows = &.{ "orders", "missing" };
    request.workflows = .{ .exists = TestWorkflows.exists };
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "{\"generated\":32,\"given\":\"order-7\",\"errors\":[\"permission-denied\",\"not-found\",\"invalid-argument\",\"TypeError\",\"invalid-argument\",\"TypeError\"]}");
    try testing.expectEqual(@as(i64, 3), try fixture.outboxCount());

    const connection = try fixture.store.connection();
    const statement = try connection.prepare("SELECT destination, event_type, aggregate_id, payload FROM outbox WHERE aggregate_id = 'order-7' OR aggregate_id = 'kept' ORDER BY aggregate_id;");
    defer statement.deinit();
    try testing.expect(try statement.next());
    try testing.expectEqualStrings("workflow:orders", statement.readText(0).?);
    try testing.expectEqualStrings("workflow.start", statement.readText(1).?);
    try testing.expectEqualStrings("{\"start\":{\"runId\":\"kept\",\"input\":{\"n\":1}}}", statement.readBlob(3).?);
    try testing.expect(try statement.next());
    try testing.expectEqualStrings("{\"start\":{\"runId\":\"order-7\",\"input\":{}}}", statement.readBlob(3).?);

    // Without a workflow source (as in `tagline-fn run`), start is unavailable.
    var bare = dataRequest(&fixture.store,
        \\import { start } from "tagline:workflow";
        \\export function handler() { try { start("orders", {}); } catch (e) { return e.code; } }
    );
    bare.grants.workflows = &.{"orders"};
    var unavailable = invoke(testing.allocator, bare);
    try expectSuccess(&unavailable, "\"unavailable\"");
}

test "stream events are checked when they are published" {
    var fixture = try TestStore.open();
    defer fixture.close();
    var request = dataRequest(&fixture.store,
        \\import { publish } from "tagline:events";
        \\export function handler() {
        \\  publish("stream:metrics", "point", { t: 1, v: 2 });
        \\  publish("stream:metrics", "message", "plain text");
        \\  const errors = [];
        \\  for (const [type, payload] of [["bad type", 1], ["_gap", 1], ["point", new Uint8Array([0xff])], ["point", "x".repeat(70000)]]) {
        \\    try { publish("stream:metrics", type, payload); } catch (e) { errors.push(e.name); }
        \\  }
        \\  try { publish("stream:Bad", "point", 1); } catch (e) { errors.push(e.name); }
        \\  return errors;
        \\}
    );
    request.grants.publish = &.{ "stream:metrics", "stream:Bad" };
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "[\"TypeError\",\"TypeError\",\"TypeError\",\"RangeError\",\"TypeError\"]");
    try testing.expectEqual(@as(i64, 2), try fixture.outboxCount());
}

test "reserved destinations are refused even with a grant" {
    var fixture = try TestStore.open();
    defer fixture.close();
    var request = dataRequest(&fixture.store,
        \\import { publish } from "tagline:events";
        \\export function handler() {
        \\  const errors = [];
        \\  for (const d of ["links:on-delete", "workflow:orders"]) {
        \\    try { publish(d, "on-delete", { collection: "users", id: "u1", seq: 1, part: 1 }); } catch (e) { errors.push(e.name + ": " + e.message); }
        \\  }
        \\  return errors;
        \\}
    );
    // A grant stored before the prefixes were reserved.
    request.grants.publish = &.{ "links:on-delete", "workflow:orders" };
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "[\"TypeError: destination is not valid, or is reserved (workflow:, links:)\",\"TypeError: destination is not valid, or is reserved (workflow:, links:)\"]");
    try testing.expectEqual(@as(i64, 0), try fixture.outboxCount());
}

fn documentRequest(store: *kvstore.Store, source: []const u8) Request {
    var request = dataRequest(store, source);
    request.grants.documents = &.{
        .{ .collection = "devices", .read = true, .write = true },
        .{ .collection = "audit", .read = true },
    };
    return request;
}

test "db: create, get, merge update, set with versions, query, delete" {
    var fixture = try TestStore.open();
    defer fixture.close();
    var outcome = invoke(testing.allocator, documentRequest(&fixture.store,
        \\import { db } from "tagline:data";
        \\export async function handler() {
        \\  const created = await db.create("devices", "d1", { name: "probe", temp: 20 });
        \\  await db.create("devices", "d2", { name: "gate", temp: 31 });
        \\  const updated = await db.update("devices", "d1", { temp: 25, extra: null }, { version: 1 });
        \\  const doc = await db.get("devices", "d1");
        \\  const missing = await db.get("devices", "nope");
        \\  let conflict;
        \\  try { await db.set("devices", "d1", { name: "x" }, 1); } catch (e) { conflict = e.code; }
        \\  let exists;
        \\  try { await db.create("devices", "d1", {}); } catch (e) { exists = e.code; }
        \\  const hot = await db.query("devices", { where: [["temp", ">", 24]], orderBy: ["temp", "desc"] });
        \\  const first = await db.query("devices", { orderBy: "name", limit: 1 });
        \\  const second = await db.query("devices", { orderBy: "name", limit: 1, cursor: first.cursor });
        \\  const deleted = await db.delete("devices", "d2", { version: 1 });
        \\  const again = await db.delete("devices", "d2");
        \\  return {
        \\    created, updated, data: doc.data, version: doc.version, hasTimes: doc.createdAtMs > 0,
        \\    missing, conflict, exists, hot: hot.docs.map((d) => d.id), pages: [first.docs[0].id, second.docs[0].id, second.cursor],
        \\    deleted, again,
        \\  };
        \\}
    ));
    try expectSuccess(&outcome, "{\"created\":{\"version\":1},\"updated\":{\"version\":2},\"data\":{\"name\":\"probe\",\"temp\":25},\"version\":2,\"hasTimes\":true," ++
        "\"missing\":null,\"conflict\":\"conflict\",\"exists\":\"already-exists\",\"hot\":[\"d2\",\"d1\"],\"pages\":[\"d2\",\"d1\",null]," ++
        "\"deleted\":true,\"again\":false}");
}

test "db.getMany: a batch by id in one host call, in order, with grants and inside a transaction" {
    var fixture = try TestStore.open();
    defer fixture.close();
    const request = documentRequest(&fixture.store,
        \\import { db, transaction } from "tagline:data";
        \\export async function handler() {
        \\  await db.create("devices", "d1", { n: 1 });
        \\  await db.create("devices", "d2", { n: 2 });
        \\  const many = await db.getMany("devices", ["d2", "nope", "d1", "d2"]);
        \\  const empty = await db.getMany("devices", []);
        \\  const errors = [];
        \\  for (const f of [
        \\    () => db.getMany("secrets", ["s"]),
        \\    () => db.getMany("devices", "d1"),
        \\    () => db.getMany("devices", [1]),
        \\    () => db.getMany("devices", ["a/b"]),
        \\    () => db.getMany("devices", Array.from({ length: 101 }, (_, i) => "d" + i)),
        \\  ]) {
        \\    try { await f(); errors.push("allowed"); } catch (e) { errors.push(e.code ?? e.name); }
        \\  }
        \\  const inTx = transaction((tx) => {
        \\    tx.db.create("devices", "d3", { n: 3 });
        \\    return tx.db.getMany("devices", ["d3", "d1"]).map((d) => d.data.n);
        \\  });
        \\  return { ids: many.map((d) => d && d.id), n: many[0].data.n, version: many[0].version, empty, errors, inTx };
        \\}
    );
    var outcome = invoke(testing.allocator, request);
    const document_calls = outcome.host_calls.calls[@backingInt(host_mod.CallKind.documents)];
    try expectSuccess(&outcome, "{\"ids\":[\"d2\",null,\"d1\",\"d2\"],\"n\":2,\"version\":1,\"empty\":[]," ++
        "\"errors\":[\"permission-denied\",\"TypeError\",\"invalid-argument\",\"invalid-argument\",\"resource-exhausted\"],\"inTx\":[3,1]}");
    // Each getMany is one host call: two creates, six getMany calls that
    // reach the host (a string for ids is refused before), and two in the
    // transaction.
    try testing.expectEqual(@as(u32, 10), document_calls);
}

test "db include: references beside the result, one host call, the read grant on every included collection" {
    var fixture = try TestStore.open();
    defer fixture.close();
    var request = documentRequest(&fixture.store,
        \\import { db, transaction } from "tagline:data";
        \\export async function handler() {
        \\  const include = [{ field: "auditId", from: "audit" }, { field: "auditIds", from: "audit" }];
        \\  const page = await db.query("devices", { orderBy: "n", include });
        \\  const one = await db.get("devices", "d1", { include });
        \\  const plain = await db.get("devices", "d1");
        \\  const errors = [];
        \\  for (const f of [
        \\    () => db.query("devices", { include: [{ field: "auditId", from: "secrets" }] }),
        \\    () => db.get("devices", "d1", { include: [{ field: "auditId", from: "secrets" }] }),
        \\    () => db.get("devices", "d1", { include: [{ field: "auditId" }] }),
        \\    () => db.get("devices", "d1", { include: "auditId" }),
        \\  ]) {
        \\    try { await f(); errors.push("allowed"); } catch (e) { errors.push(e.code); }
        \\  }
        \\  const inTx = transaction((tx) => Object.keys(tx.db.get("devices", "d2", { include }).included.audit));
        \\  return {
        \\    docs: page.docs.map((d) => d.id), included: Object.keys(page.included.audit),
        \\    a1: page.included.audit.a1.data, stored: page.docs[0].data,
        \\    one: [one.id, Object.keys(one.included.audit)], plain: "included" in plain, errors, inTx,
        \\  };
        \\}
    );
    request.grants.documents = &.{
        .{ .collection = "devices", .read = true, .write = true },
        .{ .collection = "audit", .read = true },
    };
    _ = try documents.write(&fixture.store, .{ .create = .{ .collection = "audit", .id = "a1", .data = "{\"by\":\"ann\"}" } }, .{});
    _ = try documents.write(&fixture.store, .{ .create = .{ .collection = "audit", .id = "a2", .data = "{}" } }, .{});
    _ = try documents.write(&fixture.store, .{ .create = .{ .collection = "devices", .id = "d1", .data = "{\"n\":1,\"auditId\":\"a1\",\"auditIds\":[\"a2\",\"gone\"]}" } }, .{});
    _ = try documents.write(&fixture.store, .{ .create = .{ .collection = "devices", .id = "d2", .data = "{\"n\":2,\"auditId\":\"a1\"}" } }, .{});
    var outcome = invoke(testing.allocator, request);
    const document_calls = outcome.host_calls.calls[@backingInt(host_mod.CallKind.documents)];
    try expectSuccess(&outcome, "{\"docs\":[\"d1\",\"d2\"],\"included\":[\"a1\",\"a2\"],\"a1\":{\"by\":\"ann\"}," ++
        "\"stored\":{\"n\":1,\"auditId\":\"a1\",\"auditIds\":[\"a2\",\"gone\"]},\"one\":[\"d1\",[\"a1\",\"a2\"]],\"plain\":false," ++
        "\"errors\":[\"permission-denied\",\"permission-denied\",\"invalid-argument\",\"invalid-argument\"]," ++
        "\"inTx\":[\"a1\"]}");
    // query, get, get, four refused calls that reach the host, and the one
    // in the transaction: each one host call.
    try testing.expectEqual(@as(u32, 8), document_calls);
}

test "db links: a restricted delete fails with failed-precondition; an include without from follows the link" {
    var fixture = try TestStore.open();
    defer fixture.close();
    _ = try documents.write(&fixture.store, .{ .create = .{ .collection = "audit", .id = "a1", .data = "{}" } }, .{});
    _ = try documents.write(&fixture.store, .{ .create = .{ .collection = "devices", .id = "d1", .data = "{\"auditId\":\"a1\",\"ownerId\":\"d2\"}" } }, .{});
    _ = try documents.write(&fixture.store, .{ .create = .{ .collection = "devices", .id = "d2", .data = "{}" } }, .{});
    {
        var tx = try fixture.store.beginTransaction();
        try documents.ensureLink(&tx, "devices", "auditId", "audit", .ignore, .{});
        try documents.ensureLink(&tx, "devices", "ownerId", "devices", .restrict, .{});
        try tx.commit();
    }
    var outcome = invoke(testing.allocator, documentRequest(&fixture.store,
        \\import { db, transaction } from "tagline:data";
        \\export async function handler() {
        \\  let refused;
        \\  try { await db.delete("devices", "d2"); } catch (e) { refused = e.code; }
        \\  const linked = await db.get("devices", "d1", { include: [{ field: "auditId" }] });
        \\  let unknown;
        \\  try { await db.query("devices", { include: [{ field: "nothing" }] }); } catch (e) { unknown = e.code; }
        \\  // Refused inside a transaction, which goes on.
        \\  const inTx = transaction((tx) => {
        \\    let code;
        \\    try { tx.db.delete("devices", "d2"); } catch (e) { code = e.code; }
        \\    tx.db.update("devices", "d1", { ownerId: null });
        \\    return [code, tx.db.delete("devices", "d2")];
        \\  });
        \\  return { refused, included: Object.keys(linked.included.audit), unknown, inTx };
        \\}
    ));
    try expectSuccess(&outcome, "{\"refused\":\"failed-precondition\",\"included\":[\"a1\"],\"unknown\":\"invalid-argument\",\"inTx\":[\"failed-precondition\",true]}");
}

test "db links: a delete whose nullify or cascade work this host cannot queue fails with failed-precondition" {
    var fixture = try TestStore.open();
    defer fixture.close();
    _ = try documents.write(&fixture.store, .{ .create = .{ .collection = "devices", .id = "d1", .data = "{}" } }, .{});
    _ = try documents.write(&fixture.store, .{ .create = .{ .collection = "readings", .id = "r1", .data = "{\"deviceId\":\"d1\"}" } }, .{});
    {
        var tx = try fixture.store.beginTransaction();
        try documents.ensureLink(&tx, "readings", "deviceId", "devices", .cascade, .{});
        try tx.commit();
    }
    var outcome = invoke(testing.allocator, documentRequest(&fixture.store,
        \\import { db } from "tagline:data";
        \\export async function handler() {
        \\  try { await db.delete("devices", "d1"); return "deleted"; } catch (e) { return [e.code, (await db.get("devices", "d1")).id]; }
        \\}
    ));
    try expectSuccess(&outcome, "[\"failed-precondition\",\"d1\"]");
}

test "db: collection grants, transactions with tx.db, and the change feed" {
    var fixture = try TestStore.open();
    defer fixture.close();
    var outcome = invoke(testing.allocator, documentRequest(&fixture.store,
        \\import { db, transaction } from "tagline:data";
        \\export async function handler() {
        \\  const denied = [];
        \\  for (const f of [() => db.create("audit", "a", {}), () => db.get("secrets", "s"), () => db.create("devices", "x", [1])]) {
        \\    try { await f(); denied.push("allowed"); } catch (e) { denied.push(e.code); }
        \\  }
        \\  transaction((tx) => {
        \\    tx.db.create("devices", "d1", { n: 1 });
        \\    tx.put("count", 1);
        \\  });
        \\  let rolledBack;
        \\  try {
        \\    transaction((tx) => { tx.db.update("devices", "d1", { n: 2 }); throw new Error("abort"); });
        \\  } catch (e) { rolledBack = e.message; }
        \\  let pending;
        \\  transaction(() => { pending = db.create("devices", "d9", {}); });
        \\  let outside;
        \\  try { await pending; } catch (e) { outside = e.message; }
        \\  const inTx = transaction((tx) => tx.db.get("devices", "d1").data.n);
        \\  return { denied, rolledBack, outside, inTx, n: (await db.get("devices", "d1")).data.n, d9: await db.get("devices", "d9") };
        \\}
    ));
    try expectSuccess(&outcome, "{\"denied\":[\"permission-denied\",\"permission-denied\",\"invalid-argument\"],\"rolledBack\":\"abort\"," ++
        "\"outside\":\"a transaction is active; use the tx object inside transaction()\",\"inTx\":1,\"n\":1,\"d9\":null}");
    var page = try documents.changesSince(&fixture.store, testing.allocator, 0, 10);
    defer page.deinit();
    try testing.expectEqual(@as(usize, 1), page.changes.len);
    try testing.expectEqual(documents.ChangeOp.create, page.changes[0].op);
}

test "tagline:redux: store, combined reducers, middleware, slices and machines" {
    const request = testRequest(
        \\import { createStore, combineReducers, applyMiddleware, thunk, createSlice, createAction, createReducer, createMachine, isAnyOf } from "tagline:redux";
        \\const counter = createSlice({ name: "counter", initialState: { n: 0 }, reducers: {
        \\  add(state, action) { state.n += action.payload; },
        \\  reset: () => ({ n: 0 }),
        \\  named: { reducer(state, action) { state.by = action.payload; }, prepare: (who) => ({ payload: who.toUpperCase() }) },
        \\} });
        \\const ping = createAction("ping");
        \\const pings = createReducer(0, (b) => b.addCase(ping, (n) => n + 1).addMatcher(isAnyOf(counter.actions.reset), () => -1));
        \\const machine = createMachine({ initial: "draft", context: { items: 0 }, states: {
        \\  draft: { on: { add: { update: (ctx) => { ctx.items += 1; } }, submit: [{ target: "submitted", guard: (ctx) => ctx.items > 0 }] } },
        \\  submitted: { on: { pay: "paid" } },
        \\  paid: { final: true },
        \\} });
        \\export function handler() {
        \\  const seen = [];
        \\  const logger = (api) => (next) => (action) => { seen.push(action.type ?? "thunk"); return next(action); };
        \\  const store = createStore(combineReducers({ counter: counter.reducer, pings }), applyMiddleware(thunk, logger));
        \\  let calls = 0;
        \\  store.subscribe(() => calls++);
        \\  store.dispatch(counter.actions.add(5));
        \\  store.dispatch((dispatch, getState) => { if (getState().counter.n === 5) dispatch(ping()); });
        \\  store.dispatch(counter.actions.named("ada"));
        \\  const before = store.getState();
        \\  store.dispatch({ type: "unrelated" });
        \\  const same = store.getState() === before;
        \\  store.dispatch(counter.actions.reset());
        \\  let s = machine(undefined, { type: "@@init" });
        \\  const codes = [];
        \\  try { machine(s, { type: "submit" }); } catch (e) { codes.push(e.code, e.status); }
        \\  s = machine(s, { type: "add" });
        \\  s = machine(s, { type: "submit" });
        \\  try { machine(s, { type: "add" }); } catch (e) { codes.push(e.code); }
        \\  s = machine(s, { type: "pay" });
        \\  return { state: store.getState(), before, same, calls, seen, machine: s, done: machine.done(s), can: machine.can({ value: "draft" }, "submit"), codes, type: counter.actions.add.type };
        \\}
    );
    var outcome = invoke(testing.allocator, request);
    try expectSuccess(&outcome, "{\"state\":{\"counter\":{\"n\":0},\"pings\":-1},\"before\":{\"counter\":{\"n\":5,\"by\":\"ADA\"},\"pings\":1},\"same\":true,\"calls\":5," ++
        "\"seen\":[\"counter/add\",\"ping\",\"counter/named\",\"unrelated\",\"counter/reset\"]," ++
        "\"machine\":{\"value\":\"paid\",\"context\":{\"items\":1}},\"done\":true,\"can\":true," ++
        "\"codes\":[\"guard-rejected\",409,\"invalid-transition\"],\"type\":\"counter/add\"}");
}

test "tagline:redux: entity stores keep state across invocations and refuse atomically" {
    var fixture = try TestStore.open();
    defer fixture.close();
    const source =
        \\import { createMachine, createEntityStore } from "tagline:redux";
        \\const order = createMachine({ initial: "draft", context: { items: [] }, states: {
        \\  draft: { on: { "order/add": { update: (ctx, a) => { ctx.items.push(a.payload); } }, "order/submit": "submitted" } },
        \\  submitted: { on: { "order/pay": "paid" } },
        \\  paid: { final: true },
        \\} });
        \\const orders = createEntityStore({ reducer: order, collection: "orders", publish: "alerts" });
        \\const carts = createEntityStore({ reducer: (n = 0, a) => a.type === "inc" ? n + 1 : n, kvPrefix: "cart/" });
        \\async function code(p) { try { await p; return "ok"; } catch (e) { return e.code; } }
        \\export async function handler(event) {
        \\  if (event.step === 1) {
        \\    const a = await orders.dispatch("o1", [{ type: "order/add", payload: "x" }, { type: "order/add", payload: "y" }]);
        \\    const b = await orders.dispatch("o1", { type: "unknown" });
        \\    const c = await carts.dispatch("c1", [{ type: "inc" }, { type: "inc" }]);
        \\    return [a.version, a.created, a.state.context.items, b.changed, c.state, c.version];
        \\  }
        \\  const refused = await code(orders.dispatch("o1", [{ type: "order/submit" }, { type: "order/submit" }]));
        \\  const after = await orders.load("o1");
        \\  const conflict = await code(orders.dispatch("o1", { type: "order/submit" }, { expectedVersion: 99 }));
        \\  const done = await orders.dispatch("o1", [{ type: "order/submit" }, { type: "order/pay" }], { expectedVersion: after.version });
        \\  return [refused, after.state.value, conflict, done.state.value, done.version, await carts.get("c1"), await orders.get("new"), await carts.remove("c1"), await carts.get("c1")];
        \\}
    ;
    var request = dataRequest(&fixture.store, source);
    request.grants.documents = &.{.{ .collection = "orders", .read = true, .write = true }};
    request.event_json = "{\"step\":1}";
    var first = invoke(testing.allocator, request);
    try expectSuccess(&first, "[1,true,[\"x\",\"y\"],false,2,1]");
    // One event per action that changed the state.
    try testing.expectEqual(@as(i64, 2), try fixture.outboxCount());

    request.event_json = "{\"step\":2}";
    var second = invoke(testing.allocator, request);
    try expectSuccess(&second, "[\"invalid-transition\",\"draft\",\"conflict\",\"paid\",2,2,{\"value\":\"draft\",\"context\":{\"items\":[]}},true,0]");
    try testing.expectEqual(@as(i64, 4), try fixture.outboxCount());
}

test "a function's modules are compiled once, and behave the same from the cache" {
    var cache = module_cache_mod.ModuleCache.init(testing.allocator, 1024 * 1024);
    defer cache.deinit();
    const files = [_]bundle_mod.File{
        .{ .path = "./app.js", .source =
        \\import { log } from "tagline:log";
        \\import { count, fail } from "./lib/count.js";
        \\export async function handler(event) {
        \\  if (event === "fail") fail();
        \\  const { late } = await import("./lib/late.js");
        \\  return [count(), count(), late, typeof log, handler.toString().slice(0, 14)];
        \\}
        },
        .{ .path = "./lib/count.js", .source =
        \\import { step } from "./step.js";
        \\import { handler } from "../app.js";
        \\export const back = () => handler;
        \\let total = 0;
        \\export const count = () => (total += step);
        \\export function fail() {
        \\  throw new Error("boom");
        \\}
        },
        .{ .path = "./lib/step.js", .source = "import { back } from \"./count.js\"; export const step = 2; export const again = () => back();" },
        .{ .path = "./lib/late.js", .source = "export const late = import.meta.url ?? \"late\";" },
    };
    const source = try bundle_mod.encode(testing.allocator, "./app.js", &files);
    defer testing.allocator.free(source);
    var request = Request{
        .source = source,
        .context = .{ .invocation_id = "i", .function_name = "app", .tenant = "acme", .trigger = "test" },
        .module_cache = &cache,
    };
    // State does not leak from one invocation to the next: both count from 0.
    var bodies: [2]Outcome = undefined;
    for (&bodies) |*body| {
        body.* = invoke(testing.allocator, request);
        try testing.expect(body.failure == null);
    }
    defer for (&bodies) |*body| body.deinit();
    try testing.expect(std.mem.startsWith(u8, bodies[0].body, "[2,4,"));
    try testing.expectEqualStrings(bodies[0].body, bodies[1].body);
    try testing.expectEqual(@as(u64, 1), cache.hits.load(.monotonic));

    // The stack still names files and lines.
    request.event_json = "\"fail\"";
    var failed = invoke(testing.allocator, request);
    defer failed.deinit();
    try testing.expectEqual(FailureKind.exception, failed.failure.?);
    try testing.expect(std.mem.indexOf(u8, failed.body, "./lib/count.js:7:") != null);
    try testing.expectEqual(@as(u64, 2), cache.hits.load(.monotonic));

    // Out of memory at any point of loading is an error like any other.
    request.event_json = "null";
    var succeeded = false;
    var limit: usize = 64 * 1024;
    while (!succeeded) : (limit += 4 * 1024) {
        request.limits.memory_bytes = limit;
        var outcome = invoke(testing.allocator, request);
        defer outcome.deinit();
        succeeded = outcome.failure == null;
        try testing.expect(limit < 4 * 1024 * 1024);
    }
    request.limits = .{};

    // A function that does not compile leaves nothing behind.
    request.source = "export const = 1;";
    for (0..2) |_| {
        var broken = invoke(testing.allocator, request);
        defer broken.deinit();
        try testing.expectEqual(FailureKind.load_failed, broken.failure.?);
    }
    try testing.expectEqual(@as(usize, 1), cache.entries.items.len);
}
