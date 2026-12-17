// Tagline v1 API: server identity, version negotiation and health
// (ADR-0006 §10.1 SystemService, P9 metrics; Pigeon `GET /system/status`).

namespace py tagline.rpc.v1

include "common.thrift"

// Health of one component.
enum HealthState {
  UNKNOWN = 0
  // Working normally.
  OK = 1
  // Working with reduced capacity or partial failure.
  DEGRADED = 2
  // Not working; dependent requests raise Unavailable.
  UNAVAILABLE = 3
  // Not configured in this process (e.g. no RPC TCP listener); not a fault.
  DISABLED = 4
}

// Kind of a network listener (ADR-0006 §9.1; ADR-0002). There are no
// default listeners: only explicitly configured ones are reported.
enum ListenerKind {
  UNKNOWN = 0
  // Semtech UDP (GWMP) gateway listener, `--udp-listen` / `--udp-listen-fd`.
  GATEWAY_UDP = 1
  // Thrift RPC on a Unix domain socket, `--rpc-unix`.
  RPC_UNIX = 2
  // Thrift RPC on TCP, `--rpc-listen`, with or without TLS.
  RPC_TCP = 3
}

// Static server identity returned by SystemService.getServerInfo, so SDKs can
// fail fast on an incompatible server (ADR-0006 §10.1).
struct ServerInfo {
  // API contract version as semantic version "MAJOR.MINOR.PATCH" (decimal,
  // no leading zeros); MAJOR matches the IDL namespace (1 for v1). MINOR
  // increases with additive IDL changes.
  1: required string api_version
  // Optional capabilities enabled on this server, each a lowercase token
  // ^[a-z0-9][a-z0-9_.]{0,62}$, sorted and without duplicates. Clients must
  // ignore tokens they do not know. Absent token = feature not available.
  2: required list<string> feature_flags
  // Server wall-clock time when the reply was built, ms since epoch (UTC).
  3: required common.Timestamp server_time
  // Server build version string (free text, at most 64 printable ASCII
  // characters), for diagnostics only; never parse it for compatibility.
  4: optional string server_version
}

// Health of one component, e.g. storage or the join service.
struct ComponentHealth {
  // Current state.
  1: required HealthState state
  // Machine-readable detail in lowercase snake case when state is not OK,
  // e.g. "busy", "unreachable", "timeout". Never contains paths, keys or
  // payloads.
  2: optional string detail
  // When the state was last checked, ms since epoch (UTC).
  3: optional common.Timestamp checked_at
}

// Health of one configured listener.
struct ListenerHealth {
  // Listener kind.
  1: required ListenerKind kind
  // Current state; DISABLED is not reported (absent listeners are omitted).
  2: required HealthState state
  // Bound endpoint: "HOST:PORT" for UDP and TCP, the socket path for Unix
  // sockets, at most 256 bytes. Absent when the listener was inherited as a
  // file descriptor without a known address.
  3: optional string endpoint
  // True when the TCP RPC listener uses TLS; absent for other kinds.
  4: optional bool tls
  // Currently open connections (RPC listeners only), >= 0.
  5: optional i64 open_connections
}

