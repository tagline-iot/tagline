//! Functions runtime composition (ADR-0006): deploys functions into the
//! control database, runs HTTP invocations on the worker pool, and delivers
//! asynchronous invocations from each tenant's outbox.
//!
//! Threads:
//! - The event-loop thread deploys, starts HTTP invocations, runs the
//!   scheduler, and finishes deferred HTTP responses.
//! - Pool workers run JavaScript; a finished HTTP invocation is handed back
//!   to the loop through a uv_async.
//! - Each tenant's relay thread delivers `function:<name>` outbox events by
//!   running the invocation on the pool and waiting for it.
//!
//! Documents (ADR-0005): each tenant runtime holds a document store over
//! its connection. On the loop thread, after a write through the data API
//! and on every scheduler tick, each function with a `document` trigger
//! reads the change feed from its cursor and enqueues one invocation per
//! matching change (see `change_feed.zig`). The same tick prunes the feed.
//!
//! Workers (ADR-0008): each worker that is not paused has a runner thread
//! (`workers/runner.zig`) that stores batches in its tenant's outbox, where
//! the relay delivers them like any asynchronous invocation. The loop
//! thread starts and stops runners whenever the registry changes.
//!
//! Streams (ADR-0009): outbox events for `stream:<channel>` go to the
//! stream hub (`streams/hub.zig`), which fans them out to SSE and WebSocket
//! subscribers. The relay is woken after every invocation so events a
//! function published leave without waiting for the next scan. Messages
//! WebSocket clients send, and connects and disconnects, come back from the
//! hub on the loop thread and are enqueued for functions with a matching
//! `stream` trigger, like any asynchronous invocation.

const std = @import("std");
const functions = @import("functions");

const db_mod = @import("../../lib/db.zig");
const sqlite_mod = @import("../../lib/db/sqlite.zig");
const uv_mod = @import("../../lib/uv.zig");
const time_mod = @import("../../lib/time.zig");
const static_assets = @import("../static_assets.zig");
const assets_repo = @import("../repository/impl/assets_repository.zig");
pub const freeAssetInfos = assets_repo.freeInfos;
const logger_mod = @import("../../lib/logger.zig");
const deferred_mod = @import("../../lib/http/deferred.zig");
const response_mod = @import("../../lib/http/response.zig");
const functions_repo = @import("../repository/impl/functions_repository.zig");
const tenants_repo = @import("../repository/impl/tenants_repository.zig");
const outbox = @import("../repository/impl/outbox_repository.zig");
const relay_mod = @import("../outbox/relay.zig");
const kv = @import("../../lib/db/kv.zig");
const change_feed = @import("change_feed.zig");
const log_budget_mod = @import("log_budget.zig");
const invocation_log = @import("invocation_log.zig");
const invocations_repo = @import("../repository/impl/invocations_repository.zig");
pub const InvocationRecord = invocations_repo.Record;
pub const InvocationFilter = invocations_repo.Filter;
const transport_mod = @import("../outbox/transport.zig");
const workers_repo = @import("../repository/impl/workers_repository.zig");
const versioned = @import("../repository/versioned.zig");
const workflows_repo = @import("../repository/impl/workflows_repository.zig");
const workflow_definition = @import("../workflows/definition.zig");
const workflow_engine = @import("../workflows/engine.zig");
const workflow_runs = @import("../repository/impl/workflow_runs_repository.zig");

/// The trigger of invocations made by workflow tasks (ADR-0016).
pub const workflow_trigger = "workflow";
const secrets_repo = @import("../repository/impl/secrets_repository.zig");

pub const SecretInfo = secrets_repo.SecretInfo;
pub const freeSecretInfos = secrets_repo.freeInfos;
const runner_mod = @import("../workers/runner.zig");
const sources_mod = @import("../workers/sources.zig");
const source_mod = @import("../workers/source.zig");
const hub_mod = @import("../streams/hub.zig");
const token_mod = @import("../streams/token.zig");
const debug_sessions_mod = @import("../debug/sessions.zig");
const rpc_bridge_mod = @import("rpc_bridge.zig");

const Db = db_mod.Db;
const Manifest = functions.Manifest;
const documents = kv.documents;

pub const Config = struct {
    workers: usize = 2,
    /// Directory for tenant databases created by deploy.
    tenant_directory: []const u8,
    scheduler_interval_ms: u64 = 1_000,
    relay_scan_interval_ms: u64 = 1_000,
    /// Longer than the largest invocation timeout, so a lease never expires
    /// while its invocation still runs.
    relay_lease_ms: i64 = 120_000,
    relay_max_attempts: i64 = 5,
    relay_retry_base_delay_ms: i64 = 1_000,
    /// How long ended workflow runs are kept (ADR-0016 Runs). Each start
    /// deletes a bounded batch of older ones.
    workflow_run_retention_ms: i64 = 30 * 24 * 60 * 60 * 1000,
    workflow_prune_batch: usize = 100,
    /// Where handlers run (ADR-0007). `.process` is required before
    /// running code the operator does not trust.
    isolation: functions.pool.Isolation = .thread,
    sandbox: functions.sandbox.Config = .{},
    /// Limits for documents written through the data API; the same bound
    /// functions get, so every document fits in an event.
    document_limits: documents.Limits = .{ .max_document_bytes = 256 * 1024 },
    /// Changes read per page by a document-trigger consumer, and pages per
    /// consumer per pass.
    change_batch: usize = 100,
    change_pages_per_pass: usize = 10,
    change_retention: documents.Retention = .{},
    /// Optional worker-to-loop bridge for tenant-scoped LNS SDK calls.
    lns_rpc_bridge: ?*rpc_bridge_mod.Bridge = null,
    /// Optional `_default`-only bridge to the reconciler's OrchestratorService.
    admin_rpc_bridge: ?*rpc_bridge_mod.Bridge = null,
    /// Writes per batch of `onDelete: nullify | cascade` work (ADR-0015).
    link_batch: usize = 100,
    prune_interval_ms: i64 = 60_000,
    optimize_interval_ms: i64 = 60 * 60_000,
    /// Delivered outbox rows are deleted this long after delivery.
    delivered_retention_ms: i64 = 24 * 60 * 60_000,
    /// Creates worker sources; null uses the built-in sources.
    worker_sources: ?source_mod.Factory = null,
    worker_options: runner_mod.Options = .{},
    streams: hub_mod.Config = .{},
    /// Function log bytes each tenant may write per minute; past it, lines
    /// are dropped and counted (ADR-0012).
    log_bytes_per_minute: usize = 1024 * 1024,
    /// How many invocation records each tenant keeps, and for how long.
    invocation_retention: invocations_repo.Retention = .{},
    /// Key material for stream tokens; null picks a random key per process.
    stream_secret: ?[]const u8 = null,
    /// A tenant database larger than this cannot be debugged on the server
    /// (ADR-0013 Debug runs).
    debug_snapshot_limit_bytes: u64 = functions.debug.run.default_snapshot_limit_bytes,
    /// Debug session limits (ADR-0013 Sessions and access).
    debug_sessions: debug_sessions_mod.Config = .{},
};

pub const Error = error{
    InvalidName,
    TenantNotFound,
    FunctionNotFound,
    NoHttpTrigger,
    InvalidEvent,
    Busy,
    NotStarted,
    WorkerNotFound,
    WorkflowNotFound,
    WorkflowVersionNotFound,
    /// A workflow cannot be deleted while one of its runs has not ended.
    WorkflowRunning,
    RunNotFound,
    InvalidRunId,
    /// The run ID is taken by a run of another workflow.
    RunIdConflict,
    /// A run's input is not JSON, or is larger than 256 KiB.
    InvalidInput,
    /// A debug run names neither a function nor a worker.
    NoDebugTarget,
    InvocationNotFound,
    /// The invocation's event was not captured (ADR-0012 Replay).
    EventNotCaptured,
    /// A worker that is not a cron worker needs an event to debug.
    NoEvent,
};

/// A registered worker and, when it runs, its runner's status.
pub const WorkerView = struct {
    worker: workers_repo.Worker,
    status: ?runner_mod.Snapshot,

    pub fn deinit(self: *WorkerView, allocator: std.mem.Allocator) void {
        self.worker.deinit(allocator);
    }
};

/// A workflow with one of its versions and the list of all of them.
pub const WorkflowView = struct {
    workflow: workflows_repo.Workflow,
    version: workflows_repo.Version,
    /// Newest first.
    versions: []workflows_repo.VersionInfo,

    pub fn deinit(self: *WorkflowView, allocator: std.mem.Allocator) void {
        self.workflow.deinit(allocator);
        self.version.deinit(allocator);
        allocator.free(self.versions);
    }
};

/// Every tenant's functions, workers and workflows at their current
/// versions.
pub const Deployments = struct {
    functions: []const versioned.Deployed,
    workers: []const versioned.Deployed,
    workflows: []const versioned.Deployed,
};

pub const StartedRun = struct {
    run_id: []u8,
    /// False when a run with the caller's ID already existed.
    created: bool,
};

pub const RunView = struct {
    run: workflow_runs.Run,
    history: []workflow_runs.HistoryEntry,
    /// The runs of the latest `parallel` state it reached, by branch.
    branches: []workflow_runs.ChildSummary,
};

pub fn freeWorkerViews(allocator: std.mem.Allocator, views: []WorkerView) void {
    for (views) |*view| view.deinit(allocator);
    allocator.free(views);
}

pub const Deployment = struct {
    version: i64,
    sha256: [64]u8,
};

