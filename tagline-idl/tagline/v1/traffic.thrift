// Tagline v1 API: uplink records, the downlink queue, application events
// and the audit log (ADR-0006 §8, §10.1, §10.2, §10.4; Pigeon
// `/uplinks`, `/downlinks`, `/tenants/{tenantId}/devices/{devEui}/downlinks`,
// `/events`, decision `LID-008`).
//
// Scopes (ADR-0006 §10.5): uplinks use `uplinks:read`; downlinks use
// `downlinks:read` / `downlinks:write`; application events and the audit
// log use `events:read`.
//
// Radio values: a "data rate" is the Semtech packet-forwarder `datr`
// spelling, "SF<7..12>BW<125|250>" for LoRa (e.g. "SF7BW125") or the FSK
// bit rate in decimal (e.g. "50000"); a "coding rate" is "4/5".."4/8";
// frequencies are in Hz; concentrator timestamps are the gateway's 32-bit
// microsecond counter `tmst` (0..4294967295, wraps), never wall-clock time.
//
// Traffic is read-only through the API except for enqueueing and
// cancelling downlinks: uplinks, receptions, attempts, frame counters and
// session state are written only by the radio path
// (Pigeon DATABASE.md "Mutation rules"). Records are retained for a bounded,
// deployment-configured period; a purged record raises NotFound.
//
// No method returns session keys, root keys, nonces or credential
// references. All services act on the authenticated tenant
// (`ctx.acting_tenant_id` for operator keys); records of other tenants
// raise NotFound.

namespace py tagline.rpc.v1

include "common.thrift"
include "payloads.thrift"

// ---------------------------------------------------------------------------
// Shared radio types
// ---------------------------------------------------------------------------

// Receive window of a Class A downlink (Pigeon `rx_window` 1 or 2; the
// values equal the window number).
enum RxWindow {
  UNKNOWN = 0
  // RX1: uplink channel, RX1 delay after the uplink.
  RX1 = 1
  // RX2: fixed network-policy frequency and data rate; not used by the
  // initial profile (ADR-0006 §8.3) but recorded if a later profile does.
  RX2 = 2
}

// One gateway observation of an accepted uplink (Pigeon
// `uplink_receptions`). Output only.
struct UplinkReception {
  // Gateway that received the frame, in the same tenant.
  1: required common.Eui64 gateway_eui
  // Concentrator timestamp `tmst` in microseconds, 0..4294967295; absent
  // when the gateway did not report one.
  2: optional i64 concentrator_tmst
  // Receive frequency in Hz.
  3: required i64 frequency_hz
  // Data rate, a data rate (see file header).
  4: required string data_rate
  // Coding rate, a coding rate; absent when not reported.
  5: optional string coding_rate
  // Concentrator IF channel, 0..255; absent when not reported.
  6: optional i32 channel
  // RSSI in dBm, -200..0; absent when not reported.
  7: optional i32 rssi
  // LoRa SNR in dB, -30.0..+30.0; absent when not reported.
  8: optional double snr
  // Server time the gateway observation arrived, ms since epoch (UTC); for
  // display only, not radio scheduling.
  9: required common.Timestamp received_at
  // Opaque Station uplink timestamp, if reported.
  10: optional i64 station_xtime
  // Opaque Station radio context, if reported.
  11: optional i64 station_rctx
}

// LoRaWAN message type of an accepted uplink (Pigeon `mtype`, e.g.
// "UnconfirmedDataUp").
enum UplinkMType {
  UNKNOWN = 0
  // UnconfirmedDataUp (MType 010).
  UNCONFIRMED_DATA_UP = 1
  // ConfirmedDataUp (MType 100).
  CONFIRMED_DATA_UP = 2
}

// ---------------------------------------------------------------------------
// Uplinks
// ---------------------------------------------------------------------------

