// Tagline v1 payload schemas, bindings and dry-run codecs (ADR-0007 §10).

namespace py tagline.rpc.v1

include "common.thrift"

// Traffic direction used to resolve a payload schema binding.
enum PayloadDirection {
  UNKNOWN = 0,
  // Device-to-network application payload.
  UPLINK = 1,
  // Network-to-device application payload.
  DOWNLINK = 2
}

// Reference to an immutable schema version in the authenticated tenant.
struct PayloadSchemaRef {
  // Descriptor ID matching [a-z0-9][a-z0-9._-]{0,127}.
  1: required string schema_id
  // Descriptor version, at least 1.
  2: required i32 version
  // "sha256:" followed by 64 lowercase hex digits over the canonical
  // descriptor bytes. Always set on output; optional pin on input.
  3: optional string content_hash
}

// An immutable registered schema version. Output only.
struct PayloadSchema {
  // Identity and content hash of this schema version.
  1: required PayloadSchemaRef ref
  // Tenant that owns this schema.
  2: required common.Id tenant_id
  // Descriptor format identifier, "wiretype/1".
  3: required string format
  // Canonical UTF-8 JSON descriptor, at most 64 KiB.
  4: required string descriptor
  // Registration time in milliseconds since the Unix epoch (UTC).
  5: required common.Timestamp created_at
}

// One page of the authenticated tenant's schema versions. Output only.
struct PayloadSchemaPage {
  // Schema versions in this page; at most the requested page limit.
  1: required list<PayloadSchema> schemas
  // Opaque, tenant-bound cursor; absent on the last page.
  2: optional string next_cursor
}

// Raw type of a decoded leaf.
enum ValueKind {
  UNKNOWN = 0,
  // Integer leaf.
  INTEGER = 1,
  // Boolean leaf.
  BOOLEAN = 2,
  // Byte string leaf.
  BYTES = 3
}

// A decoded leaf. Exactly one raw value field is set, as selected by kind.
struct DecodedValue {
  // Canonical path: dot-separated field names with zero-based decimal array
  // indices in brackets, e.g. flags.status or readings[2].temp. Field names
  // match [a-z][a-z0-9_]{0,63}; indices have no leading zeros.
  1: required string path
  // Selects the raw value field.
  2: required ValueKind kind
  // Raw integer (absolute value less than 2^48); present iff kind is INTEGER.
  3: optional i64 integer_value
  // Raw boolean; present iff kind is BOOLEAN, including when false.
  4: optional bool boolean_value
  // Raw bytes, at most 1024 bytes; present iff kind is BYTES.
  5: optional binary bytes_value
  // Exact normalized decimal string; present iff scale or offset applies.
  6: optional string normalized_decimal
  // Correctly rounded double parsed from normalized_decimal; same presence.
  7: optional double normalized_value
  // Printable ASCII unit; present when the descriptor supplies one.
  8: optional string unit
  // Printable ASCII symbol; present when the raw value has a symbol mapping.
  9: optional string symbol
}

// Outcome of resolving and decoding an application payload.
enum DecodeStatus {
  UNKNOWN = 0,
  // The payload decoded successfully.
  DECODED = 1,
  // No schema was resolved for this payload.
  NO_SCHEMA = 2,
  // A schema was resolved and decoding failed.
  FAILED = 3
}

// The first error in decode order (ADR-0007 §5.7).
struct PayloadError {
  // Machine-readable wiretype decode error code.
  1: required string code
  // Zero-based byte offset from the beginning of the payload.
  2: required i32 byte_offset
  // Bit offset within that byte (0..7); present for errors at a bit position.
  3: optional i32 bit_offset
  // Canonical path (DecodedValue.path); absent if no field applies.
  4: optional string path
}

// Decode outcome with status-dependent fields. Output only.
struct PayloadDecode {
  // Determines which result fields are present.
  1: required DecodeStatus status
  // Resolved schema version; present for DECODED and FAILED.
  2: optional PayloadSchemaRef schema
  // First decode error; present iff FAILED.
  3: optional PayloadError error
  // Leaves in pre-order, at most 1024; present iff DECODED, even when empty.
  4: optional list<DecodedValue> values
  // Bytes in the decoded prefix, excluding allowed trailing bytes.
  // Present iff DECODED.
  5: optional i32 consumed_bytes
}