pub const Service = struct {
    allocator: std.mem.Allocator,
    control: *Db,
    config: Config,
    pool: *functions.Pool,
    /// Delivers outbox events whose destination is not a function.
    fallback: ?transport_mod.Transport,
    io_backend: std.Io.Threaded,
    loop: ?uv_mod.Loop = null,
    async_handle: ?uv_mod.Async = null,
    timer: ?uv_mod.Timer = null,
    /// Finished HTTP invocations waiting for the loop thread; guarded by
    /// `mutex`.
    mutex: std.Io.Mutex = .init,
    finished: ?*HttpInvocation = null,
    /// HTTP invocations submitted and not yet answered (loop thread).
    in_flight: usize = 0,
    tenants: std.StringHashMapUnmanaged(*TenantRuntime) = .empty,
    schedules: std.ArrayList(Schedule) = .empty,
    schedules_dirty: bool = true,
    /// Bumped by deploy; tenant runtimes reload their document consumers
    /// when theirs differs.
    trigger_generation: u64 = 1,
    /// Running workers by `tenant/name` (loop thread).
    runners: std.StringHashMapUnmanaged(*runner_mod.Runner) = .empty,
    /// Fans `stream:` events out to subscribers.
    hub: *hub_mod.Hub,
    stream_signer: token_mod.Signer,
    /// Debug sessions and their runs.
    debug_sessions: *debug_sessions_mod.Manager,
    /// Orders client events queued in the same millisecond (loop thread).
    client_event_counter: u32 = 0,
    /// JSON Web Key Sets fetched for `jwt.verify`, shared by all tenants:
    /// a key set is public, and the URL must be granted to each function.
    key_sets: functions.key_sets.Cache,
    /// Function log bytes per tenant per minute (ADR-0012).
    log_budget: log_budget_mod.LogBudget,

    pub fn init(allocator: std.mem.Allocator, control: *Db, config: Config, fallback: ?transport_mod.Transport) !*Service {
        const self = try allocator.create(Service);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .control = control,
            .config = config,
            .pool = undefined,
            .fallback = fallback,
            .io_backend = std.Io.Threaded.init(allocator, .{}),
            .hub = undefined,
            .debug_sessions = undefined,
            .stream_signer = token_mod.Signer.init(config.stream_secret),
            .key_sets = undefined,
            .log_budget = log_budget_mod.LogBudget.init(allocator, config.log_bytes_per_minute),
        };
        errdefer self.log_budget.deinit();
        errdefer self.io_backend.deinit();
        self.key_sets = functions.key_sets.Cache.init(allocator, self.io_backend.io(), .{}, functions.key_sets.http_fetcher);
        errdefer self.key_sets.deinit();
        self.hub = try hub_mod.Hub.create(allocator, config.streams);
        errdefer self.hub.destroy();
        self.hub.sink = .{ .context = self, .deliver = onClientEvent };
        self.debug_sessions = try debug_sessions_mod.Manager.create(allocator, self, config.debug_sessions);
        errdefer self.debug_sessions.destroy();
        std.Io.Dir.cwd().createDirPath(self.io(), config.tenant_directory) catch return error.TenantDirectoryUnavailable;
        self.pool = try functions.Pool.init(allocator, .{ .workers = config.workers, .isolation = config.isolation, .sandbox = config.sandbox });
        return self;
    }

    fn io(self: *Service) std.Io {
        return self.io_backend.io();
    }

    /// Start the loop-side machinery and a relay for every tenant that has
    /// functions. Call on the event-loop thread.
    pub fn start(self: *Service, loop: uv_mod.Loop) !void {
        self.loop = loop;
        // Platform administration functions have their own isolated state
        // namespace. This reserved functions tenant is not an LNS TenantId.
        try self.ensureTenant("_default");
        self.async_handle = try uv_mod.Async.create(self.allocator, loop, onAsync);
        self.async_handle.?.setData(self);
        self.timer = try uv_mod.Timer.create(self.allocator, loop);
        self.timer.?.setData(self);
        try self.timer.?.start(onTimer, self.config.scheduler_interval_ms, self.config.scheduler_interval_ms);
        try self.hub.start(loop);
        try self.debug_sessions.start(loop);

        const active = try functions_repo.Repository.init(self.control).listActive(self.allocator, null);
        defer functions_repo.freeVersions(self.allocator, active);
        for (active) |version| {
            _ = self.tenantRuntime(version.tenant_id) catch |err| logger_mod.err("functions", "tenant_start_failed", "could not start the tenant relay", .{
                .tenant_id = version.tenant_id,
                .error_name = @errorName(err),
            });
        }
        // Workflow runs resume through their tenant's relay (ADR-0016).
        const with_workflows = try workflows_repo.Repository.init(self.control).tenants(self.allocator);
        defer workflows_repo.freeTenants(self.allocator, with_workflows);
        for (with_workflows) |tenant_id| {
            _ = self.tenantRuntime(tenant_id) catch |err| logger_mod.err("functions", "tenant_start_failed", "could not start the tenant relay", .{
                .tenant_id = tenant_id,
                .error_name = @errorName(err),
            });
        }
        self.reconcileWorkers() catch |err| logger_mod.err("workers", "start_failed", "could not start workers", .{ .error_name = @errorName(err) });
    }

    /// Stops relays (finishing deliveries in progress), then the pool, then
    /// answers or drops HTTP invocations still pending. Call after the HTTP
    /// listener closed its connections.
    pub fn deinit(self: *Service) void {
        // Debug runs record through their tenants: end them first.
        self.debug_sessions.destroy();
        // Runners store their last batch through the relays: stop them first.
        var runners = self.runners.iterator();
        while (runners.next()) |entry| {
            entry.value_ptr.*.destroy();
            self.allocator.free(entry.key_ptr.*);
        }
        self.runners.deinit(self.allocator);
        var tenants = self.tenants.valueIterator();
        while (tenants.next()) |runtime| runtime.*.stop();
        self.pool.deinit();
        self.drainFinished();
        tenants = self.tenants.valueIterator();
        while (tenants.next()) |runtime| runtime.*.destroy();
        self.tenants.deinit(self.allocator);
        // Relays have stopped, so nothing publishes to the hub any more.
        self.hub.destroy();
        for (self.schedules.items) |*schedule| schedule.deinit(self.allocator);
        self.schedules.deinit(self.allocator);
        if (self.timer) |timer| timer.destroy();
        if (self.async_handle) |handle| handle.destroy();
        if (self.loop) |loop| loop.run(.nowait) catch {};
        // The pool has stopped, so no invocation reads the cache any more.
        self.key_sets.deinit();
        self.log_budget.deinit();
        self.io_backend.deinit();
        self.allocator.destroy(self);
    }

    pub fn metrics(self: *Service) functions.pool.Metrics {
        return self.pool.metrics();
    }

    // --- deploy ------------------------------------------------------------

    /// Validate and store a new version and make it active. Creates the
    /// tenant (and its database) when it does not exist yet.
    pub fn deploy(self: *Service, tenant_id: []const u8, name: []const u8, manifest_json: []const u8, source: []const u8) !Deployment {
        if (!functions.manifest.validTenantName(tenant_id) or !functions.manifest.validName(name)) return error.InvalidName;
        var manifest = try functions.manifest.parse(self.allocator, manifest_json);
        defer manifest.deinit();
        const canonical = try manifest.canonicalJson(self.allocator);
        defer self.allocator.free(canonical);
        if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidBundle;
        if (functions.bundle.isBundle(source)) {
            var checked = functions.bundle.parse(self.allocator, source) catch |err| return switch (err) {
                error.OutOfMemory => err,
                else => error.InvalidBundle,
            };
            checked.deinit();
        }
        try self.ensureTenant(tenant_id);
        const deployed = try functions_repo.Repository.init(self.control).deploy(tenant_id, name, canonical, source, time_mod.milliTimestamp());
        try self.triggersChanged(tenant_id);
        logger_mod.info("functions", "deployed", "function version deployed", .{ .tenant_id = tenant_id, .function = name, .version = deployed.version });
        return .{ .version = deployed.version, .sha256 = deployed.sha256 };
    }

    /// Load the triggers of the tenant's active versions again.
    fn triggersChanged(self: *Service, tenant_id: []const u8) !void {
        self.schedules_dirty = true;
        self.trigger_generation += 1;
        // A new document consumer starts at the head of the feed now.
        if (self.loop != null) (try self.tenantRuntime(tenant_id)).pumpChanges();
    }

    /// Make an earlier (or any stored) version active; null means the
    /// previous one. Returns the version. Invocations already queued keep
    /// the version they were queued for.
    pub fn rollbackFunction(self: *Service, tenant_id: []const u8, name: []const u8, wanted: ?i64) !i64 {
        const version = try functions_repo.Versions.target(self.control, tenant_id, name, wanted);
        if (!try functions_repo.Repository.init(self.control).activate(tenant_id, name, version, time_mod.milliTimestamp())) return error.NotDeployed;
        try self.triggersChanged(tenant_id);
        logger_mod.info("functions", "rolled_back", "function version activated", .{ .tenant_id = tenant_id, .function = name, .version = version });
        return version;
    }

    /// Remove a function and its versions, unless a worker or a workflow's
    /// current version uses it (`FunctionInUse`, explained in
    /// `diagnostic`). Invocations still queued for it are rejected.
    pub fn deleteFunction(self: *Service, tenant_id: []const u8, name: []const u8, diagnostic: *workflow_definition.Diagnostic) !void {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const registry = functions_repo.Repository.init(self.control);
        if (try registry.activeVersion(tenant_id, name) == null) return error.NotDeployed;
        for (try workers_repo.Repository.init(self.control).list(arena, tenant_id)) |worker| {
            const spec = try functions.worker.parse(arena, worker.spec);
            if (std.mem.eql(u8, spec.function, name)) {
                diagnostic.set("the job \"{s}\" runs this function; remove the job first", .{worker.name});
                return error.FunctionInUse;
            }
        }
        const workflows = workflows_repo.Repository.init(self.control);
        for (try workflows.list(arena, tenant_id)) |workflow| {
            const stored = (try workflows.loadVersion(arena, tenant_id, workflow.name, null)) orelse continue;
            const definition = try workflow_definition.parse(arena, stored.definition, .{}, diagnostic);
            for (definition.tasks) |task| if (std.mem.eql(u8, task.function, name)) {
                diagnostic.set("the workflow \"{s}\" runs this function; remove the workflow first", .{workflow.name});
                return error.FunctionInUse;
            };
        }
        if (!try registry.delete(tenant_id, name)) return error.NotDeployed;
        try self.triggersChanged(tenant_id);
        logger_mod.info("functions", "deleted", "function deleted", .{ .tenant_id = tenant_id, .function = name });
    }

    /// Strings are allocated in `arena`.
    pub fn listDeployments(self: *Service, arena: std.mem.Allocator) !Deployments {
        return .{
            .functions = try functions_repo.Versions.deployed(self.control, arena),
            .workers = try workers_repo.Versions.deployed(self.control, arena),
            .workflows = try workflows_repo.Versions.deployed(self.control, arena),
        };
    }

    fn ensureTenant(self: *Service, tenant_id: []const u8) !void {
        const repo = tenants_repo.Repository.init(self.control);
        if (try repo.get(self.allocator, tenant_id)) |existing| {
            var tenant = existing;
            tenant.deinit(self.allocator);
            return;
        }
        const file_name = try std.fmt.allocPrint(self.allocator, "{s}.db", .{tenant_id});
        defer self.allocator.free(file_name);
        const path = try std.fs.path.join(self.allocator, &.{ self.config.tenant_directory, file_name });
        defer self.allocator.free(path);
        const now = time_mod.milliTimestamp();
        try repo.create(.{ .tenant_id = tenant_id, .display_name = tenant_id, .database_path = path, .created_at_ms = now, .updated_at_ms = now });
    }

    /// One deployed version with its source, or null.
    pub fn getVersion(self: *Service, allocator: std.mem.Allocator, tenant_id: []const u8, name: []const u8, version: i64) !?functions_repo.Version {
        return functions_repo.Repository.init(self.control).loadVersion(allocator, tenant_id, name, version);
    }

    pub fn list(self: *Service, allocator: std.mem.Allocator, tenant_id: []const u8) ![]functions_repo.Version {
        return functions_repo.Repository.init(self.control).listActive(allocator, tenant_id);
    }

    // --- synchronous HTTP invocations ------------------------------------------

    /// Start an HTTP-triggered invocation of the active version. Errors are
    /// reported before anything runs. On success, set the returned
    /// invocation's `deferred` before control returns to the event loop.
    pub fn startHttp(self: *Service, tenant_id: []const u8, name: []const u8, event_json: []const u8, identity: ?[]const u8) !*HttpInvocation {
        const invocation = try self.prepareHttp(tenant_id, name);
        try self.submitHttp(invocation, event_json, identity, .{});
        return invocation;
    }

    /// Load the active version of a function with an HTTP trigger. The
    /// caller reads `invocation.trigger` to authenticate and build the event,
    /// then calls `submitHttp`, or `cancelHttp` to give up.
    pub fn prepareHttp(self: *Service, tenant_id: []const u8, name: []const u8) !*HttpInvocation {
        if (self.loop == null) return error.NotStarted;
        if (!functions.manifest.validTenantName(tenant_id) or !functions.manifest.validName(name)) return error.FunctionNotFound;
        var version = (try functions_repo.Repository.init(self.control).loadActive(self.allocator, tenant_id, name)) orelse return error.FunctionNotFound;
        var manifest = functions.manifest.parse(self.allocator, version.manifest) catch |err| {
            version.deinit(self.allocator);
            return err;
        };
        const invocation = self.allocator.create(HttpInvocation) catch |err| {
            manifest.deinit();
            version.deinit(self.allocator);
            return err;
        };
        // From here the invocation owns the version and manifest.
        invocation.* = .{ .service = self, .version = version, .manifest = manifest, .job = undefined, .capture = invocation_log.Capture.init(self.allocator, self.logSink(), time_mod.milliTimestamp) };
        invocation.trigger = invocation.manifest.httpTrigger() orelse {
            invocation.release();
            return error.NoHttpTrigger;
        };
        return invocation;
    }

    pub fn cancelHttp(_: *Service, invocation: *HttpInvocation) void {
        invocation.release();
    }

    /// Where an HTTP invocation came from (ADR-0012 Traces).
    pub const HttpOrigin = struct {
        /// The caller's W3C `traceparent`; the invocation joins its trace
        /// when it is valid.
        traceparent: ?[]const u8 = null,
        /// The server's `X-Request-Id`, logged with the invocation.
        request_id: ?[]const u8 = null,
    };

    /// Run a prepared invocation; on error it is released.
    pub fn submitHttp(self: *Service, invocation: *HttpInvocation, event_json: []const u8, identity: ?[]const u8, origin: HttpOrigin) !void {
        errdefer invocation.release();
        const tenant = try self.tenantRuntime(invocation.version.tenant_id);
        invocation.event_json = try self.allocator.dupe(u8, event_json);
        invocation.filename = try std.fmt.allocPrint(self.allocator, "{s}.js", .{invocation.version.name});
        if (identity) |value| invocation.identity = try self.allocator.dupe(u8, value);
        if (origin.request_id) |value| invocation.request_id = try self.allocator.dupe(u8, value);
        randomId(&invocation.invocation_id);
        invocation.trace_id = (if (origin.traceparent) |header| functions.trace.parseTraceparent(header) else null) orelse functions.trace.newTraceId();
        invocation.job = self.job(&invocation.version, &invocation.manifest, tenant, .{
            .invocation_id = &invocation.invocation_id,
            .function_name = invocation.version.name,
            .version = invocation.version.version,
            .tenant = invocation.version.tenant_id,
            .trigger = "http",
            .identity = invocation.identity,
            .trace_id = &invocation.trace_id,
        }, invocation.event_json, invocation.filename, invocation.capture.sink());
        invocation.job.on_complete = HttpInvocation.complete;
        invocation.job.user_data = invocation;
        self.pool.submit(&invocation.job) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Busy,
        };
        self.in_flight += 1;
    }

    fn job(self: *Service, version: *const functions_repo.Version, manifest: *const Manifest, tenant: *TenantRuntime, context: functions.runtime.Context, event_json: []const u8, filename: []const u8, log: functions.runtime.LogSink) functions.Job {
        return .{
            .request = .{
                .source = version.source,
                .filename = filename,
                .handler = manifest.handler,
                .event_json = event_json,
                .context = context,
                .limits = manifest.runtimeLimits(),
                .grants = manifest.grants(),
                .log = log,
                .resolver = .{ .context = self, .resolve = resolveVersion },
                .secrets = .{ .context = self, .get = readSecret },
                .key_sets = self.key_sets.source(),
                .stream_tokens = .{ .context = self, .issue = issueStreamToken },
                .workflows = .{ .context = self, .exists = workflowExists },
                .lns_rpc = if (self.config.lns_rpc_bridge) |bridge| .{ .context = bridge, .call = callLnsRpc } else null,
                .admin_rpc = if (self.config.admin_rpc_bridge) |bridge| .{ .context = bridge, .call = callLnsRpc } else null,
            },
            .database_path = tenant.database_path,
            .concurrency_limit = manifest.limits.concurrency,
            .on_complete = undefined,
        };
    }

    fn callLnsRpc(context: ?*anyopaque, allocator: std.mem.Allocator, tenant_id: []const u8, service: []const u8, method: []const u8, args_json: []const u8) anyerror!functions.runtime.RpcSource.Reply {
        const bridge: *rpc_bridge_mod.Bridge = @ptrCast(@alignCast(context.?));
        return bridge.call(allocator, tenant_id, service, method, args_json);
    }

    fn drainFinished(self: *Service) void {
        self.mutex.lockUncancelable(self.io());
        var pending = self.finished;
        self.finished = null;
        self.mutex.unlock(self.io());
        // The list is newest first; answer in completion order.
        var ordered: ?*HttpInvocation = null;
        while (pending) |item| {
            pending = item.next;
            item.next = ordered;
            ordered = item;
        }
        while (ordered) |item| {
            ordered = item.next;
            self.in_flight -= 1;
            item.respond();
        }
    }

    fn onAsync(handle: *uv_mod.Async) void {
        const self = handle.getData(Service) orelse return;
        self.drainFinished();
    }

    // --- asynchronous invocations ----------------------------------------------

    /// Enqueue an invocation of the active version in the tenant's outbox.
    /// Returns the invocation ID (32 hex characters).
    /// The HTTP trigger of a function's active version, or null if it has none.
    pub fn httpTriggerOf(self: *Service, tenant_id: []const u8, name: []const u8) !?functions.manifest.HttpTrigger {
        if (!functions.manifest.validTenantName(tenant_id) or !functions.manifest.validName(name)) return error.FunctionNotFound;
        var version = (try functions_repo.Repository.init(self.control).loadActive(self.allocator, tenant_id, name)) orelse return error.FunctionNotFound;
        defer version.deinit(self.allocator);
        var manifest = try functions.manifest.parse(self.allocator, version.manifest);
        defer manifest.deinit();
        return manifest.httpTrigger();
    }

    /// `traceparent`, when valid, puts the invocation in the caller's trace.
    pub fn enqueue(self: *Service, tenant_id: []const u8, name: []const u8, trigger: []const u8, event_json: []const u8, traceparent: ?[]const u8) ![32]u8 {
        if (!functions.manifest.validTenantName(tenant_id) or !functions.manifest.validName(name)) return error.FunctionNotFound;
        const version = (try functions_repo.Repository.init(self.control).activeVersion(tenant_id, name)) orelse return error.FunctionNotFound;
        const tenant = try self.tenantRuntime(tenant_id);
        var id: [32]u8 = undefined;
        randomId(&id);
        const joined: ?[32]u8 = if (traceparent) |header| functions.trace.parseTraceparent(header) else null;
        try tenant.enqueue(&id, name, version, trigger, event_json, .{ .trace_id = if (joined) |*trace_id| trace_id else null });
        return id;
    }

    // --- scheduler -----------------------------------------------------------

    fn onTimer(timer: *uv_mod.Timer) void {
        const self = timer.getData(Service) orelse return;
        self.tick(time_mod.milliTimestamp());
    }

    /// The periodic work: due schedules, document changes written by
    /// functions (on worker connections), and change-feed maintenance.
    /// Call on the event-loop thread.
    pub fn tick(self: *Service, now_ms: i64) void {
        self.runSchedules(now_ms) catch |err| logger_mod.err("functions", "scheduler_failed", "scheduler tick failed", .{ .error_name = @errorName(err) });
        var tenants = self.tenants.valueIterator();
        while (tenants.next()) |tenant| {
            tenant.*.pumpChanges();
            tenant.*.maintain(now_ms);
        }
    }

    /// Enqueue one invocation per due slot. A slot's invocation ID is
    /// derived from the slot, so enqueueing it twice (for example around a
    /// restart) is a no-op. Missed slots are not replayed.
    pub fn runSchedules(self: *Service, now_ms: i64) !void {
        if (self.schedules_dirty) try self.reloadSchedules();
        for (self.schedules.items) |*schedule| {
            const every_ms = @as(i64, schedule.every_seconds) * std.time.ms_per_s;
            const slot = @divFloor(now_ms, every_ms);
            if (schedule.last_slot == slot) continue;
            const tenant = self.tenantRuntime(schedule.tenant_id) catch |err| {
                logger_mod.err("functions", "schedule_tenant_failed", "could not open the tenant for a schedule", .{ .tenant_id = schedule.tenant_id, .error_name = @errorName(err) });
                continue;
            };
            var id_buffer: [160]u8 = undefined;
            const id = try std.fmt.bufPrint(&id_buffer, "schedule:{s}:{d}:{d}", .{ schedule.name, schedule.every_seconds, slot });
            var event_buffer: [96]u8 = undefined;
            const event = try std.fmt.bufPrint(&event_buffer, "{{\"scheduledAtMs\":{d},\"everySeconds\":{d}}}", .{ slot * every_ms, schedule.every_seconds });
            tenant.enqueue(id, schedule.name, schedule.version, "schedule", event, .{}) catch |err| switch (err) {
                error.SqliteStepFailed => {}, // already enqueued for this slot
                else => return err,
            };
            schedule.last_slot = slot;
        }
    }

    fn reloadSchedules(self: *Service) !void {
        const active = try functions_repo.Repository.init(self.control).listActive(self.allocator, null);
        defer functions_repo.freeVersions(self.allocator, active);
        var next: std.ArrayList(Schedule) = .empty;
        errdefer {
            for (next.items) |*schedule| schedule.deinit(self.allocator);
            next.deinit(self.allocator);
        }
        for (active) |version| {
            var manifest = functions.manifest.parse(self.allocator, version.manifest) catch continue;
            defer manifest.deinit();
            for (manifest.triggers) |trigger| switch (trigger) {
                .schedule => |schedule| {
                    var entry = Schedule{
                        .tenant_id = try self.allocator.dupe(u8, version.tenant_id),
                        .name = undefined,
                        .version = version.version,
                        .every_seconds = schedule.every_seconds,
                    };
                    entry.name = self.allocator.dupe(u8, version.name) catch |err| {
                        self.allocator.free(entry.tenant_id);
                        return err;
                    };
                    for (self.schedules.items) |previous| {
                        if (previous.matches(entry)) entry.last_slot = previous.last_slot;
                    }
                    next.append(self.allocator, entry) catch |err| {
                        entry.deinit(self.allocator);
                        return err;
                    };
                },
                else => {},
            };
        }
        for (self.schedules.items) |*schedule| schedule.deinit(self.allocator);
        self.schedules.deinit(self.allocator);
        self.schedules = next;
        self.schedules_dirty = false;
    }

    // --- documents -------------------------------------------------------------

    /// The tenant's document store, for the data API. With `create`, a
    /// missing tenant is provisioned. Call on the event-loop thread; the
    /// store is valid until the service is deinitialized.
    pub fn documentStore(self: *Service, tenant_id: []const u8, create: bool) !*kv.Store {
        if (!functions.manifest.validTenantName(tenant_id)) return error.InvalidName;
        if (create) try self.ensureTenant(tenant_id);
        return &(try self.tenantRuntime(tenant_id)).store;
    }

    /// Feed changes just written through `documentStore` to document
    /// triggers now rather than at the next tick, and run any link actions
    /// a delete queued (ADR-0015).
    pub fn documentsChanged(self: *Service, tenant_id: []const u8) void {
        const tenant = self.tenants.get(tenant_id) orelse return;
        tenant.pumpChanges();
        tenant.relay.wake();
    }

    /// The tenant's oldest dead link action batches (ADR-0015), at most
    /// 100. Free each and the slice.
    pub fn deadLinkActions(self: *Service, allocator: std.mem.Allocator, tenant_id: []const u8) ![]outbox.Repository.DeadEvent {
        const tenant = try self.tenantRuntime(tenant_id);
        return outbox.Repository.init(tenant.db).listDeadFor(allocator, tenant.tenant_id, documents.link_actions_destination, outbox.max_batch_size);
    }

    /// Queue dead link action batches again: the oldest 100, or the events
    /// named. Each starts with a fresh attempt count; the relay runs them
    /// at once. Returns how many were queued.
    pub fn requeueLinkActions(self: *Service, tenant_id: []const u8, event_ids: ?[]const []const u8) !usize {
        const tenant = try self.tenantRuntime(tenant_id);
        const count = try outbox.Repository.init(tenant.db).replayDeadFor(tenant.tenant_id, documents.link_actions_destination, event_ids, time_mod.milliTimestamp(), outbox.max_batch_size);
        if (count > 0) {
            logger_mod.info("documents", "link_actions_requeued", "dead link action batches queued again", .{ .tenant_id = tenant.tenant_id, .count = count });
            tenant.relay.wake();
        }
        return count;
    }

    pub fn documentLimits(self: *const Service) documents.Limits {
        return self.config.document_limits;
    }

    // --- workers ---------------------------------------------------------------

    /// Create or replace a worker. Its function must exist. Returns the new
    /// revision; a running worker restarts with it.
    // --- secrets -------------------------------------------------------------

    /// Store a tenant secret, creating the tenant when it does not exist
    /// yet. Returns true when the secret is new.
    pub fn putSecret(self: *Service, tenant_id: []const u8, name: []const u8, value: []const u8) !bool {
        if (!functions.manifest.validTenantName(tenant_id)) return error.InvalidName;
        if (!functions.runtime.validSecretName(name)) return error.InvalidSecretName;
        if (value.len == 0 or value.len > functions.runtime.max_secret_value_bytes or !std.unicode.utf8ValidateSlice(value)) return error.InvalidSecretValue;
        try self.ensureTenant(tenant_id);
        const created = try secrets_repo.Repository.init(self.control).put(tenant_id, name, value, time_mod.milliTimestamp());
        logger_mod.info("functions", "secret_saved", "secret saved", .{ .tenant_id = tenant_id, .secret = name });
        return created;
    }

    pub fn listSecrets(self: *Service, allocator: std.mem.Allocator, tenant_id: []const u8) ![]secrets_repo.SecretInfo {
        return secrets_repo.Repository.init(self.control).list(allocator, tenant_id);
    }

    pub fn deleteSecret(self: *Service, tenant_id: []const u8, name: []const u8) !void {
        if (!try secrets_repo.Repository.init(self.control).delete(tenant_id, name)) return error.SecretNotFound;
        logger_mod.info("functions", "secret_deleted", "secret deleted", .{ .tenant_id = tenant_id, .secret = name });
    }

    pub const AssetSaved = struct { result: assets_repo.PutResult, content_type: []const u8, sha256: [64]u8 };

    /// Store a tenant asset (ADR-0011), creating the tenant if needed.
    pub fn putAsset(self: *Service, tenant_id: []const u8, path: []const u8, body: []const u8) !AssetSaved {
        if (!functions.manifest.validTenantName(tenant_id)) return error.InvalidName;
        if (!static_assets.validPath(path)) return error.InvalidAssetPath;
        if (body.len > static_assets.max_asset_bytes) return error.AssetTooLarge;
        const content_type = static_assets.contentType(path).?;
        const sha256 = static_assets.sha256Hex(body);
        try self.ensureTenant(tenant_id);
        const result = try assets_repo.Repository.init(self.control).put(tenant_id, path, content_type, &sha256, body, time_mod.milliTimestamp(), .{
            .max_assets = static_assets.max_assets_per_tenant,
            .max_bytes = static_assets.max_bytes_per_tenant,
        });
        if (result != .unchanged) logger_mod.info("functions", "asset_saved", "asset saved", .{ .tenant_id = tenant_id, .path = path, .size = body.len });
        return .{ .result = result, .content_type = content_type, .sha256 = sha256 };
    }

    /// The asset, owned by the caller, with its bytes only when `with_body`.
    pub fn getAsset(self: *Service, allocator: std.mem.Allocator, tenant_id: []const u8, path: []const u8, with_body: bool) !?assets_repo.Asset {
        if (!functions.manifest.validTenantName(tenant_id) or !static_assets.validPath(path)) return null;
        return assets_repo.Repository.init(self.control).get(allocator, tenant_id, path, with_body);
    }

    pub fn listAssets(self: *Service, allocator: std.mem.Allocator, tenant_id: []const u8) ![]assets_repo.AssetInfo {
        return assets_repo.Repository.init(self.control).list(allocator, tenant_id);
    }

    pub fn deleteAsset(self: *Service, tenant_id: []const u8, path: []const u8) !void {
        if (!try assets_repo.Repository.init(self.control).delete(tenant_id, path)) return error.AssetNotFound;
        logger_mod.info("functions", "asset_deleted", "asset deleted", .{ .tenant_id = tenant_id, .path = path });
    }

    /// `tagline:secrets` reads; called on pool threads (or the supervisor's)
    /// after the runtime checked the grant.
    fn readSecret(context: ?*anyopaque, allocator: std.mem.Allocator, tenant_id: []const u8, name: []const u8) error{ OutOfMemory, Storage }!?[]u8 {
        const self: *Service = @ptrCast(@alignCast(context.?));
        return secrets_repo.Repository.init(self.control).get(allocator, tenant_id, name) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Storage,
        };
    }

    /// Tokens functions hand their pages (ADR-0010), signed with the same
    /// key that checks subscriptions. The host has checked grants and TTL.
    fn issueStreamToken(context: ?*anyopaque, allocator: std.mem.Allocator, tenant_id: []const u8, channels: []const []const u8, ttl_ms: i64, send: bool) error{ OutOfMemory, InvalidStreamToken }![]u8 {
        const self: *Service = @ptrCast(@alignCast(context.?));
        const expires_at_ms = time_mod.milliTimestamp() + ttl_ms;
        return self.stream_signer.issue(allocator, tenant_id, channels, expires_at_ms, .{ .send = send }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidChannel, error.TooManyChannels, error.InvalidTtl => error.InvalidStreamToken,
        };
    }

    pub fn putWorker(self: *Service, tenant_id: []const u8, name: []const u8, spec_json: []const u8) !i64 {
        if (!functions.manifest.validTenantName(tenant_id) or !functions.manifest.validName(name)) return error.InvalidName;
        var spec = try functions.worker.parse(self.allocator, spec_json);
        defer spec.deinit();
        if (try functions_repo.Repository.init(self.control).activeVersion(tenant_id, spec.function) == null) return error.FunctionNotFound;
        const canonical = try spec.canonicalJson(self.allocator);
        defer self.allocator.free(canonical);
        const revision = try workers_repo.Repository.init(self.control).put(tenant_id, name, canonical, time_mod.milliTimestamp());
        logger_mod.info("workers", "saved", "worker saved", .{ .tenant_id = tenant_id, .worker = name, .revision = revision });
        try self.reconcileWorkers();
        return revision;
    }

    /// Return a worker to a stored revision; null means the previous one.
    /// A running worker restarts with that revision's spec, whose function
    /// must be deployed. Returns the revision.
    pub fn rollbackWorker(self: *Service, tenant_id: []const u8, name: []const u8, wanted: ?i64) !i64 {
        const repo = workers_repo.Repository.init(self.control);
        const revision = try workers_repo.Versions.target(self.control, tenant_id, name, wanted);
        const spec_json = (try repo.loadSpec(self.allocator, tenant_id, name, revision)) orelse return error.VersionNotFound;
        defer self.allocator.free(spec_json);
        var spec = try functions.worker.parse(self.allocator, spec_json);
        defer spec.deinit();
        if (try functions_repo.Repository.init(self.control).activeVersion(tenant_id, spec.function) == null) return error.FunctionNotFound;
        if (!try repo.activate(tenant_id, name, revision, time_mod.milliTimestamp())) return error.NotDeployed;
        logger_mod.info("workers", "rolled_back", "worker revision activated", .{ .tenant_id = tenant_id, .worker = name, .revision = revision });
        try self.reconcileWorkers();
        return revision;
    }

    pub fn setWorkerPaused(self: *Service, tenant_id: []const u8, name: []const u8, paused: bool) !void {
        if (!try workers_repo.Repository.init(self.control).setPaused(tenant_id, name, paused, time_mod.milliTimestamp())) return error.WorkerNotFound;
        logger_mod.info("workers", if (paused) "paused" else "resumed", if (paused) "worker paused" else "worker resumed", .{ .tenant_id = tenant_id, .worker = name });
        try self.reconcileWorkers();
    }

    /// Stop and remove a worker. Batches it already stored are still
    /// delivered.
    pub fn deleteWorker(self: *Service, tenant_id: []const u8, name: []const u8) !void {
        if (!try workers_repo.Repository.init(self.control).delete(tenant_id, name)) return error.WorkerNotFound;
        logger_mod.info("workers", "deleted", "worker deleted", .{ .tenant_id = tenant_id, .worker = name });
        try self.reconcileWorkers();
    }

    pub fn getWorker(self: *Service, allocator: std.mem.Allocator, tenant_id: []const u8, name: []const u8) !WorkerView {
        const worker = (try workers_repo.Repository.init(self.control).get(allocator, tenant_id, name)) orelse return error.WorkerNotFound;
        return .{ .worker = worker, .status = self.workerStatus(worker) };
    }

    /// One tenant's workers, or every tenant's.
    pub fn listWorkers(self: *Service, allocator: std.mem.Allocator, tenant_id: ?[]const u8) ![]WorkerView {
        const workers = try workers_repo.Repository.init(self.control).list(allocator, tenant_id);
        var moved: usize = 0;
        defer {
            for (workers[moved..]) |*worker| worker.deinit(allocator);
            allocator.free(workers);
        }
        const views = try allocator.alloc(WorkerView, workers.len);
        for (workers, views) |worker, *view| {
            view.* = .{ .worker = worker, .status = self.workerStatus(worker) };
            moved += 1;
        }
        return views;
    }

    /// Validate a workflow definition (ADR-0016 Definitions) and store it
    /// as the workflow's next version, unless it equals the current one.
    /// A refusal is explained in `diagnostic`: `InvalidDefinition`, or
    /// `FunctionNotFound` for a task whose function is not deployed.
    pub fn putWorkflow(self: *Service, tenant_id: []const u8, name: []const u8, definition_json: []const u8, diagnostic: *workflow_definition.Diagnostic) !workflows_repo.Saved {
        if (!functions.manifest.validTenantName(tenant_id) or !functions.manifest.validName(name)) return error.InvalidName;
        var tenant = (try tenants_repo.Repository.init(self.control).get(self.allocator, tenant_id)) orelse return error.TenantNotFound;
        tenant.deinit(self.allocator);
        var definition = try workflow_definition.parse(self.allocator, definition_json, .{}, diagnostic);
        defer definition.deinit();
        try self.checkTasksDeployed(tenant_id, definition.tasks, diagnostic);
        const saved = try workflows_repo.Repository.init(self.control).put(tenant_id, name, definition.canonical, time_mod.milliTimestamp());
        if (saved.created) logger_mod.info("workflows", "saved", "workflow version saved", .{ .tenant_id = tenant_id, .workflow = name, .version = saved.version });
        return saved;
    }

    fn checkTasksDeployed(self: *Service, tenant_id: []const u8, tasks: []const workflow_definition.TaskRef, diagnostic: *workflow_definition.Diagnostic) !void {
        const registry = functions_repo.Repository.init(self.control);
        for (tasks) |task| {
            if (try registry.activeVersion(tenant_id, task.function) == null) {
                diagnostic.set("{s}: function \"{s}\" is not deployed", .{ task.location, task.function });
                return error.FunctionNotFound;
            }
        }
    }

    /// Make a stored version of a workflow current; null means the
    /// previous one. Runs keep the version they started with. Returns the
    /// version.
    pub fn rollbackWorkflow(self: *Service, tenant_id: []const u8, name: []const u8, wanted: ?i64, diagnostic: *workflow_definition.Diagnostic) !i64 {
        const repo = workflows_repo.Repository.init(self.control);
        const version = try workflows_repo.Versions.target(self.control, tenant_id, name, wanted);
        var stored = (try repo.loadVersion(self.allocator, tenant_id, name, version)) orelse return error.VersionNotFound;
        defer stored.deinit(self.allocator);
        var definition = try workflow_definition.parse(self.allocator, stored.definition, .{}, diagnostic);
        defer definition.deinit();
        try self.checkTasksDeployed(tenant_id, definition.tasks, diagnostic);
        if (!try repo.activate(tenant_id, name, version, time_mod.milliTimestamp())) return error.NotDeployed;
        logger_mod.info("workflows", "rolled_back", "workflow version activated", .{ .tenant_id = tenant_id, .workflow = name, .version = version });
        return version;
    }

    /// A workflow with a version: the current one when `version` is null.
    pub fn getWorkflow(self: *Service, allocator: std.mem.Allocator, tenant_id: []const u8, name: []const u8, version: ?i64) !WorkflowView {
        const repo = workflows_repo.Repository.init(self.control);
        var workflow = (try repo.get(allocator, tenant_id, name)) orelse return error.WorkflowNotFound;
        errdefer workflow.deinit(allocator);
        var loaded = (try repo.loadVersion(allocator, tenant_id, name, version)) orelse return error.WorkflowVersionNotFound;
        errdefer loaded.deinit(allocator);
        return .{ .workflow = workflow, .version = loaded, .versions = try repo.versions(allocator, tenant_id, name) };
    }

    pub fn listWorkflows(self: *Service, allocator: std.mem.Allocator, tenant_id: []const u8) ![]workflows_repo.Workflow {
        return workflows_repo.Repository.init(self.control).list(allocator, tenant_id);
    }

    /// Remove a workflow and its versions, unless one of its runs has not
    /// ended (`WorkflowRunning`). Ended runs stay in the tenant database.
    pub fn deleteWorkflow(self: *Service, tenant_id: []const u8, name: []const u8) !void {
        if (try workflows_repo.Repository.init(self.control).get(self.allocator, tenant_id, name)) |found| {
            var workflow = found;
            workflow.deinit(self.allocator);
            const runtime = try self.tenantRuntime(tenant_id);
            if (try workflow_runs.countRunning(runtime.db, name) > 0) return error.WorkflowRunning;
        }
        if (!try workflows_repo.Repository.init(self.control).delete(tenant_id, name)) return error.WorkflowNotFound;
        logger_mod.info("workflows", "deleted", "workflow deleted", .{ .tenant_id = tenant_id, .workflow = name });
    }

    /// Start a run of a workflow's current version with `input_json` (at
    /// most 256 KiB) and queue its first step. With `run_id`, a second
    /// start with the same ID finds the run and starts nothing. Every
    /// task's function must be deployed (`FunctionNotFound`, explained in
    /// `diagnostic`). The returned ID is owned by `allocator`.
    pub fn startWorkflowRun(self: *Service, allocator: std.mem.Allocator, tenant_id: []const u8, name: []const u8, input_json: []const u8, run_id: ?[]const u8, diagnostic: *workflow_definition.Diagnostic) !StartedRun {
        if (!functions.manifest.validTenantName(tenant_id) or !functions.manifest.validName(name)) return error.InvalidName;
        if (run_id) |id| if (!workflow_runs.validRunId(id)) return error.InvalidRunId;
        const limits: workflow_engine.Limits = .{};
        if (input_json.len > limits.max_data_bytes) return error.InvalidInput;
        if (!(std.json.validate(self.allocator, input_json) catch false)) return error.InvalidInput;
        const runtime = try self.tenantRuntime(tenant_id);
        const generated = functions.trace.newTraceId();
        const id = run_id orelse &generated;
        const trace_id = functions.trace.newTraceId();
        const started = try runtime.beginRun(name, id, input_json, &trace_id, diagnostic);
        return .{ .run_id = try allocator.dupe(u8, id), .created = started == .created };
    }

    /// Cancel a running run and its branch runs (ADR-0016 Runs).
    pub fn cancelWorkflowRun(self: *Service, tenant_id: []const u8, name: []const u8, run_id: []const u8, by: []const u8) !void {
        if (!functions.manifest.validTenantName(tenant_id)) return error.TenantNotFound;
        const runtime = try self.tenantRuntime(tenant_id);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const run = (try workflow_runs.get(runtime.db, arena.allocator(), run_id)) orelse return error.RunNotFound;
        if (!std.mem.eql(u8, run.workflow, name)) return error.RunNotFound;
        const cause = try std.fmt.allocPrint(arena.allocator(), "cancelled by {s}", .{by});
        switch (try workflow_runs.cancel(runtime.db, run_id, cause, time_mod.milliTimestamp())) {
            .cancelled => logger_mod.info("workflows", "run_cancelled", "workflow run cancelled", .{ .tenant_id = tenant_id, .workflow = name, .run_id = run_id, .by = by }),
            .not_found => return error.RunNotFound,
            .ended => return error.RunEnded,
            .branch => return error.BranchRun,
        }
    }

    /// A run of the workflow with its kept history. Strings are allocated
    /// in `arena`.
    pub fn getWorkflowRun(self: *Service, arena: std.mem.Allocator, tenant_id: []const u8, name: []const u8, run_id: []const u8) !RunView {
        if (!functions.manifest.validTenantName(tenant_id)) return error.TenantNotFound;
        const runtime = try self.tenantRuntime(tenant_id);
        const run = (try workflow_runs.get(runtime.db, arena, run_id)) orelse return error.RunNotFound;
        if (!std.mem.eql(u8, run.workflow, name)) return error.RunNotFound;
        return .{
            .run = run,
            .history = try workflow_runs.history(runtime.db, arena, run_id),
            .branches = try workflow_runs.children(runtime.db, arena, run_id),
        };
    }

    /// A workflow's runs, newest first. Strings are allocated in `arena`.
    pub fn listWorkflowRuns(self: *Service, arena: std.mem.Allocator, tenant_id: []const u8, name: []const u8, status: ?workflow_runs.Status, before: ?i64, limit: usize) ![]workflow_runs.Run {
        if (!functions.manifest.validTenantName(tenant_id)) return error.TenantNotFound;
        const runtime = try self.tenantRuntime(tenant_id);
        return workflow_runs.list(runtime.db, arena, name, status, before, limit);
    }

    /// The runner's status if it runs this revision.
    fn workerStatus(self: *Service, worker: workers_repo.Worker) ?runner_mod.Snapshot {
        var key_buffer: [2 * functions.manifest.max_name_bytes + 1]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buffer, "{s}/{s}", .{ worker.tenant_id, worker.name }) catch return null;
        const runner = self.runners.get(key) orelse return null;
        if (runner.revision != worker.revision) return null;
        return runner.snapshot();
    }

    /// Make the running workers match the registry: stop the removed,
    /// paused and changed ones, then start what should run. Call on the
    /// event-loop thread.
    fn reconcileWorkers(self: *Service) !void {
        if (self.loop == null) return;
        const allocator = self.allocator;
        const workers = try workers_repo.Repository.init(self.control).list(allocator, null);
        defer workers_repo.freeWorkers(allocator, workers);
        var key_buffer: [2 * functions.manifest.max_name_bytes + 1]u8 = undefined;

        var obsolete: std.ArrayList([]const u8) = .empty;
        defer obsolete.deinit(allocator);
        var runners = self.runners.iterator();
        while (runners.next()) |entry| {
            const runner = entry.value_ptr.*;
            const keep = for (workers) |worker| {
                if (std.mem.eql(u8, worker.tenant_id, runner.tenant_id) and std.mem.eql(u8, worker.name, runner.name))
                    break !worker.paused and worker.revision == runner.revision;
            } else false;
            if (!keep) try obsolete.append(allocator, entry.key_ptr.*);
        }
        for (obsolete.items) |key| {
            const removed = self.runners.fetchRemove(key).?;
            logger_mod.info("workers", "stopping", "stopping worker", .{ .tenant_id = removed.value.tenant_id, .worker = removed.value.name });
            removed.value.destroy();
            allocator.free(removed.key);
        }

        for (workers) |worker| {
            if (worker.paused) continue;
            const key = try std.fmt.bufPrint(&key_buffer, "{s}/{s}", .{ worker.tenant_id, worker.name });
            if (self.runners.contains(key)) continue;
            self.startRunner(key, worker) catch |err| logger_mod.err("workers", "start_failed", "could not start a worker", .{
                .tenant_id = worker.tenant_id,
                .worker = worker.name,
                .error_name = @errorName(err),
            });
        }
    }

    fn startRunner(self: *Service, key: []const u8, worker: workers_repo.Worker) !void {
        const allocator = self.allocator;
        const tenant = try self.tenantRuntime(worker.tenant_id);
        const runner = try runner_mod.Runner.create(allocator, worker.tenant_id, worker.name, worker.revision, worker.spec, .{
            .control = self.control,
            .db = tenant.db,
            .relay = &tenant.relay,
            .factory = self.config.worker_sources orelse sources_mod.factory,
        }, self.config.worker_options);
        errdefer runner.destroy();
        const owned_key = try allocator.dupe(u8, key);
        errdefer allocator.free(owned_key);
        try self.runners.put(allocator, owned_key, runner);
        errdefer _ = self.runners.remove(owned_key);
        try runner.start();
        logger_mod.info("workers", "started", "worker started", .{ .tenant_id = worker.tenant_id, .worker = worker.name, .revision = worker.revision });
    }

    // --- tenants -------------------------------------------------------------

    /// The tenant's database connection and relay, opened on first use. Call
    /// on the event-loop thread.
    fn tenantRuntime(self: *Service, tenant_id: []const u8) !*TenantRuntime {
        if (self.tenants.get(tenant_id)) |existing| return existing;
        const loop = self.loop orelse return error.NotStarted;
        var tenant = (try tenants_repo.Repository.init(self.control).get(self.allocator, tenant_id)) orelse return error.TenantNotFound;
        defer tenant.deinit(self.allocator);
        if (tenant.status != .active) return error.TenantNotFound;
        const runtime = try TenantRuntime.open(self, loop, tenant.tenant_id, tenant.database_path);
        errdefer runtime.destroy();
        try self.tenants.put(self.allocator, runtime.tenant_id, runtime);
        runtime.relay.start() catch |err| {
            _ = self.tenants.remove(runtime.tenant_id);
            return err;
        };
        return runtime;
    }

    /// Loop thread: a stream client's message, connect or disconnect.
    fn onClientEvent(context: *anyopaque, event: hub_mod.ClientEvent) hub_mod.SinkResult {
        const self: *Service = @ptrCast(@alignCast(context));
        const tenant = self.tenantRuntime(event.tenant) catch return .no_listener;
        return tenant.enqueueClientEvent(event) catch |err| {
            logger_mod.warn("streams", "client_event_failed", "could not queue a stream client event", .{ .tenant_id = event.tenant, .channel = event.channel, .kind = @tagName(event.kind), .error_name = @errorName(err) });
            return .failed;
        };
    }

    fn logSink(self: *Service) functions.runtime.LogSink {
        return .{ .context = self, .write = writeLog };
    }

    // --- invocation records (ADR-0012) ------------------------------------------

    // --- debug runs (ADR-0013) ----------------------------------------------------

    /// Start a debug run of `target` under the debugger client on `client`,
    /// on a thread of its own. Call on the event-loop thread. The caller
    /// keeps `client` usable until it calls `DebugRun.join`, and joins
    /// every run before `deinit`.
    pub fn startDebug(self: *Service, tenant_id: []const u8, target: DebugTarget, client: functions.debug.Channel) !*DebugRun {
        const run = try self.prepareDebug(tenant_id, target);
        errdefer run.discard();
        try run.start(client, null);
        return run;
    }

    /// Resolve `target` into a debug run that has not started: what runs,
    /// and with which event. Fails as `startDebug` would. Call on the
    /// event-loop thread; then `DebugRun.start` or `DebugRun.discard`.
    pub fn prepareDebug(self: *Service, tenant_id: []const u8, target: DebugTarget) !*DebugRun {
        if (!functions.manifest.validTenantName(tenant_id)) return error.TenantNotFound;
        const tenant = try self.tenantRuntime(tenant_id);
        const run = try self.allocator.create(DebugRun);
        errdefer self.allocator.destroy(run);
        run.* = .{ .service = self, .tenant = tenant, .arena = .init(self.allocator) };
        errdefer run.release();
        try run.resolve(target);
        return run;
    }

    /// A tenant's invocation records, newest first (oldest first with
    /// `after`). Slices are allocated with `allocator`; pass an arena. Call
    /// on the event-loop thread.
    pub fn listInvocations(self: *Service, allocator: std.mem.Allocator, tenant_id: []const u8, filter: InvocationFilter) ![]InvocationRecord {
        const tenant = try self.recordsOf(tenant_id);
        return invocations_repo.Repository.init(tenant.db).list(allocator, filter);
    }

    /// The latest attempt of one invocation, with its logs.
    pub fn getInvocation(self: *Service, allocator: std.mem.Allocator, tenant_id: []const u8, id: []const u8) !?InvocationRecord {
        const tenant = try self.recordsOf(tenant_id);
        return invocations_repo.Repository.init(tenant.db).get(allocator, id);
    }

    /// The tenant runtime, with records still queued written first so a
    /// reader sees every finished invocation.
    fn recordsOf(self: *Service, tenant_id: []const u8) !*TenantRuntime {
        if (!functions.manifest.validTenantName(tenant_id)) return error.TenantNotFound;
        const tenant = try self.tenantRuntime(tenant_id);
        tenant.flushRecords(time_mod.milliTimestamp());
        return tenant;
    }

    /// A function's log line: charged to its tenant's budget, then written
    /// with the function's own fields as `attrs`.
    fn writeLog(context: ?*anyopaque, level: functions.runtime.LogLevel, invocation: *const functions.runtime.Context, message: []const u8, attrs: []const u8) void {
        const self: *Service = @ptrCast(@alignCast(context.?));
        const decision = self.log_budget.take(invocation.tenant, message.len + attrs.len, time_mod.milliTimestamp());
        if (decision.dropped_before > 0) logger_mod.warn("function", "log_dropped", "function log lines were dropped: the tenant's log budget was used up", .{
            .tenant_id = invocation.tenant,
            .dropped = decision.dropped_before,
        });
        if (!decision.allowed) return;
        const base = .{ .tenant_id = invocation.tenant, .function = invocation.function_name, .version = invocation.version, .invocation_id = invocation.invocation_id, .trace_id = invocation.trace_id };
        if (attrs.len == 0) return emitLog(level, message, base);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), attrs, .{}) catch std.json.Value{ .string = attrs };
        emitLog(level, message, .{ .tenant_id = base.tenant_id, .function = base.function, .version = base.version, .invocation_id = base.invocation_id, .trace_id = base.trace_id, .attrs = value });
    }

    fn emitLog(level: functions.runtime.LogLevel, message: []const u8, fields: anytype) void {
        switch (level) {
            .debug => logger_mod.debug("function", "log", message, fields),
            .info => logger_mod.info("function", "log", message, fields),
            .warn => logger_mod.warn("function", "log", message, fields),
            .@"error" => logger_mod.err("function", "log", message, fields),
        }
    }

    fn workflowExists(context: ?*anyopaque, tenant_id: []const u8, name: []const u8) error{Storage}!bool {
        const self: *Service = @ptrCast(@alignCast(context.?));
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const found = workflows_repo.Repository.init(self.control).get(arena.allocator(), tenant_id, name) catch return error.Storage;
        return found != null;
    }

    fn resolveVersion(context: ?*anyopaque, tenant_id: []const u8, name: []const u8) ?i64 {
        const self: *Service = @ptrCast(@alignCast(context.?));
        return functions_repo.Repository.init(self.control).activeVersion(tenant_id, name) catch null;
    }
};

