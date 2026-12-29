//! One debug session over one run (ADR-0013 Debugger core): breakpoints,
//! stepping, pausing, and the Chrome DevTools Protocol methods a client
//! uses to look at a paused run.
//!
//! Ported to Zig from QuickJS-Debugger's `DebugSession` and `CDPHandler`
//! (https://github.com/G-Yong/QuickJS-Debugger, `debugger/src/cdp/`):
//!
//!     MIT License
//!     Copyright (c) 2025 韭菜钟
//!
//!     Permission is hereby granted, free of charge, to any person obtaining
//!     a copy of this software and associated documentation files (the
//!     "Software"), to deal in the Software without restriction, including
//!     without limitation the rights to use, copy, modify, merge, publish,
//!     distribute, sublicense, and/or sell copies of the Software, and to
//!     permit persons to whom the Software is furnished to do so, subject to
//!     the following conditions:
//!
//!     The above copyright notice and this permission notice shall be
//!     included in all copies or substantial portions of the Software.
//!
//!     THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND.
//!
//! The full notice is in THIRD_PARTY_NOTICES at the repository root.
//!
//! Unlike the original, everything runs on the thread that runs the
//! JavaScript: the session waits on its channel while paused and polls it
//! at each statement while running, so evaluation happens where the engine
//! is, without a second thread. Objects the client sees stay live while
//! paused and their properties are read when asked for.
//!
//! The run's owner (`runtime.invoke` with `Request.debug`) calls `attach`
//! before parsing any code, `addScript` for each built-in module it loads,
//! `waitForStart` before the first statement, and `detach` before freeing
//! the runtime.

const std = @import("std");
const unixMs = @import("../clock.zig").unixMs;
const quickjs = @import("quickjs");
const channel_mod = @import("channel.zig");

const qjs = quickjs.c_api;
const engine = quickjs.debug;

pub const Channel = channel_mod.Channel;

/// How the run's time limits follow pauses (ADR-0013 Debug runs): they
/// stop while paused; an evaluation while paused or waiting gets its own
/// limits, and any limit it hits is forgotten.
pub const Clock = struct {
    context: ?*anyopaque,
    pause: *const fn (context: ?*anyopaque) void,
    begin_evaluation: *const fn (context: ?*anyopaque) void,
    end_evaluation: *const fn (context: ?*anyopaque) void,
    /// Execution continues after `paused_ns` stopped.
    @"resume": *const fn (context: ?*anyopaque, paused_ns: u64) void,
    /// Whether a time limit is stopping the run; its throw is not an
    /// exception to pause on.
    interrupted: *const fn (context: ?*anyopaque) bool,
};

/// Told when the run stops for the debugger (waiting for the client to
/// start it, or paused) and when it goes on: a sandboxed run tells its
/// supervisor, whose kill timer stops too.
pub const Hold = struct {
    context: ?*anyopaque,
    changed: *const fn (context: ?*anyopaque, held: bool) void,
};

pub const PauseOnExceptions = enum { none, uncaught, all };

/// The most properties `Runtime.getProperties` lists for one object.
const max_properties = 1000;
/// The most lines `Debugger.getPossibleBreakpoints` lists.
const max_possible_lines = 1000;
/// The longest description of a function, in bytes.
const max_description_bytes = 120;

const Script = struct {
    /// The engine's name for it; scripts are looked up by this.
    url: []u8,
    /// The URL the client is shown, when it differs: where the client has
    /// the file (`Session.source_url`).
    shown_url: ?[]u8 = null,
    source: []u8,
    /// A `tagline:` module: shown in stacks, never stepped into, and
    /// breakpoints are not set in it.
    builtin: bool,
};

const Breakpoint = struct {
    id: u32,
    /// The `url` or `urlRegex` it was set with.
    pattern: []u8,
    regex: bool,
    /// 1-based, as the engine counts.
    line: i32,
    column: i32,
    /// Indexes of the scripts it applies to.
    scripts: std.ArrayList(usize) = .empty,
};

const StepMode = enum { none, into, over, out };

const Frame = struct {
    /// The engine's stack level; also the CDP `callFrameId`.
    level: usize,
    script: usize,
    line: i32,
    column: i32,
    function: []u8,
    /// Object ids of the frame's scope objects.
    local: u32,
    closure: u32,
};

const Paused = struct {
    frames: std.ArrayList(Frame) = .empty,
    depth: usize,
    line: i32,
    script: usize,
};

const Reason = struct {
    kind: enum { other, step, exception },
    breakpoint: ?u32 = null,
};

const MethodError = error{ Rejected, OutOfMemory, WriteFailed };

