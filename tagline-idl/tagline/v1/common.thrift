// Tagline v1 API: shared typedefs, request context, pagination, errors and
// shared enums (ADR-0006 §10.1, §10.2).
//
// Compatibility (ADR-0006 §10.1): never reuse or renumber a field ID; a
// removed field is kept as a comment `// N: reserved (was ...)`. New struct
// fields are optional. New enum values are additive; clients map values they
// do not know to UNKNOWN. Breaking changes go to a new namespace (v2).
//
// Enum convention: value 0 is UNKNOWN in every enum. The server never sends
// UNKNOWN and rejects it on input with InvalidArgument.

namespace py tagline.rpc.v1

// ---------------------------------------------------------------------------
// Typedefs
// ---------------------------------------------------------------------------

// EUI-64 (DevEUI, JoinEUI, gateway EUI) as exactly 16 lowercase hexadecimal
// digits, most significant byte first, no separators: ^[0-9a-f]{16}$.
// The server rejects any other spelling with InvalidArgument; SDKs normalize
// case and separators client-side.
typedef string Eui64

// Resource identifier chosen by the client or server, validated as
// ^[a-z0-9][a-z0-9-]{0,62}$ (1 to 63 characters, lowercase ASCII letters,
// digits and '-', not starting with '-'). Identifiers are unique within their
// resource type and tenant.
typedef string Id

// Instant in UTC as signed milliseconds since 1970-01-01T00:00:00Z (Unix
// epoch, leap seconds ignored). Server-generated timestamps are wall-clock
// readings for display and audit only; ordering uses cursors and revisions.
typedef i64 Timestamp

// LoRaWAN device address (DevAddr, 32 bits) as exactly 8 lowercase
// hexadecimal digits, most significant byte first: ^[0-9a-f]{8}$ (Pigeon
// `dev_addr`). Server-assigned; never writable through the API.
typedef string DevAddr

// Optimistic-concurrency revision of a configuration resource: starts at 1
// on create and increases by 1 on every successful update (Pigeon `revision`
// / `If-Match`). Read-only on outputs; sent as `expected_revision` on updates.
typedef i64 Revision

// ---------------------------------------------------------------------------
// Request context and pagination
// ---------------------------------------------------------------------------

// First argument (field 1, named `ctx`) of every service method. Thrift
// Binary carries no headers, so authentication and request metadata travel
// here. The tenant is taken from the authenticated key, never from method
// arguments.
struct RequestContext {
  // API key `tgl_<id>_<secret>` (ADR-0006 §10.5); bearer credential, never
  // echoed, logged or stored in plaintext. Missing, malformed, unknown,
  // revoked or expired keys raise Unauthenticated.
  1: required string api_key
  // Client-chosen request identifier for logs and audit events: 1 to 128
  // printable ASCII characters (0x21..0x7e). The server generates one when
  // absent. Never used for idempotency.
  2: optional string request_id
  // Idempotency key for creates and enqueues (ADR-0006 §10.2): 1 to 128
  // printable ASCII characters (0x21..0x7e), scoped to the authenticated key's
  // tenant and the method. A repeated key with the same request replays the
  // stored result for 24 h; with a different request it raises Conflict.
  // Ignored by methods that document no idempotency.
  3: optional string idempotency_key
  // Tenant to act on, accepted only for keys with the `operator` scope;
  // tenant-bound keys that set it raise PermissionDenied. Methods that are
  // not tenant-scoped (SystemService, TenantService) reject it with
  // InvalidArgument.
  4: optional Id acting_tenant_id
  // W3C Trace Context `traceparent` of the caller's current span (ADR-0008),
  // e.g. "00-<32 hex trace-id>-<16 hex parent-id>-<2 hex flags>". The server
  // continues that trace. Advisory: an absent, malformed or unsupported value
  // is ignored and never fails the request. Never carries credentials.
  5: optional string traceparent
  // W3C Trace Context `tracestate` (vendor key=value list, at most 512
  // bytes), read only together with a valid traceparent. An invalid value is
  // discarded. Never put secrets or personal data here.
  6: optional string tracestate
}

// Cursor pagination for list methods. Results carry `next_cursor`, absent on
// the last page. Order is stable and documented per list method.
struct PageRequest {
  // Maximum items to return, 1..100; default 50 when absent. Out-of-range
  // values raise InvalidArgument (field "page.limit").
  1: optional i32 limit
  // Opaque cursor from a previous result's `next_cursor`; absent for the
  // first page. Cursors are stable and bound to the tenant and list method;
  // a foreign, tampered or expired cursor raises InvalidArgument
  // (field "page.cursor"). At most 512 bytes.
  2: optional string cursor
}