const Schedule = struct {
    tenant_id: []u8,
    name: []u8,
    version: i64,
    every_seconds: u32,
    last_slot: ?i64 = null,

    fn matches(self: Schedule, other: Schedule) bool {
        return self.every_seconds == other.every_seconds and std.mem.eql(u8, self.tenant_id, other.tenant_id) and std.mem.eql(u8, self.name, other.name);
    }

    fn deinit(self: *Schedule, allocator: std.mem.Allocator) void {
        allocator.free(self.tenant_id);
        allocator.free(self.name);
    }
};

/// The outbox schema of a tenant database; the same shape as the control
/// database's outbox (migrations 3-4) and kvstore's.
const tenant_outbox_schema =
    "CREATE TABLE IF NOT EXISTS outbox (" ++
    "tenant_id TEXT NOT NULL, event_id TEXT NOT NULL, destination TEXT NOT NULL, " ++
    "event_type TEXT NOT NULL, aggregate_id TEXT NOT NULL, payload BLOB NOT NULL, " ++
    "state TEXT NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'processing', 'delivered', 'dead')), " ++
    "attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0), available_at_ms INTEGER NOT NULL, " ++
    "created_at_ms INTEGER NOT NULL, lease_expires_at_ms INTEGER, lease_token TEXT, " ++
    "delivered_at_ms INTEGER, last_error TEXT, " ++
    "CHECK (lease_expires_at_ms IS NULL OR lease_expires_at_ms >= 0), " ++
    "CHECK (delivered_at_ms IS NULL OR delivered_at_ms >= 0), " ++
    "PRIMARY KEY (tenant_id, event_id));" ++
    "CREATE INDEX IF NOT EXISTS outbox_ready_by_available ON outbox(tenant_id, available_at_ms, created_at_ms, event_id) WHERE state = 'pending';" ++
    "CREATE INDEX IF NOT EXISTS outbox_expired_leases_by_expiry ON outbox(tenant_id, lease_expires_at_ms) WHERE state = 'processing' AND lease_expires_at_ms IS NOT NULL;";