// Accepted, authenticated uplink frame with all its gateway receptions
// (Pigeon `uplink_frames` + `uplink_receptions`). Output only.
struct Uplink {
  // Uplink identifier assigned by the server when the frame was accepted.
  1: required common.Id id
  // Owning tenant, read-only.
  2: required common.Id tenant_id
  // Device that sent the frame.
  3: required common.Eui64 dev_eui
  // Activation (session) that authenticated the frame.
  4: required common.Id activation_id
  // Trace identifier of the radio path, unique per tenant; 1 to 128
  // printable ASCII characters. Also used in events and logs.
  5: required string correlation_id
  // Device address of the session.
  6: required common.DevAddr dev_addr
  // Message type.
  7: required UplinkMType mtype
  // Reconstructed 32-bit uplink frame counter, 0..4294967295.
  8: required i64 fcnt_up
  // FPort, 0..223; absent when the frame has no FPort (no FRMPayload).
  // 0 carries MAC commands only.
  9: optional i32 fport
  // True for ConfirmedDataUp; always equal to mtype == CONFIRMED_DATA_UP.
  10: required bool confirmed
  // Complete PHYPayload as received (MHDR..MIC), 12..255 bytes. Contains
  // the encrypted FRMPayload and the MIC, never a key.
  11: required binary phy_payload
  // Decrypted application payload (FRMPayload for FPort 1..223), 0..242
  // bytes; absent when fport is absent or 0.
  12: optional binary application_payload
  // Server time the frame was accepted, ms since epoch (UTC).
  13: required common.Timestamp received_at
  // Gateway receptions kept by deduplication, 1..16 entries (ADR-0006
  // §8.1), ordered best first (SNR, RSSI, earlier receipt, gateway EUI).
  14: required list<UplinkReception> receptions
  // Read-time decode outcome against the schema pinned at acceptance.
  // Present iff application_payload is present, including NO_SCHEMA.
  15: optional payloads.PayloadDecode payload_decode
}

// One page of UplinkService.listUplinks. Output only.
struct UplinkPage {
  // Uplinks of the tenant ordered newest first (received_at descending,
  // then id descending); at most `page.limit`.
  1: required list<Uplink> uplinks
  // Cursor for the next page; absent on the last page.
  2: optional string next_cursor
}

// Retained accepted uplinks of the authenticated tenant. Read only.
service UplinkService {
  // Lists retained uplinks with their receptions. Requires `uplinks:read`.
  UplinkPage listUplinks(1: common.RequestContext ctx,
                         2: common.PageRequest page)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.Overloaded overloaded,
            5: common.Unavailable unavailable)

  // Returns one uplink with all its receptions. Requires `uplinks:read`.
  Uplink getUplink(1: common.RequestContext ctx, 2: common.Id uplink_id)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.Overloaded overloaded,
            6: common.Unavailable unavailable)
}

// ---------------------------------------------------------------------------
// Downlinks
// ---------------------------------------------------------------------------

// Lifecycle of a queued downlink (Pigeon `downlink_queue.status`, same
// values and meaning).
enum DownlinkStatus {
  UNKNOWN = 0
  // Waiting for an uplink that opens a receive window. Cancellable.
  QUEUED = 1
  // Taken by the device actor for the current window; no frame counter
  // consumed yet. Returns to QUEUED if planning fails.
  CLAIMED = 2
  // Frame built, frame counter consumed and an attempt planned in one
  // transaction (ADR-0006 §8.3); never cancellable from here on.
  SCHEDULED = 3
  // Handed to the gateway (PULL_RESP sent); waiting for TX_ACK.
  SENT = 4
  // The gateway reported acceptance (TX_ACK `NONE`). Means "transmitted by
  // the gateway", not "received by the device". Terminal.
  ACKNOWLEDGED = 5
  // The gateway rejected the transmission or TX_ACK timed out. Terminal.
  FAILED = 6
  // `expires_at` passed before scheduling. Terminal.
  EXPIRED = 7
  // Cancelled through cancelDownlink before scheduling. Terminal.
  CANCELLED = 8
}

// Queue priority (Pigeon `priority`).
enum DownlinkPriority {
  UNKNOWN = 0
  // Default order: oldest first.
  NORMAL = 1
  // Claimed before NORMAL downlinks (after pending ACK obligations).
  HIGH = 2
}

