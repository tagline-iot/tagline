//! LNS runtime constructor for Store, Station and the uplink ingress path.

const std = @import("std");
const Allocator = std.mem.Allocator;
const uv = @import("../../lib/uv.zig");
const Store = @import("store.zig");
const Station = @import("station_server.zig");
const StationRuntime = @import("runtime/station_runtime.zig");
const StationListener = @import("station_listener.zig");
const GatewayBridge = @import("gateway_bridge.zig");
const UdpListener = @import("../../lib/lorawan/gwmp/udp_listener.zig");
const UdpSession = @import("../../lib/lorawan/gwmp/udp_session.zig");
const CliConfig = @import("cli/config.zig");

pub const JoinClientRuntime = @import("runtime/join_client_runtime.zig").Runtime;
pub const StationJoinHandoff = @import("runtime/station_join_handoff.zig");

pub const Config = struct {
    store: Store.Service.Config,
    station: ?Station.Service.Config = null,
    station_options: Station.Service.Options,
    ingress: StationRuntime.Config,
};

/// Owns the Store worker service, Station listener and the callback/timer
/// bridge that feeds authenticated uplinks into Store. Construct this value
/// once and keep it at the returned stable address.
pub const Runtime = struct {
    gpa: Allocator,
    loop: uv.Loop,
    queue: *@import("../../lib/async/async_core.zig").RunQueue,
    store: *Store.Service.Service,
    station: ?*Station.Service = null,
    uplink: StationRuntime.Runtime,
    gateway: ?*GatewayBridge.Bridge = null,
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
            .loop = loop,
            .queue = config.station_options.queue,
            .store = store_service,
            .uplink = undefined,
        };
        try self.uplink.init(gpa, config.station_options.clock, config.station_options.wall_now, store_service, upstream, config.ingress, config.store.path);
        errdefer self.uplink.deinit();
        if (config.station) |station_config| {
            const station = try gpa.create(Station.Service);
            errdefer gpa.destroy(station);
            station.init(gpa, @ptrCast(loop.handle), station_config, self.uplink.callbacks(), config.station_options) catch |err| return switch (err) {
                error.InvalidArgument => error.InvalidArgument,
                error.OutOfMemory => error.OutOfMemory,
                error.Uv => error.Uv,
            };
            self.station = station;
        }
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

    /// Attach the bound UDP listener to the same runtime ingress used by
    /// Station. The bridge owns its receive handle and queue consumer.
    pub fn attachUdp(
        self: *Runtime,
        config: UdpListener.Config,
        address: UdpSession.Address,
        callbacks: GatewayBridge.Callbacks,
    ) !void {
        if (self.gateway != null) return error.AlreadyAttached;
        self.gateway = try GatewayBridge.Bridge.create(
            self.gpa,
            self.loop.handle,
            config,
            address,
            self.queue,
            self.uplink.clock,
            &self.uplink,
            callbacks,
        );
    }

    /// Attach Station after the other configured listeners have opened, so a
    /// Station bind failure can unwind RPC, metrics and UDP startup together.
    pub fn attachStation(self: *Runtime, config: Station.Service.Config, options: Station.Service.Options) anyerror!void {
        if (self.station != null) return error.AlreadyAttached;
        const station = try self.gpa.create(Station.Service);
        errdefer self.gpa.destroy(station);
        try station.init(self.gpa, @ptrCast(self.loop.handle), config, self.uplink.callbacks(), options);
        self.station = station;
    }

    pub fn renderMetrics(self: *const Runtime, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const connections: usize = if (self.station) |station| station.activeConnections() else 0;
        try writer.print("lorawan_gateway_connections{{transport=\"basic_station\"}} {d}\n", .{connections});
        if (self.station) |station| {
            try writer.print("lorawan_gateway_receptions_total{{transport=\"basic_station\",result=\"success\"}} {d}\n", .{station.successfulUplinks()});
            try station.renderMetrics(writer);
        }
    }

    /// Attach the UDP bind endpoint from validated `lns serve` configuration.
    /// The CLI's IP representation stores IPv6 as host-order groups; convert
    /// it to the network-order octets expected by the GWMP listener here.
    pub fn attachUdpEndpoint(
        self: *Runtime,
        listener_config: UdpListener.Config,
        endpoint: CliConfig.Endpoint,
        callbacks: GatewayBridge.Callbacks,
    ) !void {
        var octets: [16]u8 = undefined;
        const address = UdpSession.Address.v(endpoint.host.octets(&octets), endpoint.port) orelse return error.InvalidArgument;
        try self.attachUdp(listener_config, address, callbacks);
    }

    /// Attach a duplicated, already-bound systemd datagram socket.
    pub fn attachUdpSocket(
        self: *Runtime,
        config: UdpListener.Config,
        fd: std.posix.socket_t,
        callbacks: GatewayBridge.Callbacks,
    ) !void {
        if (self.gateway != null) return error.AlreadyAttached;
        self.gateway = try GatewayBridge.Bridge.ofSocket(
            self.gpa,
            self.loop.handle,
            config,
            fd,
            self.queue,
            self.uplink.clock,
            &self.uplink,
            callbacks,
        );
    }

    pub fn storeService(self: *Runtime) *Store.Service.Service {
        return self.store;
    }

    pub fn stationService(self: *Runtime) ?*Station.Service {
        if (self.station) |station| return station;
        return null;
    }

    pub fn listeningPort(self: *const Runtime) ?u16 {
        if (self.station) |station| return station.listeningPort();
        return null;
    }

    /// Stop accepting Station connections, cancel active connections and
    /// submit pending aggregates. Keep running the loop until `drained()`.
    pub fn stop(self: *Runtime) void {
        if (self.stopped) return;
        self.stopped = true;
        if (self.gateway) |gateway| gateway.stop();
        if (self.station) |station| station.cancel();
        self.uplink.flushAll();
    }

    /// True when Station has closed all connection work. Once true after
    /// `stop`, `destroy` can safely tear down the listener and Store jobs.
    pub fn drained(self: *const Runtime) bool {
        return self.stopped and (self.station == null or self.station.?.drained()) and (self.gateway == null or self.gateway.?.drained());
    }

    /// Call on the loop after `stop` and `drained`. Store shutdown drains
    /// writer jobs and runs their completions before the ingress context is
    /// freed.
    pub fn destroy(self: *Runtime) void {
        std.debug.assert(self.drained());
        const gpa = self.gpa;
        if (self.gateway) |gateway| gateway.destroy();
        if (self.station) |station| {
            station.deinit();
            gpa.destroy(station);
        }
        self.store.destroy();
        self.uplink.deinit();
        gpa.destroy(self);
    }
};

// PORT STATUS
// source: Lns_runtime.create in lib/lns_runtime/lns_runtime.ml
// status: Store and Station lifecycle composition plus uplink ingress wiring
//         ported; RPC services and post-uplink MAC/downlink effects remain separate.
