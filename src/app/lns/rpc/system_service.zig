//! System identity and health handlers.
//! OCaml `lib/lns_rpc/system_service.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Authenticator = @import("authenticator.zig").Authenticator;
const Common = @import("common.zig").Common;
const Request = @import("request.zig");
const Scope = @import("scope.zig").Scope;
const SystemModule = @import("system.zig");
const System = SystemModule.System;
const Thrift = @import("../../../lib/thrift/wire.zig");

pub const api_version = "1.0.0";

pub const HealthProbe = struct {
    context: *anyopaque,
    check: *const fn (*anyopaque) System.ComponentHealth,

    pub fn run(self: HealthProbe) System.ComponentHealth {
        return self.check(self.context);
    }
};

pub const Listeners = struct {
    context: *anyopaque,
    snapshot: *const fn (*anyopaque, Allocator) Allocator.Error![]const System.ListenerHealth,
};

pub const WallClock = struct {
    context: *anyopaque,
    now_ms: *const fn (*anyopaque) i64,

    pub fn now(self: WallClock) i64 {
        return self.now_ms(self.context);
    }
};

pub const Config = struct {
    allocator: Allocator,
    feature_flags: []const []const u8,
    server_version: ?[]const u8,
    now_ms: WallClock,
    started_ns: u64,
    storage: HealthProbe,
    join_service: HealthProbe,
    listeners: Listeners,
    metrics_context: ?*anyopaque,
    metrics_snapshot: ?*const fn (*anyopaque) ?System.StatusMetrics,

    pub fn init(
        allocator: Allocator,
        feature_flags: []const []const u8,
        server_version: ?[]const u8,
        now_ms: WallClock,
        started_ns: u64,
        storage: HealthProbe,
        join_service: HealthProbe,
        listeners: Listeners,
        metrics_context: ?*anyopaque,
        metrics_snapshot: ?*const fn (*anyopaque) ?System.StatusMetrics,
    ) (Allocator.Error || error{InvalidArgument})!Config {
        if (!validFlags(feature_flags) or (server_version != null and !validVersion(server_version.?))) return error.InvalidArgument;
        const flags = try allocator.alloc([]const u8, feature_flags.len);
        var initialized: usize = 0;
        errdefer {
            for (flags[0..initialized]) |flag| allocator.free(flag);
            allocator.free(flags);
        }
        for (feature_flags, flags) |flag, *copy| {
            copy.* = try allocator.dupe(u8, flag);
            initialized += 1;
        }
        const version = if (server_version) |v| try allocator.dupe(u8, v) else null;
        errdefer if (version) |v| allocator.free(v);
        return .{
            .allocator = allocator,
            .feature_flags = flags,
            .server_version = version,
            .now_ms = now_ms,
            .started_ns = started_ns,
            .storage = storage,
            .join_service = join_service,
            .listeners = listeners,
            .metrics_context = metrics_context,
            .metrics_snapshot = metrics_snapshot,
        };
    }

    pub fn deinit(self: *Config) void {
        for (self.feature_flags) |flag| self.allocator.free(flag);
        self.allocator.free(self.feature_flags);
        if (self.server_version) |v| self.allocator.free(v);
        self.* = undefined;
    }
};

fn validFlag(flag: []const u8) bool {
    if (flag.len == 0 or flag.len > 63) return false;
    for (flag, 0..) |ch, i| {
        const alnum = (ch >= 'a' and ch <= 'z') or (ch >= '0' and ch <= '9');
        if (i == 0) {
            if (!alnum) return false;
        } else if (!alnum and ch != '_' and ch != '.') return false;
    }
    return true;
}

fn validFlags(flags: []const []const u8) bool {
    for (flags, 0..) |flag, i| {
        if (!validFlag(flag)) return false;
        if (i > 0 and std.mem.order(u8, flags[i - 1], flag) != .lt) return false;
    }
    return true;
}

fn validVersion(version: []const u8) bool {
    if (version.len == 0 or version.len > 64) return false;
    for (version) |ch| if (ch < 0x20 or ch > 0x7e) return false;
    return true;
}

pub const Service = struct {
    allocator: Allocator,
    request_env: *Request.Env,
    authenticator: *Authenticator,
    config: *const Config,

    pub fn init(allocator: Allocator, request_env: *Request.Env, authenticator: *Authenticator, config: *const Config) Service {
        return .{ .allocator = allocator, .request_env = request_env, .authenticator = authenticator, .config = config };
    }

    pub fn handler(self: *Service) Handler {
        return .{ .service = self };
    }
};