// Outcome of one transmission attempt (Pigeon `downlink_attempts.status`).
enum DownlinkAttemptStatus {
  UNKNOWN = 0
  // Committed with frame and counter; not yet handed to the gateway.
  PLANNED = 1
  // PULL_RESP handed to the gateway socket; waiting for TX_ACK.
  SUBMITTED = 2
  // TX_ACK reported acceptance (`NONE`). Terminal.
  ACCEPTED = 3
  // TX_ACK reported an error, see `tx_ack_code`. Terminal.
  REJECTED = 4
  // No TX_ACK within the scheduled window plus 5 s (Pigeon `LID-007`).
  // Terminal.
  TIMEOUT = 5
}

// One transmission attempt of a downlink (Pigeon `downlink_attempts`).
// Output only; the transmitted PHYPayload and internal monotonic deadline
// are not exposed.
struct DownlinkAttempt {
  // Attempt number within the downlink, >= 1.
  1: required i32 attempt
  // Gateway selected for transmission; absent before selection.
  2: optional common.Eui64 gateway_eui
  // Receive window; absent before planning.
  3: optional RxWindow rx_window
  // Concentrator timestamp `tmst` of the transmission in microseconds,
  // 0..4294967295; absent before planning or for a Station attempt.
  4: optional i64 concentrator_tmst
  // Transmit frequency in Hz; absent before planning.
  5: optional i64 frequency_hz
  // Data rate, a data rate (see file header); absent before planning.
  6: optional string data_rate
  // Coding rate, a coding rate; absent before planning.
  7: optional string coding_rate
  // Transmit power in dBm, at most 16 (EU868); absent before planning.
  8: optional i32 power_dbm
  // Attempt outcome.
  9: required DownlinkAttemptStatus status
  // Semtech TX_ACK error code as reported by the gateway ("NONE",
  // "TOO_LATE", "TOO_EARLY", "COLLISION_PACKET", "COLLISION_BEACON",
  // "TX_FREQ", "TX_POWER", "GPS_UNLOCKED"; others possible); absent until a
  // TX_ACK arrives.
  10: optional string tx_ack_code
  // Creation time of the attempt, ms since epoch (UTC).
  11: required common.Timestamp created_at
  // Time the terminal outcome was recorded, ms since epoch (UTC); absent
  // while PLANNED or SUBMITTED.
  12: optional common.Timestamp completed_at
  // Opaque Station uplink timestamp used for this attempt.
  13: optional i64 station_xtime
  // Opaque Station radio context used for this attempt.
  14: optional i64 station_rctx
  // Delay from the Station uplink to RX1, in whole seconds.
  15: optional i32 rx_delay_s
  // Ping-slot transmit time in microseconds since the GPS epoch.
  16: optional i64 gps_time_us
  // Read-only. True for an immediate Class C transmission; absent for timed attempts.
  17: optional bool immediate
}

// Durable downlink queue entry with its attempts (Pigeon `downlink_queue`
// + `downlink_attempts`). Output only.
struct Downlink {
  // Downlink identifier, generated by the server on enqueue (common.Id
  // rules).
  1: required common.Id id
  // Owning tenant, read-only.
  2: required common.Id tenant_id
  // Target device.
  3: required common.Eui64 dev_eui
  // Activation the downlink is bound to; absent once no session applies.
  // A downlink never moves to another activation.
  4: optional common.Id activation_id
  // Client correlation identifier, unique within the tenant.
  5: required string correlation_id
  // FPort 1..223; absent only for server-created ACK-only intents
  // (`ack_required` without application data, Pigeon migration 010).
  6: optional i32 fport
  // True for a confirmed downlink; always false in the initial profile.
  7: required bool confirmed
  // Application payload (FRMPayload before encryption), 0..222 bytes.
  8: required binary payload
  // Queue priority.
  9: required DownlinkPriority priority
  // Current lifecycle state.
  10: required DownlinkStatus status
  // NFCntDown/AFCntDown consumed by scheduling, 0..4294967295; absent
  // until SCHEDULED. Never reused, even after FAILED (ADR-0006 §8.3).
  11: optional i64 frame_counter
  // True when the frame also carries the ACK of a confirmed uplink (Pigeon
  // migration 010 `ack_required`). Set by the radio path only.
  12: required bool ack_required
  // Expiry time, ms since epoch (UTC); absent = no expiry.
  13: optional common.Timestamp expires_at
  // Attempts ordered by attempt number; empty until SCHEDULED.
  14: required list<DownlinkAttempt> attempts
  // Enqueue time, ms since epoch (UTC).
  15: required common.Timestamp created_at
  // Time of the last state change, ms since epoch (UTC).
  16: required common.Timestamp updated_at
  // Pinned schema used to encode the payload at typed enqueue, including
  // its content hash. Absent for raw enqueues and server-created ACKs.
  17: optional payloads.PayloadSchemaRef payload_schema
}