// Identifies a binding within the tenant resolved from the request context.
struct PayloadBindingKey {
  // ID of the device profile in that tenant.
  1: required common.Id device_profile_id
  // Application payload direction, UPLINK or DOWNLINK.
  2: required PayloadDirection direction
  // Application FPort, 1..223.
  3: required i32 fport
}

// Current schema binding for a device profile, direction and FPort.
struct PayloadBinding {
  // ID of the bound device profile in the authenticated tenant.
  1: required common.Id device_profile_id
  // Application payload direction, UPLINK or DOWNLINK.
  2: required PayloadDirection direction
  // Application FPort, 1..223.
  3: required i32 fport
  // Immutable schema version selected by this binding.
  4: required PayloadSchemaRef schema
  // Current binding revision for optimistic concurrency.
  5: required i64 revision
  // Creation time in milliseconds since the Unix epoch (UTC).
  6: required common.Timestamp created_at
  // Last modification time in milliseconds since the Unix epoch (UTC).
  7: required common.Timestamp updated_at
}

// Create a binding or replace its schema using optimistic concurrency.
struct PayloadBindingWrite {
  // Device profile, direction and FPort to bind within the tenant.
  1: required PayloadBindingKey key
  // Schema version to bind within the same tenant.
  2: required PayloadSchemaRef schema
  // Absent to create only. Present to replace only if the revision matches.
  3: optional i64 expected_revision
}

// One page of bindings for a device profile. Output only.
struct PayloadBindingPage {
  // Bindings in this page; at most the requested page limit.
  1: required list<PayloadBinding> bindings
  // Opaque, tenant-bound cursor; absent on the last page.
  2: optional string next_cursor
}

// An encode input leaf. Supply exactly one raw value field matching the
// schema at path. An input list contains at most 1024 leaves, with unique paths.
struct PayloadValueInput {
  // Canonical leaf path, using the syntax of DecodedValue.path.
  1: required string path
  // Raw integer (absolute value less than 2^48); present for integer leaves.
  2: optional i64 integer_value
  // Raw boolean; present for boolean leaves, including when false.
  3: optional bool boolean_value
  // Raw bytes, at most 1024 bytes; present for byte string leaves.
  4: optional binary bytes_value
}

