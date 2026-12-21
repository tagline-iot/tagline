//! Compose Station callbacks with deduplicated uplink ingress and Store jobs.

const std = @import("std");
const Allocator = std.mem.Allocator;
const core = @import("../../../lib/async/async_core.zig");
const Store = @import("../store.zig");
const Server = @import("../station_server.zig");
const IngressMod = @import("uplink_ingress.zig");
const StationIngress = @import("station_ingress.zig");
const Admission = @import("station_admission.zig");
const StoreAdmission = @import("../station_admission.zig");

pub const Config = struct {
    max_pending_uplinks: usize,
    dedup_window_ns: i64 = 200_000_000,
    metadata: IngressMod.MetadataProvider,
    completion: IngressMod.Completion,
    dropped: ?StationIngress.Dropped = null,
};

/// Event-loop lifecycle bridge. Initialize it before StationServer with the
/// result of `callbacks`; drive its timer through the supplied clock. The
/// Store service must remain active until pending ingress and writer jobs
/// have drained. Keep this value at a stable address after `init`, because
/// timer and Station callback contexts point back to it.
pub const Runtime = struct {
    gpa: Allocator,
    clock: core.Clock,
    wall_now: *const fn () f64,
    ingress: IngressMod.Ingress,
    adapter: StationIngress.Adapter,
    forwarded: Server.Service.Callbacks,
    admission: Admission.Adapter,
    store_path: []u8,
    timer: core.Clock.Timer = .{ .task = .{ .run = onTimer } },
    stopped: bool = false,

    pub const Error = IngressMod.Ingress.Error;

    pub fn init(
        self: *Runtime,
        gpa: Allocator,
        clock: core.Clock,
        wall_now: *const fn () f64,
        store: *Store.Service.Service,
        upstream: Server.Service.Callbacks,
        config: Config,
        store_path: []const u8,
    ) Error!void {
        var ingress = try IngressMod.Ingress.create(gpa, store, config.max_pending_uplinks, config.dedup_window_ns, config.metadata);
        errdefer ingress.deinit();
        const path = try gpa.dupe(u8, store_path);
        errdefer gpa.free(path);
        self.* = .{
            .gpa = gpa,
            .clock = clock,
            .wall_now = wall_now,
            .ingress = ingress,
            .adapter = undefined,
            .forwarded = upstream,
            .admission = .{ .gpa = gpa, .store_path = path },
            .store_path = path,
        };
        self.adapter = .{
            .gpa = gpa,
            .ingress = &self.ingress,
            .now = .{ .context = self, .call = nowNs },
            .completion = config.completion,
            .dropped = config.dropped,
        };
    }

    /// Call before deinit when accepting uplinks has stopped. Pending
    /// aggregates are submitted to Store; keep callback contexts alive until
    /// their writer completions have run.
    pub fn flushAll(self: *Runtime) void {
        if (self.stopped) return;
        self.stopped = true;
        self.clock.cancel(&self.timer);
        self.ingress.flushAll(self.adapter.completion);
    }

    /// Release pending dedup state after `flushAll` and after the caller has
    /// drained Store completions. Active aggregates are freed if the caller
    /// stops without flushing.
    pub fn deinit(self: *Runtime) void {
        self.clock.cancel(&self.timer);
        self.ingress.deinit();
        self.gpa.free(self.store_path);
        self.* = undefined;
    }

    /// Wrap Station callbacks, installing the ingress adapter while
    /// preserving all existing application callbacks.
    pub fn callbacks(self: *Runtime) Server.Service.Callbacks {
        var result = self.forwarded;
        result.context = self;
        result.authenticate = authenticate;
        result.router_config = routerConfig;
        result.submit_uplink = submitUplink;
        result.router_config_async = self.admission.callbacks();
        result.on_message = onMessage;
        result.on_outcome = onOutcome;
        if (result.on_confirmed_async != null) result.on_confirmed_async = onConfirmedAsync;
        result.on_close = onClose;
        return result;
    }

    /// UDP and Station share the deduplication timer. Every observation must
    /// keep the timer armed even when no further packets arrive.
    pub fn ingest(self: *Runtime, uplink: @import("../../../lib/lorawan/gateway_core.zig").Uplink, received_mono_ns: i64) IngressMod.Ingested {
        const result = self.ingress.ingest(uplink, received_mono_ns, self.adapter.completion);
        self.armTimer();
        return result;
    }

    /// Earliest aggregate deadline; useful to expose to diagnostics.
    pub fn nextDeadlineNs(self: *const Runtime) ?i64 {
        return self.ingress.nextDeadlineNs();
    }

    fn nowNs(context: *anyopaque) i64 {
        const self: *Runtime = @ptrCast(@alignCast(context));
        return @intCast(self.clock.now());
    }

    fn armTimer(self: *Runtime) void {
        if (self.stopped) return;
        self.clock.cancel(&self.timer);
        if (self.ingress.nextDeadlineNs()) |deadline| {
            self.clock.sleepUntil(&self.timer, @intCast(@max(deadline, 0)));
        }
    }

    fn onTimer(task: *core.Task) void {
        const timer: *core.Clock.Timer = @fieldParentPtr("task", task);
        const self: *Runtime = @fieldParentPtr("timer", timer);
        if (self.stopped) return;
        self.ingress.expire(@intCast(self.clock.now()), self.adapter.completion);
        self.armTimer();
    }

    fn fromContext(context: *anyopaque) *Runtime {
        return @ptrCast(@alignCast(context));
    }

    fn authenticate(context: *anyopaque, bearer: []const u8) ?u64 {
        const self = fromContext(context);
        return self.forwarded.authenticate(self.forwarded.context, bearer);
    }

    fn routerConfig(context: *anyopaque, router: u64) ?Server.Service.RouterSetup {
        const self = fromContext(context);
        if (!StoreAdmission.knownRouter(self.gpa, self.store_path, router)) return null;
        return .{ .config = .{ .json = "" }, .data_rates = &.{} };
    }

    fn submitUplink(context: *anyopaque, submission: *Server.Service.Submission) void {
        const self = fromContext(context);
        if (self.stopped) {
            submission.done();
            return;
        }
        StationIngress.submitUplink(@ptrCast(&self.adapter), submission);
        self.armTimer();
    }

    fn onMessage(context: *anyopaque, router: u64, message: @import("../../../lib/lorawan/basic_station.zig").Incoming) void {
        const self = fromContext(context);
        self.forwarded.on_message(self.forwarded.message_context orelse self.forwarded.context, router, message);
    }

    fn onConfirmedAsync(context: *anyopaque, router: u64, diid: i64, outcome: Server.Outcome, complete: Server.Service.Confirm) void {
        const self = fromContext(context);
        self.forwarded.on_confirmed_async.?(self.forwarded.outcome_context orelse self.forwarded.context, router, diid, outcome, complete);
    }

    fn onOutcome(context: *anyopaque, router: u64, diid: i64, outcome: Server.Outcome) void {
        const self = fromContext(context);
        self.forwarded.on_outcome(self.forwarded.outcome_context orelse self.forwarded.context, router, diid, outcome);
    }

    fn onClose(context: *anyopaque, router: ?u64, reason: Server.Termination) void {
        const self = fromContext(context);
        self.forwarded.on_close(self.forwarded.context, router, reason);
    }
};

// PORT STATUS
// source: LNS runtime lifecycle in lib/lns_runtime/lns_runtime.ml
// status: Station callback composition, monotonic dedup expiry and Store
//         ingress lifecycle ported; application-specific providers remain injected.
