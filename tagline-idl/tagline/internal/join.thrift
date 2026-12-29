// Tagline internal API: JoinService between the LNS and the separate
// `lns-join` process (ADR-0006 §7, §8.2; Pigeon decisions `LID-002`,
// `LID-005`, `LID-010`; migrations 001, 003 and 006).
//
// INTERNAL ONLY. This service is never exposed through the public RPC
// listeners (`--rpc-unix`, `--rpc-listen`) or the Python SDK. `lns-join`
// serves it only on a private Unix socket given explicitly with
// `--socket PATH` (no TCP, no default path), created `0600` in a `0700`
// directory owned by the service user. As for API keys over the public Unix
// socket (ADR-0006 §10.5), file permissions are the boundary: any process
// able to connect is trusted as the LNS, so the service carries no API key
// and no Unauthenticated exception.
//
// Key material. `lns-join` owns the root keys and the join anti-replay
// state in its own database (`join.db`: `join_credentials`,
// `device_join_state`, `used_dev_nonces`, `join_accept_handoffs`):
//   - AppKey is write-only: it is accepted only by prepareCredential and is
//     never returned by any method, exception or health reply.
//   - Session keys (NwkSKey, AppSKey) appear in exactly one place,
//     JoinAccepted, the reply of handleJoinRequest. They are present only
//     because this service is internal and served on the private Unix socket
//     above; the LNS stores them in its own `device_sessions` row and they
//     never reach the public v1 API, events, logs or `pp` output.
//   - No exception text, reason or log line contains key bytes, the raw
//     PHYPayload or the credential reference of another tenant.
//
// Tenancy. Every device, credential or handoff mutation names its tenant;
// `lns-join` scopes lookups by tenant and treats cross-tenant records as absent.
// Health and startup replay are process-wide operations for the trusted LNS.
//
// Compatibility follows the v1 rules (ADR-0006 §10.1): field IDs are never
// reused or renumbered; new fields are optional; new enum values are
// additive and unknown values map to UNKNOWN. A breaking change requires a
// new namespace, so current and replacement LNS processes can coexist.
//
// This file deliberately does not include `../v1/common.thrift`: the
// public RequestContext carries an API key, and the internal contract must
// evolve independently of the public one. Identifier typedefs below repeat
// the v1 validation rules.

namespace py tagline.rpc.internal

// ---------------------------------------------------------------------------
// Typedefs (same validation rules as idl/tagline/v1/common.thrift)
// ---------------------------------------------------------------------------

// EUI-64 (DevEUI, JoinEUI, gateway EUI) as exactly 16 lowercase hexadecimal
// digits, most significant byte first, no separators: ^[0-9a-f]{16}$.
typedef string Eui64

// Identifier (tenant, activation, handoff) validated as
// ^[a-z0-9][a-z0-9-]{0,62}$ (1 to 63 characters).
typedef string Id

// LoRaWAN device address (32 bits) as exactly 8 lowercase hexadecimal
// digits, most significant byte first: ^[0-9a-f]{8}$.
typedef string DevAddr

// LoRaWAN NetID (24 bits) as exactly 6 lowercase hexadecimal digits, most
// significant byte first: ^[0-9a-f]{6}$ (Pigeon network policy `net_id`).
// The initial profile supports only the private NetID "000000" (`LID-005`).
typedef string NetId

// Opaque join credential reference issued by prepareCredential and stored
// by the LNS on the device row (Pigeon `devices.join_credential_ref`):
// 1 to 64 printable ASCII characters (0x21..0x7e). Not secret, but never
// exposed through the public v1 API. Callers must not parse it.
typedef string CredentialRef

// Instant in UTC as signed milliseconds since the Unix epoch, for display
// and audit only; ordering and deadlines never use it.
typedef i64 Timestamp

// Reading of the host's monotonic clock (Linux CLOCK_MONOTONIC) in
// milliseconds, > 0. Comparable between the LNS and `lns-join` because both
// run on the same host (the socket is local); meaningless across reboots.
typedef i64 MonotonicMs