pub const Session = struct {
    allocator: std.mem.Allocator,
    channel: Channel,
    clock: ?Clock = null,
    on_hold: ?Hold = null,
    /// What the client is told the function's script is called, such as
    /// `file:///home/me/app/handler.js`, so that an editor finds its own
    /// copy and its breakpoints there apply. Borrowed; set before `attach`.
    source_url: ?[]const u8 = null,
    handler: engine.TraceHandler,
    ctx: ?*qjs.JSContext = null,

    scripts: std.ArrayList(Script) = .empty,
    /// Script of each filename atom seen; the atoms are held.
    atoms: std.ArrayList(struct { atom: engine.Atom, script: usize }) = .empty,
    breakpoints: std.ArrayList(Breakpoint) = .empty,
    next_breakpoint: u32 = 1,
    breakpoints_active: bool = true,
    pause_on_exceptions: PauseOnExceptions = .none,
    debugger_enabled: bool = false,

    /// Before the first statement, until `Runtime.runIfWaitingForDebugger`.
    waiting: bool = false,
    disconnected: bool = false,
    /// Handling a message or paused: statements run by the debugger itself
    /// (evaluations) are not traced.
    busy: u32 = 0,
    pause_requested: bool = false,
    step: StepMode = .none,
    step_depth: usize = 0,
    step_line: i32 = 0,
    step_script: usize = 0,
    paused: ?Paused = null,
    resume_requested: bool = false,
    /// Values the client holds by object id (index + 1), held until the
    /// pause ends.
    objects: std.ArrayList(qjs.JSValue) = .empty,
    /// Why the last method was refused.
    rejection: []const u8 = "",

    pub fn init(allocator: std.mem.Allocator, channel: Channel) Session {
        return .{
            .allocator = allocator,
            .channel = channel,
            .handler = .{ .callback = trace },
        };
    }

    pub fn deinit(self: *Session) void {
        std.debug.assert(self.ctx == null);
        for (self.scripts.items) |script| {
            self.allocator.free(script.url);
            if (script.shown_url) |shown| self.allocator.free(shown);
            self.allocator.free(script.source);
        }
        self.scripts.deinit(self.allocator);
        self.atoms.deinit(self.allocator);
        for (self.breakpoints.items) |*breakpoint| {
            self.allocator.free(breakpoint.pattern);
            breakpoint.scripts.deinit(self.allocator);
        }
        self.breakpoints.deinit(self.allocator);
        self.objects.deinit(self.allocator);
        self.* = undefined;
    }

    /// Install the trace handler on `ctx` and register the run's script.
    /// Call before any code is parsed: only code parsed afterwards stops.
    /// The session must stay at this address until `detach`.
    pub fn attach(self: *Session, ctx: *qjs.JSContext, url: []const u8, source: []const u8) error{OutOfMemory}!void {
        self.ctx = ctx;
        self.handler.context = self;
        engine.setTraceHandler(ctx, &self.handler);
        _ = try self.addScriptShown(url, self.source_url, source, false);
    }

    /// Release what the session holds in the runtime. Call before the
    /// runtime is freed.
    pub fn detach(self: *Session) void {
        const ctx = self.ctx orelse return;
        self.releaseObjects();
        for (self.atoms.items) |entry| qjs.JS_FreeAtom(ctx, entry.atom);
        self.atoms.clearRetainingCapacity();
        engine.setTraceHandler(ctx, null);
        self.ctx = null;
    }

    /// Register a script, telling an enabled client about it. Returns its
    /// index.
    pub fn addScript(self: *Session, url: []const u8, source: []const u8, builtin: bool) error{OutOfMemory}!usize {
        return self.addScriptShown(url, null, source, builtin);
    }

    /// Register one of the run's files besides its entry (ADR-0006
    /// Bundles). When the client named the entry's file (`source_url`), the
    /// file is shown at its place next to it, so breakpoints set in it
    /// apply.
    pub fn addModule(self: *Session, name: []const u8, source: []const u8) error{OutOfMemory}!usize {
        const shown = if (self.source_url) |url| try moduleUrl(self.allocator, url, name) else null;
        defer if (shown) |text| self.allocator.free(text);
        return self.addScriptShown(name, shown, source, false);
    }

    fn addScriptShown(self: *Session, url: []const u8, shown_url: ?[]const u8, source: []const u8, builtin: bool) error{OutOfMemory}!usize {
        for (self.scripts.items, 0..) |script, index| {
            if (std.mem.eql(u8, script.url, url)) return index;
        }
        const url_copy = try self.allocator.dupe(u8, url);
        errdefer self.allocator.free(url_copy);
        const shown_copy = if (shown_url) |shown| try self.allocator.dupe(u8, shown) else null;
        errdefer if (shown_copy) |shown| self.allocator.free(shown);
        const source_copy = try self.allocator.dupe(u8, source);
        errdefer self.allocator.free(source_copy);
        try self.scripts.append(self.allocator, .{ .url = url_copy, .shown_url = shown_copy, .source = source_copy, .builtin = builtin });
        const index = self.scripts.items.len - 1;
        if (!builtin) {
            for (self.breakpoints.items) |*breakpoint| {
                if (self.breakpointApplies(breakpoint.*, index)) try breakpoint.scripts.append(self.allocator, index);
            }
        }
        if (self.debugger_enabled) self.sendScriptParsed(index);
        return index;
    }

    /// Serve the client until it sends `Runtime.runIfWaitingForDebugger`.
    pub fn waitForStart(self: *Session) error{Disconnected}!void {
        self.waiting = true;
        defer self.waiting = false;
        self.setHeld(true);
        defer self.setHeld(false);
        while (self.waiting and !self.disconnected) self.receiveOne();
        if (self.disconnected) return error.Disconnected;
    }

    // --- the engine's side ----------------------------------------------

    fn trace(ctx: *qjs.JSContext, event: engine.TraceEvent, context: ?*anyopaque) engine.TraceAction {
        const self: *Session = @ptrCast(@alignCast(context.?));
        if (self.busy > 0) return .@"continue";
        if (self.disconnected) return .abort;
        if (event.exception) {
            self.onThrow(ctx, event);
            return .@"continue";
        }
        self.pollMessages();
        if (self.disconnected) return .abort;
        if (event.line <= 0) return .@"continue";
        const script = self.scriptOf(event.filename) orelse return .@"continue";
        if (self.scripts.items[script].builtin) return .@"continue";
        const depth = engine.stackDepth(ctx);
        const reason: Reason = reason: {
            if (self.pause_requested) break :reason .{ .kind = .other };
            if (self.breakpointAt(script, event.line)) |id| break :reason .{ .kind = .other, .breakpoint = id };
            if (event.debugger_statement) break :reason .{ .kind = .other };
            const moved = event.line != self.step_line or script != self.step_script;
            const stop = switch (self.step) {
                .none => false,
                .into => moved or depth != self.step_depth,
                .over => depth < self.step_depth or (depth == self.step_depth and moved),
                .out => depth < self.step_depth,
            };
            if (stop) break :reason .{ .kind = .step };
            return .@"continue";
        };
        return self.pause(ctx, event, script, reason, null);
    }

    fn onThrow(self: *Session, ctx: *qjs.JSContext, event: engine.TraceEvent) void {
        if (self.pause_on_exceptions == .none or event.line <= 0) return;
        if (self.clock) |clock| if (clock.interrupted(clock.context)) return;
        const script = self.scriptOf(event.filename) orelse return;
        if (self.scripts.items[script].builtin) return;
        if (self.pause_on_exceptions == .uncaught and self.caughtByFunction(ctx)) return;
        const thrown = engine.thrownValue(ctx);
        defer qjs.JS_FreeValue(ctx, thrown);
        // An abort here is seen at the next statement.
        _ = self.pause(ctx, event, script, .{ .kind = .exception }, thrown);
    }

    /// Whether a try block of the function's own code will catch the
    /// exception being thrown. Built-in modules do not count: the
    /// `tagline:http` router turns every error into a 500, and that is the
    /// exception escaping the function. Only the frames on the stack are
    /// seen, so an exception thrown after an `await` counts as uncaught
    /// even when the awaiting caller catches it.
    fn caughtByFunction(self: *Session, ctx: *qjs.JSContext) bool {
        var level: usize = 0;
        while (engine.frameInfo(ctx, level)) |frame| : (level += 1) {
            if (frame.native) continue;
            const script = self.scriptOf(frame.filename) orelse continue;
            if (self.scripts.items[script].builtin) continue;
            if (engine.frameCatches(ctx, level) orelse false) return true;
        }
        return false;
    }

    fn pause(self: *Session, ctx: *qjs.JSContext, event: engine.TraceEvent, script: usize, reason: Reason, thrown: ?qjs.JSValue) engine.TraceAction {
        self.busy += 1;
        defer self.busy -= 1;
        self.pause_requested = false;
        self.step = .none;
        const started = quickjs.monotonicNs();
        if (self.clock) |clock| clock.pause(clock.context);
        self.setHeld(true);
        defer self.setHeld(false);

        self.paused = .{ .depth = engine.stackDepth(ctx), .line = event.line, .script = script };
        // A pause the client is not told of would wait for a resume that
        // never comes: without memory to describe it, the function runs on.
        const announced = announce: {
            self.collectFrames(ctx, event) catch break :announce false;
            self.sendPaused(reason, thrown) catch break :announce false;
            break :announce true;
        };
        self.resume_requested = false;
        if (announced) {
            while (!self.resume_requested and !self.disconnected) self.receiveOne();
        }

        if (self.paused) |*paused| {
            for (paused.frames.items) |frame| self.allocator.free(frame.function);
            paused.frames.deinit(self.allocator);
        }
        self.paused = null;
        self.releaseObjects();
        if (announced and !self.disconnected) self.sendEvent("Debugger.resumed", "{}");
        if (self.clock) |clock| clock.@"resume"(clock.context, quickjs.monotonicNs() -| started);
        return if (self.disconnected) .abort else .@"continue";
    }

    /// The JavaScript frames on the stack, innermost first. The innermost
    /// one is where the event is; the others are at the call they wait on.
    fn setHeld(self: *Session, held: bool) void {
        if (self.on_hold) |listener| listener.changed(listener.context, held);
    }

    fn collectFrames(self: *Session, ctx: *qjs.JSContext, event: engine.TraceEvent) !void {
        const paused = &self.paused.?;
        var first = true;
        var level: usize = 0;
        while (engine.frameInfo(ctx, level)) |info| : (level += 1) {
            if (info.native) continue;
            const script = self.scriptOf(info.filename) orelse continue;
            const line = if (first) event.line else info.line orelse continue;
            const column = if (first) event.column else info.column;
            first = false;

            const name = engine.atomText(ctx, info.function);
            defer if (name) |text| qjs.JS_FreeCString(ctx, text);
            const function = try self.allocator.dupe(u8, if (name) |text| std.mem.span(text) else "");
            errdefer self.allocator.free(function);

            const local = try self.hold(qjs.JS_NewObject(ctx));
            const closure = try self.hold(qjs.JS_NewObject(ctx));
            if (engine.localVariables(ctx, level)) |variables_value| {
                var variables = variables_value;
                defer variables.deinit();
                for (0..variables.len()) |index| {
                    const variable = variables.at(index);
                    const target = self.objects.items[(if (variable.kind == .closure) closure else local) - 1];
                    _ = qjs.JS_DefinePropertyValueStr(ctx, target, variable.name.ptr, qjs.JS_DupValue(ctx, variable.value), qjs.JS_PROP_C_W_E);
                }
            } else |_| clearException(ctx);
            try paused.frames.append(self.allocator, .{
                .level = level,
                .script = script,
                .line = line,
                .column = column,
                .function = function,
                .local = local,
                .closure = closure,
            });
        }
    }

    fn pollMessages(self: *Session) void {
        while (!self.disconnected) {
            const message = self.channel.poll(self.allocator) catch {
                self.disconnected = true;
                return;
            } orelse return;
            defer self.allocator.free(message);
            self.handle(message);
        }
    }

    fn receiveOne(self: *Session) void {
        const message = self.channel.receive(self.allocator) catch {
            self.disconnected = true;
            return;
        };
        defer self.allocator.free(message);
        self.handle(message);
    }

    /// The script of a filename atom, registering a script it names that
    /// was not known (code without a source the session was given).
    fn scriptOf(self: *Session, atom: engine.Atom) ?usize {
        if (atom == 0) return null;
        for (self.atoms.items) |entry| {
            if (entry.atom == atom) return entry.script;
        }
        const ctx = self.ctx orelse return null;
        const text = engine.atomText(ctx, atom) orelse return null;
        defer qjs.JS_FreeCString(ctx, text);
        const url = std.mem.span(text);
        const script = self.addScript(url, "", std.mem.startsWith(u8, url, "tagline:")) catch return null;
        const held = qjs.JS_DupAtom(ctx, atom);
        self.atoms.append(self.allocator, .{ .atom = held, .script = script }) catch qjs.JS_FreeAtom(ctx, held);
        return script;
    }

    fn breakpointAt(self: *const Session, script: usize, line: i32) ?u32 {
        if (!self.breakpoints_active) return null;
        for (self.breakpoints.items) |breakpoint| {
            if (breakpoint.line != line) continue;
            for (breakpoint.scripts.items) |index| {
                if (index == script) return breakpoint.id;
            }
        }
        return null;
    }

    fn breakpointApplies(self: *Session, breakpoint: Breakpoint, script_index: usize) bool {
        const script = self.scripts.items[script_index];
        if (script.builtin) return false;
        if (script.shown_url) |shown| {
            if (breakpoint.regex and self.regexMatches(breakpoint.pattern, shown)) return true;
            if (!breakpoint.regex and std.mem.eql(u8, breakpoint.pattern, shown)) return true;
        }
        if (breakpoint.regex) return self.regexMatches(breakpoint.pattern, script.url);
        if (std.mem.eql(u8, breakpoint.pattern, script.url)) return true;
        // `file:///path/to/handler.js` for a script named `handler.js`.
        return std.mem.endsWith(u8, breakpoint.pattern, script.url) and
            breakpoint.pattern[breakpoint.pattern.len - script.url.len - 1] == '/';
    }

    /// `new RegExp(pattern).test(text)`, false when the pattern is invalid.
    fn regexMatches(self: *Session, pattern: []const u8, text: []const u8) bool {
        const ctx = self.ctx orelse return false;
        const global = qjs.JS_GetGlobalObject(ctx);
        defer qjs.JS_FreeValue(ctx, global);
        const constructor = qjs.JS_GetPropertyStr(ctx, global, "RegExp");
        defer qjs.JS_FreeValue(ctx, constructor);
        var pattern_value = [_]qjs.JSValue{qjs.JS_NewStringLen(ctx, pattern.ptr, pattern.len)};
        defer qjs.JS_FreeValue(ctx, pattern_value[0]);
        const regex = qjs.JS_CallConstructor(ctx, constructor, 1, &pattern_value);
        defer qjs.JS_FreeValue(ctx, regex);
        if (qjs.JS_IsException(regex)) {
            clearException(ctx);
            return false;
        }
        const method = qjs.JS_GetPropertyStr(ctx, regex, "test");
        defer qjs.JS_FreeValue(ctx, method);
        var text_value = [_]qjs.JSValue{qjs.JS_NewStringLen(ctx, text.ptr, text.len)};
        defer qjs.JS_FreeValue(ctx, text_value[0]);
        const matched = qjs.JS_Call(ctx, method, regex, 1, &text_value);
        defer qjs.JS_FreeValue(ctx, matched);
        if (qjs.JS_IsException(matched)) {
            clearException(ctx);
            return false;
        }
        return qjs.JS_ToBool(ctx, matched) == 1;
    }

    /// Keep `value` for the client; returns its object id. Takes ownership.
    fn hold(self: *Session, value: qjs.JSValue) error{OutOfMemory}!u32 {
        self.objects.append(self.allocator, value) catch |err| {
            qjs.JS_FreeValue(self.ctx.?, value);
            return err;
        };
        return @intCast(self.objects.items.len);
    }

    fn heldObject(self: *const Session, object_id: []const u8) ?qjs.JSValue {
        const id = std.fmt.parseInt(usize, object_id, 10) catch return null;
        if (id == 0 or id > self.objects.items.len) return null;
        return self.objects.items[id - 1];
    }

    fn releaseObjects(self: *Session) void {
        const ctx = self.ctx orelse return;
        for (self.objects.items) |value| qjs.JS_FreeValue(ctx, value);
        self.objects.clearRetainingCapacity();
    }

    // --- messages ---------------------------------------------------------

    fn handle(self: *Session, text: []const u8) void {
        self.busy += 1;
        defer self.busy -= 1;
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const message = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return;
        if (message != .object) return;
        const id: ?i64 = if (message.object.get("id")) |value| switch (value) {
            .integer => |n| n,
            else => null,
        } else null;
        const method = stringField(message.object.get("method")) orelse "";
        const params: Params = .{ .object = if (message.object.get("params")) |value| switch (value) {
            .object => |object| object,
            else => null,
        } else null };

        var result: std.Io.Writer.Allocating = .init(a);
        var s: std.json.Stringify = .{ .writer = &result.writer };
        self.rejection = "";
        const outcome = self.dispatch(method, params, &s);
        const request_id = id orelse return;
        var response: std.Io.Writer.Allocating = .init(a);
        const reason: ?[]const u8 = if (outcome) |_| null else |err| if (err == error.Rejected) self.rejection else "internal error";
        writeResponse(&response.writer, request_id, result.written(), reason) catch return;
        self.send(response.written());
    }

    fn reject(self: *Session, reason: []const u8) MethodError {
        self.rejection = reason;
        return error.Rejected;
    }

    fn dispatch(self: *Session, method: []const u8, params: Params, s: *std.json.Stringify) MethodError!void {
        const Method = enum {
            @"Debugger.enable",
            @"Debugger.disable",
            @"Debugger.setBreakpointByUrl",
            @"Debugger.removeBreakpoint",
            @"Debugger.setBreakpointsActive",
            @"Debugger.getPossibleBreakpoints",
            @"Debugger.pause",
            @"Debugger.resume",
            @"Debugger.stepOver",
            @"Debugger.stepInto",
            @"Debugger.stepOut",
            @"Debugger.evaluateOnCallFrame",
            @"Debugger.setVariableValue",
            @"Debugger.getScriptSource",
            @"Debugger.setPauseOnExceptions",
            @"Runtime.enable",
            @"Runtime.getProperties",
            @"Runtime.evaluate",
            @"Runtime.callFunctionOn",
            @"Runtime.runIfWaitingForDebugger",
        };
        const known = std.meta.stringToEnum(Method, method) orelse {
            // Other methods succeed with nothing, so clients don't fail.
            try s.beginObject();
            return s.endObject();
        };
        switch (known) {
            .@"Debugger.enable" => {
                self.debugger_enabled = true;
                for (0..self.scripts.items.len) |index| self.sendScriptParsed(index);
                try s.beginObject();
                try s.objectField("debuggerId");
                try s.write("tagline-debugger");
                try s.endObject();
            },
            .@"Debugger.disable" => {
                self.debugger_enabled = false;
                try emptyResult(s);
            },
            .@"Debugger.setBreakpointByUrl" => try self.setBreakpointByUrl(params, s),
            .@"Debugger.removeBreakpoint" => {
                const id = std.fmt.parseInt(u32, params.string("breakpointId") orelse "", 10) catch 0;
                for (self.breakpoints.items, 0..) |*breakpoint, index| {
                    if (breakpoint.id != id) continue;
                    self.allocator.free(breakpoint.pattern);
                    breakpoint.scripts.deinit(self.allocator);
                    _ = self.breakpoints.orderedRemove(index);
                    break;
                }
                try emptyResult(s);
            },
            .@"Debugger.setBreakpointsActive" => {
                self.breakpoints_active = params.boolean("active") orelse true;
                try emptyResult(s);
            },
            .@"Debugger.getPossibleBreakpoints" => try self.possibleBreakpoints(params, s),
            .@"Debugger.pause" => {
                self.pause_requested = true;
                try emptyResult(s);
            },
            .@"Debugger.resume" => {
                if (self.paused != null) self.resume_requested = true;
                try emptyResult(s);
            },
            .@"Debugger.stepOver" => try self.resumeStepping(.over, s),
            .@"Debugger.stepInto" => try self.resumeStepping(.into, s),
            .@"Debugger.stepOut" => try self.resumeStepping(.out, s),
            .@"Debugger.evaluateOnCallFrame" => {
                const frame = try self.frameParam(params);
                const expression = params.string("expression") orelse "";
                try self.evaluate(frame.level, expression, params.boolean("returnByValue") orelse false, s);
            },
            .@"Debugger.setVariableValue" => try self.setVariableValue(params, s),
            .@"Debugger.getScriptSource" => {
                const id = std.fmt.parseInt(usize, params.string("scriptId") orelse "", 10) catch 0;
                if (id == 0 or id > self.scripts.items.len) return self.reject("no such script");
                try s.beginObject();
                try s.objectField("scriptSource");
                try s.write(self.scripts.items[id - 1].source);
                try s.endObject();
            },
            .@"Debugger.setPauseOnExceptions" => {
                const state = params.string("state") orelse "none";
                self.pause_on_exceptions = if (std.mem.eql(u8, state, "all") or std.mem.eql(u8, state, "caught"))
                    .all
                else if (std.mem.eql(u8, state, "uncaught"))
                    .uncaught
                else
                    .none;
                try emptyResult(s);
            },
            .@"Runtime.enable" => {
                self.sendEvent("Runtime.executionContextCreated",
                    \\{"context":{"id":1,"origin":"","name":"tagline","uniqueId":"tagline-1","auxData":{"isDefault":true}}}
                );
                try emptyResult(s);
            },
            .@"Runtime.getProperties" => try self.getProperties(params, s),
            .@"Runtime.evaluate" => {
                const expression = params.string("expression") orelse "";
                const by_value = params.boolean("returnByValue") orelse false;
                if (self.paused) |paused| {
                    if (paused.frames.items.len > 0) return self.evaluate(paused.frames.items[0].level, expression, by_value, s);
                }
                try self.evaluate(null, expression, by_value, s);
            },
            .@"Runtime.callFunctionOn" => try s.print("{{\"result\":{{\"type\":\"undefined\"}}}}", .{}),
            .@"Runtime.runIfWaitingForDebugger" => {
                self.waiting = false;
                try emptyResult(s);
            },
        }
    }

    fn resumeStepping(self: *Session, mode: StepMode, s: *std.json.Stringify) MethodError!void {
        const paused = self.paused orelse return self.reject("not paused");
        self.step = mode;
        self.step_depth = paused.depth;
        self.step_line = paused.line;
        self.step_script = paused.script;
        self.resume_requested = true;
        try emptyResult(s);
    }

    fn frameParam(self: *Session, params: Params) MethodError!Frame {
        const paused = self.paused orelse return self.reject("not paused");
        const level = std.fmt.parseInt(usize, params.string("callFrameId") orelse "", 10) catch return self.reject("no such call frame");
        for (paused.frames.items) |frame| {
            if (frame.level == level) return frame;
        }
        return self.reject("no such call frame");
    }

    fn setBreakpointByUrl(self: *Session, params: Params, s: *std.json.Stringify) MethodError!void {
        const regex = params.string("urlRegex");
        const pattern = params.string("url") orelse regex orelse return self.reject("url or urlRegex is required");
        const line = params.integer("lineNumber") orelse return self.reject("lineNumber is required");
        if (line < 0 or line >= std.math.maxInt(i32)) return self.reject("lineNumber is out of range");
        const column = params.integer("columnNumber") orelse 0;

        const owned = try self.allocator.dupe(u8, pattern);
        try self.breakpoints.append(self.allocator, .{
            .id = self.next_breakpoint,
            .pattern = owned,
            .regex = params.string("url") == null,
            .line = @intCast(line + 1),
            .column = std.math.cast(i32, column) orelse 0,
        });
        self.next_breakpoint += 1;
        const breakpoint = &self.breakpoints.items[self.breakpoints.items.len - 1];
        for (0..self.scripts.items.len) |index| {
            if (self.breakpointApplies(breakpoint.*, index)) try breakpoint.scripts.append(self.allocator, index);
        }

        try s.beginObject();
        try s.objectField("breakpointId");
        try s.print("\"{d}\"", .{breakpoint.id});
        try s.objectField("locations");
        try s.beginArray();
        for (breakpoint.scripts.items) |index| {
            try s.print("{{\"scriptId\":\"{d}\",\"lineNumber\":{d},\"columnNumber\":{d}}}", .{ index + 1, line, breakpoint.column });
        }
        try s.endArray();
        try s.endObject();
    }

    fn possibleBreakpoints(_: *Session, params: Params, s: *std.json.Stringify) MethodError!void {
        const start = params.child("start");
        const script_id = start.string("scriptId") orelse "";
        const first = start.integer("lineNumber") orelse 0;
        const last = params.child("end").integer("lineNumber") orelse first + 1;
        try s.beginObject();
        try s.objectField("locations");
        try s.beginArray();
        var line = @max(first, 0);
        while (line < last and line - first < max_possible_lines) : (line += 1) {
            try s.beginObject();
            try s.objectField("scriptId");
            try s.write(script_id);
            try s.objectField("lineNumber");
            try s.write(line);
            try s.objectField("columnNumber");
            try s.write(0);
            try s.endObject();
        }
        try s.endArray();
        try s.endObject();
    }

    /// Evaluate in the frame at `level`, or as global code when null.
    fn evaluate(self: *Session, level: ?usize, expression: []const u8, by_value: bool, s: *std.json.Stringify) MethodError!void {
        const ctx = self.ctx orelse return self.reject("no run");
        const source = try self.allocator.dupeSentinel(u8, expression, 0);
        defer self.allocator.free(source);
        const limited = self.paused != null or self.waiting;
        if (limited) if (self.clock) |clock| clock.begin_evaluation(clock.context);
        const value = if (level) |frame|
            engine.evalInFrame(ctx, frame, source, "<debugger>")
        else
            qjs.JS_Eval(ctx, source.ptr, source.len, "<debugger>", qjs.JS_EVAL_TYPE_GLOBAL);
        if (limited) if (self.clock) |clock| clock.end_evaluation(clock.context);
        defer qjs.JS_FreeValue(ctx, value);

        try s.beginObject();
        if (qjs.JS_IsException(value)) {
            const exception = qjs.JS_GetException(ctx);
            defer qjs.JS_FreeValue(ctx, exception);
            try s.objectField("result");
            try self.writeRemote(s, exception, false);
            try s.objectField("exceptionDetails");
            try s.beginObject();
            try s.objectField("exceptionId");
            try s.write(1);
            try s.objectField("text");
            try s.write("Uncaught");
            try s.objectField("lineNumber");
            try s.write(0);
            try s.objectField("columnNumber");
            try s.write(0);
            try s.objectField("exception");
            try self.writeRemote(s, exception, false);
            try s.endObject();
        } else {
            try s.objectField("result");
            try self.writeRemote(s, value, by_value);
        }
        try s.endObject();
    }

    fn setVariableValue(self: *Session, params: Params, s: *std.json.Stringify) MethodError!void {
        const ctx = self.ctx orelse return self.reject("no run");
        const frame = try self.frameParam(params);
        const name = try self.allocator.dupeSentinel(u8, params.string("variableName") orelse return self.reject("variableName is required"), 0);
        defer self.allocator.free(name);
        const new_value = params.child("newValue");

        const value = if (new_value.object == null)
            quickjs.undefinedValue()
        else if (new_value.string("objectId")) |object_id|
            qjs.JS_DupValue(ctx, self.heldObject(object_id) orelse return self.reject("no such object"))
        else if (new_value.string("unserializableValue")) |text| value: {
            const source = try self.allocator.dupeSentinel(u8, text, 0);
            defer self.allocator.free(source);
            if (self.clock) |clock| clock.begin_evaluation(clock.context);
            defer if (self.clock) |clock| clock.end_evaluation(clock.context);
            break :value qjs.JS_Eval(ctx, source.ptr, source.len, "<debugger>", qjs.JS_EVAL_TYPE_GLOBAL);
        } else if (new_value.object.?.get("value")) |json| value: {
            const text = try std.json.Stringify.valueAlloc(self.allocator, json, .{});
            defer self.allocator.free(text);
            const text_z = try self.allocator.dupeSentinel(u8, text, 0);
            defer self.allocator.free(text_z);
            break :value qjs.JS_ParseJSON(ctx, text_z.ptr, text.len, "<debugger>");
        } else quickjs.undefinedValue();
        if (qjs.JS_IsException(value)) {
            clearException(ctx);
            return self.reject("the new value is not valid");
        }

        const kept = qjs.JS_DupValue(ctx, value);
        defer qjs.JS_FreeValue(ctx, kept);
        engine.setVariable(ctx, frame.level, name, value) catch |err| return self.reject(switch (err) {
            error.NotFound => "no such variable in the frame",
            error.ReadOnly => "the variable is a constant",
            error.InvalidArgument => "the variable cannot be set",
        });
        // Keep the frame's scope objects in step with the frame.
        for ([_]u32{ frame.local, frame.closure }) |object_id| {
            const scope = self.objects.items[object_id - 1];
            const atom = qjs.JS_NewAtom(ctx, name.ptr);
            defer qjs.JS_FreeAtom(ctx, atom);
            if (qjs.JS_GetOwnProperty(ctx, null, scope, atom) == 1) {
                _ = qjs.JS_DefinePropertyValueStr(ctx, scope, name.ptr, qjs.JS_DupValue(ctx, kept), qjs.JS_PROP_C_W_E);
            }
        }
        try emptyResult(s);
    }

    fn getProperties(self: *Session, params: Params, s: *std.json.Stringify) MethodError!void {
        const ctx = self.ctx orelse return self.reject("no run");
        const object = self.heldObject(params.string("objectId") orelse "") orelse return self.reject("no such object");
        try s.beginObject();
        try s.objectField("result");
        try s.beginArray();
        if (!(params.boolean("accessorPropertiesOnly") orelse false)) {
            var names: [*c]qjs.JSPropertyEnum = null;
            var count: u32 = 0;
            if (qjs.JS_GetOwnPropertyNames(ctx, &names, &count, object, qjs.JS_GPN_STRING_MASK) < 0) {
                clearException(ctx);
            } else {
                defer qjs.JS_FreePropertyEnum(ctx, names, count);
                for (0..@min(count, max_properties)) |index| try self.writeProperty(s, object, names[index].atom);
            }
        }
        try s.endArray();
        try s.endObject();
    }

    /// One own property, read without calling getters.
    fn writeProperty(self: *Session, s: *std.json.Stringify, object: qjs.JSValue, atom: qjs.JSAtom) MethodError!void {
        const ctx = self.ctx.?;
        var descriptor: qjs.JSPropertyDescriptor = undefined;
        const found = qjs.JS_GetOwnProperty(ctx, &descriptor, object, atom);
        if (found < 0) {
            clearException(ctx);
            return;
        }
        if (found == 0) return;
        defer {
            qjs.JS_FreeValue(ctx, descriptor.value);
            qjs.JS_FreeValue(ctx, descriptor.getter);
            qjs.JS_FreeValue(ctx, descriptor.setter);
        }
        const name = qjs.JS_AtomToCString(ctx, atom) orelse {
            clearException(ctx);
            return;
        };
        defer qjs.JS_FreeCString(ctx, name);
        try s.beginObject();
        try s.objectField("name");
        try s.write(std.mem.span(name));
        if (descriptor.flags & qjs.JS_PROP_GETSET != 0) {
            if (!qjs.JS_IsUndefined(descriptor.getter)) {
                try s.objectField("get");
                try self.writeRemote(s, descriptor.getter, false);
            }
            if (!qjs.JS_IsUndefined(descriptor.setter)) {
                try s.objectField("set");
                try self.writeRemote(s, descriptor.setter, false);
            }
        } else {
            try s.objectField("value");
            try self.writeRemote(s, descriptor.value, false);
            try s.objectField("writable");
            try s.write(descriptor.flags & qjs.JS_PROP_WRITABLE != 0);
        }
        try s.objectField("configurable");
        try s.write(descriptor.flags & qjs.JS_PROP_CONFIGURABLE != 0);
        try s.objectField("enumerable");
        try s.write(descriptor.flags & qjs.JS_PROP_ENUMERABLE != 0);
        try s.objectField("isOwn");
        try s.write(true);
        try s.endObject();
    }

    /// A CDP `RemoteObject`. Objects are held and get an object id; with
    /// `by_value` a value that JSON can carry is sent as JSON instead.
    fn writeRemote(self: *Session, s: *std.json.Stringify, value: qjs.JSValue, by_value: bool) MethodError!void {
        try s.beginObject();
        try self.writeRemoteFields(s, value, by_value);
        try s.endObject();
    }

    fn writeRemoteFields(self: *Session, s: *std.json.Stringify, value: qjs.JSValue, by_value: bool) MethodError!void {
        const ctx = self.ctx.?;
        if (qjs.JS_IsUndefined(value) or qjs.JS_IsUninitialized(value)) {
            try s.objectField("type");
            return s.write("undefined");
        }
        if (qjs.JS_IsNull(value)) {
            try s.objectField("type");
            try s.write("object");
            try s.objectField("subtype");
            try s.write("null");
            try s.objectField("value");
            return s.write(null);
        }
        if (qjs.JS_IsBool(value)) {
            try s.objectField("type");
            try s.write("boolean");
            try s.objectField("value");
            return s.write(qjs.JS_ToBool(ctx, value) == 1);
        }
        if (qjs.JS_IsNumber(value)) {
            var number: f64 = 0;
            _ = qjs.JS_ToFloat64(ctx, &number, value);
            try s.objectField("type");
            try s.write("number");
            if (std.math.isNan(number) or std.math.isInf(number) or (number == 0 and std.math.signbit(number))) {
                const text = if (std.math.isNan(number)) "NaN" else if (std.math.isInf(number)) (if (number > 0) "Infinity" else "-Infinity") else "-0";
                try s.objectField("unserializableValue");
                try s.write(text);
                try s.objectField("description");
                return s.write(text);
            }
            try s.objectField("value");
            if (@floor(number) == number and @abs(number) < 9007199254740992) {
                const integer: i64 = @intFromFloat(number);
                try s.write(integer);
                try s.objectField("description");
                return s.print("\"{d}\"", .{integer});
            }
            try s.write(number);
            try s.objectField("description");
            return s.print("\"{d}\"", .{number});
        }
        if (qjs.JS_IsString(value)) {
            try s.objectField("type");
            try s.write("string");
            try s.objectField("value");
            return self.writeText(s, value, null);
        }
        if (qjs.JS_IsBigInt(value)) {
            try s.objectField("type");
            try s.write("bigint");
            try s.objectField("unserializableValue");
            try self.writeTextSuffixed(s, value, "n");
            try s.objectField("description");
            return self.writeTextSuffixed(s, value, "n");
        }
        if (qjs.JS_IsSymbol(value)) {
            try s.objectField("type");
            try s.write("symbol");
            try s.objectField("description");
            return s.write("Symbol()");
        }
        if (!qjs.JS_IsObject(value)) {
            try s.objectField("type");
            return s.write("undefined");
        }

        if (by_value) {
            const json = qjs.JS_JSONStringify(ctx, value, quickjs.undefinedValue(), quickjs.undefinedValue());
            defer qjs.JS_FreeValue(ctx, json);
            if (qjs.JS_IsString(json)) {
                var len: usize = 0;
                if (qjs.JS_ToCStringLen2(ctx, &len, json, false)) |text| {
                    defer qjs.JS_FreeCString(ctx, text);
                    try s.objectField("type");
                    try s.write(if (qjs.JS_IsFunction(ctx, value)) "function" else "object");
                    try s.objectField("value");
                    try s.beginWriteRaw();
                    try s.writer.writeAll(text[0..len]);
                    s.endWriteRaw();
                    return;
                }
            }
            clearException(ctx);
        }

        const id = try self.hold(qjs.JS_DupValue(ctx, value));
        if (qjs.JS_IsFunction(ctx, value)) {
            try s.objectField("type");
            try s.write("function");
            try s.objectField("className");
            try s.write("Function");
            try s.objectField("description");
            try self.writeText(s, value, max_description_bytes);
        } else {
            try s.objectField("type");
            try s.write("object");
            if (qjs.JS_IsArray(value)) {
                var length: i64 = 0;
                if (qjs.JS_GetLength(ctx, value, &length) < 0) clearException(ctx);
                try s.objectField("subtype");
                try s.write("array");
                try s.objectField("className");
                try s.write("Array");
                try s.objectField("description");
                try s.print("\"Array({d})\"", .{length});
            } else if (qjs.JS_IsError(value)) {
                try s.objectField("subtype");
                try s.write("error");
                try s.objectField("className");
                try s.write("Error");
                try s.objectField("description");
                try self.writeText(s, value, null);
            } else {
                try s.objectField("className");
                try s.write("Object");
                try s.objectField("description");
                try s.write("Object");
            }
        }
        try s.objectField("objectId");
        try s.print("\"{d}\"", .{id});
    }

    /// `String(value)` as a JSON string, cut to `limit` bytes.
    fn writeText(self: *Session, s: *std.json.Stringify, value: qjs.JSValue, limit: ?usize) MethodError!void {
        const ctx = self.ctx.?;
        var len: usize = 0;
        const text = qjs.JS_ToCStringLen2(ctx, &len, value, false) orelse {
            clearException(ctx);
            return s.write("");
        };
        defer qjs.JS_FreeCString(ctx, text);
        var shown = text[0..len];
        if (limit) |max| if (shown.len > max) {
            shown = shown[0..max];
            // Don't cut a UTF-8 sequence.
            while (shown.len > 0 and shown[shown.len - 1] & 0xC0 == 0x80) shown.len -= 1;
            if (shown.len > 0 and shown[shown.len - 1] & 0x80 != 0) shown.len -= 1;
        };
        try s.write(shown);
    }

    fn writeTextSuffixed(self: *Session, s: *std.json.Stringify, value: qjs.JSValue, suffix: []const u8) MethodError!void {
        const ctx = self.ctx.?;
        var len: usize = 0;
        const text = qjs.JS_ToCStringLen2(ctx, &len, value, false) orelse {
            clearException(ctx);
            return s.write(suffix);
        };
        defer qjs.JS_FreeCString(ctx, text);
        try s.print("\"{s}{s}\"", .{ text[0..len], suffix });
    }

    /// A log line of the function, as a console message in the client:
    /// `kind` is the console type (`log`, `debug`, `warning`, `error`). The
    /// stack trace holds the frames of the function's own code, so the
    /// client shows where the line was written.
    pub fn console(self: *Session, ctx: *qjs.JSContext, kind: []const u8, message: []const u8, fields: []const u8) void {
        if (self.disconnected) return;
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        self.writeConsole(&out.writer, ctx, kind, message, fields) catch return;
        self.sendEvent("Runtime.consoleAPICalled", out.written());
    }

    fn writeConsole(self: *Session, w: *std.Io.Writer, ctx: *qjs.JSContext, kind: []const u8, message: []const u8, fields: []const u8) !void {
        var s: std.json.Stringify = .{ .writer = w };
        try s.beginObject();
        try s.objectField("type");
        try s.write(kind);
        try s.objectField("args");
        try s.beginArray();
        for ([_][]const u8{ message, fields }, 0..) |text, index| {
            if (index > 0 and text.len == 0) continue;
            try s.beginObject();
            try s.objectField("type");
            try s.write("string");
            try s.objectField("value");
            try s.write(text);
            try s.endObject();
        }
        try s.endArray();
        try s.objectField("executionContextId");
        try s.write(1);
        try s.objectField("timestamp");
        try s.write(unixMs());
        try s.objectField("stackTrace");
        try s.beginObject();
        try s.objectField("callFrames");
        try s.beginArray();
        var level: usize = 0;
        while (engine.frameInfo(ctx, level)) |info| : (level += 1) {
            if (info.native) continue;
            const index = self.scriptOf(info.filename) orelse continue;
            const script = self.scripts.items[index];
            if (script.builtin) continue;
            const line = info.line orelse continue;
            const name = engine.atomText(ctx, info.function);
            defer if (name) |text| qjs.JS_FreeCString(ctx, text);
            try s.beginObject();
            try s.objectField("functionName");
            try s.write(if (name) |text| std.mem.span(text) else "");
            try s.objectField("scriptId");
            try s.print("\"{d}\"", .{index + 1});
            try s.objectField("url");
            try s.write(script.shown_url orelse script.url);
            try s.objectField("lineNumber");
            try s.write(@max(line - 1, 0));
            try s.objectField("columnNumber");
            try s.write(@max(info.column - 1, 0));
            try s.endObject();
        }
        try s.endArray();
        try s.endObject();
        try s.endObject();
    }

    // --- events -----------------------------------------------------------

    fn send(self: *Session, message: []const u8) void {
        if (self.disconnected) return;
        self.channel.send(message) catch {
            self.disconnected = true;
        };
    }

    /// Send an event whose params are already JSON.
    fn sendEvent(self: *Session, method: []const u8, params_json: []const u8) void {
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        out.writer.print("{{\"method\":\"{s}\",\"params\":{s}}}", .{ method, params_json }) catch return;
        self.send(out.written());
    }

    fn sendScriptParsed(self: *Session, index: usize) void {
        const script = self.scripts.items[index];
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        var s: std.json.Stringify = .{ .writer = &out.writer };
        writeScriptParsed(&s, index, script) catch return;
        self.sendEvent("Debugger.scriptParsed", out.written());
    }

    fn sendPaused(self: *Session, reason: Reason, thrown: ?qjs.JSValue) !void {
        const ctx = self.ctx.?;
        const paused = self.paused.?;
        var out: std.Io.Writer.Allocating = .init(self.allocator);
        defer out.deinit();
        var s: std.json.Stringify = .{ .writer = &out.writer };
        const global = try self.hold(qjs.JS_GetGlobalObject(ctx));
        try s.beginObject();
        try s.objectField("callFrames");
        try s.beginArray();
        for (paused.frames.items) |frame| {
            const script = self.scripts.items[frame.script];
            try s.beginObject();
            try s.objectField("callFrameId");
            try s.print("\"{d}\"", .{frame.level});
            try s.objectField("functionName");
            try s.write(frame.function);
            try s.objectField("location");
            try s.print("{{\"scriptId\":\"{d}\",\"lineNumber\":{d},\"columnNumber\":{d}}}", .{ frame.script + 1, @max(frame.line - 1, 0), @max(frame.column - 1, 0) });
            try s.objectField("url");
            try s.write(script.shown_url orelse script.url);
            try s.objectField("scopeChain");
            try s.beginArray();
            try writeScope(&s, "local", frame.local);
            try writeScope(&s, "closure", frame.closure);
            try writeScope(&s, "global", global);
            try s.endArray();
            try s.objectField("this");
            try s.print("{{\"type\":\"undefined\"}}", .{});
            try s.endObject();
        }
        try s.endArray();
        try s.objectField("reason");
        try s.write(@tagName(reason.kind));
        try s.objectField("hitBreakpoints");
        try s.beginArray();
        if (reason.breakpoint) |id| try s.print("\"{d}\"", .{id});
        try s.endArray();
        if (thrown) |value| {
            try s.objectField("data");
            try self.writeRemote(&s, value, false);
        }
        try s.endObject();
        self.sendEvent("Debugger.paused", out.written());
    }
};