/// A function with a `document` trigger, reading the change feed.
const Consumer = struct {
    name: []u8,
    version: i64,
    triggers: []functions.manifest.DocumentTrigger,

    fn matches(self: Consumer, change: documents.Change) bool {
        for (self.triggers) |trigger| if (trigger.matches(change.collection, change.id, change.op)) return true;
        return false;
    }

    fn deinit(self: *Consumer, allocator: std.mem.Allocator) void {
        for (self.triggers) |trigger| trigger.free(allocator);
        allocator.free(self.triggers);
        allocator.free(self.name);
    }
};

/// A function with a `stream` trigger.
const Listener = struct {
    name: []u8,
    version: i64,
    triggers: []functions.manifest.StreamTrigger,

    fn matches(self: Listener, channel: []const u8, kind: functions.manifest.StreamEventKind) bool {
        for (self.triggers) |trigger| if (trigger.matches(channel, kind)) return true;
        return false;
    }

    fn deinit(self: *Listener, allocator: std.mem.Allocator) void {
        for (self.triggers) |trigger| allocator.free(trigger.channel);
        allocator.free(self.triggers);
        allocator.free(self.name);
    }
};

/// The event a `stream` trigger delivers:
/// `{"channel","connectionId","kind","message"?,"receivedAtMs"}`, with
/// `message` embedded as JSON when it is JSON and as a string otherwise.
fn encodeClientEvent(allocator: std.mem.Allocator, event: hub_mod.ClientEvent) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"channel\":");
    try std.json.Stringify.value(event.channel, .{}, w);
    try w.writeAll(",\"connectionId\":");
    try std.json.Stringify.value(event.connection_id, .{}, w);
    try w.print(",\"kind\":\"{s}\"", .{@tagName(event.kind)});
    if (event.message) |message| {
        try w.writeAll(",\"message\":");
        if (event.json) try w.writeAll(message) else try std.json.Stringify.value(message, .{}, w);
    }
    try w.print(",\"receivedAtMs\":{d}}}", .{event.at_ms});
    return out.toOwnedSlice();
}

