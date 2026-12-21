//! Own the shared runtime dependencies used by every management RPC handler.
//! The caller owns the Store and event loop and keeps both alive through RPC
//! drain; this value must stay at a fixed address after `init`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const AsyncCore = @import("../../../lib/async/async_core.zig");
const uv_c = @import("uv_c");
const time = @import("../../../lib/time.zig");
const observability = @import("../../../lib/observability.zig");
const Store = @import("../store.zig");
const AuthModule = @import("authenticator.zig");
const Auth = AuthModule.Authenticator;
const Derivation = @import("derivation.zig");
const Event = @import("event_service.zig");
const Request = @import("request.zig");
const SecretHash = @import("secret_hash.zig");
const ServiceEnv = @import("service_env.zig").ServiceEnv;
const StoreCall = @import("store_call.zig");
const TrafficCursor = @import("traffic_cursor.zig").TrafficCursor;
const ServiceOwner = @import("service_owner.zig");
const SystemService = @import("system_service.zig");
const JoinClient = @import("../join_client.zig").Client;
const Notifier = @import("notifier.zig").Notifier;
const JoinRuntime = @import("../runtime/join_client_runtime.zig").Runtime;
const System = @import("system.zig").System;

pub const Config = struct {
    derivation_parallelism: usize = 4,
    secret_hash_iterations: u32 = SecretHash.default_iterations,
    key_cache_capacity: usize = 1024,
    key_cache_ttl_seconds: f64 = 30,
    auth_retry_after_ms: i64 = 100,
    store_retry_after_ms: i64 = 100,
    request_deadline_seconds: f64 = Request.default_deadline_seconds,
    max_event_pollers_per_tenant: usize = 64,
    event_retry_after_ms: i64 = 100,
};