// Request of DownlinkService.enqueueDownlink (Pigeon `DownlinkWrite`).
// Input only.
struct DownlinkEnqueue {
  // Target device; a missing or cross-tenant device raises NotFound
  // (resource "device"), a device without an active session raises
  // NotFound (resource "device_session").
  1: required common.Eui64 dev_eui
  // Client correlation identifier: 1 to 128 printable ASCII characters
  // (0x21..0x7e), unique within the tenant (Pigeon `UNIQUE (tenant_id,
  // correlation_id)`); a duplicate raises Conflict "already_exists".
  2: required string correlation_id
  // FPort, 1..223 (0 and 224..255 raise InvalidArgument "out_of_range").
  3: required i32 fport
  // Confirmed downlink flag (Pigeon default false). Only false is accepted
  // in the initial profile (ADR-0006 §8.3); true raises InvalidArgument
  // reason "unsupported_feature".
  4: required bool confirmed
  // Application payload, 1..222 bytes, and at most the EU868 maximum
  // payload of the session's current data rate (51 bytes at DR0..DR2, 115
  // at DR3, 222 at DR4..DR7); longer raises InvalidArgument (field
  // "downlink.payload", reason "too_long").
  5: required binary payload
  // Queue priority (Pigeon default NORMAL).
  6: required DownlinkPriority priority
  // Optional expiry, ms since epoch (UTC), in the future and at most 7 days
  // ahead; absent = no expiry. A downlink not scheduled by then becomes
  // EXPIRED.
  7: optional common.Timestamp expires_at
}

// One page of DownlinkService.listDownlinks. Output only.
struct DownlinkPage {
  // Queued and historical downlinks of the tenant ordered newest first
  // (created_at descending, then id descending); at most `page.limit`.
  1: required list<Downlink> downlinks
  // Cursor for the next page; absent on the last page.
  2: optional string next_cursor
}

