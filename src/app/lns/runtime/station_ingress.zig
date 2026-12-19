//! Basic Station submission callback adapter for runtime uplink ingress.

const Allocator = @import("std").mem.Allocator;
const Server = @import("../station_server.zig");
const Ingress = @import("uplink_ingress.zig").Ingress;
const Ingested = @import("uplink_ingress.zig").Ingested;
const Completion = @import("uplink_ingress.zig").Completion;
const GatewayCore = @import("../../../lib/lorawan/gateway_core.zig");

pub const MonotonicNow = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque) i64,
};

pub const Dropped = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, Ingested) void,
};

/// Context stored in StationServer.Callbacks.context when using
/// `submitUplink` as the server's `submit_uplink` callback.
pub const Adapter = struct {
    gpa: Allocator,
    ingress: *Ingress,
    now: MonotonicNow,
    completion: Completion,
    dropped: ?Dropped = null,
};

/// Exact callback shape required by StationServer.Callbacks.submit_uplink.
/// Packet bytes are copied before the station submission is completed, so
/// the station connection may resume or close while dedup retains the copy.
pub fn submitUplink(context: *anyopaque, submission: *Server.Service.Submission) void {
    const adapter: *Adapter = @ptrCast(@alignCast(context));
    if (submission.cancel.canceled) return;
    const payload = adapter.gpa.dupe(u8, submission.uplink.phy_payload) catch {
        submission.done();
        if (adapter.dropped) |callback| callback.call(callback.context, .dropped_allocation_failure);
        return;
    };
    var uplink: GatewayCore.Uplink = submission.uplink;
    uplink.phy_payload = payload;
    const received = adapter.now.call(adapter.now.context);
    submission.done();
    const result = adapter.ingress.ingestOwned(uplink, payload, received, adapter.completion);
    switch (result) {
        .started, .aggregated => {},
        else => if (adapter.dropped) |callback| callback.call(callback.context, result),
    }
}

// PORT STATUS
// source: Basic Station `submit_uplink` lifecycle in station_server/service.zig
// status: station packet is copied before `Submission.done`; cancellation and
//         aggregate ownership are handled.
