//! The engine's debugger API (ADR-0013 Engine hooks), from quickjs-ng pull
//! request #1421, carried in `patches/debugger-api.diff`.
//!
//! - `setTraceHandler` installs a callback that runs before each statement
//!   of code parsed while it is set, and at every `debugger;` statement.
//!   Code parsed without a handler has no statement hooks and runs as
//!   before. The callback runs on the thread executing JavaScript; it may
//!   block (a paused debugger) and may inspect the stack.
//! - `stackDepth`, `frameInfo`, `localVariables`, `setVariable` and
//!   `evalInFrame` work on the stack of the context's runtime; level 0 is
//!   the innermost frame. Call them from inside the trace callback.
//! - The callback also runs when a value is about to be thrown
//!   (`TraceEvent.exception`), at the innermost JavaScript frame;
//!   `thrownValue` reads the value. `frameInfo` and the exception event come
//!   from `patches/debugger-frames.diff`.

const std = @import("std");
const qjs = @import("quickjs_c");

pub const Atom = qjs.JSAtom;

/// One statement about to run. `filename` and `function` are atoms valid
/// during the callback; either may be 0 (anonymous code).
pub const TraceEvent = struct {
    filename: Atom,
    function: Atom,
    line: i32,
    column: i32,
    /// A `debugger;` statement rather than a statement boundary.
    debugger_statement: bool,
    /// A value is about to be thrown here; `thrownValue` reads it. The
    /// callback's action is ignored for this event.
    exception: bool = false,
};

/// What the callback asks the engine to do.
pub const TraceAction = enum {
    @"continue",
    /// Throw at this statement: the callback's own pending exception, or
    /// `InternalError: aborted by debugger`.
    abort,
};

pub const TraceFn = *const fn (ctx: *qjs.JSContext, event: TraceEvent, context: ?*anyopaque) TraceAction;

/// Holds the callback the engine's C callback forwards to. It must stay at
/// a fixed address while it is installed.
pub const TraceHandler = struct {
    callback: TraceFn,
    context: ?*anyopaque = null,

    fn trampoline(ctx: ?*qjs.JSContext, filename: Atom, function: Atom, line: c_int, column: c_int, flags: c_int, opaque_ptr: ?*anyopaque) callconv(.c) c_int {
        const self: *TraceHandler = @ptrCast(@alignCast(opaque_ptr.?));
        const event = TraceEvent{
            .filename = filename,
            .function = function,
            .line = line,
            .column = column,
            .debugger_statement = flags & qjs.JS_DEBUG_TRACE_DEBUGGER_STMT != 0,
            .exception = flags & qjs.JS_DEBUG_TRACE_EXCEPTION != 0,
        };
        return switch (self.callback(ctx.?, event, self.context)) {
            .@"continue" => 0,
            .abort => 1,
        };
    }
};

/// Install `handler`, or remove the current one with null. Only code parsed
/// while a handler is installed gets statement hooks, so install it before
/// evaluating any code.
pub fn setTraceHandler(ctx: *qjs.JSContext, handler: ?*TraceHandler) void {
    if (handler) |value| {
        qjs.JS_SetDebugTraceHandler(ctx, &TraceHandler.trampoline, value);
    } else {
        qjs.JS_SetDebugTraceHandler(ctx, null, null);
    }
}

/// Frames on the stack, 0 when none.
pub fn stackDepth(ctx: *qjs.JSContext) usize {
    return @intCast(qjs.JS_GetStackDepth(ctx));
}

/// Where a frame is. `filename` and `function` are atoms owned by the
/// frame, or 0. `line` is null when unknown: a native frame, or a
/// JavaScript frame that has not called out yet. A caller's position is the
/// call it is waiting on; the innermost frame's position is the trace
/// event's.
pub const FrameInfo = struct {
    native: bool,
    filename: Atom,
    function: Atom,
    line: ?i32,
    column: i32,
};

