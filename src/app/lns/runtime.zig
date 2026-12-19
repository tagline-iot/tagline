//! LNS runtime constructor for Store, Station and the uplink ingress path.

const std = @import("std");
const Allocator = std.mem.Allocator;
const uv = @import("../../lib/uv.zig");
const Store = @import("store.zig");
const Station = @import("station_server.zig");
const StationRuntime = @import("runtime/station_runtime.zig");
const StationListener = @import("station_listener.zig");

pub const Config = struct {
    store: Store.Service.Config,
    station: Station.Service.Config,
    station_options: Station.Service.Options,
    ingress: StationRuntime.Config,
};

/// Owns the Store worker service, Station listener and the callback/timer
/// bridge that feeds authenticated uplinks into Store. Construct this value
/// once and keep it at the returned stable address.
pub const Runtime = struct {
    gpa: Allocator,
    store: *Store.Service.Service,
    station: Station.Service,
    uplink: StationRuntime.Runtime,
    stopped: bool = false,

    pub const CreateError = Allocator.Error || error{
        InvalidArgument,
        StoreUnavailable,
        Uv,
    };

    /// Start Store, then create the Station listener with the uplink bridge
    /// installed. `upstream` supplies authentication, router configuration,
    /// message, downlink outcome and close handling. `station_options.clock`
    /// drives both Station and dedup deadlines.
    pub fn create(
        gpa: Allocator,
        loop: uv.Loop,
        config: Config,
        upstream: Station.Service.Callbacks,
    ) CreateError!*Runtime {
        const self = try gpa.create(Runtime);
        errdefer gpa.destroy(self);
        const store_service = Store.Service.Service.start(gpa, loop, config.store) catch |err| return switch (err) {
            error.InvalidArgument => error.InvalidArgument,
            error.OutOfMemory => error.OutOfMemory,
            else => error.StoreUnavailable,
        };
        errdefer store_service.destroy();
        self.* = .{
            .gpa = gpa,
            .store = store_service,
            .station = undefined,
            .uplink = undefined,
        };
        try self.uplink.init(gpa, config.station_options.clock, config.station_options.wall_now, store_service, upstream, config.ingress);
        errdefer self.uplink.deinit();
        self.station.init(gpa, @ptrCast(loop.handle), config.station, self.uplink.callbacks(), config.station_options) catch |err| return switch (err) {
            error.InvalidArgument => error.InvalidArgument,
            error.OutOfMemory => error.OutOfMemory,
            error.Uv => error.Uv,
        };
        return self;
    }

    /// Create the runtime directly from a loaded Station listener. Keep
    /// `loaded` at a stable address and alive until this Runtime is drained
    /// and destroyed; its credentials back authentication callbacks.
    pub fn createWithStation(
        gpa: Allocator,
        loop: uv.Loop,
        base: Config,
        loaded: *StationListener.Loaded,
    ) CreateError!*Runtime {
        var config = base;
        config.station = loaded.config;
        return create(gpa, loop, config, loaded.callbacks());
    }

    pub fn storeService(self: *Runtime) *Store.Service.Service {
        return self.store;
    }

    pub fn stationService(self: *Runtime) *Station.Service {
        return &self.station;
    }

    pub fn listeningPort(self: *const Runtime) u16 {
        return self.station.listeningPort();
    }

    /// Stop accepting Station connections, cancel active connections and
    /// submit pending aggregates. Keep running the loop until `drained()`.
    pub fn stop(self: *Runtime) void {
        if (self.stopped) return;
        self.stopped = true;
        self.station.cancel();
        self.uplink.flushAll();
    }

    /// True when Station has closed all connection work. Once true after
    /// `stop`, `destroy` can safely tear down the listener and Store jobs.
    pub fn drained(self: *const Runtime) bool {
        return self.stopped and self.station.drained();
    }

    /// Call on the loop after `stop` and `drained`. Store shutdown drains
    /// writer jobs and runs their completions before the ingress context is
    /// freed.
    pub fn destroy(self: *Runtime) void {
        std.debug.assert(self.drained());
        const gpa = self.gpa;
        self.station.deinit();
        self.store.destroy();
        self.uplink.deinit();
        gpa.destroy(self);
    }
};

// PORT STATUS
// source: Lns_runtime.create in lib/lns_runtime/lns_runtime.ml
// status: Store and Station lifecycle composition plus uplink ingress wiring
//         ported; RPC services and post-uplink MAC/downlink effects remain separate.
