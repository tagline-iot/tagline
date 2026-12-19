//! Async RPC request pipeline: context validation, authentication,
//! authorization, deadline, tracing and declared exception mapping.
//! OCaml `lib/lns_rpc/request.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const AsyncCore = @import("../../../lib/async/async_core.zig");
const ApiError = @import("api_error.zig");
const AuthLimit = @import("auth_limit.zig");
const Authenticator = @import("authenticator.zig").Authenticator;
const Common = @import("common.zig").Common;
const Principal = @import("principal.zig").Principal;
const RequestContext = @import("request_context.zig");
const Scope = @import("scope.zig").Scope;
const Result = @import("../../../lib/result.zig").Result;
const observability = @import("../../../lib/observability.zig");
const RpcLog = @import("log.zig");

/// Interpret the server's opaque per-connection context as an auth limiter.
pub fn connectionLimiter(context: ?*anyopaque) ?*AuthLimit.Limiter {
    const raw = context orelse return null;
    return @ptrCast(@alignCast(raw));
}

pub const default_deadline_seconds = 10.0;
const billion: f64 = 1_000_000_000.0;

pub fn Outcome(comptime T: type, comptime Exc: type) type {
    return union(enum) {
        ok: T,
        declared: Exc,
        /// Unexpected, internal, undeclared or expired request. The transport
        /// maps this to INTERNAL_ERROR with only this request ID.
        failed: []const u8,
    };
}

pub const IdGenerator = struct {
    context: *anyopaque,
    generate: *const fn (*anyopaque) []const u8,

    pub fn generateRequestId(self: IdGenerator) []const u8 {
        return self.generate(self.context);
    }
};

pub const Env = struct {
    allocator: Allocator,
    clock: AsyncCore.Clock,
    authenticator: *Authenticator,
    generator: IdGenerator,
    deadline_ns: u64,
    observer: observability.Observer,

    pub fn init(
        allocator: Allocator,
        clock_value: AsyncCore.Clock,
        authenticator: *Authenticator,
        generator: IdGenerator,
        deadline_seconds: ?f64,
        observer: observability.Observer,
    ) error{InvalidArgument}!Env {
        return .{
            .allocator = allocator,
            .clock = clock_value,
            .authenticator = authenticator,
            .generator = generator,
            .deadline_ns = try checkedDeadline(deadline_seconds orelse default_deadline_seconds),
            .observer = observer,
        };
    }
};

fn checkedDeadline(seconds: f64) error{InvalidArgument}!u64 {
    if (!std.math.isFinite(seconds) or seconds <= 0) return error.InvalidArgument;
    const ns = seconds * billion;
    if (ns >= 18446744073709551615.0) return error.InvalidArgument;
    return @intFromFloat(ns);
}

pub fn clock(env: *const Env) AsyncCore.Clock {
    return env.clock;
}