/// The frame at `level`, or null when the stack is shallower.
pub fn frameInfo(ctx: *qjs.JSContext, level: usize) ?FrameInfo {
    var filename: Atom = 0;
    var function: Atom = 0;
    var line: c_int = -1;
    var column: c_int = 0;
    const kind = qjs.JS_GetStackFrameInfo(ctx, @intCast(level), &filename, &function, &line, &column);
    if (kind < 0) return null;
    return .{
        .native = kind == 1,
        .filename = filename,
        .function = function,
        .line = if (line < 0) null else line,
        .column = column,
    };
}

/// Whether the frame at `level` has a try block that would catch an
/// exception thrown now; null for a native frame or no such frame. A try
/// block that only runs a `finally` clause and rethrows does not catch.
/// Exact inside a trace callback.
pub fn frameCatches(ctx: *qjs.JSContext, level: usize) ?bool {
    const result = qjs.JS_DebugFrameCatches(ctx, @intCast(level));
    if (result < 0) return null;
    return result == 1;
}

/// The value being thrown, during an `exception` trace event; undefined
/// otherwise. Free it.
pub fn thrownValue(ctx: *qjs.JSContext) qjs.JSValue {
    return qjs.JS_GetDebugThrownValue(ctx);
}

pub const Variable = struct {
    name: [:0]const u8,
    /// Borrowed from the list; duplicate it to keep it.
    value: qjs.JSValueConst,
    kind: Kind,
    /// The block nesting level of a local; 0 for arguments and closures.
    scope_level: i32,

    pub const Kind = enum { argument, local, closure };
};

/// The variables of one frame: arguments, then locals, then variables
/// captured from enclosing scopes. Variables in their temporal dead zone
/// read as `undefined`; engine-internal names are left out.
pub const Variables = struct {
    ctx: *qjs.JSContext,
    raw: ?[*]qjs.JSDebugLocalVar,
    count: usize,

    pub fn len(self: Variables) usize {
        return self.count;
    }

    pub fn at(self: Variables, index: usize) Variable {
        const entry = self.raw.?[index];
        return .{
            .name = std.mem.span(entry.name),
            .value = entry.value,
            .kind = if (entry.is_closure) .closure else if (entry.is_arg) .argument else .local,
            .scope_level = entry.scope_level,
        };
    }

    /// The variable named `name`, if the frame has one.
    pub fn find(self: Variables, name: []const u8) ?Variable {
        for (0..self.count) |index| {
            const variable = self.at(index);
            if (std.mem.eql(u8, variable.name, name)) return variable;
        }
        return null;
    }

    pub fn deinit(self: *Variables) void {
        if (self.raw) |raw| qjs.JS_FreeLocalVariables(self.ctx, raw, @intCast(self.count));
        self.* = undefined;
    }
};

/// The variables of the frame at `level`; an empty list when there is no
/// such frame or it is not a JavaScript function.
pub fn localVariables(ctx: *qjs.JSContext, level: usize) error{JsException}!Variables {
    var raw: [*c]qjs.JSDebugLocalVar = null;
    var count: c_int = 0;
    if (qjs.JS_GetLocalVariablesAtLevel(ctx, @intCast(level), &raw, &count) < 0) return error.JsException;
    return .{ .ctx = ctx, .raw = if (raw == null) null else raw, .count = @intCast(count) };
}

pub const SetVariableError = error{ NotFound, ReadOnly, InvalidArgument };

/// Assign `value` to a variable of the frame at `level`. Takes ownership of
/// `value` whatever the result.
pub fn setVariable(ctx: *qjs.JSContext, level: usize, name: [:0]const u8, value: qjs.JSValue) SetVariableError!void {
    return switch (qjs.JS_SetVariableAtLevel(ctx, @intCast(level), name.ptr, value)) {
        0 => {},
        -1 => error.NotFound,
        -2 => error.ReadOnly,
        else => error.InvalidArgument,
    };
}

