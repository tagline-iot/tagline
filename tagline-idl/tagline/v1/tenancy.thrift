// Tagline v1 API: tenants, users and API keys (ADR-0006 §10.1, §10.2,
// §10.5; Pigeon `/tenants`, `/users`, `/api-keys`).
//
// Text rules used below: a "name" is 1 to 128 characters (Unicode scalar
// values) of valid UTF-8 without control characters (U+0000..U+001F,
// U+007F); leading or trailing whitespace raises InvalidArgument. Lengths in
// "characters" count Unicode scalar values, lengths in "bytes" count UTF-8
// bytes.
//
// Method names follow Pigeon's operationIds (listTenants, getUser, ...)
// because `list` is a Thrift keyword and `delete` a reserved word of the
// Apache compiler (see docs/api/thrift-mapping.md, Open points).
//
// API-key scopes (ADR-0006 §10.5). Scopes are strings so that
// PermissionDenied.required_scope uses the same spelling; the server accepts
// exactly this set and rejects other values with InvalidArgument (reason
// "unsupported_scope"):
//   tenants:read       tenants:write
//   users:read         users:write
//   keys:read          keys:write
//   gateways:read      gateways:write
//   profiles:read      profiles:write
//   devices:read       devices:write
//   applications:read  applications:write
// Reserved by ADR-0009: integrations:read and integrations:write.
//   downlinks:read     downlinks:write
//   uplinks:read       uplinks:write
//   events:read        events:write
//   schemas:read       schemas:write
//   operator           cross-tenant administration; implies every other scope
//                      and allows ctx.acting_tenant_id
// A `:write` scope does not imply the matching `:read` scope. Pigeon's four
// scopes (applications:read, devices:read, gateways:read, downlinks:write)
// keep their spelling and meaning.

namespace py tagline.rpc.v1

include "common.thrift"

// ---------------------------------------------------------------------------
// Tenants
// ---------------------------------------------------------------------------

// Tenant: the root isolation boundary (Pigeon `tenants`). Output only.
struct Tenant {
  // Tenant identifier, immutable (common.Id rules). Chosen by the client in
  // TenantService.bootstrap.
  1: required common.Id id
  // Display name, a name (1 to 128 characters), unique across all tenants
  // (compared byte for byte).
  2: required string name
  // False when the tenant is disabled by an administrator.
  3: required bool enabled
  // Current revision, starts at 1; send it as `expected_revision`.
  4: required common.Revision revision
  // Creation time, ms since epoch (UTC), read-only.
  5: required common.Timestamp created_at
  // Time of the last successful update, ms since epoch (UTC), read-only.
  6: required common.Timestamp updated_at
}

// Full replacement of a tenant's mutable configuration (Pigeon PUT
// `TenantWrite`). Input only.
struct TenantUpdate {
  // New display name, a name (1 to 128 characters), unique across tenants.
  1: required string name
  // New enabled flag. Required here, where Pigeon defaults an omitted
  // `enabled` to true.
  2: required bool enabled
}

// Input of TenantService.bootstrap: one atomic request that creates a tenant
// and the minimum configuration to commission devices (Pigeon `POST
// /tenants` quick tenant request, `POST /v1/internal/tenants/provision`).
// The server derives the identifiers of the created resources from `id`:
//   network policy  "<id>-network"   EU868, RX1 delay 1 s, RX2 delay 2 s,
//                                    RX2 869525000 Hz, RX2 DR0 (Pigeon
//                                    `network_policies` defaults)
//   area            "<id>-area"      in the network policy
//   application     "<id>-app"
//   device group    "<id>-group"     in the network policy (Pigeon profiles
//                                    require a group)
//   device profile  "<id>-profile"   LoRaWAN 1.0.4, EU868, Class A, OTAA,
//                                    ADR enabled, RX1 delay 1 s, profile
//                                    revision 1, published
//   gateway         gateway_eui      Semtech UDP, RF chain 0, antenna gain
//                                    0 dB, in the area, enabled
// All derived resources are enabled and named after the tenant `name`.
// Input only.
struct TenantBootstrap {
  // Tenant identifier, common.Id rules and at most 55 characters so that
  // every derived identifier ("<id>-network") stays within 63 characters.
  // An existing tenant ID raises Conflict "already_exists".
  1: required common.Id id
  // Tenant display name, a name (1 to 128 characters), unique across
  // tenants.
  2: required string name
  // EUI of the first gateway. Gateway EUIs are unique across all tenants
  // (Pigeon `gateways.gateway_eui` primary key): a registered EUI raises
  // Conflict "already_exists".
  3: required common.Eui64 gateway_eui
  // Name of the first gateway, a name (1 to 128 characters).
  4: required string gateway_name
  // LoRaWAN NetID of the network policy: exactly 6 lowercase hexadecimal
  // digits (24 bits), ^[0-9a-f]{6}$ (Pigeon `net_id`).
  5: required string net_id
}

