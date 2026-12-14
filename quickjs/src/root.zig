//! Reusable QuickJS-ng FFI primitives for Zig host adapters.
//!
//! This module deliberately has no SQLite or kvstore dependency. Policy and
//! storage adapters should import `c_api` and these small value helpers rather
//! than translating QuickJS headers independently.

const std = @import("std");
const qjs = @import("quickjs_c");

/// The one translated QuickJS API shared by all host-side adapters.
pub const c_api = qjs;
/// The engine's debugger API (ADR-0013).
pub const debug = @import("debug.zig");

/// Owns a QuickJS runtime and its default context.
///
/// Storage adapters may also accept a context owned by a larger host, but
/// this small owner is the reusable lifecycle boundary for hosts that want
/// the standalone module to establish and tear down the engine. `deinit` is
/// idempotent and releases the context before the runtime.
///
/// Every runtime is bounded by `Limits`. Scripts are untrusted: a script that
/// exceeds the memory limit or the stack limit gets a JavaScript exception,
/// and one that exceeds its CPU budget is interrupted with an uncatchable
/// error. The runtime stays usable afterwards.
pub const OwnedRuntime = struct {
    runtime_ptr: ?*qjs.JSRuntime,
    ctx_ptr: ?*qjs.JSContext,
    budget: ?*CpuBudget,

    pub const Error = error{OutOfMemory};

    pub const Limits = struct {
        /// Upper bound on memory QuickJS allocates for this runtime.
        memory_bytes: usize = 32 * 1024 * 1024,
        /// Upper bound on native stack used by JavaScript calls, measured
        /// from the stack top recorded at init or by `updateStackTop`.
        /// QuickJS's own default; about 900 nested calls with the
        /// optimized engine build.
        stack_bytes: usize = 1024 * 1024,
        /// CPU time one execution may use, measured with the calling
        /// thread's CPU clock. `null` disables the budget.
        cpu_time_ns: ?u64 = 100 * std.time.ns_per_ms,
    };

    /// Which limit stopped the last interrupted execution.
    pub const Interrupt = enum { none, cpu_time, deadline };

    /// Lives in QuickJS-owned memory so its address stays stable while the
    /// `OwnedRuntime` value is moved.
    const CpuBudget = struct {
        limit_ns: ?u64,
        deadline_ns: u64 = std.math.maxInt(u64),
        /// Absolute `monotonicNs` time after which every execution is
        /// interrupted, independent of the CPU budget.
        wall_deadline_ns: u64 = std.math.maxInt(u64),
        tripped: Interrupt = .none,
    };

    /// A runtime with the default `Limits`.
    pub fn init() Error!OwnedRuntime {
        return initWithLimits(.{});
    }

    pub fn initWithLimits(limits: Limits) Error!OwnedRuntime {
        const rt = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
        errdefer qjs.JS_FreeRuntime(rt);
        // Allocate the budget before the memory limit applies.
        const raw = qjs.js_malloc_rt(rt, @sizeOf(CpuBudget)) orelse return error.OutOfMemory;
        errdefer qjs.js_free_rt(rt, raw);
        const budget: *CpuBudget = @ptrCast(@alignCast(raw));
        budget.* = .{ .limit_ns = limits.cpu_time_ns };
        qjs.JS_SetInterruptHandler(rt, &interruptHandler, budget);
        qjs.JS_SetMaxStackSize(rt, limits.stack_bytes);
        qjs.JS_SetMemoryLimit(rt, limits.memory_bytes);
        const ctx = qjs.JS_NewContext(rt) orelse return error.OutOfMemory;
        return .{ .runtime_ptr = rt, .ctx_ptr = ctx, .budget = budget };
    }

    pub fn context(self: *const OwnedRuntime) *qjs.JSContext {
        return self.ctx_ptr.?;
    }

    pub fn runtime(self: *const OwnedRuntime) *qjs.JSRuntime {
        return self.runtime_ptr.?;
    }

    /// Start a fresh CPU budget for the next execution. `eval` and
    /// `executePendingJobs` call this themselves; a host that calls QuickJS
    /// directly (for example `JS_Call`) must call it first.
    pub fn armCpuBudget(self: *const OwnedRuntime) void {
        const budget = self.budget.?;
        const limit = budget.limit_ns orelse return;
        budget.deadline_ns = std.math.add(u64, threadCpuNs(), limit) catch std.math.maxInt(u64);
    }

    /// Leave `ns` of thread CPU time out of the current budget: for native
    /// work, such as password hashing, that a script cannot drive in a loop
    /// faster than the wall-clock deadline allows.
    pub fn excludeCpu(self: *const OwnedRuntime, ns: u64) void {
        const budget = self.budget.?;
        if (budget.limit_ns == null) return;
        budget.deadline_ns = std.math.add(u64, budget.deadline_ns, ns) catch std.math.maxInt(u64);
    }

    /// Interrupt any execution that runs past `deadline_ns`, an absolute
    /// `monotonicNs` time; `null` clears it. Unlike the CPU budget, the
    /// deadline is not re-armed per execution: it bounds the whole
    /// invocation, including time spent between executions.
    pub fn setDeadline(self: *const OwnedRuntime, deadline_ns: ?u64) void {
        self.budget.?.wall_deadline_ns = deadline_ns orelse std.math.maxInt(u64);
    }

    /// The limit that interrupted the most recent interrupted execution, or
    /// `.none`. Cleared by `clearInterrupt`.
    pub fn lastInterrupt(self: *const OwnedRuntime) Interrupt {
        return self.budget.?.tripped;
    }

    pub fn clearInterrupt(self: *const OwnedRuntime) void {
        self.budget.?.tripped = .none;
    }

    /// Whether the wall-clock deadline has passed.
    pub fn deadlineExpired(self: *const OwnedRuntime) bool {
        return monotonicNs() >= self.budget.?.wall_deadline_ns;
    }

    /// Record the current native stack position as the top for the stack
    /// limit. Call it before running JavaScript on a thread other than the
    /// one that created the runtime.
    pub fn updateStackTop(self: *const OwnedRuntime) void {
        qjs.JS_UpdateStackTop(self.runtime());
    }

    /// Evaluate global code under a fresh CPU budget. The caller owns the
    /// returned value, which may be an exception.
    pub fn eval(self: *const OwnedRuntime, source: []const u8, filename: [:0]const u8) qjs.JSValue {
        self.armCpuBudget();
        return qjs.JS_Eval(self.context(), source.ptr, source.len, filename.ptr, qjs.JS_EVAL_TYPE_GLOBAL);
    }

    pub fn runGC(self: *const OwnedRuntime) void {
        qjs.JS_RunGC(self.runtime());
    }

    /// Run one pending job under a fresh CPU budget.
    pub fn executePendingJobs(self: *const OwnedRuntime) bool {
        self.armCpuBudget();
        var job_ctx: ?*qjs.JSContext = null;
        return qjs.JS_ExecutePendingJob(self.runtime(), &job_ctx) > 0;
    }

    pub fn deinit(self: *OwnedRuntime) void {
        if (self.ctx_ptr) |ctx| {
            qjs.JS_FreeContext(ctx);
            self.ctx_ptr = null;
        }
        if (self.runtime_ptr) |rt| {
            if (self.budget) |budget| {
                qjs.JS_SetInterruptHandler(rt, null, null);
                qjs.js_free_rt(rt, budget);
                self.budget = null;
            }
            qjs.JS_FreeRuntime(rt);
            self.runtime_ptr = null;
        }
    }

    fn interruptHandler(_: ?*qjs.JSContext, opaque_ptr: ?*anyopaque) callconv(.c) c_int {
        const budget: *CpuBudget = @ptrCast(@alignCast(opaque_ptr orelse return 0));
        if (budget.wall_deadline_ns != std.math.maxInt(u64) and monotonicNs() >= budget.wall_deadline_ns) {
            budget.tripped = .deadline;
            return 1;
        }
        if (budget.limit_ns == null) return 0;
        if (threadCpuNs() < budget.deadline_ns) return 0;
        budget.tripped = .cpu_time;
        return 1;
    }
};