/// Evaluate `source` as if by `eval` inside the frame at `level`, seeing its
/// arguments, locals and closures. Returns an exception value on error.
pub fn evalInFrame(ctx: *qjs.JSContext, level: usize, source: [:0]const u8, filename: [:0]const u8) qjs.JSValue {
    return qjs.JS_EvalInStackFrame(ctx, @intCast(level), source.ptr, source.len, filename.ptr);
}

/// The text of an atom, or null for atom 0. Free with `JS_FreeCString`.
pub fn atomText(ctx: *qjs.JSContext, atom: Atom) ?[*:0]const u8 {
    if (atom == 0) return null;
    return qjs.JS_AtomToCString(ctx, atom);
}

// --- tests --------------------------------------------------------------

const testing = std.testing;
const root = @import("root.zig");

/// Records each statement as "function:line" and runs a test hook at one
/// line.
const Recorder = struct {
    lines: std.ArrayList(u8) = .empty,
    debugger_statements: usize = 0,
    abort_at: ?i32 = null,
    hook_line: ?i32 = null,
    hook: ?*const fn (ctx: *qjs.JSContext, recorder: *Recorder) anyerror!void = null,
    hook_error: ?anyerror = null,

    fn trace(ctx: *qjs.JSContext, event: TraceEvent, context: ?*anyopaque) TraceAction {
        const self: *Recorder = @ptrCast(@alignCast(context.?));
        if (event.debugger_statement) self.debugger_statements += 1;
        const name = atomText(ctx, event.function);
        defer if (name) |text| qjs.JS_FreeCString(ctx, text);
        self.lines.print(testing.allocator, "{s}:{d} ", .{ if (name) |text| std.mem.span(text) else "-", event.line }) catch
            @panic("Recorder: out of memory for a trace line");
        if (self.hook_line == event.line) if (self.hook) |hook| {
            hook(ctx, self) catch |err| {
                self.hook_error = err;
            };
        };
        if (self.abort_at == event.line) return .abort;
        return .@"continue";
    }
};

fn evalNumber(owner: *const root.OwnedRuntime, source: []const u8) !f64 {
    const ctx = owner.context();
    const value = owner.eval(source, "debug.js");
    defer qjs.JS_FreeValue(ctx, value);
    if (qjs.JS_IsException(value)) return error.JsException;
    var number: f64 = 0;
    if (qjs.JS_ToFloat64(ctx, &number, value) < 0) return error.JsException;
    return number;
}

fn exceptionMessage(ctx: *qjs.JSContext, buffer: []u8) []const u8 {
    const exception = qjs.JS_GetException(ctx);
    defer qjs.JS_FreeValue(ctx, exception);
    const text = qjs.JS_ToCString(ctx, exception) orelse return "";
    defer qjs.JS_FreeCString(ctx, text);
    const span = std.mem.span(text);
    const n = @min(span.len, buffer.len);
    @memcpy(buffer[0..n], span[0..n]);
    return buffer[0..n];
}

test "statements are traced only in code parsed with a handler" {
    var owner = try root.OwnedRuntime.init();
    defer owner.deinit();
    const ctx = owner.context();
    var recorder = Recorder{};
    defer recorder.lines.deinit(testing.allocator);
    var handler = TraceHandler{ .callback = Recorder.trace, .context = &recorder };

    // Parsed before the handler: no statement hooks.
    _ = try evalNumber(&owner, "function early(n) {\n  const m = n + 1;\n  return m;\n}\n0");
    setTraceHandler(ctx, &handler);
    try testing.expectEqual(@as(f64, 3), try evalNumber(&owner, "early(2)"));
    // The one hook is the top-level expression statement of the eval.
    try testing.expectEqualStrings("<eval>:1 ", recorder.lines.items);

    recorder.lines.clearRetainingCapacity();
    try testing.expectEqual(@as(f64, 6), try evalNumber(&owner,
        \\function add(a, b) {
        \\  const sum = a + b;
        \\  debugger;
        \\  return sum;
        \\}
        \\add(2, 4)
    ));
    try testing.expectEqualStrings("<eval>:6 add:2 add:3 add:4 ", recorder.lines.items);
    try testing.expectEqual(@as(usize, 1), recorder.debugger_statements);

    setTraceHandler(ctx, null);
    recorder.lines.clearRetainingCapacity();
    try testing.expectEqual(@as(f64, 6), try evalNumber(&owner, "add(2, 4)"));
    try testing.expectEqualStrings("", recorder.lines.items);
}