// Reference to another resource, used to report dependents in ResourceInUse.
struct ResourceRef {
  // Resource type in lowercase snake case, e.g. "device", "gateway",
  // "device_profile", "application", "downlink".
  // Reserved by ADR-0009: "integration" and "delivery_event".
  1: required string resource
  // Identifier of the resource: an Id, or an Eui64 for EUI-keyed resources.
  2: required string id
}

// ---------------------------------------------------------------------------
// Exceptions (ADR-0006 §10.2 error table). Every method declares in `throws`
// exactly the exceptions it can raise. Unexpected server failures are
// TApplicationException INTERNAL_ERROR carrying only the request ID.
// Exception texts never contain key material, payloads or secrets.
// ---------------------------------------------------------------------------

// Missing, unknown, revoked or expired API key (Pigeon 401). The reason does
// not distinguish unknown from revoked or expired keys.
exception Unauthenticated {
  // Machine-readable reason: "missing" (empty api_key) or "invalid"
  // (malformed, unknown, revoked or expired). Clients must accept other
  // values as additive.
  1: required string reason
}

// The key is valid but lacks the scope or tenant access the method needs
// (Pigeon 403).
exception PermissionDenied {
  // Scope that would allow the call, per ADR-0006 §10.5, e.g.
  // "devices:write" or "operator".
  1: required string required_scope
}

// A request value failed validation (Pigeon 400 / 422).
exception InvalidArgument {
  // Dotted path of the offending argument or field, e.g. "device.dev_eui",
  // "page.limit", "ctx.acting_tenant_id".
  1: required string field
  // Machine-readable reason in lowercase snake case, e.g. "malformed",
  // "out_of_range", "too_long", "unknown_enum_value", "missing".
  2: required string reason
}

// The resource does not exist or belongs to another tenant (Pigeon 404).
// Cross-tenant resources are indistinguishable from absent ones.
exception NotFound {
  // Resource type in lowercase snake case, as in ResourceRef.resource.
  1: required string resource
  // Identifier as supplied by the caller.
  2: required string id
}

// Revision mismatch or duplicate (Pigeon 409 `revision_conflict`, duplicate
// create, idempotency key reused with a different request).
exception Conflict {
  // Machine-readable reason: "revision_mismatch", "already_exists" or
  // "idempotency_key_reused"; clients must accept other values as additive.
  1: required string reason
  // Current revision of the resource; present for "revision_mismatch".
  2: optional Revision current_revision
}

// Delete blocked by dependent resources (Pigeon 409 `resource_in_use`,
// `ON DELETE RESTRICT`).
exception ResourceInUse {
  // Some of the blocking dependents, at most 20 entries, ordered by
  // resource then id; non-empty.
  1: required list<ResourceRef> dependents
}

// A bounded queue or rate limit is full (Pigeon 429 / 503). The request had
// no effect and may be retried.
exception Overloaded {
  // Suggested wait before retrying, in milliseconds, 0..60000.
  1: required i64 retry_after_ms
}

// A required backend is down: storage or the join service (Pigeon 503). The
// request had no effect unless stated otherwise by the method.
exception Unavailable {
  // Machine-readable reason: "storage_unavailable" or
  // "join_service_unavailable"; clients must accept other values as additive.
  1: required string reason
}

// ---------------------------------------------------------------------------
// Shared enums (initial profile, ADR-0006 §2: LoRaWAN 1.0.4, EU868, Class A,
// OTAA, Semtech UDP). Further values are additive.
// ---------------------------------------------------------------------------

// Regional parameters band (Pigeon `region`).
enum Region {
  UNKNOWN = 0
  // EU863-870 per RP002-1.0.4.
  EU868 = 1
}

// LoRaWAN link-layer version (Pigeon `lorawan_version`).
enum LorawanVersion {
  UNKNOWN = 0
  // LoRaWAN TS001-1.0.4.
  V1_0_4 = 1
}

// End-device class (Pigeon `device_class`).
enum DeviceClass {
  UNKNOWN = 0
  // Class A: downlinks only in receive windows after an uplink.
  A = 1,
  // Class B: scheduled unicast ping slots.
  B = 2,
  // Class C: immediate downlinks (TS001-1.0.4 section 15).
  C = 3
}

// End-device activation mode (Pigeon `activation_mode`).
enum ActivationMode {
  UNKNOWN = 0
  // Over-the-air activation with a Join procedure.
  OTAA = 1
}

// Gateway transport protocol (Pigeon gateway `transport`).
enum GatewayTransport {
  UNKNOWN = 0
  // Semtech UDP packet forwarder (GWMP).
  SEMTECH_UDP = 1,
  // LoRa Basics Station.
  BASIC_STATION = 2
}