pub const Runtime = struct {
    gpa: Allocator,
    clock: AsyncCore.Clock,
    store: *Store.Service.Service,
    join_runtime: ?*JoinRuntime = null,
    request_id: [32]u8 = undefined,
    cursor_key: [32]u8 = undefined,
    derivation_pool: Derivation.Pool,
    authenticator: Auth,
    service_env: ServiceEnv,
    request_env: Request.Env,
    cursor: TrafficCursor,
    event_pollers: Event.Pollers,
    initialized: bool = false,

    pub const InitError = Allocator.Error || error{InvalidArgument};

    /// Initialize worker-safe derivation, API-key authentication, request
    /// context, secure cursor signing and bounded Event polling.
    pub fn init(
        self: *Runtime,
        gpa: Allocator,
        loop: *uv_c.uv_loop_t,
        clock: AsyncCore.Clock,
        store: *Store.Service.Service,
        observer: observability.Observer,
        config: Config,
    ) InitError!void {
        self.* = .{
            .gpa = gpa,
            .clock = clock,
            .store = store,
            .request_id = undefined,
            .cursor_key = undefined,
            .derivation_pool = undefined,
            .authenticator = undefined,
            .service_env = undefined,
            .request_env = undefined,
            .cursor = undefined,
            .event_pollers = undefined,
        };
        self.derivation_pool = try Derivation.Pool.init(loop, config.derivation_parallelism);
        self.service_env = try ServiceEnv.init(
            store,
            .{ .context = self, .now_ms = wallNow },
            .{ .context = self, .fill = randomFill },
            self.derivation_pool.derivation(),
            config.secret_hash_iterations,
            config.store_retry_after_ms,
            observer,
        );
        self.authenticator = try Auth.init(
            gpa,
            store,
            self.derivation_pool.derivation(),
            .{ .context = self, .monotonic_ns = monotonicNow, .wall_ms = wallNow },
            config.key_cache_capacity,
            config.key_cache_ttl_seconds,
            config.auth_retry_after_ms,
        );
        errdefer self.authenticator.deinit();
        std.c.arc4random_buf(&self.cursor_key, self.cursor_key.len);
        self.cursor = try TrafficCursor.init(&self.cursor_key);
        self.request_env = try Request.Env.init(
            gpa,
            clock,
            &self.authenticator,
            .{ .context = self, .generate = generateRequestId },
            config.request_deadline_seconds,
            observer,
        );
        self.event_pollers = try Event.Pollers.init(config.max_event_pollers_per_tenant, config.event_retry_after_ms);
        self.initialized = true;
    }

    pub fn deinit(self: *Runtime) void {
        std.debug.assert(self.initialized);
        self.authenticator.deinit();
        self.* = undefined;
    }

    pub fn serviceDependencies(
        self: *Runtime,
        system_config: *const SystemService.Config,
        join_client: *JoinClient,
        notifier: Notifier,
    ) ServiceOwner.Dependencies {
        return .{
            .allocator = self.gpa,
            .request_env = &self.request_env,
            .service_env = &self.service_env,
            .authenticator = &self.authenticator,
            .system_config = system_config,
            .join_client = join_client,
            .cursor = &self.cursor,
            .notifier = notifier,
            .event_pollers = &self.event_pollers,
        };
    }

    pub fn serviceDependenciesWithJoin(
        self: *Runtime,
        system_config: *const SystemService.Config,
        join_runtime: *JoinRuntime,
        notifier: Notifier,
    ) ServiceOwner.Dependencies {
        self.join_runtime = join_runtime;
        return self.serviceDependencies(system_config, join_runtime.client, notifier);
    }

    /// Attach the Join runtime before constructing SystemService health
    /// providers. The providers are passed back into `serviceDependencies`.
    pub fn bindJoinRuntime(self: *Runtime, join_runtime: *JoinRuntime) void {
        self.join_runtime = join_runtime;
    }

    /// Build SystemService's synchronous health providers over the live Store
    /// and Join runtime. A socket JoinClient has no health RPC, so its status
    /// remains UNKNOWN rather than claiming the remote process is reachable.
    pub fn systemConfig(
        self: *Runtime,
        feature_flags: []const []const u8,
        server_version: ?[]const u8,
        started_ns: u64,
        listeners: SystemService.Listeners,
    ) (Allocator.Error || error{InvalidArgument})!SystemService.Config {
        if (self.join_runtime == null) return error.InvalidArgument;
        return SystemService.Config.init(
            self.gpa,
            feature_flags,
            server_version,
            .{ .context = self, .now_ms = wallNow },
            started_ns,
            .{ .context = self, .check = storageHealth },
            .{ .context = self, .check = joinHealth },
            listeners,
            null,
            null,
        );
    }

    fn storageHealth(context: *anyopaque) System.ComponentHealth {
        const self: *Runtime = @ptrCast(@alignCast(context));
        return .{
            .state = if (self.store.stopping) .UNAVAILABLE else .OK,
            .checked_at = time.milliTimestamp(),
        };
    }

    fn joinHealth(context: *anyopaque) System.ComponentHealth {
        const self: *Runtime = @ptrCast(@alignCast(context));
        const join = self.join_runtime orelse return .{ .state = .UNKNOWN, .checked_at = time.milliTimestamp() };
        return .{
            .state = if (join.db != null) .OK else .UNKNOWN,
            .checked_at = time.milliTimestamp(),
        };
    }

    fn wallNow(_: *anyopaque) i64 {
        return time.milliTimestamp();
    }

    fn monotonicNow(context: *anyopaque) u64 {
        const self: *Runtime = @ptrCast(@alignCast(context));
        return self.clock.now();
    }

    fn randomFill(_: *anyopaque, out: []u8) void {
        std.c.arc4random_buf(out.ptr, out.len);
    }

    fn generateRequestId(context: *anyopaque) []const u8 {
        const self: *Runtime = @ptrCast(@alignCast(context));
        std.c.arc4random_buf(&self.request_id, self.request_id.len);
        return &self.request_id;
    }
};