test "a trace handler can abort, and inspect and change the paused frame" {
    var owner = try root.OwnedRuntime.init();
    defer owner.deinit();
    const ctx = owner.context();
    var recorder = Recorder{};
    defer recorder.lines.deinit(testing.allocator);
    var handler = TraceHandler{ .callback = Recorder.trace, .context = &recorder };
    setTraceHandler(ctx, &handler);

    const source =
        \\const base = 10;
        \\function outer(x) {
        \\  let counter = 1;
        \\  function inner(y) {
        \\    const fixed = 5;
        \\    let total = x + y + counter + base;
        \\    return total + fixed;
        \\  }
        \\  return inner(2);
        \\}
        \\outer(1)
    ;
    // At `return total + fixed;` (line 7), inside inner, called from outer.
    recorder.hook_line = 7;
    recorder.hook = struct {
        fn run(c: *qjs.JSContext, _: *Recorder) !void {
            try testing.expect(stackDepth(c) >= 3);
            var variables = try localVariables(c, 0);
            defer variables.deinit();
            try testing.expectEqual(Variable.Kind.argument, variables.find("y").?.kind);
            try testing.expectEqual(Variable.Kind.local, variables.find("total").?.kind);
            try testing.expectEqual(Variable.Kind.closure, variables.find("counter").?.kind);
            var total: i32 = 0;
            _ = qjs.JS_ToInt32(c, &total, variables.find("total").?.value);
            try testing.expectEqual(@as(i32, 14), total);

            var caller = try localVariables(c, 1);
            defer caller.deinit();
            try testing.expect(caller.find("x") != null);

            try testing.expectError(error.ReadOnly, setVariable(c, 0, "fixed", qjs.JS_NewInt32(c, 0)));
            try testing.expectError(error.NotFound, setVariable(c, 0, "nothing", qjs.JS_NewInt32(c, 0)));
            try setVariable(c, 0, "total", qjs.JS_NewInt32(c, 100));

            const seen = evalInFrame(c, 0, "total + y + counter + base", "<debugger>");
            defer qjs.JS_FreeValue(c, seen);
            if (qjs.JS_IsException(seen)) {
                var buffer: [256]u8 = undefined;
                std.debug.print("evalInFrame threw: {s}\n", .{exceptionMessage(c, &buffer)});
                return error.JsException;
            }
            var value: i32 = 0;
            _ = qjs.JS_ToInt32(c, &value, seen);
            try testing.expectEqual(@as(i32, 113), value);
        }
    }.run;
    try testing.expectEqual(@as(f64, 105), try evalNumber(&owner, source));
    if (recorder.hook_error) |err| return err;

    // Aborting throws at the statement.
    recorder.hook = null;
    recorder.abort_at = 2;
    const aborted = owner.eval("function f() {\n  return 1;\n}\nf()", "debug.js");
    defer qjs.JS_FreeValue(ctx, aborted);
    try testing.expect(qjs.JS_IsException(aborted));
    var buffer: [128]u8 = undefined;
    try testing.expectEqualStrings("InternalError: aborted by debugger", exceptionMessage(ctx, &buffer));
}