fn writeScope(s: *std.json.Stringify, kind: []const u8, object_id: u32) !void {
    try s.beginObject();
    try s.objectField("type");
    try s.write(kind);
    try s.objectField("object");
    try s.print("{{\"type\":\"object\",\"className\":\"Object\",\"description\":\"Object\",\"objectId\":\"{d}\"}}", .{object_id});
    try s.endObject();
}

/// The URL of the bundle file `name` (`./lib/view.js`, `../shared/a.js`)
/// when the entry is at `entry_url` (`file:///app/todo.js`). Owned by the
/// caller.
pub fn moduleUrl(allocator: std.mem.Allocator, entry_url: []const u8, name: []const u8) error{OutOfMemory}![]u8 {
    const root_end = if (std.mem.find(u8, entry_url, "://")) |at| at + 3 else 0;
    var directory = entry_url[0 .. std.mem.findScalarLast(u8, entry_url, '/') orelse return allocator.dupe(u8, name)];
    var rest = name;
    if (std.mem.startsWith(u8, rest, "./")) rest = rest[2..];
    // Above the root stays at the root, as in a browser.
    while (std.mem.startsWith(u8, rest, "../")) : (rest = rest[3..]) {
        const slash = std.mem.findScalarLast(u8, directory, '/') orelse continue;
        if (slash >= root_end) directory = directory[0..slash];
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, directory);
    try out.append(allocator, '/');
    for (rest) |byte| {
        if (std.ascii.isAlphanumeric(byte) or std.mem.findScalar(u8, "-._~!$&'()*+,;=:@/", byte) != null) {
            try out.append(allocator, byte);
        } else {
            try out.print(allocator, "%{X:0>2}", .{byte});
        }
    }
    return out.toOwnedSlice(allocator);
}