// Class A application downlinks of the authenticated tenant.
service DownlinkService {
  // Queues a downlink for the device's active session (status QUEUED) and
  // returns it; it is sent in RX1 after a later uplink. Requires
  // `downlinks:write`. Accepts `ctx.idempotency_key` (ADR-0006 §10.2): a
  // retry with the same key and request replays the Downlink as stored at
  // enqueue time (use getDownlink for the current state); the same key with
  // a different request raises Conflict "idempotency_key_reused". Conflict
  // "already_exists" names a reused correlation_id. Overloaded when the
  // device's bounded queue is full.
  Downlink enqueueDownlink(1: common.RequestContext ctx,
                           2: DownlinkEnqueue downlink)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.Conflict conflict,
            6: common.Overloaded overloaded,
            7: common.Unavailable unavailable)

  // Lists queued and historical downlinks with their attempts. Requires
  // `downlinks:read`.
  DownlinkPage listDownlinks(1: common.RequestContext ctx,
                             2: common.PageRequest page)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.Overloaded overloaded,
            5: common.Unavailable unavailable)

  // Returns one downlink with its attempts. Requires `downlinks:read`.
  Downlink getDownlink(1: common.RequestContext ctx,
                       2: common.Id downlink_id)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.Overloaded overloaded,
            6: common.Unavailable unavailable)

  // Cancels a downlink that has not consumed a frame counter (status
  // QUEUED, or CLAIMED without frame_counter) and returns it with status
  // CANCELLED. Any other status, including an already cancelled downlink,
  // raises Conflict "not_cancellable" and changes nothing; a consumed
  // counter is never rolled back. Requires `downlinks:write`.
  Downlink cancelDownlink(1: common.RequestContext ctx,
                          2: common.Id downlink_id)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.Conflict conflict,
            6: common.Overloaded overloaded,
            7: common.Unavailable unavailable)

  // Queues a Class A downlink using the profile's bound DOWNLINK schema.
  // Requires `downlinks:write`. Uses enqueueDownlink's validation,
  // exceptions and 24 h idempotency semantics, including replay of the
  // stored result. After authorization and active-session lookup, checks
  // the binding for the device profile and FPort. A missing binding or
  // mismatched schema ID, version or supplied hash raises InvalidArgument
  // (field "downlink.schema", reason "schema_not_bound"). Encoding errors
  // use InvalidArgument with field "values" or the leaf path and the
  // encode error code as reason. Checks the encoded payload against the
  // same byte limits as enqueueDownlink before queuing it with its schema.
  // Excess bytes raise InvalidArgument (field "downlink.payload", reason
  // "too_long").
  Downlink enqueueTypedDownlink(1: common.RequestContext ctx,
                                2: TypedDownlinkEnqueue downlink)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.Conflict conflict,
            6: common.Overloaded overloaded,
            7: common.Unavailable unavailable)
}

// ---------------------------------------------------------------------------
// Application events (long-poll, ADR-0006 §10.4)
// ---------------------------------------------------------------------------

// Type of an application event. The event's `version` versions the
// fields of each type.
enum EventType {
  UNKNOWN = 0
  // "application.uplink" v2 (extends Pigeon `LID-008`): an accepted data uplink;
  // `uplink` is present.
  APPLICATION_UPLINK = 1
  // "application.join": a device joined and a new activation became
  // active; no type-specific struct.
  APPLICATION_JOIN = 2
  // "application.downlink": a downlink reached a terminal status
  // (ACKNOWLEDGED, FAILED, EXPIRED or CANCELLED); `downlink` is present.
  APPLICATION_DOWNLINK = 3
}

// Best gateway reception of an uplink event (Pigeon `LID-008`
// `best_reception`). Output only.
struct ReceptionSummary {
  // Gateway with the best reception.
  1: required common.Eui64 gateway_eui
  // RSSI in dBm, -200..0; absent when not reported.
  2: optional i32 rssi
  // LoRa SNR in dB, -30.0..+30.0; absent when not reported.
  3: optional double snr
  // Receive frequency in Hz.
  4: required i64 frequency_hz
  // Data rate, a data rate (see file header).
  5: required string data_rate
}

// Fields of an "application.uplink" v2 event (extends Pigeon `LID-008`).
// Output only.
struct UplinkEventData {
  // Uplink record, readable with UplinkService.getUplink while retained.
  1: required common.Id uplink_id
  // Accepted 32-bit uplink frame counter, 0..4294967295.
  2: required i64 fcnt_up
  // Application port, 1..223.
  3: required i32 fport
  // Decrypted application payload, 0..242 bytes (Pigeon Base64
  // `payload_base64`; raw bytes here).
  4: required binary payload
  // Server time the frame was accepted, ms since epoch (UTC); not radio
  // scheduling time.
  5: required common.Timestamp received_at
  // Best reception chosen by deduplication.
  6: required ReceptionSummary best_reception
  // Read-time decode outcome for the payload, including NO_SCHEMA.
  // Present in version 2 events; absent in version 1 events.
  7: optional payloads.PayloadDecode payload_decode
}