pub const Handler = struct {
    service: *Service,

    pub fn getServerInfo(self: *Handler, reply: anytype, args: System.SystemService.getServerInfo_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .info) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.begin();
    }

    pub fn status(self: *Handler, reply: anytype, args: System.SystemService.status_args) void {
        const Call = @TypeOf(reply.responder.call.*);
        const state = allocateState(Call, self.service, reply.responder, .status) catch |err| return reply.fail(err);
        state.copyRequest(args.ctx) catch return state.immediateFail(error.OutOfMemory);
        state.begin();
    }
};

const Method = enum { info, status };
const Response = union(enum) { info: System.ServerInfo, status: System.SystemStatus };
const Declared = union(enum) {
    unauthenticated: Common.Unauthenticated,
    denied: Common.PermissionDenied,
    invalid: Common.InvalidArgument,
    overloaded: Common.Overloaded,
};

fn allocateState(comptime Call: type, service: *Service, responder: Thrift.Rpc.Responder(Call), method: Method) Allocator.Error!*CallState(Call) {
    const state = try service.allocator.create(CallState(Call));
    state.* = .{ .service = service, .responder = responder, .method = method, .arena_state = std.heap.ArenaAllocator.init(service.allocator) };
    return state;
}

fn CallState(comptime Call: type) type {
    return struct {
        const Self = @This();
        const Operation = Request.Operation(*Self, Response, Declared);

        service: *Service,
        responder: Thrift.Rpc.Responder(Call),
        method: Method,
        arena_state: std.heap.ArenaAllocator,
        operation: Operation = undefined,
        request_context: ?*const Common.RequestContext = null,
        auth_pending: bool = true,
        completed: bool = false,

        fn arena(self: *Self) Allocator {
            return self.arena_state.allocator();
        }

        fn copyRequest(self: *Self, context: ?*const Common.RequestContext) Allocator.Error!void {
            const source = context orelse return;
            const copy = try self.arena().create(Common.RequestContext);
            copy.* = .{
                .api_key = try self.arena().dupe(u8, source.api_key),
                .request_id = if (source.request_id) |v| try self.arena().dupe(u8, v) else null,
                .idempotency_key = if (source.idempotency_key) |v| try self.arena().dupe(u8, v) else null,
                .acting_tenant_id = if (source.acting_tenant_id) |v| try self.arena().dupe(u8, v) else null,
                .traceparent = if (source.traceparent) |v| try self.arena().dupe(u8, v) else null,
                .tracestate = if (source.tracestate) |v| try self.arena().dupe(u8, v) else null,
            };
            self.request_context = copy;
        }

        fn begin(self: *Self) void {
            self.operation.start(
                self.service.request_env,
                self,
                self.arena(),
                .global,
                if (self.method == .status) .operator else null,
                Request.connectionLimiter(self.responder.call.connection_context),
                null,
                self.request_context,
                .{ .context = self, .call = authRetired },
                runAfterAuth,
                requestDone,
            ) catch self.immediateFail(error.InvalidArgument);
        }

        fn runAfterAuth(raw: *Self, _: @import("request_context.zig").Authorized, done: Operation.HandlerDone) void {
            const response = switch (raw.method) {
                .info => raw.info(),
                .status => raw.statusResponse(),
            } catch |err| return done(&raw.operation, err);
            done(&raw.operation, .{ .ok = response });
        }

        fn info(self: *Self) Allocator.Error!Response {
            return .{ .info = .{
                .api_version = api_version,
                .feature_flags = self.service.config.feature_flags,
                .server_time = self.service.config.now_ms.now(),
                .server_version = self.service.config.server_version,
            } };
        }

        fn statusResponse(self: *Self) Allocator.Error!Response {
            const config = self.service.config;
            const storage = config.storage.run();
            const join_service = config.join_service.run();
            const unsorted = try config.listeners.snapshot(config.listeners.context, self.arena());
            const listeners = try self.arena().dupe(System.ListenerHealth, unsorted);
            std.mem.sort(System.ListenerHealth, listeners, {}, listenerLess);
            var healthy = isOk(storage.state) and isOk(join_service.state);
            for (listeners) |listener| healthy = healthy and isOk(listener.state);
            const metrics = if (config.metrics_snapshot) |snapshot| if (config.metrics_context) |ctx| blk: {
                const value = snapshot(ctx) orelse break :blk null;
                const boxed = try self.arena().create(System.StatusMetrics);
                boxed.* = value;
                break :blk boxed;
            } else null else null;
            const now_ns = self.service.request_env.clock.now();
            const uptime = (now_ns -| config.started_ns) / 1_000_000;
            return .{ .status = .{
                .overall = if (healthy) .OK else .DEGRADED,
                .api_version = api_version,
                .server_time = config.now_ms.now(),
                .storage = storage,
                .join_service = join_service,
                .listeners = listeners,
                .uptime_ms = @intCast(@min(uptime, std.math.maxInt(i64))),
                .metrics = metrics,
            } };
        }

        fn isActive(self: *Self) bool {
            const call = self.responder.call;
            return call.generation == self.responder.generation and !call.cancel.canceled and !call.done;
        }

        fn authRetired(raw: *anyopaque) void {
            const self: *Self = @ptrCast(@alignCast(raw));
            self.auth_pending = false;
            self.maybeDestroy();
        }

        fn requestDone(self: *Self, outcome: Request.Outcome(Response, Declared)) void {
            if (self.completed) return;
            self.completed = true;
            if (self.isActive()) switch (outcome) {
                .ok => |response| self.sendResponse(response),
                .declared => |failure| self.sendDeclared(failure),
                .failed => |request_id| self.responder.internalError(request_id),
            };
            self.maybeDestroy();
        }

        fn sendResponse(self: *Self, response: Response) void {
            switch (self.method) {
                .info => {
                    var reply: System.SystemService.AsyncDispatcher(Handler, Call).getServerInfo_reply = .{ .responder = self.responder };
                    reply.ok(response.info);
                },
                .status => {
                    var reply: System.SystemService.AsyncDispatcher(Handler, Call).status_reply = .{ .responder = self.responder };
                    reply.ok(response.status);
                },
            }
        }

        fn sendDeclared(self: *Self, failure: Declared) void {
            switch (self.method) {
                .info => {
                    const mapped = translate(System.SystemService.getServerInfo_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: System.SystemService.AsyncDispatcher(Handler, Call).getServerInfo_reply = .{ .responder = self.responder };
                    reply.declared(mapped);
                },
                .status => {
                    const mapped = translate(System.SystemService.status_exception, failure) orelse return self.responder.fail(error.RequestFailed);
                    var reply: System.SystemService.AsyncDispatcher(Handler, Call).status_reply = .{ .responder = self.responder };
                    reply.declared(mapped);
                },
            }
        }

        fn immediateFail(self: *Self, err: anyerror) void {
            self.auth_pending = false;
            if (!self.completed) {
                self.completed = true;
                if (self.isActive()) self.responder.fail(err);
            }
            self.maybeDestroy();
        }

        fn maybeDestroy(self: *Self) void {
            if (!self.completed or self.auth_pending) return;
            self.arena_state.deinit();
            self.service.allocator.destroy(self);
        }
    };
}

fn isOk(state: System.HealthState) bool {
    return state == .OK;
}

fn listenerRank(kind: System.ListenerKind) i32 {
    return switch (kind) {
        .UNKNOWN => 0,
        .GATEWAY_UDP => 1,
        .RPC_UNIX => 2,
        .RPC_TCP => 3,
        else => @backingInt(kind),
    };
}

fn listenerLess(_: void, a: System.ListenerHealth, b: System.ListenerHealth) bool {
    const rank = std.math.order(listenerRank(a.kind), listenerRank(b.kind));
    if (rank != .eq) return rank == .lt;
    return switch (std.mem.order(u8, a.endpoint orelse "", b.endpoint orelse "")) {
        .lt => true,
        .eq, .gt => false,
    };
}

fn translate(comptime Exc: type, failure: Declared) ?Exc {
    return switch (failure) {
        .unauthenticated => |v| make(Exc, "unauthenticated", v),
        .denied => |v| make(Exc, "denied", v),
        .invalid => |v| make(Exc, "invalid", v),
        .overloaded => |v| make(Exc, "overloaded", v),
    };
}

fn make(comptime Exc: type, comptime field: []const u8, value: anytype) ?Exc {
    if (!@hasField(Exc, field)) return null;
    return @unionInit(Exc, field, value);
}

// PORT STATUS
// source: lib/lns_rpc/system_service.ml (+ .mli)
// todos: 0    confidence: medium
// note: health probes are injected providers; listener snapshots are copied and ordered per response