test "frame eval sees bindings of the block the frame is paused in" {
    var owner = try root.OwnedRuntime.init();
    defer owner.deinit();
    const ctx = owner.context();
    var recorder = Recorder{};
    defer recorder.lines.deinit(testing.allocator);
    var handler = TraceHandler{ .callback = Recorder.trace, .context = &recorder };
    setTraceHandler(ctx, &handler);
    recorder.hook_line = 6;
    recorder.hook = struct {
        fn run(c: *qjs.JSContext, _: *Recorder) !void {
            const seen = evalInFrame(c, 0, "first + second + inner + later", "<debugger>");
            defer qjs.JS_FreeValue(c, seen);
            if (qjs.JS_IsException(seen)) {
                var buffer: [256]u8 = undefined;
                std.debug.print("evalInFrame threw: {s}\n", .{exceptionMessage(c, &buffer)});
                return error.JsException;
            }
            var value: i32 = 0;
            _ = qjs.JS_ToInt32(c, &value, seen);
            try testing.expectEqual(@as(i32, 1111), value);
        }
    }.run;
    try testing.expectEqual(@as(f64, 1111), try evalNumber(&owner,
        \\function f(first) {
        \\  let second = 10;
        \\  if (first) {
        \\    let inner = 100;
        \\    let later = 1000;
        \\    return first + second + inner + later;
        \\  }
        \\}
        \\f(1)
    ));
    if (recorder.hook_error) |err| return err;
}

test "throws are reported at the throwing frame, with callers' positions" {
    var owner = try root.OwnedRuntime.init();
    defer owner.deinit();
    const ctx = owner.context();
    const Seen = struct {
        throws: usize = 0,
        line: i32 = 0,
        message: [64]u8 = undefined,
        message_len: usize = 0,
        caller_line: ?i32 = null,
        native_frames: usize = 0,

        fn trace(c: *qjs.JSContext, event: TraceEvent, context: ?*anyopaque) TraceAction {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            if (!event.exception) return .@"continue";
            self.throws += 1;
            self.line = event.line;
            const value = thrownValue(c);
            defer qjs.JS_FreeValue(c, value);
            const text = qjs.JS_ToCString(c, value) orelse return .@"continue";
            defer qjs.JS_FreeCString(c, text);
            const span = std.mem.span(text);
            self.message_len = @min(span.len, self.message.len);
            @memcpy(self.message[0..self.message_len], span[0..self.message_len]);
            var level: usize = 0;
            while (frameInfo(c, level)) |frame| : (level += 1) {
                if (frame.native) self.native_frames += 1;
            }
            // Level 0 is `inner`; level 1 waits on the call at line 5.
            if (frameInfo(c, 1)) |caller| self.caller_line = caller.line;
            return .@"continue";
        }
    };
    var seen = Seen{};
    var handler = TraceHandler{ .callback = Seen.trace, .context = &seen };
    setTraceHandler(ctx, &handler);
    try testing.expectEqual(@as(f64, 1), try evalNumber(&owner,
        \\function inner() {
        \\  throw new Error("boom");
        \\}
        \\function outer() {
        \\  try { inner(); } catch (e) { return 1; }
        \\}
        \\outer()
    ));
    try testing.expectEqual(@as(usize, 1), seen.throws);
    try testing.expectEqual(@as(i32, 2), seen.line);
    try testing.expectEqualStrings("Error: boom", seen.message[0..seen.message_len]);
    try testing.expectEqual(@as(?i32, 5), seen.caller_line);

    // A native function's throw is reported at the JavaScript caller.
    seen = .{};
    try testing.expectEqual(@as(f64, 2), try evalNumber(&owner, "let r = 0;\ntry {\n  JSON.parse('{');\n} catch (e) { r = 2; }\nr"));
    try testing.expectEqual(@as(usize, 1), seen.throws);
    try testing.expectEqual(@as(i32, 3), seen.line);
    try testing.expect(seen.native_frames >= 1);
    try testing.expectEqual(@as(usize, 0), stackDepth(ctx));
    try testing.expect(frameInfo(ctx, 0) == null);
}