// Operational counters and gauges (ADR-0006 P9). All fields are optional:
// a server omits values it does not collect. Counters are monotonic since
// process start and reset on restart; gauges are instantaneous values.
// All values are >= 0.
struct StatusMetrics {
  // Counter: Semtech UDP datagrams received from gateways.
  1: optional i64 gateway_datagrams_received
  // Counter: uplinks dropped because the gateway is unknown or disabled.
  2: optional i64 uplinks_unknown_gateway
  // Counter: deduplicated uplink frames handed to the router.
  3: optional i64 uplinks_deduplicated
  // Counter: data uplinks accepted and committed.
  4: optional i64 uplinks_accepted
  // Counter: data uplinks with no session candidate whose MIC verifies
  // (`authentication_failed`).
  5: optional i64 uplinks_authentication_failed
  // Counter: data uplinks matching several sessions (`ambiguous_session`).
  6: optional i64 uplinks_ambiguous_session
  // Counter: data uplinks exceeding the DevAddr candidate bound
  // (`candidate_limit`).
  7: optional i64 uplinks_candidate_limit
  // Counter: data uplinks rejected by frame-counter policy (replay, gap).
  8: optional i64 uplinks_counter_rejected
  // Counter: join requests accepted (new or replayed committed response).
  9: optional i64 joins_accepted
  // Counter: join requests rejected (unknown device, bad MIC, DevNonce
  // replay, join service error).
  10: optional i64 joins_rejected
  // Counter: downlinks acknowledged as transmitted by a gateway (TX_ACK ok).
  11: optional i64 downlinks_transmitted
  // Counter: downlinks terminally `missed_window` (RX1 not feasible).
  12: optional i64 downlinks_missed_window
  // Counter: downlinks terminally failed (TX_ACK error or timeout).
  13: optional i64 downlinks_failed
  // Gauge: downlinks currently queued across all tenants.
  14: optional i64 downlinks_queued
  // 15, 16: reserved (outbox_pending, outbox_dead_lettered; ADR-0009).
  // Gauge: active gateway actors.
  17: optional i64 active_gateways
  // Gauge: active (non-passivated) device actors across all tenants.
  18: optional i64 active_devices
  // Gauge: tenant subtrees currently quarantined after a restart limit.
  19: optional i64 quarantined_tenants
  // Counter: messages recorded as actor dead letters.
  20: optional i64 actor_dead_letters
  // Gauge: jobs waiting in the storage deadline queue.
  21: optional i64 storage_deadline_queue_depth
  // Gauge: jobs waiting in the storage normal queue.
  22: optional i64 storage_normal_queue_depth
  // Counter: RPC requests dispatched (all services).
  23: optional i64 rpc_requests
  // Counter: RPC requests rejected with Unauthenticated.
  24: optional i64 rpc_authentication_failures
  // Counter: RPC requests rejected with Overloaded.
  25: optional i64 rpc_overloaded
  // Gauge: EventService long-poll requests currently waiting.
  26: optional i64 event_pollers
}

// Server health snapshot (Pigeon `SystemStatus`).
struct SystemStatus {
  // Overall state: OK when storage, the join service and every configured
  // listener are OK; otherwise DEGRADED (Pigeon `status`: ok | degraded).
  1: required HealthState overall
  // API contract version, as ServerInfo.api_version (Pigeon `version`).
  2: required string api_version
  // Server wall-clock time when the snapshot was taken, ms since epoch (UTC).
  3: required common.Timestamp server_time
  // SQLite storage health from a read-only probe (Pigeon `database`).
  4: required ComponentHealth storage
  // Health of the connection to the lns-join process (ADR-0006 §7), or of
  // the in-process join service in the development profile.
  5: required ComponentHealth join_service
  // Configured listeners, ordered by kind then endpoint; empty when none is
  // configured.
  6: required list<ListenerHealth> listeners
  // Gateway ingress actors (Pigeon `gateway_actor`).
  7: optional ComponentHealth ingress
  // Uplink router actor (Pigeon `router_actor`).
  8: optional ComponentHealth router
  // Process uptime in milliseconds, from the monotonic clock, >= 0.
  9: optional i64 uptime_ms
  // Operational counters and gauges; absent when metrics are not collected.
  10: optional StatusMetrics metrics
}

// Server identity and health. Not tenant-scoped: `ctx.acting_tenant_id`
// must be absent.
service SystemService {
  // Returns API version, feature flags and server time. Any valid API key
  // may call it; no scope is required. Served without storage access, so it
  // works while storage is unavailable.
  ServerInfo getServerInfo(1: common.RequestContext ctx)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.InvalidArgument invalid,
            3: common.Overloaded overloaded)

  // Returns the health snapshot. Requires the `operator` scope because
  // counters aggregate all tenants. Storage or join failures are reported
  // in the snapshot as DEGRADED/UNAVAILABLE, not raised.
  SystemStatus status(1: common.RequestContext ctx)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.Overloaded overloaded)
}