// ---------------------------------------------------------------------------
// Request context and pagination
// ---------------------------------------------------------------------------

// First argument (field 1, named `ctx`) of every JoinService method. There
// is no API key: the private Unix socket is the authentication boundary
// (see file header).
struct RequestContext {
  // Request identifier chosen by the LNS, 1 to 128 printable ASCII
  // characters (0x21..0x7e); logged and returned in errors for correlation.
  // For prepareCredential, activateCredential and deleteCredential it is
  // also the idempotency key (scoped to the tenant and the method): a retry
  // with the same request_id and identical arguments returns the stored
  // result without a second effect; with different arguments it raises
  // Conflict "request_id_reused". handleJoinRequest is idempotent by the
  // authenticated JoinRequest instead (see the method).
  1: required string request_id
  // W3C Trace Context `traceparent` of the LNS span that made the call, as
  // in v1 RequestContext (ADR-0008). Advisory: a malformed value is ignored.
  // Never inserted into PHYPayload.
  2: optional string traceparent
  // W3C Trace Context `tracestate`, as in v1 RequestContext.
  3: optional string tracestate
}

// Cursor pagination, as in v1 PageRequest.
struct PageRequest {
  // Maximum items to return, 1..100; default 50 when absent. Out-of-range
  // values raise InvalidArgument (field "page.limit").
  1: optional i32 limit
  // Opaque cursor from a previous page's `next_cursor`; absent for the first
  // page. At most 512 bytes; a foreign or tampered cursor raises
  // InvalidArgument (field "page.cursor").
  2: optional string cursor
}

// Reference to a record blocking a deletion, as in v1 ResourceRef.
struct ResourceRef {
  // Record type in lowercase snake case: "join_accept_handoff".
  // Clients must accept other values as additive.
  1: required string resource
  // Identifier of the record as an Id.
  2: required string id
}

// ---------------------------------------------------------------------------
// Enums (declared before use)
// ---------------------------------------------------------------------------

// Reason carried by JoinRejected. The LNS counts reasons; it must not
// forward them to the radio side or to tenants of other devices.
enum JoinRejectReason {
  UNKNOWN = 0
  // Not a LoRaWAN 1.0.4 JoinRequest: wrong MHDR, or length other than 23
  // bytes.
  MALFORMED_JOIN_REQUEST = 1
  // JoinEUI or DevEUI in the PHYPayload differ from the request fields.
  IDENTITY_MISMATCH = 2
  // No credential for (tenant, DevEUI, reference), or it is only prepared
  // and not yet activated: the device is not joinable (ADR-0006 §7).
  CREDENTIAL_NOT_ACTIVE = 3
  // The MIC does not verify with the device's AppKey.
  BAD_MIC = 4
  // DevNonce is not strictly greater than the last accepted one (replay or
  // rollback, TS001-1.0.4 §6.2.5); a duplicate of the last accepted request
  // is not rejected but replayed (see handleJoinRequest).
  DEV_NONCE_NOT_INCREASING = 5
  // The device's 24-bit JoinNonce is exhausted; the device must be
  // recommissioned.
  JOIN_NONCE_EXHAUSTED = 6
  // No free DevAddr within 32 candidates of the tenant sequence (`LID-005`
  // `address_exhausted`).
  ADDRESS_EXHAUSTED = 7
  // The RX1 deadline had already passed when `lns-join` was ready to
  // commit; committing would create a handoff that can never be sent.
  DEADLINE_PASSED = 8
}

// Commissioning state of a join credential (Pigeon prepare/activate,
// `LID-002`).
enum CredentialState {
  UNKNOWN = 0
  // Stored by prepareCredential; the device cannot join yet.
  PREPARED = 1
  // Activated by activateCredential; the device can join.
  ACTIVE = 2
}

