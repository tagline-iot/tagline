// Private reconciler API. Field IDs are append-only and use ADR-0006 §9.2.
namespace py tagline.rpc.v1

// Desired tenant lifecycle intent.
enum Intent {
  // Unknown is reserved for absent or invalid intent values.
  UNKNOWN = 0
  // Run the tenant deployment.
  RUNNING = 1
  // Stop the deployment while retaining its data.
  SUSPENDED = 2
  // Remove runtime resources and retain the tombstone.
  DELETED = 3
}

// Projected lifecycle state from ADR-0016 §4.2.
enum LifecycleState {
  // Unknown projection.
  UNKNOWN = 0
  // Runtime provisioning is in progress.
  PROVISIONING = 1
  // Runtime is ready and healthy.
  READY = 2
  // Runtime is degraded or reconciliation has failed.
  DEGRADED = 3
  // Tenant is intentionally suspended.
  SUSPENDED_STATE = 4
  // Runtime deletion is in progress.
  DELETING = 5
  // Tenant deletion is complete.
  DELETED_STATE = 6
}

// Authentication context for the private orchestrator API.
struct RequestContext {
  // Bearer key in tgl_<id>_<secret> format; never echoed or logged.
  1: required string api_key
}

// Complete desired tenant state submitted as one generation.
struct TenantIntent {
  // Validated tenant identifier.
  1: required string tenant_id
  // Monotonic generation chosen by the caller.
  2: required i64 generation
  // Requested lifecycle intent.
  3: required Intent intent
  // Immutable OCI image digest.
  4: required string image_digest
  // Memory limit in MiB.
  5: required i32 memory_mib
  // CPU quota in millicores.
  6: required i32 cpu_millis
  // Stable retry identifier; retries must reuse this value.
  7: required string operation_id
  // Optional Basic Station routing identity.
  8: optional StationSpec station
}

// Station identity provisioned for a tenant.
struct StationSpec {
  // Gateway mux EUI.
  1: required string mux_eui
}

// Acceptance of a new or previously accepted operation.
struct Accepted {
  // Stable caller-supplied operation ID.
  1: required string operation_id
  // Accepted tenant generation.
  2: required i64 generation
  // True when this operation was accepted by an earlier call.
  3: required bool duplicate
}

// One projected condition for a tenant.
struct Condition {
  // Condition name.
  1: required string type
  // "True", "False" or "Unknown".
  2: required string status
  // Optional machine-readable reason.
  3: optional string reason
}

// Current desired and observed tenant state.
struct TenantStatus {
  // Validated tenant identifier.
  1: required string tenant_id
  // Most recent generation confirmed by observation.
  2: required i64 observed_generation
  // Projected lifecycle state.
  3: required LifecycleState state
  // Current conditions.
  4: required list<Condition> conditions
  // Redacted last reconciliation error, when present.
  5: optional string last_error
}

// Public endpoints assigned to a tenant.
struct Endpoints {
  // Tenant identifier.
  1: required string tenant_id
  // Public tenant hostname.
  2: required string hostname
  // Semtech UDP listener port.
  3: required i32 udp_port
  // TLS RPC listener port.
  4: required i32 rpc_tls_port
  // Optional Basic Station WebSocket URI.
  5: optional string station_uri
}

// Request to issue an API key in a tenant LNS.
struct TenantKeyRequest {
  // Tenant identifier.
  1: required string tenant_id
  // Human-readable key name.
  2: required string name
  // Requested API scopes.
  3: required list<string> scopes
  // Optional expiration time in Unix milliseconds.
  4: optional i64 expires_at_ms
  // Stable retry identifier.
  5: required string operation_id
}

// Newly issued tenant API key; the secret is returned only once.
struct IssuedTenantKey {
  // Tenant identifier.
  1: required string tenant_id
  // Stable key identifier.
  2: required string key_id
  // One-time API key secret.
  3: required string secret
}

// Request to initialize a tenant LNS identity.
struct LnsTenantBootstrap {
  // Tenant identifier.
  1: required string tenant_id
  // Tenant name.
  2: required string name
  // Initial gateway EUI.
  3: required string gateway_eui
  // Initial gateway name.
  4: required string gateway_name
  // LoRaWAN network identifier.
  5: required string net_id
  // Stable retry identifier.
  6: required string operation_id
}

// One page of tenant statuses.
struct TenantPage {
  // Status values in this page.
  1: required list<TenantStatus> tenants
  // Cursor for the next page, when present.
  2: optional string next_cursor
}

// Request to create an administrative API key.
struct AdminKeyRequest {
  // Human-readable key name.
  1: required string name
  // Granted administrative scopes.
  2: required list<string> scopes
}

// Administrative API key metadata.
struct AdminKey {
  // Stable key identifier.
  1: required string key_id
  // Human-readable key name.
  2: required string name
  // Granted scopes.
  3: required list<string> scopes
  // Whether the key has been revoked.
  4: required bool revoked
}

// Newly created administrative key; the secret is returned only once.
struct CreatedAdminKey {
  // Key metadata.
  1: required AdminKey key
  // One-time API key secret.
  2: required string secret
}