/// Monotonic wall-clock time in nanoseconds, the clock `setDeadline` uses.
/// Returns maxInt on clock failure so deadlines fail closed.
pub fn monotonicNs() u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts) != 0) return std.math.maxInt(u64);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// CPU time consumed by the calling thread, in nanoseconds.
pub fn threadCpuNs() u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.THREAD_CPUTIME_ID, &ts) != 0) return std.math.maxInt(u64);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Keeps a QuickJS value rooted until the owner explicitly releases it.
/// The value is tied to its context and is intentionally not copyable by API.
pub const RootedValue = struct {
    ctx: *qjs.JSContext,
    value: qjs.JSValue,
    released: bool = false,

    pub fn init(ctx: *qjs.JSContext, value: qjs.JSValueConst) RootedValue {
        return .{ .ctx = ctx, .value = qjs.JS_DupValue(ctx, value) };
    }

    pub fn get(self: *const RootedValue) qjs.JSValueConst {
        return self.value;
    }

    pub fn deinit(self: *RootedValue) void {
        if (self.released) return;
        qjs.JS_FreeValue(self.ctx, self.value);
        self.value = undefinedValue();
        self.released = true;
    }
};

extern fn kvstore_js_undefined() qjs.JSValue;
extern fn kvstore_js_null() qjs.JSValue;
extern fn kvstore_js_exception() qjs.JSValue;
extern fn kvstore_copy_bytes(dst: [*]u8, src: [*]const u8, len: usize) void;
extern fn kvstore_to_bytes(ctx: *qjs.JSContext, value: qjs.JSValueConst, dst: [*]u8, capacity: usize) c_int;
extern fn tagline_js_module_def(value: qjs.JSValueConst) ?*qjs.JSModuleDef;