// State of a Join-Accept handoff, mirroring Pigeon
// `join_accept_handoffs.status` value for value.
enum HandoffStatus {
  UNKNOWN = 0
  // Committed by handleJoinRequest; not yet handed to a gateway.
  PLANNED = 1
  // Handed to the gateway (PULL_RESP sent); awaiting TX_ACK.
  SUBMITTED = 2
  // Terminal: TX_ACK reported acceptance (`NONE`). Gateway acceptance, not
  // proof of device reception (`LID-007`).
  ACCEPTED = 3
  // Terminal: TX_ACK reported an error, or the LNS dropped the handoff
  // (missed window, no session committed).
  REJECTED = 4
  // Terminal: no TX_ACK before correlation expiry (scheduled RX1 window
  // plus 5 s), or never submitted before the handoff deadline.
  TIMEOUT = 5
}

// Overall or per-component health.
enum HealthState {
  UNKNOWN = 0
  // Fully operational.
  OK = 1
  // Serving with reduced capability, e.g. storage unavailable.
  DEGRADED = 2
}

// ---------------------------------------------------------------------------
// Exceptions. Every method declares in `throws` the exceptions it can raise.
// Unexpected failures are TApplicationException INTERNAL_ERROR carrying only
// the request ID. No exception carries key bytes, payloads or the AppKey.
// ---------------------------------------------------------------------------

// A request value failed validation; nothing was changed.
exception InvalidArgument {
  // Dotted path of the offending argument or field, e.g.
  // "request.phy_payload", "credential.app_key", "ctx.request_id".
  1: required string field
  // Machine-readable reason in lowercase snake case, e.g. "malformed",
  // "out_of_range", "wrong_length", "unsupported_net_id",
  // "unknown_enum_value". Never echoes the rejected value.
  2: required string reason
}

// The credential, device join state or handoff does not exist for this
// tenant. Records of another tenant are indistinguishable from absent ones.
exception NotFound {
  // Record type in lowercase snake case: "join_credential",
  // "join_accept_handoff".
  1: required string resource
  // Identifier as supplied by the caller (DevEUI, credential reference or
  // handoff ID).
  2: required string id
}

// The request conflicts with stored state; nothing was changed.
exception Conflict {
  // Machine-readable reason: "already_exists" (the device already has a
  // credential), "credential_mismatch" (the reference belongs to a
  // different device in this tenant), "request_id_reused" (same request ID
  // with different arguments). Clients must accept other values as additive.
  1: required string reason
}

// A pending Join-Accept handoff blocks credential deletion.
exception ResourceInUse {
  // Some of the blocking records, at most 20 entries, ordered by resource
  // then id; non-empty.
  1: required list<ResourceRef> dependents
}

// handleJoinRequest refused the JoinRequest. Nothing was consumed: no
// DevNonce, JoinNonce, DevAddr or handoff (`LID-005`). The LNS drops the
// frame; it does not retry with the same frame.
exception JoinRejected {
  // Why the request was refused.
  1: required JoinRejectReason reason
}

// The bounded request queue of `lns-join` is full. The request had no
// effect and may be retried if the deadline allows.
exception Overloaded {
  // Suggested wait before retrying, in milliseconds, 0..60000.
  1: required i64 retry_after_ms
}

// `join.db` cannot be read or written (busy, I/O error). The request had no
// effect.
exception Unavailable {
  // Machine-readable reason: "storage_unavailable"; clients must accept
  // other values as additive.
  1: required string reason
}

// ---------------------------------------------------------------------------
// Join
// ---------------------------------------------------------------------------

// Timing from the Basic Station reception selected for RX1.
struct StationRx1Timing {
  // Opaque Station uplink timing and radio context, preserved verbatim.
  1: required i64 xtime
  // Opaque Station radio context, preserved verbatim.
  2: required i64 rctx
  // Join-Accept RX1 delay in whole seconds (5).
  3: required i32 rx_delay_s
}