// Fields of an "application.downlink" event. Output only.
struct DownlinkEventData {
  // Downlink record, readable with DownlinkService.getDownlink.
  1: required common.Id downlink_id
  // Terminal status reached: ACKNOWLEDGED, FAILED, EXPIRED or CANCELLED.
  2: required DownlinkStatus status
  // Frame counter used, 0..4294967295; absent when never scheduled.
  3: optional i64 frame_counter
  // Semtech TX_ACK code of the last attempt; absent without TX_ACK.
  4: optional string tx_ack_code
}

// One application event, written in the transaction that committed the
// uplink, join or downlink outcome (Tagline `application_events`). Never
// contains keys, full session state, credential references or raw gateway
// JSON. Delivery is at-least-once: deduplicate by `event_id`. Output only.
struct Event {
  // Position of this event in the tenant's stream; pass it as
  // `after_cursor` to resume after it. Opaque, at most 512 bytes.
  1: required string cursor
  // Stable unique event ID within the tenant; for APPLICATION_UPLINK the
  // authenticated-uplink identity (Pigeon `LID-008` `event_id`). 1 to 128
  // printable ASCII characters.
  2: required string event_id
  // Event type (named `event_type` because `type` is an OCaml keyword).
  3: required EventType event_type
  // Schema version of the type's fields. New APPLICATION_UPLINK events
  // use 2; APPLICATION_JOIN and APPLICATION_DOWNLINK use 1.
  4: required i32 version
  // Owning tenant.
  5: required common.Id tenant_id
  // Application of the device's profile at commit time.
  6: required common.Id application_id
  // Device (Pigeon `device_id` and `dev_eui`; the device ID is its DevEUI).
  7: required common.Eui64 dev_eui
  // Activation (session) of the event.
  8: required common.Id activation_id
  // Device address of the activation.
  9: required common.DevAddr dev_addr
  // Trace identifier shared with the uplink, downlink and logs; 1 to 128
  // printable ASCII characters.
  10: required string correlation_id
  // Commit time, ms since epoch (UTC).
  11: required common.Timestamp created_at
  // Present iff event_type is APPLICATION_UPLINK.
  20: optional UplinkEventData uplink
  // Present iff event_type is APPLICATION_DOWNLINK.
  21: optional DownlinkEventData downlink
}

// Result of EventService.poll. Output only.
struct EventBatch {
  // Events after `after_cursor` in commit order, at most `max_events`;
  // empty when `wait_ms` elapsed without events.
  1: required list<Event> events
  // Cursor to pass as the next `after_cursor`: the last event's cursor, or
  // the cursor that was polled when `events` is empty. Opaque, at most 512
  // bytes.
  2: required string next_cursor
  // True when events after `after_cursor` were removed by retention before
  // this poll; the batch then starts at the oldest retained event and the
  // client has missed events.
  3: required bool truncated
}

// Category of an AuditEvent (Pigeon Event `category`).
enum AuditCategory {
  UNKNOWN = 0
  // Management write recorded in `audit_events`.
  AUDIT = 1
  // 2: reserved (DELIVERY, removed by ADR-0009).
}

// Outcome of an audited management request (Pigeon `audit_events.result`).
enum AuditResult {
  UNKNOWN = 0
  // The write committed.
  SUCCESS = 1
  // Rejected by authorization.
  DENIED = 2
  // Rejected by validation.
  INVALID = 3
  // Rejected by a revision or uniqueness conflict.
  CONFLICT = 4
  // Failed for another reason.
  FAILED = 5
}

// DeliveryStatus values 0 (UNKNOWN), 1 (PENDING), 2 (PUBLISHING),
// 3 (PUBLISHED), 4 (FAILED), 5 (DEAD_LETTER) are reserved by ADR-0009.

