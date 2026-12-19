//! Store-backed Basic Station router admission.
//! Port of `bin/lns/station_admission.ml`.

const Allocator = @import("std").mem.Allocator;
const Store = @import("store.zig");
const Domain = @import("domain.zig");
const RouterConfig = @import("station_server/router_config.zig");

/// Resolve an enabled Basic Station gateway through its enabled area and
/// network policy, then build the router config advertised to the gateway.
/// Call this from a Store read worker; the returned config is owned by gpa.
pub fn routerConfig(gpa: Allocator, db: *Store.T, router: u64) Allocator.Error!?RouterConfig.Built {
    const gateway = switch (Store.resolveGateway(db, gpa, Domain.Eui64{ .bits = router })) {
        .ok => |value| value,
        .err => return null,
    };
    if (gateway.transport != .basic_station) return null;
    const area_id = gateway.area_id orelse return null;
    const area = switch (Store.Management.Areas.get(db, gpa, gateway.tenant_id, area_id)) {
        .ok => |value| value,
        .err => return null,
    };
    if (!area.enabled) return null;
    const policy = switch (Store.Management.NetworkPolicies.get(db, gpa, gateway.tenant_id, area.network_policy_id)) {
        .ok => |value| value,
        .err => return null,
    };
    if (!policy.enabled) return null;
    return RouterConfig.buildWithBeacon(gpa, gateway.beacon_enabled, policy.region, policy.net_id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

// PORT STATUS
// source: bin/lns/station_admission.ml
// status: enabled gateway/area/policy resolution and EU868 router config ported.