// Transmission plan of the Join-Accept in RX1, computed by the LNS from the
// selected reception (EU868 RX1 frequency and data rate). Semtech timing is
// uplink tmst plus 5 seconds. Station timing retains the uplink context.
// lns-join stores the immutable handoff so a restarted LNS can replay it.
// Radio values use the spellings of v1 traffic.thrift.
struct Rx1Plan {
  // Gateway that received the JoinRequest and will transmit the Join-Accept.
  1: required Eui64 gateway_eui
  // Concentrator timestamp `tmst` at which to transmit, in microseconds,
  // 0..4294967295 (wraps). Use -1 only with station_timing, so older
  // peers reject Station plans instead of treating them as UDP timing.
  2: required i64 concentrator_tmst
  // Transmit frequency in Hz, 863000000..870000000.
  3: required i64 frequency_hz
  // Data rate in Semtech `datr` spelling, e.g. "SF12BW125".
  4: required string data_rate
  // Coding rate "4/5".."4/8"; absent for FSK.
  5: optional string coding_rate
  // Transmit power in dBm, at most 16 (EU868).
  6: required i32 power_dbm
  // Latest monotonic instant at which the LNS can still hand the frame to
  // the gateway (RX1 opening minus the handoff guard, `LID-006`).
  7: required MonotonicMs deadline_monotonic_ms
  // Present for a Station plan, with concentrator_tmst set to -1.
  8: optional StationRx1Timing station_timing
}

// Allocation inputs for the new DevAddr, supplied by the LNS, which owns the
// tenant sequence and the active sessions (Pigeon `tenant_dev_addr_state`,
// active `(tenant_id, dev_addr)` uniqueness; `LID-005`).
struct DevAddrAllocation {
  // NetID of the device's network policy; only "000000" is supported in the
  // initial profile (others raise InvalidArgument "unsupported_net_id").
  1: required NetId net_id
  // Current tenant sequence value: the first NwkAddr candidate,
  // 1..33554431 (25 bits).
  2: required i64 next_nwk_addr
  // DevAddrs of active sessions of this tenant among the next 32 candidates
  // starting at `next_nwk_addr`, at most 32 entries, no duplicates.
  // Candidates in this list are skipped. The active session of the joining
  // device itself is not listed (it is replaced).
  3: required list<DevAddr> active_dev_addrs
}

// Input of handleJoinRequest: one deduplicated JoinRequest resolved by the
// router to a tenant and an enabled device (ADR-0006 §8.2).
struct JoinRequest {
  // Tenant resolved from `(JoinEUI, DevEUI)`; must own the credential.
  1: required Id tenant_id
  // DevEUI of the resolved device; must equal the PHYPayload DevEUI.
  2: required Eui64 dev_eui
  // JoinEUI of the resolved device; must equal the PHYPayload JoinEUI.
  3: required Eui64 join_eui
  // Credential reference stored on the device row.
  4: required CredentialRef credential_ref
  // Raw JoinRequest PHYPayload as received (MHDR..MIC), exactly 23 bytes.
  // Not secret; never logged above debug level.
  5: required binary phy_payload
  // RX1 transmission plan for the Join-Accept.
  6: required Rx1Plan rx1_plan
  // DevAddr allocation inputs.
  7: required DevAddrAllocation allocation
  // Correlation ID of the uplink that carried the JoinRequest, 1 to 128
  // printable ASCII characters; unique per tenant among handoffs (Pigeon
  // `UNIQUE (tenant_id, correlation_id)`).
  8: required string correlation_id
}