test "a bundle file's URL is next to the entry's" {
    const cases = [_][3][]const u8{
        .{ "file:///home/me/app/todo.js", "./lib/view.js", "file:///home/me/app/lib/view.js" },
        .{ "file:///home/me/app/todo.js", "../shared/a b.js", "file:///home/me/shared/a%20b.js" },
        .{ "file:///app.js", "../../x.js", "file:///x.js" },
        .{ "todo.js", "./x.js", "./x.js" },
    };
    for (cases) |case| {
        const url = try moduleUrl(std.testing.allocator, case[0], case[1]);
        defer std.testing.allocator.free(url);
        try std.testing.expectEqualStrings(case[2], url);
    }
}

fn writeScriptParsed(s: *std.json.Stringify, index: usize, script: Script) !void {
    try s.beginObject();
    try s.objectField("scriptId");
    try s.print("\"{d}\"", .{index + 1});
    try s.objectField("url");
    try s.write(script.shown_url orelse script.url);
    try s.objectField("startLine");
    try s.write(0);
    try s.objectField("startColumn");
    try s.write(0);
    try s.objectField("endLine");
    try s.write(std.mem.count(u8, script.source, "\n"));
    try s.objectField("endColumn");
    try s.write(0);
    try s.objectField("executionContextId");
    try s.write(1);
    try s.objectField("hash");
    try s.write("");
    try s.objectField("isModule");
    try s.write(true);
    try s.objectField("length");
    try s.write(script.source.len);
    try s.endObject();
}