/// The module record behind a value returned by compiling module source
/// with `JS_EVAL_FLAG_COMPILE_ONLY`, or null for any other value.
pub fn moduleDef(value: qjs.JSValueConst) ?*qjs.JSModuleDef {
    if (!qjs.JS_IsModule(value)) return null;
    return tagline_js_module_def(value);
}

pub fn undefinedValue() qjs.JSValue {
    return kvstore_js_undefined();
}

pub fn nullValue() qjs.JSValue {
    return kvstore_js_null();
}

pub fn exceptionValue() qjs.JSValue {
    return kvstore_js_exception();
}

pub fn copyBytes(dst: [*]u8, src: [*]const u8, len: usize) void {
    kvstore_copy_bytes(dst, src, len);
}

pub fn toBytes(ctx: *qjs.JSContext, value: qjs.JSValueConst, dst: [*]u8, capacity: usize) c_int {
    return kvstore_to_bytes(ctx, value, dst, capacity);
}

test "standalone QuickJS FFI exports the shared API" {
    _ = c_api.JSValue;
    _ = undefinedValue;
    _ = nullValue;
    _ = exceptionValue;
    _ = copyBytes;
    _ = toBytes;
}

test "standalone runtime owns context, jobs, roots, and repeated teardown" {
    var owner = try OwnedRuntime.init();
    defer owner.deinit();

    const value = qjs.JS_Eval(owner.context(), "Promise.resolve(42)".ptr, "Promise.resolve(42)".len, "runtime-test.js", qjs.JS_EVAL_TYPE_GLOBAL);
    try std.testing.expect(!qjs.JS_IsException(value));
    var root = RootedValue.init(owner.context(), value);
    qjs.JS_FreeValue(owner.context(), value);

    while (owner.executePendingJobs()) {}
    try std.testing.expectEqual(@as(c_int, qjs.JS_PROMISE_FULFILLED), qjs.JS_PromiseState(owner.context(), root.get()));
    owner.runGC();
    root.deinit();
    root.deinit();
    owner.deinit();
    owner.deinit();
}

fn expectEvalInt(owner: *const OwnedRuntime, source: []const u8, expected: i32) !void {
    const value = owner.eval(source, "limits-test.js");
    defer qjs.JS_FreeValue(owner.context(), value);
    if (qjs.JS_IsException(value)) {
        const exception = qjs.JS_GetException(owner.context());
        defer qjs.JS_FreeValue(owner.context(), exception);
        var len: usize = 0;
        if (qjs.JS_ToCStringLen2(owner.context(), &len, exception, false)) |text| {
            defer qjs.JS_FreeCString(owner.context(), text);
            std.debug.print("unexpected exception: {s}\n", .{text[0..len]});
        }
        return error.TestUnexpectedException;
    }
    var actual: i32 = 0;
    try std.testing.expect(qjs.JS_ToInt32(owner.context(), &actual, value) == 0);
    try std.testing.expectEqual(expected, actual);
}

