//! Synchronous guard used while deleting a gateway.
//!
//! The runtime supplies `withQuiesced` from the Join service integration. It
//! must stop new Join-Accept handoffs for the tenant/gateway, read at most
//! `ApiErrors.max_dependents` retained handoff IDs, invoke the visitor once,
//! and keep handoff creation quiesced until the visitor returns. The visitor
//! is where the gateway handler performs its guarded delete. ID slices are
//! borrowed and valid only during the call.

const domain = @import("../domain.zig");
const ApiErrors = @import("api_error.zig");
const ApiError = ApiErrors.ApiError;
const Result = @import("../../../lib/result.zig").Result;

pub const Decision = Result(void, ApiError);

pub const Visitor = struct {
    context: *anyopaque,
    visit: *const fn (context: *anyopaque, retained_ids: []const []const u8) Decision,
};

/// Runtime provided quiescence primitive. `withQuiesced` invokes `visitor`
/// inside the critical section that prevents new handoffs from being
/// retained for this gateway.
pub const Source = struct {
    context: ?*anyopaque,
    withQuiesced: *const fn (
        context: ?*anyopaque,
        tenant: domain.TenantId,
        gateway: domain.Eui64,
        visitor: Visitor,
    ) Decision,
};

pub const HandoffGuard = struct {
    source: Source,

    pub fn init(source: Source) HandoffGuard {
        return .{ .source = source };
    }

    /// Run `visitor` while handoff creation is quiesced. Treat a malformed
    /// source (no callback, multiple callbacks, or an overlarge result) as an
    /// unavailable Join service; deleting without this check would race a
    /// concurrent Join-Accept.
    pub fn run(self: HandoffGuard, tenant: domain.TenantId, gateway: domain.Eui64, context: *anyopaque, visitor: *const fn (context: *anyopaque, retained_ids: []const []const u8) Decision) Decision {
        var bridge = Bridge{ .context = context, .visitor = visitor };
        const result = self.source.withQuiesced(self.source.context, tenant, gateway, .{ .context = &bridge, .visit = Bridge.call });
        if (bridge.decision) |decision| if (decision == .err) return decision;
        if (result == .err) return result;
        if (!bridge.called or bridge.called_twice) return .{ .err = .{ .unavailable = .join_service_unavailable } };
        return bridge.decision.?;
    }

    const Bridge = struct {
        context: *anyopaque,
        visitor: *const fn (context: *anyopaque, retained_ids: []const []const u8) Decision,
        called: bool = false,
        called_twice: bool = false,
        decision: ?Decision = null,

        fn call(raw: *anyopaque, retained_ids: []const []const u8) Decision {
            const self: *Bridge = @ptrCast(@alignCast(raw));
            if (self.called) {
                self.called_twice = true;
                return .{ .err = .{ .unavailable = .join_service_unavailable } };
            }
            self.called = true;
            self.decision = if (retained_ids.len > ApiErrors.max_dependents)
                .{ .err = .{ .unavailable = .join_service_unavailable } }
            else
                self.visitor(self.context, retained_ids);
            return self.decision.?;
        }
    };
};

// PORT STATUS
// source: lib/lns_rpc/gateway_service.mli handoff_guard
// status: Zig callback contract and checked adapter; runtime source still to be supplied by GatewayService wiring.