/// `{"id":…,"result":…}`, or `{"id":…,"error":…}` when there is a reason.
fn writeResponse(w: *std.Io.Writer, id: i64, result_json: []const u8, reason: ?[]const u8) !void {
    const text = reason orelse return w.print("{{\"id\":{d},\"result\":{s}}}", .{ id, result_json });
    try w.print("{{\"id\":{d},\"error\":{{\"code\":-32000,\"message\":", .{id});
    try std.json.Stringify.encodeJsonString(text, .{}, w);
    try w.writeAll("}}");
}

fn emptyResult(s: *std.json.Stringify) !void {
    try s.beginObject();
    try s.endObject();
}

fn clearException(ctx: *qjs.JSContext) void {
    qjs.JS_FreeValue(ctx, qjs.JS_GetException(ctx));
}

fn stringField(value: ?std.json.Value) ?[]const u8 {
    return switch (value orelse return null) {
        .string => |text| text,
        else => null,
    };
}

/// A method's `params`, absent fields read as null.
const Params = struct {
    object: ?std.json.ObjectMap,

    fn get(self: Params, name: []const u8) ?std.json.Value {
        return (self.object orelse return null).get(name);
    }

    fn string(self: Params, name: []const u8) ?[]const u8 {
        return stringField(self.get(name));
    }

    fn integer(self: Params, name: []const u8) ?i64 {
        return switch (self.get(name) orelse return null) {
            .integer => |n| n,
            .float => |f| if (@floor(f) == f and @abs(f) < 1e15) @intFromFloat(f) else null,
            else => null,
        };
    }

    fn boolean(self: Params, name: []const u8) ?bool {
        return switch (self.get(name) orelse return null) {
            .bool => |b| b,
            else => null,
        };
    }

    fn child(self: Params, name: []const u8) Params {
        return .{ .object = switch (self.get(name) orelse return .{ .object = null }) {
            .object => |object| object,
            else => null,
        } };
    }
};