/// Evaluates `source`, expects an exception whose message contains
/// `message`, and returns whether the exception was uncatchable.
fn expectEvalThrows(owner: *const OwnedRuntime, source: []const u8, message: []const u8) !bool {
    const value = owner.eval(source, "limits-test.js");
    defer qjs.JS_FreeValue(owner.context(), value);
    try std.testing.expect(qjs.JS_IsException(value));
    const exception = qjs.JS_GetException(owner.context());
    defer qjs.JS_FreeValue(owner.context(), exception);
    var len: usize = 0;
    const text = qjs.JS_ToCStringLen2(owner.context(), &len, exception, false) orelse return error.TestUnexpectedResult;
    defer qjs.JS_FreeCString(owner.context(), text);
    const actual = text[0..len];
    if (std.mem.find(u8, actual, message) == null) {
        std.debug.print("expected exception containing \"{s}\", got \"{s}\"\n", .{ message, actual });
        return error.TestUnexpectedResult;
    }
    return qjs.JS_IsUncatchableError(exception);
}

test "CPU budget interrupts a runaway script, cannot be caught, and re-arms" {
    var owner = try OwnedRuntime.initWithLimits(.{ .cpu_time_ns = 20 * std.time.ns_per_ms });
    defer owner.deinit();

    try std.testing.expect(try expectEvalThrows(&owner, "for (;;) {}", "interrupted"));
    try std.testing.expectEqual(OwnedRuntime.Interrupt.cpu_time, owner.lastInterrupt());
    try std.testing.expect(try expectEvalThrows(&owner, "try { for (;;) {} } catch (e) {} 'escaped'", "interrupted"));
    try expectEvalInt(&owner, "let n = 0; for (let i = 0; i < 1000; i++) n += i; n", 499500);
}

test "wall-clock deadline interrupts and reports which limit tripped" {
    var owner = try OwnedRuntime.initWithLimits(.{ .cpu_time_ns = null });
    defer owner.deinit();

    owner.setDeadline(monotonicNs() + 20 * std.time.ns_per_ms);
    try std.testing.expect(try expectEvalThrows(&owner, "for (;;) {}", "interrupted"));
    try std.testing.expectEqual(OwnedRuntime.Interrupt.deadline, owner.lastInterrupt());
    try std.testing.expect(owner.deadlineExpired());
    owner.clearInterrupt();
    owner.setDeadline(null);
    try expectEvalInt(&owner, "6 * 7", 42);
    try std.testing.expectEqual(OwnedRuntime.Interrupt.none, owner.lastInterrupt());
}

test "module compilation exposes its module record" {
    var owner = try OwnedRuntime.init();
    defer owner.deinit();
    const source = "export const answer = 42;";
    const compiled = qjs.JS_Eval(owner.context(), source.ptr, source.len, "answer.js", qjs.JS_EVAL_TYPE_MODULE | qjs.JS_EVAL_FLAG_COMPILE_ONLY);
    try std.testing.expect(!qjs.JS_IsException(compiled));
    try std.testing.expect(moduleDef(compiled) != null);
    const evaluated = qjs.JS_EvalFunction(owner.context(), compiled);
    defer qjs.JS_FreeValue(owner.context(), evaluated);
    try std.testing.expect(!qjs.JS_IsException(evaluated));
    try std.testing.expect(moduleDef(evaluated) == null);
}

test "a disabled CPU budget never interrupts" {
    var owner = try OwnedRuntime.initWithLimits(.{ .cpu_time_ns = null });
    defer owner.deinit();

    try expectEvalInt(&owner, "let n = 0; for (let i = 0; i < 2000000; i++) n = (n + i) | 0; n > 0 ? 1 : 1", 1);
}

test "memory limit fails allocation and leaves the runtime usable" {
    var owner = try OwnedRuntime.initWithLimits(.{ .memory_bytes = 4 * 1024 * 1024, .cpu_time_ns = null });
    defer owner.deinit();

    _ = try expectEvalThrows(&owner, "const chunks = []; for (;;) chunks.push(new Array(4096).fill(1));", "out of memory");
    owner.runGC();
    try expectEvalInt(&owner, "40 + 2", 42);
}

test "stack limit turns deep recursion into a catchable RangeError" {
    var owner = try OwnedRuntime.initWithLimits(.{ .stack_bytes = 64 * 1024 });
    defer owner.deinit();

    try std.testing.expect(!try expectEvalThrows(&owner, "(function f() { return f() + 1; })()", "Maximum call stack size exceeded"));
    try expectEvalInt(&owner, "try { (function f() { return f() + 1; })(); 0 } catch (e) { e instanceof RangeError ? 1 : 0 }", 1);
}

test "default limits allow ordinary recursion depth" {
    var owner = try OwnedRuntime.init();
    defer owner.deinit();

    try expectEvalInt(&owner, "(function depth(n) { return n === 0 ? 0 : 1 + depth(n - 1); })(500)", 500);
}
test {
    _ = debug;
}