// Reply of handleJoinRequest. Contains SESSION KEYS: internal only (see file
// header). The LNS commits them to `device_sessions` and drops this value;
// it must never log, print or forward it.
struct JoinAccepted {
  // Encrypted Join-Accept PHYPayload (MHDR + encrypted body + MIC), 17
  // bytes (no CFList, DLSettings 0x00, RxDelay 1; `LID-005`); 33 bytes if a
  // CFList is added later. Ready to transmit; not key material.
  1: required binary phy_payload
  // New activation ID chosen by `lns-join`, a canonical positive int64
  // decimal string. The LNS stores it as `device_sessions.activation_id`.
  2: required Id activation_id
  // Allocated DevAddr.
  3: required DevAddr dev_addr
  // LoRaWAN 1.0.4 NwkSKey, exactly 16 bytes. SECRET; internal only.
  4: required binary nwk_s_key
  // LoRaWAN 1.0.4 AppSKey, exactly 16 bytes. SECRET; internal only.
  5: required binary app_s_key
  // ID of the committed Join-Accept handoff, for recordHandoffOutcome.
  6: required Id handoff_id
  // Tenant sequence value after the allocation, 1..33554431; the LNS stores
  // it as the next `tenant_dev_addr_state.next_nwk_addr`.
  7: required i64 next_nwk_addr
  // True when this is the committed reply of an earlier identical
  // authenticated request (transport retry): nothing was allocated again,
  // and the LNS must not create a second session.
  8: required bool replayed
}

// ---------------------------------------------------------------------------
// Commissioning (prepare/activate, ADR-0006 §7, `LID-002`)
// ---------------------------------------------------------------------------

// Input of prepareCredential. Contains the ROOT KEY: write-only.
struct CredentialPrepare {
  // Tenant of the device being commissioned.
  1: required Id tenant_id
  // DevEUI of the device being commissioned.
  2: required Eui64 dev_eui
  // JoinEUI of the device being commissioned.
  3: required Eui64 join_eui
  // AppKey, exactly 16 bytes. WRITE-ONLY: stored in `join_credentials` and
  // never returned, logged or echoed in errors.
  4: required binary app_key
}

// Non-secret view of a join credential. Never contains the AppKey.
struct Credential {
  // Tenant owning the credential.
  1: required Id tenant_id
  // DevEUI of the device.
  2: required Eui64 dev_eui
  // JoinEUI of the device.
  3: required Eui64 join_eui
  // Opaque reference the LNS stores on the device row.
  4: required CredentialRef credential_ref
  // Commissioning state.
  5: required CredentialState state
  // When the credential was prepared, ms since epoch (UTC).
  6: required Timestamp created_at
  // When the credential was activated; absent while PREPARED.
  7: optional Timestamp activated_at
}

// ---------------------------------------------------------------------------
// Handoffs
// ---------------------------------------------------------------------------

// Outcome of a Join-Accept handoff reported by the LNS.
struct HandoffOutcome {
  // Tenant owning the handoff.
  1: required Id tenant_id
  // Handoff ID from JoinAccepted.handoff_id or PendingHandoff.handoff_id.
  2: required Id handoff_id
  // New status: SUBMITTED, ACCEPTED, REJECTED or TIMEOUT (PLANNED and
  // UNKNOWN raise InvalidArgument).
  3: required HandoffStatus status
  // Semtech TX_ACK error code ("NONE", "TOO_LATE", ...); present only with
  // ACCEPTED or REJECTED from a TX_ACK.
  4: optional string tx_ack_code
}

// Stored state of a handoff after recordHandoffOutcome.
struct HandoffState {
  // Handoff ID.
  1: required Id handoff_id
  // Stored status after the call.
  2: required HandoffStatus status
  // True when this call changed the status; false for a duplicate, late or
  // out-of-order outcome, which is a no-op (exactly once, `LID-007`).
  3: required bool applied
}

// A pending (PLANNED or SUBMITTED), unexpired handoff, for replay after an
// LNS restart (ADR-0006 §8.2). No session keys: the LNS replays a handoff
// only if it committed the matching session, and otherwise reports it
// REJECTED.
struct PendingHandoff {
  // Handoff ID.
  1: required Id handoff_id
  // Tenant owning the handoff.
  2: required Id tenant_id
  // DevEUI of the joining device.
  3: required Eui64 dev_eui
  // Activation created by the join.
  4: required Id activation_id
  // Correlation ID of the JoinRequest uplink.
  5: required string correlation_id
  // Encrypted Join-Accept PHYPayload to transmit, 1..255 bytes.
  6: required binary phy_payload
  // Stored RX1 plan, including the monotonic deadline.
  7: required Rx1Plan rx1_plan
  // Current status: PLANNED or SUBMITTED.
  8: required HandoffStatus status
}