// Debugger core tests (ADR-0013): a scripted client drives a real run
// through `runtime.invoke` with `Request.debug`.
const bundle_mod = @import("../bundle.zig");
const runtime = @import("../runtime.zig");
const testing = std.testing;
const Step = channel_mod.Script.Step;

const sample_source =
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
    script: channel_mod.Script,
    session: Session,
    outcome: runtime.Outcome = undefined,

    fn start(self: *Run, steps: []const Step, run_request: runtime.Request) void {
        self.startShown(steps, run_request, null);
    }

    /// Like `start`, with the client shown `source_url` for the function.
    fn startShown(self: *Run, steps: []const Step, run_request: runtime.Request, source_url: ?[]const u8) void {
        self.script = channel_mod.Script.init(testing.allocator, steps);
        self.session = Session.init(testing.allocator, self.script.channel());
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
    }, request("{\"n\":5}", sample_source));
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
    }, request("{\"n\":5}", sample_source), "file:///home/me/app/todo.js");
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
    }, request("{\"n\":1}", sample_source));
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
    var limited = request("{\"n\":1}", sample_source);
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
        run.start(&.{}, request("{\"n\":1}", sample_source));
        defer run.deinit();
        try testing.expectEqual(@as(?runtime.FailureKind, .cancelled), run.outcome.failure);
    }
    {
        var run: Run = undefined;
        run.start(&.{
            .{ .send = "{\"id\":1,\"method\":\"Debugger.setBreakpointByUrl\",\"params\":{\"url\":\"handler.js\",\"lineNumber\":8}}" },
            .{ .send = "{\"id\":2,\"method\":\"Runtime.runIfWaitingForDebugger\"}" },
        }, request("{\"n\":1}", sample_source));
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
    }, request("{\"n\":1}", sample_source));
    defer run.deinit();
    try run.expectResult("{\"total\":22}");
    try run.expectSent(&.{"{\"id\":1,\"result\":{}}"});
    try run.expectSent(&.{"{\"id\":2,\"error\":{\"code\":-32000,\"message\":\"no such script\"}}"});
    try run.expectSent(&.{ "\"id\":3", "not paused" });
}