// Tenant-scoped payload schema registry, bindings and dry-run codecs.
// Common failures are invalid credentials (Unauthenticated), insufficient
// scope or tenant access (PermissionDenied), request or rate limits
// (Overloaded), and unavailable storage (Unavailable).
service PayloadSchemaService {
  // Registers a wiretype/1 JSON descriptor of at most 64 KiB. Requires
  // `schemas:write`. Stores canonical JSON and returns the existing version
  // if its canonical content hash matches. A different hash for the same
  // schema ID and version raises Conflict "immutable_version".
  // Accepts `ctx.idempotency_key` (24-hour replay); reuse with a different
  // request raises Conflict "idempotency_key_reused".
  // Descriptor errors raise InvalidArgument with field set to the JSON
  // Pointer (empty for the document root) and reason set to the descriptor
  // error code. The tenant's schema quota raises InvalidArgument
  // (field "descriptor", reason "quota_exceeded").
  PayloadSchema registerSchema(1: common.RequestContext ctx,
                               2: string descriptor)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.Conflict conflict,
            5: common.Overloaded overloaded,
            6: common.Unavailable unavailable)

  // Returns the specified version in the authenticated tenant. Requires
  // `schemas:read`. ID syntax and version bounds are those of PayloadSchemaRef.
  // Invalid IDs or versions raise InvalidArgument ("malformed" or
  // "out_of_range", respectively). Missing or cross-tenant versions raise
  // NotFound "payload_schema".
  PayloadSchema getSchema(1: common.RequestContext ctx,
                          2: string schema_id,
                          3: i32 version)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.Overloaded overloaded,
            6: common.Unavailable unavailable)

  // Lists the tenant's schema versions using PageRequest limits and cursors.
  // Requires `schemas:read`. An invalid page limit or cursor raises
  // InvalidArgument ("out_of_range" or "malformed", respectively).
  PayloadSchemaPage listSchemas(1: common.RequestContext ctx,
                                2: common.PageRequest page)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.Overloaded overloaded,
            5: common.Unavailable unavailable)

  // Creates a binding when expected_revision is absent, or replaces the
  // schema when it matches the current revision. Requires `schemas:write`.
  // Creating an existing binding raises Conflict "already_exists"; a stale
  // revision raises Conflict "revision_mismatch". Both report current_revision.
  // Missing or cross-tenant references raise NotFound "device_profile" or
  // "payload_schema"; a missing binding on replacement raises NotFound
  // "payload_binding". An FPort outside 1..223 raises InvalidArgument
  // (field "binding.key.fport", reason "out_of_range").
  PayloadBinding putBinding(1: common.RequestContext ctx,
                            2: PayloadBindingWrite binding)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.Conflict conflict,
            6: common.Overloaded overloaded,
            7: common.Unavailable unavailable)

  // Lists bindings for the given tenant-owned profile using PageRequest
  // limits and cursors. Requires `schemas:write`. A missing or cross-tenant
  // profile raises NotFound "device_profile". An invalid profile ID or
  // cursor raises InvalidArgument "malformed"; an invalid page limit raises
  // InvalidArgument "out_of_range".
  PayloadBindingPage listBindings(1: common.RequestContext ctx,
                                  2: common.Id device_profile_id,
                                  3: common.PageRequest page)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.Overloaded overloaded,
            6: common.Unavailable unavailable)

  // Deletes a binding only if expected_revision matches. Requires
  // `schemas:write`. A stale revision raises Conflict "revision_mismatch"
  // with current_revision. A missing or cross-tenant profile raises NotFound
  // "device_profile"; a missing binding raises NotFound "payload_binding".
  // An FPort outside 1..223 raises InvalidArgument (field "key.fport",
  // reason "out_of_range"). ResourceInUse denotes a deletion blocked by
  // dependent resources.
  void deleteBinding(1: common.RequestContext ctx,
                     2: PayloadBindingKey key,
                     3: i64 expected_revision)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.Conflict conflict,
            6: common.ResourceInUse in_use,
            7: common.Overloaded overloaded,
            8: common.Unavailable unavailable)

  // Dry-run decode with the specified schema version. Requires
  // `schemas:read`. A missing or cross-tenant version, or a valid hash pin
  // that does not match, raises NotFound "payload_schema". A malformed schema
  // reference raises InvalidArgument. The descriptor's payload length limit
  // is at most 1024 bytes. Decode errors, including exceeding that limit,
  // return FAILED with the first PayloadError. Success returns DECODED.
  PayloadDecode decodePayload(1: common.RequestContext ctx,
                              2: PayloadSchemaRef schema,
                              3: binary payload)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.Overloaded overloaded,
            6: common.Unavailable unavailable)

  // Dry-run encode with the specified schema version and at most 1024
  // leaves. Requires `schemas:read`. A missing or cross-tenant version,
  // or a valid hash pin that does not match, raises NotFound "payload_schema".
  // A malformed schema reference raises InvalidArgument. Encode errors raise
  // InvalidArgument with field set to the leaf path (or "values" for a
  // list-wide error) and reason set to the wiretype encode error code.
  // The encoded payload is bounded by the descriptor (at most 1024 bytes).
  binary encodePayload(1: common.RequestContext ctx,
                       2: PayloadSchemaRef schema,
                       3: list<PayloadValueInput> values)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.Overloaded overloaded,
            6: common.Unavailable unavailable)

  // Deletes a schema version that nothing uses. Requires `schemas:write`.
  // Argument rules are those of getSchema; a missing or cross-tenant version
  // raises NotFound "payload_schema". Bindings and retained uplinks and
  // downlinks that refer to the version raise ResourceInUse: their payloads
  // could not be decoded without it. The dependents are of type
  // "payload_binding" (ID "<device profile>/<direction>/<fport>"), "uplink"
  // and "downlink"; of the last two, one is given. The ID and version may be
  // registered again afterwards, with any definition. An application event
  // that refers to a deleted version reports NO_SCHEMA.
  void deleteSchema(1: common.RequestContext ctx,
                    2: string schema_id,
                    3: i32 version)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.ResourceInUse in_use,
            6: common.Overloaded overloaded,
            7: common.Unavailable unavailable)
}