// One page of pending handoffs, ordered by deadline then handoff ID.
struct PendingHandoffPage {
  // Pending handoffs whose deadline has not passed.
  1: required list<PendingHandoff> handoffs
  // Cursor for the next page; absent on the last page.
  2: optional string next_cursor
}

// ---------------------------------------------------------------------------
// Health
// ---------------------------------------------------------------------------

// Health of `lns-join`, for the LNS `SystemService.status` join_service
// component. Never contains paths, keys or payloads.
struct JoinHealth {
  // Overall state: DEGRADED when any component is not OK.
  1: required HealthState state
  // State of `join.db`.
  2: required HealthState storage
  // `lns-join` wall-clock time, ms since epoch (UTC).
  3: required Timestamp server_time
  // `lns-join` monotonic clock reading when the reply was built.
  4: required MonotonicMs monotonic_now_ms
  // Number of pending (PLANNED or SUBMITTED) handoffs, >= 0; absent when
  // storage is unavailable.
  5: optional i64 pending_handoffs
  // Build version string, at most 64 printable ASCII characters, for
  // diagnostics only.
  6: optional string server_version
}

// Exclusive lease held while the LNS checks retained handoffs and removes a
// gateway. `retained_handoff_ids` includes every retained outcome state.
struct GatewayHandoffQuiescence {
  // Opaque lease token, passed back to endGatewayHandoffQuiescence.
  1: required string token
  // Retained handoff IDs of the gateway, at most 20.
  2: required list<string> retained_handoff_ids
}

// ---------------------------------------------------------------------------
// Service
// ---------------------------------------------------------------------------