// Result of TenantService.bootstrap: the tenant and the identifiers of every
// resource created with it, all in the same transaction. Output only.
struct TenantBootstrapResult {
  // The created tenant, revision 1.
  1: required Tenant tenant
  // Identifier of the created EU868 network policy, "<id>-network".
  2: required common.Id network_policy_id
  // Identifier of the created area, "<id>-area".
  3: required common.Id area_id
  // Identifier of the created application, "<id>-app".
  4: required common.Id application_id
  // Identifier of the created device group, "<id>-group".
  5: required common.Id device_group_id
  // Identifier of the default Class A OTAA device profile, "<id>-profile"
  // (Pigeon `default_profile_id`).
  6: required common.Id device_profile_id
  // EUI of the registered first gateway, as in the request.
  7: required common.Eui64 gateway_eui
}

// One page of TenantService.listTenants. Output only.
struct TenantPage {
  // Tenants ordered by id ascending (byte order); at most `page.limit`.
  1: required list<Tenant> tenants
  // Cursor for the next page; absent on the last page.
  2: optional string next_cursor
}

// Tenant administration. Not tenant-scoped: the tenant is named by argument
// and `ctx.acting_tenant_id` must be absent (InvalidArgument, field
// "ctx.acting_tenant_id"). A tenant-bound key may only read or update its
// own tenant; any other tenant ID raises NotFound, so other tenants'
// existence is not disclosed. Writes append an audit event in their
// transaction.
service TenantService {
  // Lists tenants visible to the key: only its own tenant for tenant-bound
  // keys, all tenants for `operator` keys. Requires `tenants:read`.
  TenantPage listTenants(1: common.RequestContext ctx,
                         2: common.PageRequest page)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.Overloaded overloaded,
            5: common.Unavailable unavailable)

  // Returns one tenant. Requires `tenants:read`.
  Tenant getTenant(1: common.RequestContext ctx, 2: common.Id tenant_id)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.Overloaded overloaded,
            6: common.Unavailable unavailable)

  // Replaces the tenant's name and enabled flag if its revision equals
  // `expected_revision` (>= 1); returns the tenant with revision + 1.
  // Requires `tenants:write`. A duplicate name raises Conflict
  // "already_exists"; a stale revision raises Conflict "revision_mismatch".
  Tenant updateTenant(1: common.RequestContext ctx,
                      2: common.Id tenant_id,
                      3: common.Revision expected_revision,
                      4: TenantUpdate tenant)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.Conflict conflict,
            6: common.Overloaded overloaded,
            7: common.Unavailable unavailable)

  // Deletes a tenant that owns no resources (Pigeon "Delete an unused
  // tenant"): any user, API key, network policy, area, gateway, application,
  // device group, device profile, device or retained
  // operational state raises ResourceInUse and nothing changes. The audit
  // event survives the tenant (Pigeon migration 008). Requires `operator`.
  void deleteTenant(1: common.RequestContext ctx, 2: common.Id tenant_id)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.ResourceInUse in_use,
            6: common.Overloaded overloaded,
            7: common.Unavailable unavailable)

  // Atomically creates a tenant with its EU868 network policy, area,
  // application, device group, default Class A OTAA device profile and first
  // gateway (see TenantBootstrap); on any error nothing is created. Requires
  // `operator`. Accepts `ctx.idempotency_key`: a replay returns the stored
  // result for 24 h.
  TenantBootstrapResult bootstrap(1: common.RequestContext ctx,
                                  2: TenantBootstrap request)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.Conflict conflict,
            5: common.Overloaded overloaded,
            6: common.Unavailable unavailable)
}

// ---------------------------------------------------------------------------
// Users
// ---------------------------------------------------------------------------

// Tenant administrator account (Pigeon `users`). Credentials are never
// returned. Output only.
struct User {
  // User identifier, generated by the server on create (common.Id rules),
  // immutable.
  1: required common.Id id
  // Owning tenant, read-only.
  2: required common.Id tenant_id
  // Email address, 3 to 254 bytes, exactly one '@' with a non-empty local
  // part and domain, no whitespace or control characters; unique within the
  // tenant, compared byte for byte (Pigeon UNIQUE (tenant_id, email)).
  3: required string email
  // Display name, 1 to 128 characters; absent when not set.
  4: optional string display_name
  // Role labels in the order given, without duplicates (Pigeon
  // `management/roles.lua`). Roles are stored labels: v1 authorizes by API
  // key scopes, not by roles.
  5: required list<string> roles
  // False when the user is disabled.
  6: required bool enabled
  // Current revision, starts at 1; send it as `expected_revision`.
  7: required common.Revision revision
  // Creation time, ms since epoch (UTC), read-only.
  8: required common.Timestamp created_at
  // Time of the last successful update, ms since epoch (UTC), read-only.
  9: required common.Timestamp updated_at
}