/// A tenant's connection, with its relay and document store. Heap-allocated:
/// the relay's uv handles and its transport point at it.
const TenantRuntime = struct {
    service: *Service,
    tenant_id: []u8,
    database_path: []u8,
    db: *Db,
    /// Documents and the change feed over `db`'s connection (loop thread).
    store: kv.Store,
    /// Opened by the relay thread for link actions (ADR-0015); used only there.
    link_store: ?kv.Store = null,
    relay: relay_mod.Relay,
    stopped: bool = false,
    consumers: std.ArrayList(Consumer) = .empty,
    consumers_generation: u64 = 0,
    /// Functions with a `stream` trigger (loop thread).
    listeners: std.ArrayList(Listener) = .empty,
    listeners_generation: u64 = 0,
    last_prune_ms: i64 = 0,
    last_optimize_ms: i64 = 0,
    /// Finished invocations not yet written (ADR-0012).
    pending: invocation_log.Pending,

    fn open(service: *Service, loop: uv_mod.Loop, tenant_id: []const u8, database_path: []const u8) !*TenantRuntime {
        const allocator = service.allocator;
        const self = try allocator.create(TenantRuntime);
        errdefer allocator.destroy(self);
        const owned_id = try allocator.dupe(u8, tenant_id);
        errdefer allocator.free(owned_id);
        const owned_path = try allocator.dupe(u8, database_path);
        errdefer allocator.free(owned_path);
        const db = try sqlite_mod.create(allocator, database_path);
        errdefer db.destroy();
        try db.exec("PRAGMA journal_mode = WAL;");
        try db.exec("PRAGMA synchronous = FULL;");
        try db.exec("PRAGMA busy_timeout = 5000;");
        try db.exec(tenant_outbox_schema);
        try invocations_repo.ensureSchema(db);
        try workflow_runs.ensureSchema(db);
        var store = try kv.Store.openShared(allocator, db, &.{}, false);
        errdefer store.close();
        const now = time_mod.milliTimestamp();
        self.* = .{ .service = service, .tenant_id = owned_id, .database_path = owned_path, .db = db, .store = store, .relay = undefined, .last_prune_ms = now, .last_optimize_ms = now, .pending = invocation_log.Pending.init(allocator) };
        errdefer self.pending.deinit();
        // Deletes queue their nullify and cascade work in this tenant's
        // outbox (ADR-0015). The relay thread runs it on a store of its own.
        self.store.link_outbox_tenant = owned_id;
        const config = service.config;
        self.relay = try relay_mod.Relay.init(allocator, loop, db, .{ .context = self, .publish_fn = publish }, .{
            .tenant_id = owned_id,
            .scan_interval_ms = config.relay_scan_interval_ms,
            .lease_duration_ms = config.relay_lease_ms,
            .max_attempts = config.relay_max_attempts,
            .retry_base_delay_ms = config.relay_retry_base_delay_ms,
            .retry_max_delay_ms = @max(config.relay_retry_base_delay_ms, 60_000),
        });
        return self;
    }

    fn stop(self: *TenantRuntime) void {
        if (self.stopped) return;
        self.relay.stop();
        self.stopped = true;
    }

    fn destroy(self: *TenantRuntime) void {
        const allocator = self.service.allocator;
        self.relay.deinit();
        if (self.link_store) |*store| store.close();
        // Nothing runs any more: write the last records.
        self.flushRecords(time_mod.milliTimestamp());
        self.pending.deinit();
        for (self.consumers.items) |*consumer| consumer.deinit(allocator);
        self.consumers.deinit(allocator);
        for (self.listeners.items) |*listener| listener.deinit(allocator);
        self.listeners.deinit(allocator);
        self.store.close();
        self.db.destroy();
        allocator.free(self.database_path);
        allocator.free(self.tenant_id);
        allocator.destroy(self);
    }

    /// Insert an invocation event and wake the relay. Call on the
    /// event-loop thread. A duplicate `id` fails with `SqliteStepFailed`.
    /// Without a trace ID the invocation starts a new trace.
    fn enqueue(self: *TenantRuntime, id: []const u8, name: []const u8, version: i64, trigger: []const u8, event_json: []const u8, trace: functions.trace.Trace) !void {
        const allocator = self.service.allocator;
        const fresh = functions.trace.newTraceId();
        var carried = trace;
        if (carried.trace_id == null) carried = .{ .trace_id = &fresh };
        const payload = try functions.envelope.encode(allocator, version, trigger, event_json, carried);
        defer allocator.free(payload);
        const destination = try std.fmt.allocPrint(allocator, "{s}{s}", .{ functions.manifest.function_destination_prefix, name });
        defer allocator.free(destination);
        const now = time_mod.milliTimestamp();
        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        try outbox.enqueueInTransaction(transaction.db(), .{
            .tenant_id = self.tenant_id,
            .event_id = id,
            .destination = destination,
            .event_type = trigger,
            .aggregate_id = name,
            .payload = payload,
            .available_at_ms = now,
            .created_at_ms = now,
        });
        try transaction.commit();
        self.relay.wake();
    }

    // --- document triggers (loop thread) ------------------------------------------

    /// Enqueue invocations for changes past each consumer's cursor. Errors
    /// are logged; the next pass retries from the cursor.
    fn pumpChanges(self: *TenantRuntime) void {
        if (self.consumers_generation != self.service.trigger_generation) {
            self.reloadConsumers() catch |err| {
                logger_mod.err("functions", "document_consumers_failed", "could not load document triggers", .{ .tenant_id = self.tenant_id, .error_name = @errorName(err) });
                return;
            };
        }
        var enqueued: usize = 0;
        for (self.consumers.items) |*consumer| {
            enqueued += self.pumpConsumer(consumer) catch |err| blk: {
                logger_mod.err("functions", "document_trigger_failed", "could not enqueue document changes", .{ .tenant_id = self.tenant_id, .function = consumer.name, .error_name = @errorName(err) });
                break :blk 0;
            };
        }
        if (enqueued > 0) self.relay.wake();
    }

    // --- stream triggers (loop thread) ---------------------------------------------

    /// Enqueue one invocation per function listening for this event.
    fn enqueueClientEvent(self: *TenantRuntime, event: hub_mod.ClientEvent) !hub_mod.SinkResult {
        if (self.listeners_generation != self.service.trigger_generation) try self.reloadListeners();
        var event_json: ?[]u8 = null;
        defer if (event_json) |bytes| self.service.allocator.free(bytes);
        var enqueued: usize = 0;
        for (self.listeners.items) |listener| {
            if (!listener.matches(event.channel, event.kind)) continue;
            if (event_json == null) event_json = try encodeClientEvent(self.service.allocator, event);
            // The relay orders events queued in the same millisecond by id, so
            // ids sort by arrival: a client's messages run in the order sent.
            const service = self.service;
            service.client_event_counter +%= 1;
            var random: [6]u8 = undefined;
            std.c.arc4random_buf(&random, random.len);
            var id: [32]u8 = undefined;
            _ = std.fmt.bufPrint(&id, "{x:0>12}{x:0>8}{s}", .{ @as(u48, @truncate(@as(u64, @bitCast(event.at_ms)))), service.client_event_counter, std.fmt.bytesToHex(random, .lower) }) catch unreachable;
            try self.enqueue(&id, listener.name, listener.version, "stream", event_json.?, .{});
            enqueued += 1;
        }
        return if (enqueued == 0) .no_listener else .accepted;
    }

    fn reloadListeners(self: *TenantRuntime) !void {
        const allocator = self.service.allocator;
        const generation = self.service.trigger_generation;
        const active = try functions_repo.Repository.init(self.service.control).listActive(allocator, self.tenant_id);
        defer functions_repo.freeVersions(allocator, active);
        var next: std.ArrayList(Listener) = .empty;
        errdefer {
            for (next.items) |*listener| listener.deinit(allocator);
            next.deinit(allocator);
        }
        for (active) |version| {
            var manifest = functions.manifest.parse(allocator, version.manifest) catch continue;
            defer manifest.deinit();
            var triggers: std.ArrayList(functions.manifest.StreamTrigger) = .empty;
            defer {
                for (triggers.items) |trigger| allocator.free(trigger.channel);
                triggers.deinit(allocator);
            }
            for (manifest.triggers) |trigger| switch (trigger) {
                .stream => |stream| {
                    var owned = stream;
                    owned.channel = try allocator.dupe(u8, stream.channel);
                    triggers.append(allocator, owned) catch |err| {
                        allocator.free(owned.channel);
                        return err;
                    };
                },
                else => {},
            };
            if (triggers.items.len == 0) continue;
            const name = try allocator.dupe(u8, version.name);
            errdefer allocator.free(name);
            const owned_triggers = try triggers.toOwnedSlice(allocator);
            next.append(allocator, .{ .name = name, .version = version.version, .triggers = owned_triggers }) catch |err| {
                for (owned_triggers) |trigger| allocator.free(trigger.channel);
                allocator.free(owned_triggers);
                return err;
            };
        }
        for (self.listeners.items) |*listener| listener.deinit(allocator);
        self.listeners.deinit(allocator);
        self.listeners = next;
        self.listeners_generation = generation;
    }

    fn reloadConsumers(self: *TenantRuntime) !void {
        const allocator = self.service.allocator;
        const generation = self.service.trigger_generation;
        const active = try functions_repo.Repository.init(self.service.control).listActive(allocator, self.tenant_id);
        defer functions_repo.freeVersions(allocator, active);
        var next: std.ArrayList(Consumer) = .empty;
        errdefer {
            for (next.items) |*consumer| consumer.deinit(allocator);
            next.deinit(allocator);
        }
        for (active) |version| {
            var manifest = functions.manifest.parse(allocator, version.manifest) catch continue;
            defer manifest.deinit();
            var triggers: std.ArrayList(functions.manifest.DocumentTrigger) = .empty;
            defer {
                for (triggers.items) |trigger| trigger.free(allocator);
                triggers.deinit(allocator);
            }
            for (manifest.triggers) |trigger| switch (trigger) {
                .document => |document| {
                    const owned = try document.dupe(allocator);
                    triggers.append(allocator, owned) catch |err| {
                        owned.free(allocator);
                        return err;
                    };
                },
                else => {},
            };
            if (triggers.items.len == 0) continue;
            const name = try allocator.dupe(u8, version.name);
            errdefer allocator.free(name);
            const owned_triggers = try triggers.toOwnedSlice(allocator);
            next.append(allocator, .{ .name = name, .version = version.version, .triggers = owned_triggers }) catch |err| {
                for (owned_triggers) |trigger| trigger.free(allocator);
                allocator.free(owned_triggers);
                return err;
            };
        }
        // A function that lost its document trigger stops holding back
        // retention.
        for (self.consumers.items) |previous| {
            const kept = for (next.items) |consumer| {
                if (std.mem.eql(u8, consumer.name, previous.name)) break true;
            } else false;
            if (!kept) self.dropCursor(previous.name) catch |err| logger_mod.warn("functions", "document_cursor_drop_failed", "could not remove a document trigger's cursor", .{ .tenant_id = self.tenant_id, .function = previous.name, .error_name = @errorName(err) });
        }
        for (self.consumers.items) |*consumer| consumer.deinit(allocator);
        self.consumers.deinit(allocator);
        self.consumers = next;
        self.consumers_generation = generation;
    }

    fn pumpConsumer(self: *TenantRuntime, consumer: *const Consumer) !usize {
        const service = self.service;
        const allocator = service.allocator;
        var cursor_buffer: [80]u8 = undefined;
        const cursor = try change_feed.cursorName(&cursor_buffer, consumer.name);
        var after = (try documents.getCursor(&self.store, cursor)) orelse {
            // A new consumer sees changes from now on.
            try self.saveCursor(cursor, try documents.headSeq(&self.store));
            return 0;
        };
        var enqueued: usize = 0;
        var pages: usize = 0;
        while (pages < service.config.change_pages_per_pass) : (pages += 1) {
            var page = documents.changesSince(&self.store, allocator, after, service.config.change_batch) catch |err| switch (err) {
                error.ChangeFeedTruncated => {
                    const head = try documents.headSeq(&self.store);
                    logger_mod.err("functions", "document_trigger_truncated", "changes were pruned before this function received them; resuming at the head", .{ .tenant_id = self.tenant_id, .function = consumer.name, .cursor = after, .head = head });
                    try self.saveCursor(cursor, head);
                    return enqueued;
                },
                else => return err,
            };
            defer page.deinit();
            if (page.changes.len == 0) break;
            enqueued += try self.enqueueChanges(consumer, page.changes);
            after = page.next(after);
            try self.saveCursor(cursor, after);
            if (page.changes.len < service.config.change_batch) break;
        }
        return enqueued;
    }

    /// One transaction per page. Event IDs derive from the change, so a
    /// page enqueued again after a crash adds nothing.
    fn enqueueChanges(self: *TenantRuntime, consumer: *const Consumer, changes: []const documents.Change) !usize {
        const allocator = self.service.allocator;
        const destination = try std.fmt.allocPrint(allocator, "{s}{s}", .{ functions.manifest.function_destination_prefix, consumer.name });
        defer allocator.free(destination);
        const now = time_mod.milliTimestamp();
        var count: usize = 0;
        var transaction = try self.db.beginTransaction();
        errdefer transaction.rollback();
        for (changes) |change| {
            if (!consumer.matches(change)) continue;
            const event_json = try change_feed.eventJson(allocator, change);
            defer allocator.free(event_json);
            // A change does not record who wrote it: each starts a trace.
            const trace_id = functions.trace.newTraceId();
            const payload = try functions.envelope.encode(allocator, consumer.version, change_feed.trigger_name, event_json, .{ .trace_id = &trace_id });
            defer allocator.free(payload);
            var id_buffer: [128]u8 = undefined;
            try outbox.enqueueIfAbsentInTransaction(transaction.db(), .{
                .tenant_id = self.tenant_id,
                .event_id = try change_feed.eventId(&id_buffer, consumer.name, change.seq),
                .destination = destination,
                .event_type = change_feed.trigger_name,
                .aggregate_id = change.id,
                .payload = payload,
                .available_at_ms = now,
                .created_at_ms = now,
            });
            count += 1;
        }
        try transaction.commit();
        return count;
    }

    fn saveCursor(self: *TenantRuntime, cursor: []const u8, seq: i64) !void {
        var transaction = try self.store.beginTransaction();
        errdefer transaction.rollback() catch {};
        try documents.setCursor(&transaction, cursor, seq);
        try transaction.commit();
    }

    fn dropCursor(self: *TenantRuntime, name: []const u8) !void {
        var cursor_buffer: [80]u8 = undefined;
        const cursor = try change_feed.cursorName(&cursor_buffer, name);
        var transaction = try self.store.beginTransaction();
        errdefer transaction.rollback() catch {};
        _ = try documents.deleteCursor(&transaction, cursor);
        try transaction.commit();
    }

    /// Prune the change feed and refresh planner statistics, each on its
    /// own interval.
    fn maintain(self: *TenantRuntime, now: i64) void {
        const config = self.service.config;
        self.flushRecords(now);
        if (now - self.last_prune_ms >= config.prune_interval_ms) {
            self.last_prune_ms = now;
            self.pruneDelivered(now);
            _ = invocations_repo.Repository.init(self.db).prune(config.invocation_retention, now) catch |err|
                logger_mod.err("functions", "invocation_prune_failed", "could not prune invocation records", .{ .tenant_id = self.tenant_id, .error_name = @errorName(err) });
            if (documents.prune(&self.store, config.change_retention, now)) |result| {
                if (result.lagging_consumers > 0) {
                    logger_mod.warn("functions", "change_feed_lagging", "consumers fell behind the change feed's hard limit and lost changes", .{ .tenant_id = self.tenant_id, .consumers = result.lagging_consumers, .pruned_through = result.pruned_through });
                } else if (result.deleted > 0) {
                    logger_mod.debug("functions", "change_feed_pruned", "pruned the change feed", .{ .tenant_id = self.tenant_id, .deleted = result.deleted, .pruned_through = result.pruned_through });
                }
            } else |err| logger_mod.err("functions", "change_feed_prune_failed", "could not prune the change feed", .{ .tenant_id = self.tenant_id, .error_name = @errorName(err) });
        }
        if (now - self.last_optimize_ms >= config.optimize_interval_ms) {
            self.last_optimize_ms = now;
            documents.optimize(&self.store) catch |err| logger_mod.warn("functions", "optimize_failed", "could not refresh planner statistics", .{ .tenant_id = self.tenant_id, .error_name = @errorName(err) });
        }
    }

    /// Write queued invocation records. Loop thread, or after the relay and
    /// pool stopped.
    fn flushRecords(self: *TenantRuntime, now: i64) void {
        const flushed = self.pending.flush(self.db, self.service.config.invocation_retention, now) catch |err| {
            logger_mod.err("functions", "invocation_records_failed", "could not write invocation records", .{ .tenant_id = self.tenant_id, .error_name = @errorName(err) });
            return;
        };
        if (flushed.dropped > 0) logger_mod.warn("functions", "invocation_records_dropped", "invocation records were dropped: too many finished between writes", .{ .tenant_id = self.tenant_id, .dropped = flushed.dropped });
    }

    /// Delete delivered outbox rows past retention, a bounded amount per
    /// pass. Workers produce one row per batch, so without this the outbox
    /// grows with every message.
    fn pruneDelivered(self: *TenantRuntime, now: i64) void {
        const cutoff = now - self.service.config.delivered_retention_ms;
        if (cutoff < 0) return;
        const repo = outbox.Repository.init(self.db);
        var deleted: usize = 0;
        for (0..10) |_| {
            const count = repo.retainDelivered(self.tenant_id, cutoff, outbox.max_retention_batch_size) catch |err| {
                logger_mod.err("functions", "outbox_prune_failed", "could not delete delivered outbox rows", .{ .tenant_id = self.tenant_id, .error_name = @errorName(err) });
                return;
            };
            deleted += count;
            if (count < outbox.max_retention_batch_size) break;
        }
        if (deleted > 0) logger_mod.debug("functions", "outbox_pruned", "deleted delivered outbox rows", .{ .tenant_id = self.tenant_id, .deleted = deleted });
    }

    /// Relay transport, on the relay thread: run function invocations on the
    /// pool; hand anything else to the fallback transport.
    fn publish(context: *anyopaque, event: outbox.Event) transport_mod.PublishResult {
        const self: *TenantRuntime = @ptrCast(@alignCast(context));
        if (functions.manifest.streamTarget(event.destination)) |target| return self.toStream(target, event);
        if (std.mem.eql(u8, event.destination, documents.link_actions_destination)) return self.linkActions(event);
        if (std.mem.startsWith(u8, event.destination, workflow_runs.destination_prefix)) return self.workflowStep(event);
        const name = functions.manifest.functionTarget(event.destination) orelse {
            const fallback = self.service.fallback orelse return .permanent;
            return fallback.publish(event);
        };
        return self.deliver(name, event);
    }

    /// One batch of the nullify and cascade work a delete queued (ADR-0015),
    /// on the relay thread. When references remain, the batch queued the
    /// next part in its own transaction.
    fn linkActions(self: *TenantRuntime, event: outbox.Event) transport_mod.PublishResult {
        const service = self.service;
        var arena = std.heap.ArenaAllocator.init(service.allocator);
        defer arena.deinit();
        const link_event = documents.LinkEvent.parse(arena.allocator(), event.payload) catch |err| {
            if (err == error.OutOfMemory) return .retryable;
            logger_mod.err("documents", "link_actions_rejected", "a link actions event has an invalid payload", .{ .tenant_id = self.tenant_id, .event_id = event.event_id });
            return .permanent;
        };
        const batch = blk: {
            const store = self.linkStore() catch |err| break :blk err;
            var transaction = store.beginTransaction() catch |err| break :blk err;
            const batch = documents.applyLinkActions(&transaction, link_event, service.config.link_batch, service.config.document_limits) catch |err| {
                transaction.rollback() catch {};
                break :blk err;
            };
            transaction.commit() catch |err| break :blk err;
            break :blk batch;
        } catch |err| {
            logger_mod.warn("documents", "link_actions_failed", "a batch of link actions failed; it will be retried", .{ .tenant_id = self.tenant_id, .event_id = event.event_id, .collection = link_event.collection, .id = link_event.id, .error_name = @errorName(err) });
            return .retryable;
        };
        logger_mod.info("documents", "link_actions", "applied a batch of link actions", .{
            .tenant_id = self.tenant_id,
            .event_id = event.event_id,
            .collection = link_event.collection,
            .id = link_event.id,
            .nullified = batch.nullified,
            .deleted = batch.deleted,
            .more = batch.more,
            .recreated = batch.recreated,
        });
        // The next part, and the events of cascaded deletes, are ready now.
        if (batch.more or batch.deleted > 0) self.relay.wake();
        return .acknowledged;
    }

    /// The relay thread's own store on the tenant database: a store is used
    /// by one thread, as each pool worker has its own.
    fn linkStore(self: *TenantRuntime) !*kv.Store {
        if (self.link_store == null) {
            self.link_store = try kv.Store.open(self.service.allocator, self.database_path, &.{});
            self.link_store.?.link_outbox_tenant = self.tenant_id;
        }
        return &self.link_store.?;
    }

    fn toStream(self: *TenantRuntime, target: functions.manifest.StreamTarget, event: outbox.Event) transport_mod.PublishResult {
        const hub = self.service.hub;
        const published = if (target.connection) |connection|
            hub.publishTo(self.tenant_id, target.channel, connection, event.event_type, event.payload)
        else
            hub.publish(self.tenant_id, target.channel, event.event_type, event.payload);
        published catch |err| {
            logger_mod.warn("streams", "event_rejected", "a stream event was rejected", .{ .tenant_id = self.tenant_id, .channel = target.channel, .event_id = event.event_id, .error_name = @errorName(err) });
            return if (err == error.OutOfMemory) .retryable else .permanent;
        };
        return .acknowledged;
    }

    fn deliver(self: *TenantRuntime, name: []const u8, event: outbox.Event) transport_mod.PublishResult {
        const service = self.service;
        const allocator = service.allocator;
        var invocation = functions.envelope.decode(allocator, event.payload) catch return self.reject(event, name, "invalid invocation envelope");
        defer invocation.deinit();
        // Worker batches run the active version, so redeploying a fixed
        // handler also fixes the batches queued behind a failing one
        // (ADR-0008). Other invocations run the version they were queued for.
        const registry = functions_repo.Repository.init(service.control);
        const latest = std.mem.eql(u8, invocation.trigger, runner_mod.trigger_name);
        const loaded = (if (latest) registry.loadActive(allocator, self.tenant_id, name) else registry.loadVersion(allocator, self.tenant_id, name, invocation.version)) catch return .retryable;
        var version = loaded orelse return self.reject(event, name, if (latest) "the function no longer exists" else "the pinned function version does not exist");
        defer version.deinit(allocator);
        var manifest = functions.manifest.parse(allocator, version.manifest) catch return self.reject(event, name, "the stored manifest is invalid");
        defer manifest.deinit();
        const filename = std.fmt.allocPrint(allocator, "{s}.js", .{name}) catch return .retryable;
        defer allocator.free(filename);
        const fresh_trace = functions.trace.newTraceId();
        var capture = invocation_log.Capture.init(allocator, service.logSink(), time_mod.milliTimestamp);
        defer capture.deinit();
        var job = service.job(&version, &manifest, self, .{
            .invocation_id = event.event_id,
            .function_name = version.name,
            .version = version.version,
            .tenant = self.tenant_id,
            .trigger = invocation.trigger,
            .attempt = event.attempts + 1,
            // Events queued before traces existed start one here.
            .trace_id = invocation.trace.trace_id orelse &fresh_trace,
            .parent_id = invocation.trace.parent_id,
        }, invocation.event_json, filename, capture.sink());
        var outcome = service.pool.invokeBlocking(&job) catch |err| {
            logger_mod.warn("functions", "invocation_deferred", "the worker pool is busy; the invocation will be retried", .{ .tenant_id = self.tenant_id, .function = name, .invocation_id = event.event_id, .error_name = @errorName(err) });
            return .retryable;
        };
        defer outcome.deinit();
        // Events the function published are ready now; scan again at once.
        self.relay.wake();
        logOutcome(&job.request.context, &outcome, job.queue_ns, null);
        var host_buffer: [invocation_log.host_calls_bytes]u8 = undefined;
        const captured = invocation_log.capturedEvent(allocator, manifest.capture_events, invocation.event_json);
        defer if (captured) |bytes| allocator.free(bytes);
        self.pending.push(invocation_log.recordOf(&job.request.context, &outcome, job.queue_ns, &capture, time_mod.milliTimestamp(), &host_buffer, captured));
        const kind = outcome.failure orelse return .acknowledged;
        return if (kind.retryable()) .retryable else .permanent;
    }

    fn reject(self: *TenantRuntime, event: outbox.Event, name: []const u8, reason: []const u8) transport_mod.PublishResult {
        logger_mod.err("functions", "invocation_rejected", reason, .{ .tenant_id = self.tenant_id, .function = name, .invocation_id = event.event_id });
        return .permanent;
    }

    // --- workflow steps (relay thread; ADR-0016 Execution) ---------------------------

    /// One transition of a workflow run. A step for a run that has moved on
    /// or ended changes nothing. A task's function runs here, on the pool,
    /// before the transition commits: if the server stops in between, the
    /// step is delivered again and the function runs again (at least once).
    /// Start a run of the tenant's workflow `name` at its latest version,
    /// then prune runs that ended before the retention.
    fn beginRun(self: *TenantRuntime, name: []const u8, run_id: []const u8, input_json: []const u8, trace_id: []const u8, diagnostic: *workflow_definition.Diagnostic) !workflow_runs.Started {
        const service = self.service;
        var stored = (try workflows_repo.Repository.init(service.control).loadVersion(service.allocator, self.tenant_id, name, null)) orelse return error.WorkflowNotFound;
        defer stored.deinit(service.allocator);
        var parsed = try workflow_definition.parse(service.allocator, stored.definition, .{}, diagnostic);
        defer parsed.deinit();
        try service.checkTasksDeployed(self.tenant_id, parsed.tasks, diagnostic);
        const now_ms = time_mod.milliTimestamp();
        const started = try workflow_runs.start(self.db, .{
            .tenant_id = self.tenant_id,
            .run_id = run_id,
            .workflow = name,
            .version = stored.version,
            .start_state = parsed.root.states[parsed.root.start].name,
            .input = input_json,
            .trace_id = trace_id,
            .now_ms = now_ms,
        });
        switch (started) {
            .conflict => return error.RunIdConflict,
            .exists => {},
            .created => {
                logger_mod.info("workflows", "run_started", "workflow run started", .{ .tenant_id = self.tenant_id, .workflow = name, .version = stored.version, .run_id = run_id, .trace_id = trace_id });
                self.relay.wake();
                const pruned = workflow_runs.prune(self.db, now_ms - service.config.workflow_run_retention_ms, service.config.workflow_prune_batch) catch |err| blk: {
                    logger_mod.warn("workflows", "prune_failed", "ended workflow runs could not be pruned", .{ .tenant_id = self.tenant_id, .error_name = @errorName(err) });
                    break :blk 0;
                };
                if (pruned > 0) logger_mod.info("workflows", "runs_pruned", "ended workflow runs past their retention were deleted", .{ .tenant_id = self.tenant_id, .count = pruned });
            },
        }
        return started;
    }

    /// A run a function started (`tagline:workflow`): its start committed
    /// with the function's transaction; the run is created here, once.
    fn workflowStartEvent(self: *TenantRuntime, event: outbox.Event) transport_mod.PublishResult {
        var arena_state = std.heap.ArenaAllocator.init(self.service.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const name = event.destination[workflow_runs.destination_prefix.len..];
        const request = workflow_runs.parseStart(arena, event.payload) catch |err| {
            if (err == error.OutOfMemory) return .retryable;
            logger_mod.err("workflows", "start_rejected", "a workflow start event has an invalid payload", .{ .tenant_id = self.tenant_id, .event_id = event.event_id });
            return .permanent;
        };
        const input = std.json.Stringify.valueAlloc(arena, request.input, .{}) catch return .retryable;
        const generated = functions.trace.newTraceId();
        const trace_id = if (request.traceId) |id| (if (functions.trace.validTraceId(id)) id else &generated) else &generated;
        var diagnostic: workflow_definition.Diagnostic = .{};
        _ = self.beginRun(name, request.runId, input, trace_id, &diagnostic) catch |err| switch (err) {
            error.OutOfMemory => return .retryable,
            error.WorkflowNotFound, error.FunctionNotFound, error.RunIdConflict, error.InvalidDefinition => {
                // Nothing to retry: the start is dropped, and said so.
                logger_mod.warn("workflows", "start_dropped", "a workflow run started by a function could not start", .{
                    .tenant_id = self.tenant_id,
                    .workflow = name,
                    .run_id = request.runId,
                    .error_name = @errorName(err),
                    .detail = diagnostic.message(),
                });
                return .acknowledged;
            },
            else => {
                logger_mod.warn("workflows", "start_failed", "a workflow start failed; it will be retried", .{ .tenant_id = self.tenant_id, .run_id = request.runId, .error_name = @errorName(err) });
                return .retryable;
            },
        };
        return .acknowledged;
    }

    fn workflowStep(self: *TenantRuntime, event: outbox.Event) transport_mod.PublishResult {
        if (std.mem.eql(u8, event.event_type, functions.host.workflow_start_event_type)) return self.workflowStartEvent(event);
        var arena_state = std.heap.ArenaAllocator.init(self.service.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const step = workflow_runs.parseStep(arena, event.payload) catch |err| {
            if (err == error.OutOfMemory) return .retryable;
            logger_mod.err("workflows", "step_rejected", "a workflow step has an invalid payload", .{ .tenant_id = self.tenant_id, .event_id = event.event_id });
            return .permanent;
        };
        const run = (workflow_runs.get(self.db, arena, step.runId) catch return .retryable) orelse {
            logger_mod.warn("workflows", "step_unknown_run", "a workflow step names no run", .{ .tenant_id = self.tenant_id, .run_id = step.runId });
            return .acknowledged;
        };
        if (run.status != .running or run.transition != step.transition) return .acknowledged;
        const started_at_ms = time_mod.milliTimestamp();
        const step_result = self.applyState(arena, run, event) catch |err| {
            if (err != error.Retry) logger_mod.warn("workflows", "step_failed", "a workflow step failed; it will be retried", .{ .tenant_id = self.tenant_id, .run_id = run.run_id, .error_name = @errorName(err) });
            return .retryable;
        };
        const applied = switch (step_result) {
            .waiting => return .acknowledged,
            .fork => |input| {
                const forked = workflow_runs.fork(self.db, input) catch |err| {
                    logger_mod.warn("workflows", "fork_failed", "the branches of a parallel state could not be started; it will be retried", .{ .tenant_id = self.tenant_id, .run_id = run.run_id, .error_name = @errorName(err) });
                    return .retryable;
                };
                if (forked == .applied) self.relay.wake();
                return .acknowledged;
            },
            .applied => |applied| applied,
        };
        const committed = workflow_runs.commit(self.db, .{
            .tenant_id = self.tenant_id,
            .run_id = run.run_id,
            .workflow = run.workflow,
            .transition = run.transition,
            .state = applied.state,
            .state_type = applied.state_type,
            .attempt = run.attempt,
            .started_at_ms = started_at_ms,
            .now_ms = time_mod.milliTimestamp(),
            .outcome = applied.outcome,
            .failure = applied.failure,
            .parent = run.parent,
        }) catch |err| {
            logger_mod.warn("workflows", "step_commit_failed", "a workflow transition could not be committed; it will be retried", .{ .tenant_id = self.tenant_id, .run_id = run.run_id, .error_name = @errorName(err) });
            return .retryable;
        };
        if (committed == .stale) return .acknowledged;
        switch (applied.outcome) {
            .next => |next| {
                if (applied.failure) |failure| logger_mod.info("workflows", if (next.attempt > 1) "state_retried" else "state_caught", if (next.attempt > 1) "a workflow state failed and will be retried" else "a workflow state failed and the error was caught", .{
                    .tenant_id = self.tenant_id,
                    .run_id = run.run_id,
                    .state = applied.state,
                    .@"error" = failure.@"error",
                    .next_state = next.state,
                    .delay_ms = next.delay_ms,
                });
                // A step queued for later is found by the relay's scan.
                if (next.delay_ms == 0) self.relay.wake();
            },
            // A branch's end may have queued its parent's join.
            .succeeded => if (run.parent != null) self.relay.wake() else logger_mod.info("workflows", "run_succeeded", "workflow run succeeded", .{ .tenant_id = self.tenant_id, .workflow = run.workflow, .run_id = run.run_id, .transitions = run.transition }),
            .failed => |failed| if (run.parent != null) self.relay.wake() else logger_mod.warn("workflows", "run_failed", "workflow run failed", .{ .tenant_id = self.tenant_id, .workflow = run.workflow, .run_id = run.run_id, .state = applied.state, .@"error" = failed.@"error" }),
        }
        return .acknowledged;
    }

    const Applied = struct {
        state: []const u8,
        state_type: []const u8,
        outcome: workflow_engine.Outcome,
        /// A failure retried or caught: recorded, and the run goes on.
        failure: ?workflow_engine.Failure = null,
    };

    const StepResult = union(enum) {
        applied: Applied,
        /// A `parallel` state starts its branches.
        fork: workflow_runs.ForkInput,
        /// The run waits for its branches; nothing to do.
        waiting,
    };

    /// Run the run's current state. `error.Retry` leaves the run as it is,
    /// for the step to be delivered again.
    fn applyState(self: *TenantRuntime, arena: std.mem.Allocator, run: workflow_runs.Run, event: outbox.Event) !StepResult {
        const limits: workflow_engine.Limits = .{};
        const state_name = run.state orelse return error.InvalidRun;
        const stored = (workflows_repo.Repository.init(self.service.control).loadVersion(arena, self.tenant_id, run.workflow, run.version) catch return error.Retry) orelse
            return failedState(arena, state_name, "unknown", workflow_engine.codes.invalid_definition, "the workflow version of the run no longer exists", .{});
        var diagnostic: workflow_definition.Diagnostic = .{};
        // Parsed in the step's arena: the outcome points into it.
        const parsed = workflow_definition.parse(arena, stored.definition, .{}, &diagnostic) catch |err| {
            if (err == error.OutOfMemory) return err;
            return failedState(arena, state_name, "unknown", workflow_engine.codes.invalid_definition, "{s}", .{diagnostic.message()});
        };
        const machine = workflow_engine.machineAt(parsed.root, run.branch_path) orelse
            return failedState(arena, state_name, "unknown", workflow_engine.codes.invalid_definition, "the definition has no branch \"{s}\"", .{run.branch_path});
        const index = machine.index(state_name) orelse
            return failedState(arena, state_name, "unknown", workflow_engine.codes.invalid_definition, "the definition has no state \"{s}\"", .{state_name});
        const state_type = @tagName(machine.states[index].kind);
        if (try workflow_engine.checkLimits(arena, run.transition, run.started_at_ms, time_mod.milliTimestamp(), limits)) |over|
            return .{ .applied = .{ .state = state_name, .state_type = state_type, .outcome = over } };
        const data = std.json.parseFromSliceLeaky(std.json.Value, arena, run.data, .{}) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return failedState(arena, state_name, state_type, "internal", "the run's data is not valid JSON", .{});
        };
        // At a `parallel` state whose branches have been started: the join.
        if (run.branches_pending) |pending| {
            if (pending > 0) return .waiting;
            const resolved = if (run.branch_failure) |failure|
                try workflow_engine.recover(arena, machine, index, data, run.attempt, failure, limits)
            else if (try workflow_runs.branchOutputs(self.db, arena, run.run_id, run.transition - 1, machine.states[index].kind.parallel.branches.len)) |outputs|
                workflow_engine.Resolved{ .outcome = try workflow_engine.afterParallel(arena, machine, index, data, outputs, limits) }
            else
                workflow_engine.Resolved{ .outcome = (try failedState(arena, state_name, state_type, "internal", "the output of a branch is missing", .{})).applied.outcome };
            return .{ .applied = .{ .state = state_name, .state_type = state_type, .outcome = resolved.outcome, .failure = resolved.failure } };
        }
        const resolved: workflow_engine.Resolved = switch (try workflow_engine.plan(arena, machine, index, data, run.attempt, time_mod.milliTimestamp(), limits)) {
            .outcome => |outcome| .{ .outcome = outcome },
            .fork => |fork| {
                const parallel = machine.states[index].kind.parallel;
                const branches = try arena.alloc(workflow_runs.Branch, parallel.branches.len);
                for (parallel.branches, branches, 0..) |branch, *out, i| {
                    const id = functions.trace.newTraceId();
                    out.* = .{
                        .run_id = try arena.dupe(u8, &id),
                        .branch_index = @intCast(i),
                        .branch_path = try workflow_engine.branchPath(arena, run.branch_path, state_name, i),
                        .start_state = branch.states[branch.start].name,
                    };
                }
                return .{ .fork = .{
                    .tenant_id = self.tenant_id,
                    .run_id = run.run_id,
                    .workflow = run.workflow,
                    .version = run.version,
                    .transition = run.transition,
                    .input = fork.input,
                    .trace_id = run.trace_id,
                    .branches = branches,
                    .now_ms = time_mod.milliTimestamp(),
                } };
            },
            .invoke => |call| switch (try self.invokeTask(arena, run, state_name, call.function, call.input, event)) {
                .returned => |result| .{ .outcome = try workflow_engine.afterTask(arena, machine, index, data, result, limits) },
                // The state's retry and catch rules (ADR-0016 Execution).
                .failed => |failed| try workflow_engine.recover(arena, machine, index, data, run.attempt, .{ .@"error" = failed.code, .cause = failed.cause }, limits),
            },
        };
        return .{ .applied = .{ .state = state_name, .state_type = state_type, .outcome = resolved.outcome, .failure = resolved.failure } };
    }

    fn failedState(arena: std.mem.Allocator, state: []const u8, state_type: []const u8, code: []const u8, comptime format: []const u8, args: anytype) !StepResult {
        return .{ .applied = .{ .state = state, .state_type = state_type, .outcome = .{ .failed = .{ .@"error" = code, .cause = try std.fmt.allocPrint(arena, format, args) } } } };
    }

    const TaskResult = union(enum) {
        /// The function's return value, as JSON.
        returned: []const u8,
        failed: struct { code: []const u8, cause: ?[]const u8 },
    };

    /// Invoke a task's function (its active version) on the pool, as
    /// `deliver` does, with trigger `workflow` on the run's trace.
    fn invokeTask(self: *TenantRuntime, arena: std.mem.Allocator, run: workflow_runs.Run, state_name: []const u8, function_name: []const u8, input_json: []const u8, event: outbox.Event) !TaskResult {
        const service = self.service;
        const allocator = service.allocator;
        const registry = functions_repo.Repository.init(service.control);
        var version = (registry.loadActive(allocator, self.tenant_id, function_name) catch return error.Retry) orelse
            return .{ .failed = .{ .code = workflow_engine.codes.function_not_found, .cause = try std.fmt.allocPrint(arena, "function \"{s}\" is not deployed", .{function_name}) } };
        defer version.deinit(allocator);
        var manifest = functions.manifest.parse(allocator, version.manifest) catch |err| {
            if (err == error.OutOfMemory) return err;
            return .{ .failed = .{ .code = "internal", .cause = try std.fmt.allocPrint(arena, "the stored manifest of function \"{s}\" is invalid", .{function_name}) } };
        };
        defer manifest.deinit();
        const filename = try std.fmt.allocPrint(arena, "{s}.js", .{function_name});
        const workflow_json = try std.json.Stringify.valueAlloc(arena, .{ .name = run.workflow, .runId = run.run_id, .state = state_name, .attempt = run.attempt }, .{});
        var capture = invocation_log.Capture.init(allocator, service.logSink(), time_mod.milliTimestamp);
        defer capture.deinit();
        var job = service.job(&version, &manifest, self, .{
            .invocation_id = event.event_id,
            .function_name = version.name,
            .version = version.version,
            .tenant = self.tenant_id,
            .trigger = workflow_trigger,
            .attempt = event.attempts + 1,
            .trace_id = run.trace_id,
            .workflow_json = workflow_json,
        }, input_json, filename, capture.sink());
        var outcome = service.pool.invokeBlocking(&job) catch |err| {
            logger_mod.warn("workflows", "task_deferred", "the worker pool is busy; the workflow step will be retried", .{ .tenant_id = self.tenant_id, .function = function_name, .run_id = run.run_id, .error_name = @errorName(err) });
            return error.Retry;
        };
        defer outcome.deinit();
        // Events the function published are ready now.
        self.relay.wake();
        logOutcome(&job.request.context, &outcome, job.queue_ns, null);
        var host_buffer: [invocation_log.host_calls_bytes]u8 = undefined;
        const captured = invocation_log.capturedEvent(allocator, manifest.capture_events, input_json);
        defer if (captured) |bytes| allocator.free(bytes);
        self.pending.push(invocation_log.recordOf(&job.request.context, &outcome, job.queue_ns, &capture, time_mod.milliTimestamp(), &host_buffer, captured));
        const kind = outcome.failure orelse return .{ .returned = try arena.dupe(u8, outcome.body) };
        // Dropped at shutdown: run it again after the restart.
        if (kind == .cancelled) return error.Retry;
        return .{ .failed = .{
            .code = try arena.dupe(u8, try workflow_engine.failureCode(arena, outcome.error_code, @tagName(kind))),
            .cause = try arena.dupe(u8, workflow_engine.causeOf(outcome.body)),
        } };
    }
};

/// What a debug run runs (ADR-0013 Debug runs): a function, or the
/// function of a worker; with an event, the captured event of an
/// invocation, or for a cron worker the event of its next firing.
pub const DebugTarget = struct {
    function: ?[]const u8 = null,
    worker: ?[]const u8 = null,
    /// The version to run; the invocation's, or the active one, when null.
    version: ?i64 = null,
    event_json: ?[]const u8 = null,
    invocation_id: ?[]const u8 = null,
    /// What the debugger is told the function's script is called: the
    /// client's own copy, such as `file:///home/me/app/todo.js`, so its
    /// breakpoints apply there.
    source_url: ?[]const u8 = null,
};

/// One debug run on its own thread. Its writes go to a snapshot of the
/// tenant database; its record has trigger `debug`.
pub const DebugRun = struct {
    service: *Service,
    tenant: *TenantRuntime,
    client: functions.debug.Channel = undefined,
    /// Called on the run's thread once the run has ended.
    on_end: ?Notify = null,
    /// Owns the resolved names and event.
    arena: std.heap.ArenaAllocator,
    version: ?functions_repo.Version = null,
    manifest: ?Manifest = null,
    event_json: []const u8 = "null",
    filename: []const u8 = "",
    source_url: ?[]const u8 = null,
    invocation_id: [38]u8 = undefined,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    failure: ?functions.FailureKind = null,

    pub const Notify = struct {
        context: *anyopaque,
        ended: *const fn (context: *anyopaque) void,
    };

    /// Run under the debugger client on `client`, on a thread of its own.
    /// The caller keeps `client` usable until it calls `join`. `on_end`
    /// is called on that thread when the run has ended; `join` then does
    /// not wait long.
    pub fn start(self: *DebugRun, client: functions.debug.Channel, on_end: ?Notify) !void {
        self.client = client;
        self.on_end = on_end;
        self.thread = try std.Thread.spawn(.{ .stack_size = 16 * 1024 * 1024 }, DebugRun.main, .{self});
    }

    /// Free a run that was prepared and never started.
    pub fn discard(self: *DebugRun) void {
        const allocator = self.service.allocator;
        self.release();
        allocator.destroy(self);
    }

    /// The run's invocation ID, as its record has it.
    pub fn invocationId(self: *const DebugRun) []const u8 {
        return &self.invocation_id;
    }

    /// Whether the run has ended; `join` then does not wait.
    pub fn finished(self: *const DebugRun) bool {
        return self.done.load(.acquire);
    }

    /// Wait for the run to end and free it. Returns how it failed, or null.
    pub fn join(self: *DebugRun) ?functions.FailureKind {
        self.thread.join();
        const failure = self.failure;
        const allocator = self.service.allocator;
        self.release();
        allocator.destroy(self);
        return failure;
    }

    fn release(self: *DebugRun) void {
        const allocator = self.service.allocator;
        if (self.manifest) |*manifest| manifest.deinit();
        if (self.version) |*version| version.deinit(allocator);
        self.arena.deinit();
    }

    fn resolve(self: *DebugRun, target: DebugTarget) !void {
        const service = self.service;
        const a = self.arena.allocator();
        var function = target.function;
        var version = target.version;
        var event = target.event_json;
        if (target.invocation_id) |id| {
            self.tenant.flushRecords(time_mod.milliTimestamp());
            const record = (try invocations_repo.Repository.init(self.tenant.db).get(a, id)) orelse return error.InvocationNotFound;
            if (function == null and target.worker == null) function = record.function;
            if (version == null) version = record.version;
            if (event == null) event = record.event orelse return error.EventNotCaptured;
        }
        if (target.worker) |worker_name| {
            const worker = (try workers_repo.Repository.init(service.control).get(a, self.tenant.tenant_id, worker_name)) orelse return error.WorkerNotFound;
            const spec = functions.worker.parse(a, worker.spec) catch return error.WorkerNotFound;
            function = spec.function;
            if (event == null) event = switch (spec.source) {
                .cron => |cron| try cronEvent(a, worker_name, cron),
                else => return error.NoEvent,
            };
        }
        const name = function orelse return error.NoDebugTarget;
        if (!functions.manifest.validName(name)) return error.InvalidName;
        // The run outlives the request that named the event.
        self.event_json = if (event) |bytes| try a.dupe(u8, bytes) else "null";
        if (target.source_url) |url| self.source_url = try a.dupe(u8, url);

        const registry = functions_repo.Repository.init(service.control);
        const loaded = if (version) |number|
            try registry.loadVersion(service.allocator, self.tenant.tenant_id, name, number)
        else
            try registry.loadActive(service.allocator, self.tenant.tenant_id, name);
        self.version = loaded orelse return error.FunctionNotFound;
        self.manifest = try functions.manifest.parse(service.allocator, self.version.?.manifest);
        self.filename = try std.fmt.allocPrint(a, "{s}.js", .{name});
        var random: [16]u8 = undefined;
        std.c.arc4random_buf(&random, random.len);
        _ = std.fmt.bufPrint(&self.invocation_id, "debug:{s}", .{std.fmt.bytesToHex(random, .lower)}) catch unreachable;
    }

    /// The batch a cron worker would send for its next firing.
    fn cronEvent(a: std.mem.Allocator, worker_name: []const u8, cron: functions.worker.Cron) ![]const u8 {
        const now = time_mod.milliTimestamp();
        var out: std.Io.Writer.Allocating = .init(a);
        try out.writer.writeAll("{\"worker\":");
        try std.json.Stringify.value(worker_name, .{}, &out.writer);
        try out.writer.writeAll(",\"messages\":[");
        try runner_mod.encodeMessage(&out.writer, .{ .topic = cron.schedule, .payload = "", .scheduled_at_ms = cron.parsed.next(now) orelse now }, now);
        try out.writer.writeAll("]}");
        return out.written();
    }

    fn main(self: *DebugRun) void {
        defer {
            // Read before `done`: once it is set, the run may be freed.
            const on_end = self.on_end;
            self.done.store(true, .release);
            if (on_end) |notify| notify.ended(notify.context);
        }
        const service = self.service;
        const allocator = service.allocator;
        const version = &self.version.?;
        const manifest = &self.manifest.?;
        const trace_id = functions.trace.newTraceId();
        var capture = invocation_log.Capture.init(allocator, service.logSink(), time_mod.milliTimestamp);
        defer capture.deinit();
        const job = service.job(version, manifest, self.tenant, .{
            .invocation_id = &self.invocation_id,
            .function_name = version.name,
            .version = version.version,
            .tenant = self.tenant.tenant_id,
            .trigger = "debug",
            .trace_id = &trace_id,
        }, self.event_json, self.filename, capture.sink());
        var outcome = functions.debug.run.run(allocator, self.client, job.request, .{
            .isolation = service.config.isolation,
            .sandbox = service.config.sandbox,
            .database_path = self.tenant.database_path,
            .snapshot_limit_bytes = service.config.debug_snapshot_limit_bytes,
            .source_url = self.source_url,
        });
        defer outcome.deinit();
        self.failure = outcome.failure;
        logOutcome(&job.request.context, &outcome, 0, null);
        var host_buffer: [invocation_log.host_calls_bytes]u8 = undefined;
        const captured = invocation_log.capturedEvent(allocator, manifest.capture_events, self.event_json);
        defer if (captured) |bytes| allocator.free(bytes);
        self.tenant.pending.push(invocation_log.recordOf(&job.request.context, &outcome, 0, &capture, time_mod.milliTimestamp(), &host_buffer, captured));
    }
};

fn logOutcome(context: *const functions.runtime.Context, outcome: *const functions.Outcome, queue_ns: u64, request_id: ?[]const u8) void {
    const fields = .{
        .tenant_id = context.tenant,
        .function = context.function_name,
        .invocation_id = context.invocation_id,
        .trigger = context.trigger,
        .trace_id = context.trace_id,
        .parent_id = context.parent_id,
        .request_id = request_id,
        .duration_ms = outcome.duration_ns / std.time.ns_per_ms,
        .queue_ms = queue_ns / std.time.ns_per_ms,
        .host_calls = outcome.host_calls.totalCalls(),
        .host_ms = outcome.host_calls.totalNs() / std.time.ns_per_ms,
        .result = if (outcome.failure) |kind| @tagName(kind) else "ok",
    };
    if (outcome.failure) |_| {
        const parts = functions.runtime.splitError(outcome.body);
        logger_mod.warn("functions", "invocation_failed", outcome.body, .{
            .tenant_id = fields.tenant_id,
            .function = fields.function,
            .invocation_id = fields.invocation_id,
            .trigger = fields.trigger,
            .trace_id = fields.trace_id,
            .parent_id = fields.parent_id,
            .request_id = fields.request_id,
            .duration_ms = fields.duration_ms,
            .queue_ms = fields.queue_ms,
            .host_calls = fields.host_calls,
            .host_ms = fields.host_ms,
            .result = fields.result,
            .error_name = parts.name,
        });
    } else {
        logger_mod.info("functions", "invocation_completed", "function invocation completed", fields);
    }
}

fn randomId(out: *[32]u8) void {
    var bytes: [16]u8 = undefined;
    std.c.arc4random_buf(&bytes, bytes.len);
    out.* = std.fmt.bytesToHex(bytes, .lower);
}

/// An HTTP invocation from submit until its response is sent.
pub const HttpInvocation = struct {
    service: *Service,
    version: functions_repo.Version,
    manifest: Manifest,
    job: functions.Job,
    /// The function's HTTP trigger, set by `prepareHttp`.
    trigger: functions.manifest.HttpTrigger = .{},
    invocation_id: [32]u8 = undefined,
    event_json: []u8 = &.{},
    filename: []u8 = &.{},
    identity: ?[]u8 = null,
    request_id: ?[]u8 = null,
    trace_id: [32]u8 = undefined,
    /// The invocation's log lines, for its record.
    capture: invocation_log.Capture,
    /// Where the response goes; null if the handler could not defer.
    deferred: ?*deferred_mod.Deferred = null,
    next: ?*HttpInvocation = null,

    /// Worker thread: queue for the loop thread.
    fn complete(job: *functions.Job) void {
        const self: *HttpInvocation = @ptrCast(@alignCast(job.user_data.?));
        const service = self.service;
        service.mutex.lockUncancelable(service.io());
        self.next = service.finished;
        service.finished = self;
        service.mutex.unlock(service.io());
        if (service.async_handle) |handle| handle.send() catch {};
    }

    /// Loop thread: write the response and free the invocation.
    fn respond(self: *HttpInvocation) void {
        var outcome = self.job.outcome.?;
        defer outcome.deinit();
        logOutcome(&self.job.request.context, &outcome, self.job.queue_ns, self.request_id);
        if (self.service.tenants.get(self.version.tenant_id)) |tenant| {
            var host_buffer: [invocation_log.host_calls_bytes]u8 = undefined;
            const captured = invocation_log.capturedEvent(self.service.allocator, self.manifest.capture_events, self.event_json);
            defer if (captured) |bytes| self.service.allocator.free(bytes);
            tenant.pending.push(invocation_log.recordOf(&self.job.request.context, &outcome, self.job.queue_ns, &self.capture, time_mod.milliTimestamp(), &host_buffer, captured));
            // Deliver what the function published without waiting for a scan.
            tenant.relay.wake();
        }
        if (self.deferred) |deferred| {
            const res = deferred.response();
            // Public callers get no error details (ADR-0012 Errors).
            const detail = self.trigger.auth == .admin;
            writeResponse(res, &outcome, &self.invocation_id, detail) catch res.setText(.internal_server_error, "internal server error\n");
            const traceparent = functions.trace.formatTraceparent(&self.trace_id, &self.invocation_id);
            res.setOwnedHeader("traceparent", &traceparent) catch {};
            deferred.finish();
        }
        self.release();
    }

    fn release(self: *HttpInvocation) void {
        const allocator = self.service.allocator;
        self.version.deinit(allocator);
        self.manifest.deinit();
        allocator.free(self.event_json);
        allocator.free(self.filename);
        if (self.identity) |value| allocator.free(value);
        if (self.request_id) |value| allocator.free(value);
        self.capture.deinit();
        allocator.destroy(self);
    }
};

/// The message a caller without error details gets for a failure: fixed
/// text per kind, never the function's own error.
pub fn publicFailureMessage(kind: functions.FailureKind) []const u8 {
    return switch (kind) {
        .invalid_input => "the request is not a valid event",
        .load_failed => "the function could not be loaded",
        .exception => "the function failed",
        .timeout => "the function timed out",
        .cpu_time => "the function used too much CPU time",
        .out_of_memory => "the function ran out of memory",
        .never_settled => "the function did not finish",
        .invalid_result => "the function returned an invalid result",
        .cancelled => "the function was cancelled; try again",
        .internal => "internal error",
    };
}

/// Map an outcome to an HTTP response. A result object with a numeric
/// `statusCode` sets the status, `headers`, `cookies` (each a `Set-Cookie`
/// value) and `body` (strings as text, other values as JSON, base64 decoded
/// when `isBase64Encoded`); any other result is sent as JSON with 200.
///
/// A failure answers `{error, message, invocationId}`. `detail` decides the
/// message: the function's own error text for callers who may see it (an
/// admin-authenticated trigger), otherwise `publicFailureMessage`.
pub fn writeResponse(res: *response_mod.Response, outcome: *const functions.Outcome, invocation_id: []const u8, detail: bool) !void {
    try res.setOwnedHeader("X-Invocation-Id", invocation_id);
    if (outcome.failure) |kind| {
        const status: response_mod.Status = switch (kind) {
            .invalid_input => .bad_request,
            .timeout => .gateway_timeout,
            .cancelled => .service_unavailable,
            else => .internal_server_error,
        };
        const message = if (detail) outcome.body else publicFailureMessage(kind);
        return res.setJsonStatus(status, .{ .@"error" = @tagName(kind), .message = message, .invocationId = invocation_id });
    }
    var arena = std.heap.ArenaAllocator.init(res.allocator);
    defer arena.deinit();
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), outcome.body, .{}) catch {
        res.setOwnedBody(.ok, "application/json", try res.allocator.dupe(u8, outcome.body));
        return;
    };
    const object = switch (value) {
        .object => |object| object,
        else => return res.setOwnedBody(.ok, "application/json", try res.allocator.dupe(u8, outcome.body)),
    };
    const status_value = object.get("statusCode") orelse return res.setOwnedBody(.ok, "application/json", try res.allocator.dupe(u8, outcome.body));
    const code: u16 = switch (status_value) {
        .integer => |number| if (number >= 200 and number <= 599) @intCast(number) else return error.InvalidStatusCode,
        else => return res.setJsonStatus(.internal_server_error, .{ .@"error" = "invalid_result", .message = "statusCode must be an integer" }),
    };
    var content_type: ?[]const u8 = null;
    if (object.get("headers")) |headers| switch (headers) {
        .object => |map| {
            var it = map.iterator();
            while (it.next()) |entry| {
                const header_value = switch (entry.value_ptr.*) {
                    .string => |text| text,
                    else => continue,
                };
                if (!allowedHeader(entry.key_ptr.*, header_value)) continue;
                if (std.ascii.eqlIgnoreCase(entry.key_ptr.*, "content-type")) {
                    content_type = header_value;
                    continue;
                }
                try res.setOwnedHeader(entry.key_ptr.*, header_value);
            }
        },
        else => {},
    };
    if (object.get("cookies")) |cookies| switch (cookies) {
        .array => |items| for (items.items[0..@min(items.items.len, max_response_cookies)]) |item| switch (item) {
            .string => |cookie| if (allowedCookie(cookie)) try res.addOwnedHeader("Set-Cookie", cookie),
            else => {},
        },
        else => {},
    };
    const status: response_mod.Status = @fromBackingInt(code);
    const body = object.get("body") orelse std.json.Value.null;
    switch (body) {
        .null => res.setOwnedBody(status, try ownedContentType(res, content_type orelse "text/plain; charset=utf-8"), try res.allocator.alloc(u8, 0)),
        .string => |text| if (isBase64Encoded(object)) {
            const decoder = std.base64.standard.Decoder;
            const size = decoder.calcSizeForSlice(text) catch return res.setJsonStatus(.internal_server_error, .{ .@"error" = "invalid_result", .message = "body is not valid base64" });
            const owned_type = try ownedContentType(res, content_type orelse "application/octet-stream");
            const bytes = try res.allocator.alloc(u8, size);
            decoder.decode(bytes, text) catch {
                res.allocator.free(bytes);
                return res.setJsonStatus(.internal_server_error, .{ .@"error" = "invalid_result", .message = "body is not valid base64" });
            };
            res.setOwnedBody(status, owned_type, bytes);
        } else res.setOwnedBody(status, try ownedContentType(res, content_type orelse "text/plain; charset=utf-8"), try res.allocator.dupe(u8, text)),
        else => {
            const json = try std.json.Stringify.valueAlloc(res.allocator, body, .{});
            errdefer res.allocator.free(json);
            res.setOwnedBody(status, try ownedContentType(res, content_type orelse "application/json"), json);
        },
    }
}

