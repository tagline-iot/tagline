//! `lns_domain` library root: pure LNS policy (identifiers, frame counters,
//! deduplication, session resolution, downlink lifecycle, Class A/B/C
//! timing). No I/O, clocks or storage.
//!
//! `Identifier_text`, `Positive_int64` and `Slug` are private to the OCaml
//! library and are not re-exported.

pub const TenantId = @import("domain/tenant_id.zig").TenantId;
pub const ResourceId = @import("domain/resource_id.zig").ResourceId;
pub const ActivationId = @import("domain/activation_id.zig").ActivationId;
pub const CorrelationId = @import("domain/correlation_id.zig").CorrelationId;
pub const Revision = @import("domain/revision.zig").Revision;
pub const Eui64 = @import("domain/eui64.zig");
pub const DevAddr = @import("domain/dev_addr.zig");
pub const DevAddrAlloc = @import("domain/dev_addr_alloc.zig");
pub const FcntUp = @import("domain/fcnt_up.zig");
pub const Dedup = @import("domain/dedup.zig");
pub const Resolution = @import("domain/resolution.zig");
pub const JoinPolicy = @import("domain/join_policy.zig");
pub const Attempt = @import("domain/attempt.zig");
pub const TxAck = @import("domain/tx_ack.zig");
pub const Rx1Plan = @import("domain/rx1_plan.zig");
pub const DownlinkQueue = @import("domain/downlink_queue.zig");
pub const TxReservation = @import("domain/tx_reservation.zig");
pub const ClassB = @import("domain/class_b.zig");
pub const ClassC = @import("domain/class_c.zig");
pub const PayloadBinding = @import("domain/payload_binding.zig");
pub const PayloadSchemaRef = @import("domain/payload_schema_ref.zig");
pub const PayloadDecode = @import("domain/payload_decode.zig").PayloadDecode;

test {
    @import("std").testing.refAllDecls(@This());
}

// PORT STATUS
// source: lib/lns_domain/dune (library root)
// status: complete
