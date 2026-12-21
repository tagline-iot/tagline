//! Store-backed Basic Station router admission.
//! Port of `bin/lns/station_admission.ml`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Store = @import("store.zig");
const Domain = @import("domain.zig");
const RouterConfig = @import("station_server/router_config.zig");

/// Resolve an enabled Basic Station gateway through its enabled area and
/// network policy, then build the router config advertised to the gateway.
/// Call this from a Store read worker; the returned config is owned by gpa.
pub fn routerConfig(gpa: Allocator, db: *Store.T, router: u64) Allocator.Error!?RouterConfig.Built {
    return routerConfigWithArena(gpa, gpa, db, router);
}

fn routerConfigWithArena(gpa: Allocator, arena: Allocator, db: *Store.T, router: u64) Allocator.Error!?RouterConfig.Built {
    const gateway = switch (Store.resolveGateway(db, arena, Domain.Eui64{ .bits = router })) {
        .ok => |value| value,
        .err => return null,
    };
    if (gateway.transport != .basic_station) return null;
    const area_id = gateway.area_id orelse return null;
    const area = switch (Store.Management.Areas.get(db, arena, gateway.tenant_id, area_id)) {
        .ok => |value| value,
        .err => return null,
    };
    if (!area.enabled) return null;
    const policy = switch (Store.Management.NetworkPolicies.get(db, arena, gateway.tenant_id, area.network_policy_id)) {
        .ok => |value| value,
        .err => return null,
    };
    if (!policy.enabled) return null;
    return RouterConfig.buildWithBeacon(gpa, gateway.beacon_enabled, policy.region, policy.net_id) catch |err| return switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

/// Synchronously determine whether a gateway has a usable Station router
/// config. Router-info is a one-shot compatibility probe; data connections
/// use the asynchronous Store adapter instead.
pub fn knownRouter(gpa: Allocator, db_path: []const u8, router: u64) bool {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db = switch (Store.openDb(arena, db_path)) {
        .ok => |value| value,
        .err => return false,
    };
    defer db.close();
    const built = (routerConfigWithArena(arena, arena, &db, router) catch return false) orelse return false;
    built.deinit(arena);
    return true;
}

pub fn loadRouterConfig(gpa: Allocator, db_path: []const u8, router: u64) Allocator.Error!?RouterConfig.Built {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var db = switch (Store.openDb(arena, db_path)) {
        .ok => |value| value,
        .err => return null,
    };
    defer db.close();
    return routerConfigWithArena(gpa, arena, &db, router);
}

// PORT STATUS
// source: bin/lns/station_admission.ml
// status: enabled gateway/area/policy resolution and EU868 router config ported.