/// A stateful request. Keep it alive until `done` fires and, after timeout,
/// until any accepted authentication operation also completes.
pub fn Operation(comptime Context: type, comptime T: type, comptime Exc: type) type {
    return struct {
        const Self = @This();
        const AuthOperation = Authenticator.Operation(*Self);
        pub const HandlerDone = *const fn (*Self, anyerror!Result(T, ApiError.ApiError)) void;
        const Handler = *const fn (Context, RequestContext.Authorized, HandlerDone) void;
        pub const Retired = struct { context: *anyopaque, call: *const fn (*anyopaque) void };

        auth_operation: AuthOperation = undefined,
        timer: AsyncCore.Clock.Timer = .{ .task = .{ .run = timerFired } },
        env: *Env,
        context: Context,
        arena: Allocator,
        done: *const fn (Context, Outcome(T, Exc)) void,
        handler: Handler,
        handler_context: ?RequestContext.RequestContext = null,
        authorized: ?RequestContext.Authorized = null,
        trace_parent: observability.Context = .empty,
        trace_context: observability.Context = .empty,
        started_ns: i64 = 0,
        request_id: ?[]const u8 = null,
        finished: bool = false,
        span_started: bool = false,
        required_scope: ?Scope = null,
        retired: ?Retired = null,
        auth_retired: bool = false,

        pub fn start(
            self: *Self,
            env: *Env,
            context: Context,
            arena: Allocator,
            scoping: RequestContext.Scoping,
            required: ?Scope,
            limiter: ?*AuthLimit.Limiter,
            deadline_seconds: ?f64,
            thrift_context: ?*const Common.RequestContext,
            retired: ?Retired,
            handler: Handler,
            done: *const fn (Context, Outcome(T, Exc)) void,
        ) error{InvalidArgument}!void {
            const timeout_ns = if (deadline_seconds) |seconds| try checkedDeadline(seconds) else env.deadline_ns;
            self.* = .{
                .env = env,
                .context = context,
                .arena = arena,
                .done = done,
                .handler = handler,
                .required_scope = required,
                .retired = retired,
            };
            const validated = RequestContext.validate(scoping, env.generator, thrift_context);
            switch (validated) {
                .err => |err| {
                    self.retireAuth();
                    self.finishApiError(err, null, false);
                    return;
                },
                .ok => |request| {
                    // IdGenerator values are borrowed. Copy the generated
                    // request ID into this call's arena so later requests
                    // cannot overwrite a shared generator scratch buffer.
                    const owned_id = self.arena.dupe(u8, request.request_id) catch {
                        self.request_id = request.request_id;
                        self.retireAuth();
                        self.finishFailed(.raised);
                        return;
                    };
                    var owned_request = request;
                    owned_request.request_id = owned_id;
                    self.handler_context = owned_request;
                    self.request_id = owned_id;
                    self.trace_parent = request.trace;
                },
            }
            self.span_started = true;
            self.started_ns = env.observer.nowNs();
            self.trace_context = observability.childContext(env.observer, .debug, .rpc_request, self.trace_parent);
            const deadline = env.clock.now() +| timeout_ns;
            self.timer.task = .{ .run = timerFired };
            env.clock.sleepUntil(&self.timer, deadline);
            self.auth_operation.start(
                env.authenticator,
                arena,
                self.handler_context.?.api_key,
                limiter,
                self,
                authDone,
            );
        }

        fn authDone(self: *Self, result: Result(Principal, ApiError.ApiError)) void {
            defer self.retireAuth();
            if (self.finished) return;
            switch (result) {
                .err => |err| self.finishApiError(err, .rejected, true),
                .ok => |principal| switch (RequestContext.authorize(&self.handler_context.?, principal, self.required_scope)) {
                    .err => |err| self.finishApiError(err, .rejected, true),
                    .ok => |authorized| self.handler(self.context, authorized.withTrace(self.trace_context), handlerDone),
                },
            }
        }

        fn retireAuth(self: *Self) void {
            if (self.auth_retired) return;
            self.auth_retired = true;
            if (self.retired) |callback| callback.call(callback.context);
        }

        fn timerFired(task: *AsyncCore.Task) void {
            const timer: *AsyncCore.Clock.Timer = @fieldParentPtr("task", task);
            const self: *Self = @fieldParentPtr("timer", timer);
            if (self.finished) return;
            RpcLog.warn("request.deadline", "RPC request deadline exceeded");
            self.finishFailed(.raised);
        }

        fn handlerDone(self: *Self, result: anyerror!Result(T, ApiError.ApiError)) void {
            if (self.finished) return;
            const outcome = result catch {
                self.finishFailed(.raised);
                return;
            };
            switch (outcome) {
                .err => |err| self.finishApiError(err, .rejected, true),
                .ok => |value| self.finish(.{ .ok = value }, .succeeded),
            }
        }

        fn finishApiError(self: *Self, err: ApiError.ApiError, span_outcome: ?observability.Outcome, span_if_started: bool) void {
            if (self.finished) return;
            const declared = ApiError.toDeclared(Exc, self.arena, err) catch {
                self.finishFailed(.raised);
                return;
            };
            if (declared) |exception| {
                self.finish(.{ .declared = exception }, span_outcome orelse .rejected);
            } else {
                const id = self.request_id orelse self.env.generator.generateRequestId();
                RpcLog.err("request.undeclared", "undeclared or internal RPC error");
                self.finish(.{ .failed = id }, if (span_if_started) span_outcome orelse .rejected else null);
            }
        }

        fn finishFailed(self: *Self, outcome: observability.Outcome) void {
            if (self.finished) return;
            const id = self.request_id orelse self.env.generator.generateRequestId();
            self.finish(.{ .failed = id }, outcome);
        }

        fn finish(self: *Self, result: Outcome(T, Exc), span_outcome: ?observability.Outcome) void {
            if (self.finished) return;
            self.finished = true;
            self.env.clock.cancel(&self.timer);
            if (self.span_started) {
                const now = self.env.observer.nowNs();
                const duration = if (now >= self.started_ns) now - self.started_ns else 0;
                observability.recordSpanContext(
                    self.env.observer,
                    .debug,
                    .rpc_request,
                    self.trace_context,
                    duration,
                    span_outcome orelse .raised,
                    self.trace_parent,
                );
            }
            self.done(self.context, result);
        }
    };
}

// PORT STATUS
// source: lib/lns_rpc/request.ml (+ .mli)
// todos: 0    confidence: medium
// note: owned operation and timer replace Eio timeout fibers; handler yields via completion callback