const max_response_cookies = 32;

/// A `Set-Cookie` value: at most 4 KiB, without control characters.
fn allowedCookie(value: []const u8) bool {
    if (value.len == 0 or value.len > 4096) return false;
    for (value) |byte| if (byte < ' ' or byte == 0x7f) return false;
    return true;
}

fn isBase64Encoded(object: std.json.ObjectMap) bool {
    const value = object.get("isBase64Encoded") orelse return false;
    return value == .bool and value.bool;
}

fn ownedContentType(res: *response_mod.Response, value: []const u8) ![]const u8 {
    const owned = try res.allocator.dupe(u8, value);
    errdefer res.allocator.free(owned);
    try res.owned_header_values.append(res.allocator, owned);
    return owned;
}

/// Header names a function may set: tokens other than framing and
/// connection headers; values without control characters.
fn allowedHeader(name: []const u8, value: []const u8) bool {
    if (name.len == 0 or name.len > 64 or value.len > 1024) return false;
    for (name) |byte| if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') return false;
    for (value) |byte| if (byte < ' ' or byte == 0x7f) return false;
    const forbidden = [_][]const u8{ "content-length", "transfer-encoding", "connection", "keep-alive", "upgrade", "x-invocation-id" };
    for (forbidden) |item| if (std.ascii.eqlIgnoreCase(name, item)) return false;
    return true;
}