// Input of UserService.createUser (Pigeon POST `UserWrite`). Input only.
struct UserCreate {
  // Email address, rules as User.email; a duplicate in the tenant raises
  // Conflict "already_exists".
  1: required string email
  // Display name, 1 to 128 characters; absent = not set.
  2: optional string display_name
  // Write-only password: valid UTF-8, 12 to 256 characters (Pigeon minimum
  // 12). Stored only as a PBKDF2-HMAC-SHA-256 hash; never returned, logged
  // or included in errors or audit events (audit lists only the field name).
  3: required string password
  // Role labels, 0 to 32 entries, each 1 to 64 printable ASCII characters
  // (0x21..0x7e), no duplicates (InvalidArgument reason
  // "role_invalid_or_duplicate", as Pigeon).
  4: required list<string> roles
  // Initial enabled flag. Required here, where Pigeon defaults it to true.
  5: required bool enabled
}

// Full replacement of a user's mutable fields (Pigeon PUT `UserWrite`).
// Input only.
struct UserUpdate {
  // New email address, rules as User.email; unique within the tenant.
  1: required string email
  // New display name, 1 to 128 characters; absent = cleared.
  2: optional string display_name
  // Write-only new password, rules as UserCreate.password; absent = keep
  // the current password. Never returned.
  3: optional string password
  // New role labels, rules as UserCreate.roles; replaces the whole list.
  4: required list<string> roles
  // New enabled flag.
  5: required bool enabled
}

// One page of UserService.listUsers. Output only.
struct UserPage {
  // Users of the tenant ordered by id ascending; at most `page.limit`.
  1: required list<User> users
  // Cursor for the next page; absent on the last page.
  2: optional string next_cursor
}

// Users of the authenticated tenant (`ctx.acting_tenant_id` for operator
// keys). Users of other tenants raise NotFound. Writes append an audit event
// in their transaction.
service UserService {
  // Lists the tenant's users. Requires `users:read`.
  UserPage listUsers(1: common.RequestContext ctx, 2: common.PageRequest page)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.Overloaded overloaded,
            5: common.Unavailable unavailable)

  // Returns one user. Requires `users:read`.
  User getUser(1: common.RequestContext ctx, 2: common.Id user_id)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.Overloaded overloaded,
            6: common.Unavailable unavailable)

  // Creates a user with revision 1 and a server-generated ID. Requires
  // `users:write`. Accepts `ctx.idempotency_key`; the replayed result never
  // contains the password.
  User createUser(1: common.RequestContext ctx, 2: UserCreate user)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.Conflict conflict,
            5: common.Overloaded overloaded,
            6: common.Unavailable unavailable)

  // Replaces the user's fields if its revision equals `expected_revision`
  // (>= 1); returns the user with revision + 1. Requires `users:write`.
  // Conflict reasons: "revision_mismatch", "already_exists" (email).
  User updateUser(1: common.RequestContext ctx,
                  2: common.Id user_id,
                  3: common.Revision expected_revision,
                  4: UserUpdate user)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.Conflict conflict,
            6: common.Overloaded overloaded,
            7: common.Unavailable unavailable)

  // Deletes a user. Any API key that references the user, including revoked
  // or expired keys, raises ResourceInUse (Pigeon `ON DELETE RESTRICT`).
  // Requires `users:write`.
  void deleteUser(1: common.RequestContext ctx, 2: common.Id user_id)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.ResourceInUse in_use,
            6: common.Overloaded overloaded,
            7: common.Unavailable unavailable)
}

// ---------------------------------------------------------------------------
// API keys
// ---------------------------------------------------------------------------