// Read projection over immutable audit history. Output only.
// Never contains request bodies, secrets or payloads.
struct AuditEvent {
  // Event identifier, unique within the tenant.
  1: required string id
  // Owning tenant; audit history outlives a deleted tenant (Pigeon
  // migration 008).
  2: required common.Id tenant_id
  // Audit record.
  3: required AuditCategory category
  // The action in lowercase snake case ("create", "update",
  // "delete", "revoke", "bootstrap", ...). Clients must accept other values.
  4: required string event_type
  // Affected resource type in lowercase snake case, as in
  // common.ResourceRef.resource ("device", "uplink", ...).
  5: required string resource_type
  // Affected resource identifier (an Id or an Eui64).
  6: required string resource_id
  // Request ID.
  7: required string correlation_id
  // Outcome of the audited request.
  8: optional AuditResult audit_result
  // 9: reserved (delivery_status, removed by ADR-0009).
  // ID of the API key that made the request; absent for actions of
  // the server itself.
  10: optional common.Id actor_key_id
  // 11, 12: reserved (integration_id, delivery_attempts; ADR-0009).
  // Time the record was created, ms since epoch (UTC).
  13: required common.Timestamp created_at
}

// One page of EventService.listEvents. Output only.
struct AuditEventPage {
  // Records of the tenant ordered newest first (created_at descending,
  // then id descending); at most `page.limit`.
  1: required list<AuditEvent> events
  // Cursor for the next page; absent on the last page.
  2: optional string next_cursor
}

// Application events by long-poll and the audit log of the
// authenticated tenant.
service EventService {
  // Returns the tenant's application events after `after_cursor`
  // (ADR-0006 §10.4). Returns as soon as at least one event exists;
  // otherwise waits up to `wait_ms` for a commit and then returns an empty
  // batch. `after_cursor` is a cursor from Event.cursor or
  // EventBatch.next_cursor, or "" to start at the oldest retained event; a
  // foreign, tampered or malformed cursor raises InvalidArgument (field
  // "after_cursor"). `max_events` is 1..100, `wait_ms` 0..30000 (0 = do not
  // wait); out-of-range values raise InvalidArgument. Clients set their
  // transport timeout above `wait_ms`. Overloaded when the tenant's bounded
  // number of concurrent pollers is reached. Requires `events:read`.
  EventBatch poll(1: common.RequestContext ctx,
                  2: string after_cursor,
                  3: i32 max_events,
                  4: i32 wait_ms)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.Overloaded overloaded,
            5: common.Unavailable unavailable)

  // Lists audit records (Pigeon `listEvents`).
  // Requires `events:read`.
  AuditEventPage listEvents(1: common.RequestContext ctx,
                            2: common.PageRequest page)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.Overloaded overloaded,
            5: common.Unavailable unavailable)
}

// Request of DownlinkService.enqueueTypedDownlink. Input only.
struct TypedDownlinkEnqueue {
  // Target device; a missing or cross-tenant device raises NotFound
  // (resource "device"), a device without an active session raises
  // NotFound (resource "device_session").
  1: required common.Eui64 dev_eui
  // Client correlation identifier: 1 to 128 printable ASCII characters
  // (0x21..0x7e), unique within the tenant (Pigeon `UNIQUE (tenant_id,
  // correlation_id)`); a duplicate raises Conflict "already_exists".
  2: required string correlation_id
  // FPort, 1..223 (0 and 224..255 raise InvalidArgument "out_of_range").
  3: required i32 fport
  // Confirmed downlink flag (Pigeon default false). Only false is accepted
  // in the initial profile (ADR-0006 §8.3); true raises InvalidArgument
  // reason "unsupported_feature".
  4: required bool confirmed
  // Schema ID and version bound to the device profile for DOWNLINK on
  // this FPort, with an optional content hash pin (PayloadSchemaRef rules).
  5: required payloads.PayloadSchemaRef schema
  // Queue priority (Pigeon default NORMAL).
  6: required DownlinkPriority priority
  // Optional expiry, ms since epoch (UTC), in the future and at most 7 days
  // ahead; absent = no expiry. A downlink not scheduled by then becomes
  // EXPIRED.
  7: optional common.Timestamp expires_at
  // Up to 1024 unique leaf paths with typed raw values (PayloadValueInput
  // rules), encoded to 1..222 bytes and within the current data-rate limit.
  8: required list<payloads.PayloadValueInput> values
}