// Reconciler software and admin API versions.
struct ReconcilerInfo {
  // Reconciler release version.
  1: required string version
  // Admin API version.
  2: required string admin_api_version
}

// Missing or invalid credentials.
exception Unauthenticated {
  // Machine-readable reason.
  1: required string reason
}

// Valid key without the required scope.
exception PermissionDenied {
  // Scope required by the method.
  1: required string required_scope
}

// Invalid caller input.
exception Invalid {
  // Field containing the invalid value.
  1: required string field
  // Machine-readable validation reason.
  2: required string reason
}

// Reused operation ID with a different payload.
exception Conflict {
  // Machine-readable conflict reason.
  1: required string reason
}

// Submission generation is older than the current tenant generation.
exception StaleGeneration {
  // Current accepted generation.
  1: required i64 current_generation
}

// Tenant does not exist.
exception NotFound {
  // Requested tenant identifier.
  1: required string tenant_id
}

// Server is temporarily unable to accept the request.
exception Overloaded {
  // Suggested retry delay in milliseconds.
  1: required i32 retry_after_ms
}

// Private administration API; every call is authenticated and scoped.
service OrchestratorService {
  // Submit tenant intent; duplicate operation IDs replay the original acceptance.
  Accepted submitIntent(1: RequestContext ctx, 2: TenantIntent intent)
    throws (1: Unauthenticated unauthenticated,
            2: PermissionDenied denied,
            3: Invalid invalid,
            4: Conflict conflict,
            5: StaleGeneration stale,
            6: Overloaded overloaded)

  // Get the current projected and observed status for a tenant.
  TenantStatus getStatus(1: RequestContext ctx, 2: string tenant_id)
    throws (1: Unauthenticated unauthenticated,
            2: PermissionDenied denied,
            3: Invalid invalid,
            4: NotFound not_found,
            5: Overloaded overloaded)

  // Wait for a tenant generation to become ready, up to the server cap.
  TenantStatus waitReady(1: RequestContext ctx, 2: string tenant_id,
                         3: i64 generation, 4: i32 timeout_ms)
    throws (1: Unauthenticated unauthenticated, 2: PermissionDenied denied,
            3: Invalid invalid, 4: Conflict conflict, 5: NotFound not_found,
            6: Overloaded overloaded)

  // List tenant statuses using a bounded page size.
  TenantPage listTenants(1: RequestContext ctx, 2: string cursor, 3: i32 limit)
    throws (1: Unauthenticated unauthenticated, 2: PermissionDenied denied,
            3: Invalid invalid, 4: Overloaded overloaded)

  // Return public endpoints assigned to a tenant.
  Endpoints getEndpoints(1: RequestContext ctx, 2: string tenant_id)
    throws (1: Unauthenticated unauthenticated, 2: PermissionDenied denied,
            3: Invalid invalid, 4: NotFound not_found, 5: Overloaded overloaded)

  // Issue a tenant API key and return its secret once.
  IssuedTenantKey issueTenantKey(1: RequestContext ctx, 2: TenantKeyRequest r)
    throws (1: Unauthenticated unauthenticated, 2: PermissionDenied denied,
            3: Invalid invalid, 4: Conflict conflict, 5: NotFound not_found,
            6: Overloaded overloaded)

  // Revoke an API key in a tenant LNS.
  void revokeTenantKey(1: RequestContext ctx, 2: string tenant_id, 3: string key_id)
    throws (1: Unauthenticated unauthenticated, 2: PermissionDenied denied,
            3: Invalid invalid, 4: NotFound not_found, 5: Conflict conflict,
            6: Overloaded overloaded)

  // Bootstrap the initial tenant identity in its LNS.
  void bootstrapLnsTenant(1: RequestContext ctx, 2: LnsTenantBootstrap r)
    throws (1: Unauthenticated unauthenticated, 2: PermissionDenied denied,
            3: Invalid invalid, 4: Conflict conflict, 5: NotFound not_found,
            6: Overloaded overloaded)

  // Create an administrative API key and return its secret once.
  CreatedAdminKey createAdminKey(1: RequestContext ctx, 2: AdminKeyRequest r)
    throws (1: Unauthenticated unauthenticated, 2: PermissionDenied denied,
            3: Invalid invalid, 4: Conflict conflict, 5: Overloaded overloaded)

  // List administrative key metadata.
  list<AdminKey> listAdminKeys(1: RequestContext ctx)
    throws (1: Unauthenticated unauthenticated, 2: PermissionDenied denied,
            3: Overloaded overloaded)

  // Revoke an administrative API key.
  void revokeAdminKey(1: RequestContext ctx, 2: string key_id)
    throws (1: Unauthenticated unauthenticated, 2: PermissionDenied denied,
            3: Invalid invalid, 4: NotFound not_found, 5: Conflict conflict,
            6: Overloaded overloaded)

  // Report the reconciler and admin API versions.
  ReconcilerInfo getReconcilerInfo(1: RequestContext ctx)
    throws (1: Unauthenticated unauthenticated, 2: PermissionDenied denied)
}