// API-key metadata (Pigeon `api_keys`). Only a PBKDF2-HMAC-SHA-256 hash of
// the secret is stored; the secret is never part of this struct. Output
// only.
struct ApiKey {
  // Key identifier, generated by the server (common.Id rules, so it has no
  // '_'); it is the `<id>` part of the bearer token `tgl_<id>_<secret>`.
  1: required common.Id id
  // Owning tenant, read-only. Requests authenticated with the key act on
  // this tenant (or `ctx.acting_tenant_id` for `operator` keys).
  2: required common.Id tenant_id
  // Display name, a name (1 to 128 characters), unique within the tenant.
  3: required string name
  // User the key belongs to, in the same tenant; absent for service keys.
  4: optional common.Id user_id
  // Granted scopes from the set at the top of this file, non-empty, sorted
  // and without duplicates.
  5: required list<string> scopes
  // Non-secret token prefix "tgl_<id>" identifying the key in listings and
  // logs.
  6: required string key_prefix
  // Expiry time, ms since epoch (UTC); absent = no expiry. Requests with
  // an expired key raise Unauthenticated.
  7: optional common.Timestamp expires_at
  // Last successful authentication, ms since epoch (UTC), read-only;
  // updated at most once per minute; absent when never used.
  8: optional common.Timestamp last_used_at
  // Revocation time, ms since epoch (UTC), read-only; absent while active.
  9: optional common.Timestamp revoked_at
  // Creation time, ms since epoch (UTC), read-only.
  10: required common.Timestamp created_at
}

// Input of ApiKeyService.createApiKey (Pigeon `ApiKeyWrite`). Input only.
struct ApiKeyCreate {
  // Display name, a name (1 to 128 characters); a duplicate in the tenant
  // raises Conflict "already_exists".
  1: required string name
  // Owning user in the same tenant; absent for a service key. An unknown
  // user raises InvalidArgument (field "key.user_id", reason
  // "invalid_reference").
  2: optional common.Id user_id
  // Scopes to grant: 1 to 23 entries from the set at the top of this file,
  // no duplicates (Pigeon "scope_unsupported_or_duplicate"). A non-operator
  // caller may grant only scopes it holds itself; `operator` may be granted
  // only by an `operator` key. Otherwise PermissionDenied names the missing
  // scope.
  3: required list<string> scopes
  // Expiry time, ms since epoch (UTC), later than the server time;
  // absent = no expiry.
  4: optional common.Timestamp expires_at
}

// Result of ApiKeyService.createApiKey: the only place where the secret is
// ever returned (Pigeon `ApiKeyCreated`). Output only, exactly once.
struct CreatedApiKey {
  // Metadata of the created key, as ApiKey.
  1: required ApiKey key
  // Complete bearer token "tgl_<id>_<secret>", where <secret> is 64
  // lowercase hexadecimal digits (32 random bytes). Shown exactly once;
  // the server keeps only its hash and cannot return it again. Clients must
  // store it securely and never log it.
  2: required string secret
}

// One page of ApiKeyService.listApiKeys. Output only.
struct ApiKeyPage {
  // Keys of the tenant ordered by id ascending, including revoked and
  // expired keys; at most `page.limit`.
  1: required list<ApiKey> keys
  // Cursor for the next page; absent on the last page.
  2: optional string next_cursor
}

// API keys of the authenticated tenant (`ctx.acting_tenant_id` for operator
// keys). Keys of other tenants raise NotFound. Writes append an audit event
// in their transaction; the secret is never part of it.
service ApiKeyService {
  // Lists key metadata. Requires `keys:read`.
  ApiKeyPage listApiKeys(1: common.RequestContext ctx,
                         2: common.PageRequest page)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.Overloaded overloaded,
            5: common.Unavailable unavailable)

  // Returns one key's metadata. Requires `keys:read`.
  ApiKey getApiKey(1: common.RequestContext ctx, 2: common.Id key_id)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.Overloaded overloaded,
            6: common.Unavailable unavailable)

  // Creates a key and returns its secret exactly once. Requires
  // `keys:write`. Does not accept `ctx.idempotency_key` (InvalidArgument,
  // field "ctx.idempotency_key", reason "not_supported"): a replay would
  // have to return the secret a second time.
  CreatedApiKey createApiKey(1: common.RequestContext ctx,
                             2: ApiKeyCreate key)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.Conflict conflict,
            5: common.Overloaded overloaded,
            6: common.Unavailable unavailable)

  // Revokes a key: sets `revoked_at`, keeps the row and evicts the key from
  // the verification cache immediately (ADR-0006 §10.5). Revoking a revoked
  // key succeeds without change (Pigeon repeat DELETE 204). A key may revoke
  // itself. Requires `keys:write`.
  void revokeApiKey(1: common.RequestContext ctx, 2: common.Id key_id)
    throws (1: common.Unauthenticated unauthenticated,
            2: common.PermissionDenied denied,
            3: common.InvalidArgument invalid,
            4: common.NotFound not_found,
            5: common.Overloaded overloaded,
            6: common.Unavailable unavailable)
}
