//! Pure selection among active sessions for the parsed DevAddr.
//!
//! Port of lib/lns_domain/resolution.ml.

const TenantId = @import("tenant_id.zig").TenantId;
const ActivationId = @import("activation_id.zig").ActivationId;
const Eui64 = @import("eui64.zig");
const DevAddr = @import("dev_addr.zig");

/// Tenant evidence for an enabled gateway from the trusted gateway lookup.
pub const GatewayEvidence = struct {
    owner: TenantId,
    authorized_tenants: []const TenantId,
};

pub const Candidate = struct {
    tenant_id: TenantId,
    activation_id: ActivationId,
    dev_eui: Eui64,
    dev_addr: DevAddr,
};

pub const MicResult = enum { verified, failed };

pub const Checked = struct { candidate: Candidate, mic: MicResult };

pub const Decision = union(enum) {
    selected: Candidate,
    authentication_failed,
    ambiguous_session,
    candidate_limit,
    tenant_mismatch,
};

// LID-003
/// Eight candidates, counted before tenant or MIC checks.
pub const max_candidates = 8;

fn allows(gateway: GatewayEvidence, tenant: TenantId) bool {
    if (gateway.owner.eql(tenant)) return true;
    for (gateway.authorized_tenants) |authorized| if (authorized.eql(tenant)) return true;
    return false;
}

/// The caller supplies the active candidates for one DevAddr and their MIC
/// results. A tenant is compatible when it owns the gateway or is
/// explicitly authorized. An empty lookup or zero verified compatible
/// candidates yields `.authentication_failed`, except that a nonempty lookup
/// with no compatible candidates yields `.tenant_mismatch`. Multiple
/// verified compatible candidates yield `.ambiguous_session`.
pub fn decide(gateway: GatewayEvidence, candidates: []const Checked) Decision {
    if (candidates.len > max_candidates) return .candidate_limit;
    if (candidates.len == 0) return .authentication_failed;
    var compatible: usize = 0;
    var verified: usize = 0;
    var selected: Candidate = undefined;
    for (candidates) |checked| {
        if (!allows(gateway, checked.candidate.tenant_id)) continue;
        compatible += 1;
        if (checked.mic == .verified) {
            verified += 1;
            selected = checked.candidate;
        }
    }
    if (compatible == 0) return .tenant_mismatch;
    return switch (verified) {
        0 => .authentication_failed,
        1 => .{ .selected = selected },
        else => .ambiguous_session,
    };
}

// PORT STATUS
// source: lib/lns_domain/resolution.ml (+ .mli)
// status: complete
// divergences: `(candidate * mic_result) list` → `[]const Checked`; the
//   filters are counted in one pass.