// Join service of `lns-join`, used only by the LNS over the private Unix
// socket (ADR-0006 §7). Requests on one connection are processed in order.
service JoinService {
  // Atomically block new Join-Accept handoffs for this tenant/gateway and
  // return up to 20 retained handoff IDs. The caller must release the token.
  GatewayHandoffQuiescence beginGatewayHandoffQuiescence(1: RequestContext ctx,
                                                         2: Id tenant_id,
                                                         3: Eui64 gateway_eui)
    throws (1: InvalidArgument invalid, 2: Conflict conflict,
            3: Unavailable unavailable)
  // Release a quiescence token. Releasing an already released token is safe.
  void endGatewayHandoffQuiescence(1: RequestContext ctx,
                                   2: Id tenant_id,
                                   3: Eui64 gateway_eui,
                                   4: string token)
    throws (1: InvalidArgument invalid, 2: Unavailable unavailable)

  // Handles one JoinRequest (Pigeon `LID-005`): checks the identity against
  // the PHYPayload, loads the ACTIVE credential, verifies the MIC, requires
  // DevNonce > last accepted, takes the next JoinNonce, allocates the
  // DevAddr from `allocation` (<= 32 attempts), derives NwkSKey/AppSKey,
  // encrypts the Join-Accept and commits nonce consumption, join state and
  // the immutable handoff (frame, RX1 plan, deadline) in one transaction.
  // Any rejection changes nothing. A request with the same authenticated
  // PHYPayload as the last accepted request returns that activation and
  // handoff with `replayed = true` and allocates nothing. The LNS calls it
  // with a bounded timeout below the Join-Accept RX1 budget.
  JoinAccepted handleJoinRequest(1: RequestContext ctx,
                                 2: JoinRequest request)
    throws (1: InvalidArgument invalid, 2: JoinRejected rejected,
            3: Conflict conflict, 4: Overloaded overloaded,
            5: Unavailable unavailable)

  // Stores an AppKey for a device under a new opaque reference in state
  // PREPARED (commissioning step 1). The device cannot join until
  // activateCredential. A device (tenant, DevEUI) already holding a
  // credential raises Conflict "already_exists". Idempotent by
  // ctx.request_id.
  Credential prepareCredential(1: RequestContext ctx,
                               2: CredentialPrepare credential)
    throws (1: InvalidArgument invalid, 2: Conflict conflict,
            3: Overloaded overloaded, 4: Unavailable unavailable)

  // Makes a PREPARED credential ACTIVE after the LNS committed the device
  // row (commissioning step 2). Activating an ACTIVE credential returns it
  // unchanged. A reference of another device in this tenant raises Conflict
  // "credential_mismatch"; absent or cross-tenant references raise NotFound.
  // Idempotent by ctx.request_id.
  Credential activateCredential(1: RequestContext ctx,
                                2: Id tenant_id,
                                3: Eui64 dev_eui,
                                4: CredentialRef credential_ref)
    throws (1: InvalidArgument invalid, 2: NotFound not_found,
            3: Conflict conflict, 4: Overloaded overloaded,
            5: Unavailable unavailable)

  // Deletes a credential during failed commissioning or cleanup. Pending
  // handoffs raise ResourceInUse. Deletion preserves anti-replay state.
  // Idempotent by ctx.request_id.
  void deleteCredential(1: RequestContext ctx,
                        2: Id tenant_id,
                        3: Eui64 dev_eui,
                        4: CredentialRef credential_ref)
    throws (1: InvalidArgument invalid, 2: NotFound not_found,
            3: Conflict conflict, 4: ResourceInUse in_use,
            5: Overloaded overloaded, 6: Unavailable unavailable)

  // Records a handoff outcome exactly once along PLANNED -> SUBMITTED ->
  // ACCEPTED | REJECTED | TIMEOUT (PLANNED may also go directly to REJECTED
  // or TIMEOUT). Duplicate, late or out-of-order outcomes are no-ops
  // returning `applied = false`.
  HandoffState recordHandoffOutcome(1: RequestContext ctx,
                                    2: HandoffOutcome outcome)
    throws (1: InvalidArgument invalid, 2: NotFound not_found,
            3: Overloaded overloaded, 4: Unavailable unavailable)

  // Lists pending, unexpired handoffs of all tenants so a restarted LNS can
  // replay them (ADR-0006 §8.2). Handoffs past the transmit deadline or from
  // a previous host boot are excluded. An already submitted handoff can
  // still receive an outcome until its TX_ACK correlation expires.
  PendingHandoffPage listPendingHandoffs(1: RequestContext ctx,
                                         2: PageRequest page)
    throws (1: InvalidArgument invalid, 2: Overloaded overloaded,
            3: Unavailable unavailable)

  // Liveness and storage health. Storage failure is reported as DEGRADED,
  // not raised.
  JoinHealth health(1: RequestContext ctx)
    throws (1: InvalidArgument invalid, 2: Overloaded overloaded)
  // Change JoinEUI for future joins, keeping the AppKey and nonce history.
  // Idempotent by ctx.request_id.
  Credential setCredentialJoinEui(1: RequestContext ctx,
                                     2: Id tenant_id,
                                     3: Eui64 dev_eui,
                                     4: CredentialRef credential_ref,
                                     5: Eui64 join_eui)
    throws (1: InvalidArgument invalid, 2: NotFound not_found,
            3: Conflict conflict, 4: Overloaded overloaded,
            5: Unavailable unavailable)

  // Delete an unreferenced device credential and its unused join state.
  // Retained handoffs or consumed DevNonces raise ResourceInUse.
  // Idempotent by ctx.request_id.
  void deleteDeviceCredential(1: RequestContext ctx,
                               2: Id tenant_id,
                               3: Eui64 dev_eui,
                               4: CredentialRef credential_ref)
    throws (1: InvalidArgument invalid, 2: NotFound not_found,
            3: Conflict conflict, 4: ResourceInUse in_use,
            5: Overloaded overloaded, 6: Unavailable unavailable)

}
