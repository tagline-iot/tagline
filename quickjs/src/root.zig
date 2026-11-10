//! Reusable QuickJS-ng FFI primitives for Zig host adapters.
//!
//! This module deliberately has no SQLite or kvstore dependency. Policy and
//! storage adapters should import `c_api` and these small value helpers rather
//! than translating QuickJS headers independently.

const std = @import("std");
const qjs = @cImport({
    @cInclude("quickjs.h");
});

/// The one translated QuickJS API shared by all host-side adapters.
pub const c_api = qjs;

/// Owns a QuickJS runtime and its default context.
///
/// Storage adapters may also accept a context owned by a larger host, but
/// this small owner is the reusable lifecycle boundary for hosts that want
/// the standalone module to establish and tear down the engine. `deinit` is
/// idempotent and releases the context before the runtime.
pub const OwnedRuntime = struct {
    runtime_ptr: ?*qjs.JSRuntime,
    ctx_ptr: ?*qjs.JSContext,

    pub const Error = error{OutOfMemory};

    pub fn init() Error!OwnedRuntime {
        const rt = qjs.JS_NewRuntime() orelse return error.OutOfMemory;
        errdefer qjs.JS_FreeRuntime(rt);
        const ctx = qjs.JS_NewContext(rt) orelse return error.OutOfMemory;
        return .{ .runtime_ptr = rt, .ctx_ptr = ctx };
    }

    pub fn context(self: *const OwnedRuntime) *qjs.JSContext {
        return self.ctx_ptr.?;
    }

    pub fn runtime(self: *const OwnedRuntime) *qjs.JSRuntime {
        return self.runtime_ptr.?;
    }

    pub fn runGC(self: *const OwnedRuntime) void {
        qjs.JS_RunGC(self.runtime());
    }

    pub fn executePendingJobs(self: *const OwnedRuntime) bool {
        var job_ctx: ?*qjs.JSContext = null;
        return qjs.JS_ExecutePendingJob(self.runtime(), &job_ctx) > 0;
    }

    pub fn deinit(self: *OwnedRuntime) void {
        if (self.ctx_ptr) |ctx| {
            qjs.JS_FreeContext(ctx);
            self.ctx_ptr = null;
        }
        if (self.runtime_ptr) |rt| {
            qjs.JS_FreeRuntime(rt);
            self.runtime_ptr = null;
        }
    }
};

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
    try std.testing.expectEqual(@as(c_uint, qjs.JS_PROMISE_FULFILLED), qjs.JS_PromiseState(owner.context(), root.get()));
    owner.runGC();
    root.deinit();
    root.deinit();
    owner.deinit();
    owner.deinit();
}
