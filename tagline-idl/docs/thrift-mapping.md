# Pigeon REST → Tagline Thrift mapping

This table maps every operation of Pigeon's management API
(`docs/reference/pigeon/docs/api/openapi.yaml`, snapshot `16393b4`) to the
Tagline v1 Thrift IDL under `idl/tagline/v1/` (ADR-0006 §10). Since slice 4
it is complete: every path and verb of `openapi.yaml` has a row, either
mapped or marked "not ported" or "not mapped (ADR-0009)" with a reason (checked by `idl/check`
against the snapshot), and the legacy `management.md` routes are listed
too. `management.md` routes under `/v1/` that repeat an `openapi.yaml` path
(the server URL is `/v1`) are the same operation and have no separate row.

General rules that apply to every row (ADR-0006 §10.2, `common.thrift`):

- Pigeon Basic Auth and the `X-Pigeon-Tenant-ID` header become
  `RequestContext.api_key` and, for operator keys only,
  `RequestContext.acting_tenant_id`.
- A W3C `traceparent`/`tracestate` header pair becomes
  `RequestContext.traceparent`/`tracestate`
  ([trace-context.md](trace-context.md)).
- `If-Match` becomes `expected_revision`; `409 revision_conflict` becomes
  `Conflict { reason = "revision_mismatch", current_revision }`.
- `page`/`page_size` become `PageRequest { limit, cursor }` (limit 1–100,
  default 50) and `next_cursor`; Pigeon's `sort` parameter is not ported
  (see Open points).
- Pigeon HTTP errors map to the exceptions of the ADR-0006 §10.2 table:
  401 `Unauthenticated`, 403 `PermissionDenied`, 400/422 `InvalidArgument`,
  404 `NotFound`, 409 `Conflict` or `ResourceInUse`, 429/503 `Overloaded` or
  `Unavailable`.
- Timestamps (Pigeon RFC 3339 strings) become `Timestamp`: i64 milliseconds
  since the Unix epoch, UTC.

## Operations

| Pigeon operation | Thrift service.method | Notes |
| --- | --- | --- |
| `GET /system/status` | `SystemService.status` | `getSystemStatus`. Pigeon `status` (ok/degraded) → `SystemStatus.overall`; `version` → `api_version`; `database` (ok/unavailable) → `storage`; `gateway_actor`, `router_actor` → optional `ingress`, `router`. New: `join_service`, `listeners`, `server_time`, `uptime_ms` and optional P9 `metrics`. Requires the `operator` scope (counters span tenants). Storage failure is reported as `DEGRADED`, not raised, as in Pigeon. |
| — (new) | `SystemService.getServerInfo` | No Pigeon equivalent. API version, feature flags and server time so SDKs fail fast (ADR-0006 §10.1). Any valid key, no scope. |
| `GET /tenants` | `TenantService.listTenants` | `listTenants` ("authorized tenants"). Tenant-bound keys see only their own tenant, `operator` keys all tenants. Order: `id` ascending (Pigeon default sort). Scope `tenants:read`. |
| `POST /tenants` | `TenantService.bootstrap` | `createTenant`. The snapshot disagrees with itself: `openapi.yaml` `TenantWrite` is a plain create (`name`, `enabled`, server-generated 32-character ID, client `id` rejected), while `management.md` describes `POST /v1/tenants` as the atomic quick-tenant request. Ported, as tasked, only as `bootstrap` with a client-chosen `id`; a plain create is not ported (see Open points). Scope `operator`. |
| `POST /v1/internal/tenants/provision` | `TenantService.bootstrap` | Not in `openapi.yaml`; used by Pigeon's management API test with `{id, name, gateway_eui, gateway_name}` and returning `default_profile_id`. One transaction creates tenant, EU868 network policy `<id>-network`, area `<id>-area`, application `<id>-app`, device group `<id>-group`, default Class A OTAA profile `<id>-profile` and the first gateway; `TenantBootstrapResult` returns every ID. New required input `net_id` (the snapshot does not show how Pigeon chooses it). Idempotent via `ctx.idempotency_key`. Duplicate tenant ID, tenant name or gateway EUI → `Conflict "already_exists"`. |
| `GET /tenants/{tenantId}` | `TenantService.getTenant` | `getTenant`. Another tenant's ID with a tenant-bound key → `NotFound`. Scope `tenants:read`. |
| `PUT /tenants/{tenantId}` | `TenantService.updateTenant` | `updateTenant`; also `management.md` `PATCH /v1/tenants/{tenant_id}` (replacement semantics, no partial update). `If-Match` → `expected_revision`; `enabled` is required instead of defaulting to true. Scope `tenants:write`. |
| `DELETE /tenants/{tenantId}` | `TenantService.deleteTenant` | `deleteTenant` ("Delete an unused tenant"). Any dependent configuration, user, key or retained state → `ResourceInUse` (Pigeon test: an application blocks deletion with `resource_in_use`); the audit event outlives the tenant (migration 008). Scope `operator`. |
| `GET /users` | `UserService.listUsers` | `listUsers`. Order `id` ascending; Pigeon `UserSort` (`email`, `created_at`) not ported. Never returns `password_hash` or `roles_json`. Scope `users:read`. |
| `POST /users` | `UserService.createUser` | `createUser`. Server-generated `id`. `password` write-only, required on create (`users.password_hash` is `NOT NULL`), 12–256 characters; stored as PBKDF2-HMAC-SHA-256. Roles validated as in `management/roles.lua` (strings, non-empty, no duplicates; empty list allowed) plus Tagline bounds (≤32 roles, 1–64 printable ASCII). Duplicate email in tenant → `Conflict "already_exists"`. Idempotent. Scope `users:write`. |
| `GET /users/{id}` | `UserService.getUser` | `getUser`. Cross-tenant → `NotFound`. Scope `users:read`. |
| `PUT /users/{id}` | `UserService.updateUser` | `updateUser`. Full replacement; `password` optional (absent keeps the current hash), `display_name` absent clears it, `enabled` required. `If-Match` → `expected_revision`. Scope `users:write`. |
| `DELETE /users/{id}` | `UserService.deleteUser` | `deleteUser`. A referencing API key (even revoked) → `ResourceInUse` (`api_keys.user_id ON DELETE RESTRICT`; Pigeon test `delete-user-conflict`). Scope `users:write`. |
| `GET /api-keys` | `ApiKeyService.listApiKeys` | `listApiKeys`. Includes revoked and expired keys with `revoked_at`/`expires_at`. Order `id` ascending. Scope `keys:read`. |
| `POST /api-keys` | `ApiKeyService.createApiKey` | `createApiKey`. Returns `CreatedApiKey { key, secret }`; the secret is returned exactly once. Token format changes from Pigeon `pgl_<64 hex>` (prefix = first 12 characters) to ADR-0006 `tgl_<id>_<64 hex>` with `key_prefix = "tgl_<id>"`. Scopes from the ADR-0006 §10.5 set (Pigeon's four keep their names); callers may grant only scopes they hold, `operator` only by operator keys. `ctx.idempotency_key` is rejected (see Open points). Duplicate name → `Conflict "already_exists"`; unknown `user_id` → `InvalidArgument "invalid_reference"`. Scope `keys:write`. |
| `GET /api-keys/{id}` | `ApiKeyService.getApiKey` | `getApiKey`. Metadata only, never `secret_hash`. Cross-tenant → `NotFound`. Scope `keys:read`. |
| `DELETE /api-keys/{id}` | `ApiKeyService.revokeApiKey` | `revokeApiKey`. Sets `revoked_at`, keeps the row; repeating it succeeds (Pigeon repeat `DELETE` → 204); cross-tenant → `NotFound`. Evicts the verification cache immediately (ADR-0006 §10.5). Scope `keys:write`. |
| `GET /network-policies` | `NetworkPolicyService.listNetworkPolicies` | `listNetworkPolicies`. Order `id` ascending (Pigeon `NetworkPolicySort` default). Scope `gateways:read` (see Open points, scopes). |
| `POST /network-policies` | `NetworkPolicyService.createNetworkPolicy` | `createNetworkPolicy`. `NetworkPolicyWrite`; Pigeon defaults (`region` EU868, `rx1_delay` 1, `rx2_delay` 2, `rx2_frequency_hz` 869525000, `rx2_data_rate` 0, `enabled` true) become required fields. `region` → `common.Region`. Server-generated `id`. Duplicate name → `Conflict "already_exists"`. Idempotent. Scope `gateways:write`. |
| `GET /network-policies/{id}` | `NetworkPolicyService.getNetworkPolicy` | `getNetworkPolicy`. Cross-tenant → `NotFound` (Pigeon test). Scope `gateways:read`. |
| `PUT /network-policies/{id}` | `NetworkPolicyService.updateNetworkPolicy` | `updateNetworkPolicy`. Full replacement with `NetworkPolicyWrite`; `If-Match` → `expected_revision`. Scope `gateways:write`. |
| `DELETE /network-policies/{id}` | `NetworkPolicyService.deleteNetworkPolicy` | No operationId in the snapshot (shared `restrictedDelete` template). Areas or device groups in the policy → `ResourceInUse` (Pigeon test `delete-policy-area-blocked` → `resource_in_use`). Scope `gateways:write`. |
| `GET /areas` | `AreaService.listAreas` | `listAreas`. Order `id` ascending. Scope `gateways:read`. |
| `POST /areas` | `AreaService.createArea` | `createArea`. `AreaWrite`; `enabled` required. Missing or cross-tenant `network_policy_id` → `NotFound "network_policy"` (Pigeon 404). Server-generated `id`. Idempotent. Scope `gateways:write`. |
| `GET /areas/{id}` | `AreaService.getArea` | `getArea`. Scope `gateways:read`. |
| `PUT /areas/{id}` | `AreaService.updateArea` | `updateArea`. Full replacement; absent `description` clears it. `If-Match` → `expected_revision`. Scope `gateways:write`. |
| `DELETE /areas/{id}` | `AreaService.deleteArea` | `deleteArea` ("Delete an unreferenced area"). Gateways in the area → `ResourceInUse` (Pigeon test `delete-area-blocked`). Scope `gateways:write`. |
| `GET /gateways` | `GatewayService.listGateways` | `listGateways`. Order `gateway_eui` ascending (Pigeon `GatewaySort` default). Each `Gateway` carries its optional read-only `GatewayStatus`. Scope `gateways:read`. |
| `POST /gateways` | `GatewayService.createGateway` | `createGateway`. `GatewayWrite` → `GatewayCreate`; `transport` → `common.GatewayTransport` (only `SEMTECH_UDP`; Pigeon rejects `mqtt` with 400). Defaults (`transport`, `tx_rf_chain` 0, `antenna_gain_db` 0, `enabled` true) become required. Cross-tenant `area_id` → `NotFound "area"` (Pigeon test). EUIs are global: a registered EUI → `Conflict "already_exists"`. Idempotent. Scope `gateways:write`. |
| `GET /gateways/{gatewayEui}` | `GatewayService.getGateway` | `getGateway` ("registration and observed status"). `gateway_status` → `Gateway.status`; Pigeon `remote_endpoint`, `last_seen_at`, `last_pull_at`, `last_tx_ack_at`, `gps_locked`, `packets_received`, `packets_transmitted`, `tx_failures` keep their names; new `updated_at`; `health_json` not exposed. A malformed EUI → `InvalidArgument` (Pigeon 400). Scope `gateways:read`. |
| `PUT /gateways/{gatewayEui}` | `GatewayService.updateGateway` | `updateGateway`. Body → `GatewayUpdate` without `gateway_eui` (the EUI is argument 2 and immutable; Pigeon requires it repeated in the body) and without status (observed fields are read-only). `If-Match` → `expected_revision`. Scope `gateways:write`. |
| `DELETE /gateways/{gatewayEui}` | `GatewayService.deleteGateway` | No operationId in the snapshot (`restrictedDelete`). Deletes registration and `gateway_status`; retained uplink receptions, downlink attempts or Join-Accept handoffs → `ResourceInUse` (Pigeon test `delete-gateway-blocked`). Scope `gateways:write`. |
| `GET /device-groups` | `DeviceGroupService.listDeviceGroups` | `listDeviceGroups`. Order `id` ascending. Scope `profiles:read` (see Open points, scopes). |
| `POST /device-groups` | `DeviceGroupService.createDeviceGroup` | `createDeviceGroup`. `DeviceGroupWrite`; `enabled` required. Missing or cross-tenant `network_policy_id` → `NotFound "network_policy"` (Pigeon test). Server-generated `id`; duplicate name → `Conflict "already_exists"`. Idempotent. Scope `profiles:write`. |
| `GET /device-groups/{id}` | `DeviceGroupService.getDeviceGroup` | `getDeviceGroup`. Scope `profiles:read`. |
| `PUT /device-groups/{id}` | `DeviceGroupService.updateDeviceGroup` | `updateDeviceGroup`. Full replacement; `If-Match` → `expected_revision`. Scope `profiles:write`. |
| `DELETE /device-groups/{id}` | `DeviceGroupService.deleteDeviceGroup` | `deleteDeviceGroup`. Device profiles in the group → `ResourceInUse` (Pigeon test `delete-group-blocked`). Scope `profiles:write`. |
| `GET /device-profiles` | `DeviceProfileService.listDeviceProfiles` | `listDeviceProfiles` ("immutable device-profile revisions"). Order `id` ascending. Scope `profiles:read`. |
| `POST /device-profiles` | `DeviceProfileService.createDeviceProfile` | `createDeviceProfile` ("Create a device-profile revision"). `DeviceProfileWrite` → `DeviceProfileCreate`: `group_id` → `device_group_id`; string enums → `common.LorawanVersion`/`Region`/`DeviceClass`/`ActivationMode`; defaults become required. The revision is published on create (Pigeon test: `published_at` set). Duplicate (`name`, `profile_revision`) → `Conflict "already_exists"`. TS014 `vendor_id`, `vendor_profile_id`, `capabilities` not ported (ADR-0006 §16). Scope `profiles:write`. |
| `GET /device-profiles/{id}` | `DeviceProfileService.getDeviceProfile` | `getDeviceProfile`. Scope `profiles:read`. |
| — (no `PUT`) | — | Pigeon has no update for device profiles: a published revision is immutable; changed behaviour is a new revision and devices move with `updateDevice`. `DeviceProfileService` therefore has no update method. |
| `DELETE /device-profiles/{id}` | `DeviceProfileService.deleteDeviceProfile` | `deleteDeviceProfile`. Devices using the revision → `ResourceInUse` (Pigeon test `profile-delete-blocked`). Scope `profiles:write`. |
| `GET /end-devices/vendors/{VendorID}/profiles/{VendorProfileID}` | not ported | TS014 `GetEndDeviceProfileByID`; TS014 capability profiles are out of scope (ADR-0006 §16, `tasks/lns-idl.md`). |
| `GET /devices` | `DeviceService.listDevices` | `listDevices`. Order `dev_eui` ascending (Pigeon `DeviceSort` default). Scope `devices:read`. |
| `POST /devices` | `DeviceService.createDevice` | `createDevice` ("Commission an OTAA device"). `DeviceWrite` → `DeviceCreate`; `app_key` (32 lowercase hex) → write-only `binary` of exactly 16 bytes, passed to `lns-join` through prepare/activate (ADR-0006 §7). Output `credential_configured` → `app_key_configured` (ADR-0006 §10.2 name). Missing or cross-tenant profile → `NotFound "device_profile"` (Pigeon test). DevEUIs are global: a registered DevEUI → `Conflict "already_exists"`. Join service down → `Unavailable "join_service_unavailable"`. Idempotent; replays never contain the key. Scope `devices:write`. |
| `GET /devices/{devEui}` | `DeviceService.getDevice` | `getDevice`. Never returns `app_key` or `join_credential_ref`. Scope `devices:read`. |
| `PUT /devices/{devEui}` | `DeviceService.updateDevice` | `updateDevice` ("Replace device metadata"). `DeviceMetadataWrite` → `DeviceUpdate` without `dev_eui` (immutable, argument 2) and without `app_key` (Pigeon rejects it with 400; the struct has no such field). Cannot change session state, counters, nonces or keys. `If-Match` → `expected_revision`. Scope `devices:write`. |
| `DELETE /devices/{devEui}` | `DeviceService.deleteDevice` | No operationId in the snapshot (`restrictedDelete`; the `deleteDevice` operationId is attached to `DELETE /applications/{id}` by mistake; that path is
`ApplicationService.deleteApplication`). Deletes device, join credential and unused join state; sessions, uplinks, downlinks, handoffs or consumed DevNonces → `ResourceInUse` (Pigeon test `device-delete-blocked` with a used DevNonce). Scope `devices:write`. |
| `GET /devices/{devEui}/session` | `DeviceService.getDeviceSession` | `getDeviceSession` ("non-secret active-session projection"); the task's `getSession`. `DeviceSession` keeps Pigeon's fields: `activation_id`, `tenant_id`, `dev_eui`, `dev_addr` (`common.DevAddr`, 8 hex digits), `fcnt_up`, `n_fcnt_down`, `a_fcnt_down`, `conf_fcnt` (uint32 as `i64`), `last_seen_at`, `version`. All read-only; no keys, nonces, ADR state or MAC commands. No active session → `NotFound "device_session"`. Scope `devices:read`. |
| `GET /v1/tenants/{tenant_id}/gateways` | `GatewayService.listGateways` | `management.md` legacy route; tenant from the key / `ctx.acting_tenant_id` instead of the path. |
| `POST /v1/tenants/{tenant_id}/gateways` | `GatewayService.createGateway` | `management.md` legacy route. |
| `PATCH /v1/tenants/{tenant_id}/gateways/{gateway_eui}` | `GatewayService.updateGateway` | `management.md` legacy route; replacement semantics, no partial update. |
| `DELETE /v1/tenants/{tenant_id}/gateways/{gateway_eui}` | `GatewayService.deleteGateway` | `management.md` legacy route. |
| `GET /v1/tenants/{tenant_id}/profiles` | `DeviceProfileService.listDeviceProfiles` | `management.md` legacy route. |
| `POST /v1/tenants/{tenant_id}/profiles` | `DeviceProfileService.createDeviceProfile` | `management.md` legacy route (`--id` chosen by the client there; v1 generates the ID as `openapi.yaml` does). |
| `PATCH /v1/tenants/{tenant_id}/profiles/{profile_id}` | not ported | `management.md` legacy profile update guarded by `profile_revision`; contradicts the immutable revisions of `openapi.yaml` and `DATABASE.md`. Create a new revision instead. |
| `DELETE /v1/tenants/{tenant_id}/profiles/{profile_id}` | `DeviceProfileService.deleteDeviceProfile` | `management.md` legacy route. |
| `GET /v1/tenants/{tenant_id}/devices` | `DeviceService.listDevices` | `management.md` legacy route. |
| `POST /v1/tenants/{tenant_id}/gateways/{gateway_eui}/devices` | `DeviceService.createDevice` | `management.md` legacy route; the gateway in the path has no meaning for an OTAA device and is dropped; `profile_id` → `device_profile_id`. |
| `PATCH /v1/tenants/{tenant_id}/devices/{dev_eui}` | `DeviceService.updateDevice` | `management.md` legacy route; replacement semantics. |
| `DELETE /v1/tenants/{tenant_id}/devices/{dev_eui}` | `DeviceService.deleteDevice` | `management.md` legacy route. |
| `GET /applications` | `ApplicationService.listApplications` | `listApplications`. Order `id` ascending (Pigeon `ApplicationSort` default; `sort` not ported). Scope `applications:read`. |
| `POST /applications` | `ApplicationService.createApplication` | `createApplication`. `ApplicationWrite`; `enabled` required instead of defaulting to true. Server-generated `id`. Duplicate name → `Conflict "already_exists"`; unknown fields cannot be sent (Pigeon 400 on extra fields). Idempotent. Scope `applications:write`. |
| `GET /applications/{id}` | `ApplicationService.getApplication` | `getApplication`. Cross-tenant → `NotFound` (Pigeon test). Scope `applications:read`. |
| `PUT /applications/{id}` | `ApplicationService.updateApplication` | `updateApplication`. Full replacement; absent `description` clears it. `If-Match` → `expected_revision`. Scope `applications:write`. |
| `DELETE /applications/{id}` | `ApplicationService.deleteApplication` | Device profiles referencing the application raise `ResourceInUse` with dependent `device_profile`. Successful deletion removes its retained application events. Scope `applications:write`. |
| `GET /integrations` | not mapped (ADR-0009) | Forward application events from EventService.poll in the SDK. |
| `POST /integrations` | not mapped (ADR-0009) | Forward application events from EventService.poll in the SDK. |
| `GET /integrations/{id}` | not mapped (ADR-0009) | Forward application events from EventService.poll in the SDK. |
| `PUT /integrations/{id}` | not mapped (ADR-0009) | Forward application events from EventService.poll in the SDK. |
| `DELETE /integrations/{id}` | not mapped (ADR-0009) | Forward application events from EventService.poll in the SDK. |
| `GET /uplinks` | `UplinkService.listUplinks` | `listUplinks` ("retained uplink frame records"). Order newest first (`received_at`, then `id`, descending); the Pigeon test sorts `-received_at`. `phy_payload_base64`/`application_payload_base64` → `binary` `phy_payload`/`application_payload`; `dev_addr` → `common.DevAddr`; `mtype` string → `UplinkMType`; `fcnt_up` → `i64`. Each `Uplink` carries all `receptions`. Scope `uplinks:read`. |
| `GET /uplinks/{id}` | `UplinkService.getUplink` | `getUplink` ("an uplink and all gateway receptions"). `UplinkReception` keeps Pigeon's fields (`concentrator_tmst` and `frequency_hz` as `i64`, `snr` as `double`). Cross-tenant or purged → `NotFound "uplink"`. Scope `uplinks:read`. |
| `GET /downlinks` | `DownlinkService.listDownlinks` | `listDownlinks` ("queued and historical downlinks"). Order newest first (`created_at`, then `id`, descending; the Pigeon test sorts `-created_at`). `payload_base64` → `binary payload`; `status` → `DownlinkStatus` (the eight `downlink_queue.status` values); `priority` → `DownlinkPriority`; new read-only `ack_required` (migration 010) and `frame_counter`, `expires_at`. Each `Downlink` carries its `attempts`. Scope `downlinks:read`. |
| `POST /downlinks` | `DownlinkService.enqueueDownlink` | `enqueueDownlink` ("Enqueue a Class A application downlink", 202). `DownlinkWrite` → `DownlinkEnqueue`; defaults (`confirmed` false, `priority` normal) become required. Idempotent per ADR-0006 §10.2 through `ctx.idempotency_key` (24 h replay of the stored result); `correlation_id` stays required and unique per tenant (`UNIQUE (tenant_id, correlation_id)`), a reuse → `Conflict "already_exists"`. `confirmed = true` → `InvalidArgument "unsupported_feature"` (ADR-0006 §8.3; Pigeon's test accepts it). Unknown device → `NotFound "device"`, no active session → `NotFound "device_session"`. Payload 1–222 bytes and within the current DR maximum (ADR-0006 §8.3). Full per-device queue → `Overloaded`. Scope `downlinks:write` (Pigeon scope of the same name). |
| `POST /tenants/{tenantId}/devices/{devEui}/downlinks` | `DownlinkService.enqueueDownlink` | `enqueueTenantDeviceDownlink`. Tenant from the key / `ctx.acting_tenant_id`, DevEUI into `DownlinkEnqueue.dev_eui`. The client-chosen `id` is not ported: v1 generates the downlink ID; clients put their identifier in `correlation_id` (Pigeon copies `id` there when `correlation_id` is absent) and retry safety comes from `ctx.idempotency_key`. `payload_hex` → `binary payload`. |
| — (new) | `DownlinkService.enqueueTypedDownlink` | Scope `downlinks:write`. Uses raw enqueue validation, queue limits and 24 h idempotency, including `Conflict "already_exists"` and `"idempotency_key_reused"`. A missing or mismatched DOWNLINK binding for the device profile and FPort raises `InvalidArgument "schema_not_bound"` (field `downlink.schema`). Encode errors use the leaf path or `values` as the field and the encode error code as the reason. Encoded bytes must fit the same payload limits, including the current data rate (`InvalidArgument "too_long"` for excess bytes). The returned downlink carries the pinned schema reference. |
| `GET /downlinks/{id}` | `DownlinkService.getDownlink` | `getDownlink` ("downlink state and attempts"). `DownlinkAttempt` keeps the `downlink_attempts` fields `attempt`, `gateway_eui`, `rx_window` (→ `RxWindow`), `concentrator_tmst`, `frequency_hz`, `data_rate`, `status` (→ `DownlinkAttemptStatus`), `tx_ack_code`, plus migration 007 `coding_rate`, `power_dbm` and `created_at`/`completed_at`; `phy_payload` and `deadline_monotonic_ms` are not exposed. Cross-tenant → `NotFound` (Pigeon test). Scope `downlinks:read`. |
| `DELETE /downlinks/{id}` | `DownlinkService.cancelDownlink` | `cancelDownlink` ("Cancel a downlink that has not consumed a frame counter"). Returns the cancelled `Downlink` instead of 204. A downlink past `CLAIMED`, or already cancelled, → `Conflict "not_cancellable"` (Pigeon returns 409 `resource_in_use` for a repeated cancel; `ResourceInUse` is reserved for delete dependents here). Scope `downlinks:write`. |
| `GET /events` | `EventService.listEvents` | Lists audit records newest first. Pigeon `Event` maps to `AuditEvent` with `AuditCategory.AUDIT`, `event_type`, typed `audit_result` and optional `actor_key_id`. Scope `events:read`. |
| — (new) | `EventService.poll` | No Pigeon equivalent (Pigeon delivers only through integrations). Long-poll of ADR-0006 §10.4 with the task's signature `poll(ctx, after_cursor, max_events, wait_ms)`; `Event` carries `EventType` and every `application.uplink` v1 field of `LID-008` (`version`, `type` → `event_type`, `event_id`, `correlation_id`, `tenant_id`, `application_id`, `device_id`/`dev_eui` → `dev_eui`, `activation_id`, `dev_addr`, `fcnt_up`, `fport`, `payload_base64` → `binary payload`, `received_at`, `best_reception` → `ReceptionSummary`). New `application.uplink` events use version 2 and carry `payload_decode`. Scope `events:read`. |
| `/v1/integrations` and `/v1/integrations/{id}` (`management.md`) | not mapped (ADR-0009) | Same integration paths under the `/v1` server URL. |
| `GET /v1/downlinks` (`management.md`) | as the `openapi.yaml` row | Same operation under the `/v1` server URL. |


## Payload schemas (ADR-0007)

`PayloadSchemaService` adds the following tenant-scoped methods to the
Thrift API. They have no Pigeon REST equivalents. Uplink reads include
`payload_decode` whenever `application_payload` is present, including the
`NO_SCHEMA` outcome.

| Method | Scope | Validation and resource errors |
| --- | --- | --- |
| `registerSchema` | `schemas:write` | Descriptor errors use `InvalidArgument` with a JSON Pointer and the descriptor error code. Quota exhaustion raises `InvalidArgument "quota_exceeded"`. Conflicts use `"immutable_version"` or `"idempotency_key_reused"`. |
| `getSchema` | `schemas:read` | Invalid ID or version raises `InvalidArgument "malformed"` or `"out_of_range"`, respectively. Missing or cross-tenant versions raise `NotFound "payload_schema"`. |
| `listSchemas` | `schemas:read` | Invalid limit or cursor raises `InvalidArgument "out_of_range"` or `"malformed"`, respectively. |
| `putBinding` | `schemas:write` | `Conflict "already_exists"` on create or `"revision_mismatch"` on stale replacement, both with `current_revision`. Missing references raise `NotFound "device_profile"`, `"payload_schema"` or `"payload_binding"`. An invalid FPort raises `InvalidArgument "out_of_range"`. |
| `listBindings` | `schemas:write` | Missing or cross-tenant profile raises `NotFound "device_profile"`. Invalid profile ID or cursor raises `InvalidArgument "malformed"`; invalid limit raises `"out_of_range"`. |
| `deleteBinding` | `schemas:write` | Stale revisions raise `Conflict "revision_mismatch"` with `current_revision`. Missing resources raise `NotFound "device_profile"` or `"payload_binding"`; invalid FPort raises `InvalidArgument "out_of_range"`. Dependents can cause `ResourceInUse`. |
| `decodePayload` | `schemas:read` | Invalid references raise `InvalidArgument`. Missing or cross-tenant versions and mismatched hash pins raise `NotFound "payload_schema"`. Decode errors return `FAILED` with a `PayloadError`. |
| `encodePayload` | `schemas:read` | Missing or cross-tenant versions and mismatched hash pins raise `NotFound "payload_schema"`. Invalid references raise `InvalidArgument`; encode errors use the leaf path or `values` as the field and the encode error code as the reason. |

## Open points

- **Python namespaces (unverified).** The task requires
  `namespace py tagline.rpc.v1` in every v1 file. With the Apache Python
  generator each IDL file writes `<namespace>/ttypes.py`, so files sharing
  one namespace may overwrite each other's types. Not verified here (no
  Thrift compiler run in this task); the SDK task should check with the
  pinned compiler and, if confirmed, decide on per-file namespaces such as
  `tagline.rpc.v1.common`.
- **Id pattern.** ADR-0006 `Id` is `[a-z0-9][a-z0-9-]{0,62}`; Pigeon IDs
  are `^[a-z0-9][a-z0-9_-]*$` (underscore allowed, no length bound). The IDL
  follows the ADR; Pigeon IDs containing `_` or longer than 63 characters
  cannot be imported unchanged.
- **Sorting.** Pigeon lists accept an allow-listed `sort`; ADR-0006
  `PageRequest` has only `limit` and `cursor`. Lists use a fixed stable order
  documented per method.
- **Choices where Pigeon and the ADR are silent** (slice 1): `UNKNOWN = 0`
  in every enum; `Revision` and `ResourceRef` typedef/struct;
  `Unauthenticated.reason` values `missing`/`invalid` (unknown, revoked and
  expired keys indistinguishable); `ResourceInUse` lists at most 20
  dependents; system methods reject `acting_tenant_id`; `getServerInfo` needs
  no scope, `status` needs `operator`; the set of P9 counters in
  `StatusMetrics`; feature-flag tokens are strings so unknown flags survive
  old SDKs.
- **Method names (ADR conflict).** ADR-0006 §10.3 maps REST verbs to
  methods named `list`, `get`, `create`, `update`, `delete`. `list` is a
  Thrift keyword (`list<T>`), so `TenantService.list` cannot be parsed, and
  `delete` is in the Apache compiler's reserved-word list. From slice 2 on
  methods use Pigeon's operationIds (`listTenants`, `getUser`,
  `revokeApiKey`, ...); `TenantService.bootstrap` keeps the ADR name.
  `idl/check` rejects keywords and reserved words as method, argument and
  field names. The reserved-word list should be confirmed against the pinned
  compiler (`THRIFT_VERSION`) by the SDK task; the ADR excerpt
  should be updated.
- **`expected_revision` placement.** Updates take it as argument 3, between
  the resource ID (argument 2) and the replacement struct (argument 4), so
  the replacement struct stays free of concurrency metadata. Later slices
  should follow the same shape.
- **API-key create vs idempotency (ADR tension).** ADR-0006 §10.2 makes
  creates idempotent by storing and replaying the result for 24 h, while
  §10.5 stores only a hash and shows the secret once. Replaying
  `CreatedApiKey` would require keeping the plaintext secret, so
  `ApiKeyService.createApiKey` rejects `ctx.idempotency_key` with
  `InvalidArgument { field = "ctx.idempotency_key", reason =
  "not_supported" }`; a retried create fails with `Conflict
  "already_exists"` on the unique name, and the client revokes and
  recreates.
- **Plain tenant create not ported.** Pigeon `openapi.yaml` `createTenant`
  creates a bare tenant with a server-generated ID; the task defines only
  `bootstrap`. A tenant without the bootstrap resources cannot be created
  through v1; adding `TenantService.createTenant` later is additive.
- **Bootstrap inputs and derived IDs** (Pigeon snapshot silent). The
  snapshot shows `<id>-network`, `<id>-app`, `<id>-group` and
  `<id>-profile`; the area ID `<id>-area`, naming all derived resources
  after the tenant, the 55-character limit on the tenant ID and the
  required `net_id` and `gateway_name` are Tagline choices.
- **Scopes.** ADR-0006 §10.5 lists `<resource>:read/write` for tenants,
  users, keys, gateways, profiles, devices, applications,
  downlinks, uplinks, events plus `operator`. It names no scope for network
  policies, areas or device groups; slice 3 maps network policies and areas
  onto `gateways:read`/`gateways:write` (network configuration) and device
  groups onto `profiles:read`/`profiles:write` (groups exist to hold
  profiles) instead of adding scopes. The ADR scope list should state this
  or add dedicated scopes (additive). Also, `uplinks:write`/`events:write` authorize no v1
  method. Scopes are strings, not an enum, so they match
  `PermissionDenied.required_scope` and survive old SDKs. Tagline choices:
  `operator` implies every other scope; `:write` does not imply `:read`;
  no privilege escalation through `createApiKey`; `last_used_at` is
  updated at most once per minute. How the first operator key is created
  (CLI, out of band) is outside the IDL.
- **Users and roles.** v1 authenticates only API keys (ADR-0006 §10.5);
  user passwords are stored for parity but no v1 method verifies them, and
  roles are labels without authorization meaning (Pigeon defers its role
  vocabulary past MVP). There is no `password_configured` output flag
  because a password is required on create and cannot be removed. Email
  addresses are compared byte for byte as in Pigeon's `UNIQUE (tenant_id,
  email)`.
- **Gateway EUI disclosure.** Gateway EUIs are globally unique in Pigeon, so
  `bootstrap` reports `Conflict "already_exists"` for an EUI registered by
  another tenant; operators already see all tenants, so nothing leaks to
  tenant-bound keys.
- **Choices where Pigeon and the ADR are silent** (slice 2): tenant,
  user and key lists ordered by `id` (Pigeon `sort` not ported); input
  `enabled` flags required instead of defaulting to true; email length
  3–254 bytes; password length 12–256 characters; role bounds; `TenantService`
  rejects `ctx.acting_tenant_id` and takes the tenant as an argument;
  tenant-bound keys get `NotFound` for other tenants; `deleteTenant` and
  `bootstrap` require `operator`; a key may revoke itself.
- **Device-profile publication (Pigeon silent).** `device_profiles.published_at`
  is nullable, but the snapshot has no draft or publish operation and its
  test shows `published_at` set on create. v1 publishes on create and has
  no update; `published_at` stays optional on output so drafts can be added
  later. `management.md`'s `PATCH .../profiles/{profile_id}` (update by
  `profile_revision`) contradicts `openapi.yaml` and is not ported.
- **TS014 fields of device profiles.** `vendor_id`, `vendor_profile_id` and
  `capabilities` (migrations 005, 009) are omitted per ADR-0006 §16; adding
  them later as optional fields is additive.
- **`app_key_configured` vs `credential_configured`.** The output flag uses
  the ADR-0006 §10.2 name; Pigeon calls it `credential_configured`. Since
  `app_key` is required on create (Pigeon `DeviceWrite`, ADR §7 "never
  joinable without its credential"), it is true for every device created
  through v1.
- **Method name `getDeviceSession`.** The task names it `getSession`; it
  follows Pigeon's operationId like every other method (see "Method
  names").
- **Parent references.** A missing or cross-tenant parent in a create or
  update (`network_policy_id`, `area_id`, `device_group_id`,
  `application_id`, `device_profile_id`) raises `NotFound` naming the
  parent, as Pigeon's tests return 404. `ApiKeyCreate.user_id` (slice 2)
  raises `InvalidArgument "invalid_reference"` instead; the RPC task should
  pick one rule, or slice 5 should align them.
- **Global EUIs.** As for gateway EUIs in `bootstrap`, DevEUIs and gateway
  EUIs are primary keys across tenants in Pigeon, so a tenant-bound key
  learns from `Conflict "already_exists"` that another tenant registered an
  EUI. This matches Pigeon; avoiding it would need per-tenant EUIs, which
  radio resolution does not support.
- **Delete dependents.** `ResourceInUse.dependents` uses the resource names
  `area`, `device_group`, `gateway`, `device_profile`, `device`,
  `device_session`, `uplink`, `downlink`, `join_accept_handoff` and
  `join_state` (a device with consumed DevNonces; id = DevEUI). Pigeon
  reports only `resource_in_use` without listing dependents.
- **Choices where Pigeon and the ADR are silent** (slice 3): server-generated
  IDs for network policies, areas, groups and profiles (Pigeon generates
  32-character IDs for groups and profiles; v1 uses the common `Id` rules);
  `description` 1–1024 characters; RX2 frequency 863–870 MHz; `tx_rf_chain`
  0..1 (two-chain SX130x concentrators); antenna gain −10..30 dBi; altitude
  −1000..10000 m and latitude/longitude given together; `altitude_m` is
  exposed on output although Pigeon's test does not return it;
  `profile_revision` as `i32` 1..2^31−1; `group_id` renamed
  `device_group_id`; `GatewayStatus.updated_at` and a 64-byte
  `remote_endpoint` bound; no status field for `health_json`; the
  `gateway_status` counters as `i64` ≥ 0; `rx2_delay` is not forced to
  `rx1_delay + 1` (Pigeon checks only the ranges). `common.DevAddr` was
  added to `common.thrift` for the session projection and slice 4.
- **Downlink idempotency vs `correlation_id`** (slice 4). ADR-0006 §10.2
  makes enqueues idempotent through `ctx.idempotency_key`; Pigeon instead
  relies on the required, tenant-unique `correlation_id` (and the
  client-chosen `id` of the tenant route). v1 keeps both: the key replays
  the stored result for 24 h, a reused `correlation_id` without a matching
  key raises `Conflict "already_exists"`. The replayed `Downlink` is the
  state at enqueue time, not the current state.
- **Confirmed downlinks** (slice 4). Pigeon's `DownlinkWrite.confirmed` and
  its test accept `confirmed = true`; ADR-0006 §8.3 puts confirmed
  application downlinks out of scope for the first profile. The field is
  kept for parity and `true` raises `InvalidArgument
  "unsupported_feature"`; enabling it later changes no type.
- **ADR excerpt fields of `EnqueueDownlink`.** The illustrative ADR-0006
  §10.3 excerpt has `high_priority: bool` and `expires_in_ms`; v1 follows
  Pigeon `DownlinkWrite` (`priority` enum, absolute `expires_at`, required
  `correlation_id`, `confirmed`) and names the struct `DownlinkEnqueue` and
  the method `enqueueDownlink` (see "Method names"). The ADR excerpt should
  be updated.
- **Downlink cancellation** (slice 4). Cancellable only while `QUEUED`, or
  `CLAIMED` without a frame counter; a repeated cancel raises `Conflict
  "not_cancellable"` where Pigeon returns 409 `resource_in_use`. The
  method returns the cancelled `Downlink` instead of Pigeon's empty 204.
- **Application events** (slice 4, Pigeon silent beyond `LID-008`).
  Pigeon defines only `application.uplink` v1. Tagline emits version 2 with
  `payload_decode` (ADR-0007 §10). ADR-0006 §10.4 says events
  are written for accepted uplinks, joins and downlink outcomes, so
  `EventType` also has `APPLICATION_JOIN` (header fields only) and
  `APPLICATION_DOWNLINK` (`DownlinkEventData`: terminal status, frame
  counter, TX_ACK code); their names, the terminal-status trigger and the
  fields are Tagline choices. Thrift has no union: type-specific fields are
  optional structs present iff `event_type` matches. Events are emitted
  only for frames with FPort 1–223 (`LID-008`), so MAC-only uplinks produce
  none. `Event.application_id` is the application of the device's profile
  at commit time.
- **Event cursors** (slice 4, Tagline choices). `after_cursor = ""` starts
  at the oldest retained event; there is no "start from now" call (adding
  one is additive). A cursor older than retention is not an error: the
  batch starts at the oldest retained event with `truncated = true`.
  `max_events` 1–100 and `wait_ms` 0–30000 are plain arguments, because
  method arguments in the §9.2 subset carry no `optional`; poll is
  tenant-wide (no per-application filter yet; a new argument is additive).
- **Traffic list order and filters** (slice 4). Uplinks, downlinks and the
  audit log are listed newest first (the Pigeon tests sort `-received_at`,
  `-created_at`, `-id`), unlike configuration lists ordered by `id`. Pigeon
  has no per-device filters and v1 adds none yet; a filter argument would
  be additive.
- **Uplink records** (slice 4, Tagline choices). `UplinkMType` lists only
  the two data-up types: uplink records are accepted data frames (joins
  are not stored in `uplink_frames` by any snapshot test); join request
  records would be an additive value. `phy_payload` is exposed as in
  Pigeon; it is ciphertext plus MIC, not key material.
- **OCaml keywords as names.** `type` (Pigeon `Event.type`, `LID-008`
  `type`) is an OCaml keyword, which `thrift_gen` would have to mangle; the
  fields are named `event_type`. `idl/check` does not yet reject OCaml
  keywords; the `thrift_gen` task should decide whether to mangle or
  reject them.
- **Interim checks.** `lib/thrift_idl` and `tools/thrift_gen` are not on
  `main` yet; `idl/check/` runs a line-based POSIX awk review of the
  conventions from `dune runtest`. Replace it with the real parser once
  `thrift_idl` is merged.
- **Private join contract.** Section 10.2 describes the public RPC boundary.
  The internal service uses its own `RequestContext` with a correlation
  request ID and trusts clients admitted by the private Unix socket.
  Tenant-scoped calls carry explicit tenant IDs and scope record lookups
  accordingly. Startup replay and health are process-wide. The private
  exception set adds `JoinRejected` for radio rejection and uses
  `Conflict.reason` without a public resource revision. Credential
  activation and handoff outcomes use state transitions in place of
  `expected_revision`. The AppKey is a required write-only input to
  `prepareCredential`. Only `handleJoinRequest` returns session keys,
  because the LNS needs them to persist the session and the service is
  served on a private Unix socket.
- **Join recovery and commissioning details.** Pigeon documents the
  underlying transitions but does not specify a private RPC schema. The
  request-ID retry protocol, opaque credential reference bounds, typed
  rejection reasons, health fields and paged `listPendingHandoffs` are
  Tagline contract choices. Replay queries use a process-wide cursor and
  omit expired or previous-boot handoffs. The LNS checks that it committed
  the corresponding session before replaying a handoff. Credential deletion
  uses the pending-handoff rule from `tasks/lns-join.md` and preserves
  anti-replay state. ADR-0006 §7 describes the join transaction at the
  logical level. The separate databases leave cross-process recovery and
  serialization of the tenant address sequence to the join and runtime
  implementations.
- **Public convention review.** `DeviceCreate.app_key` is required even
  though §10.2 describes optional AppKey inputs. `TenantService` takes an
  explicit target for tenant administration and rejects
  `ctx.acting_tenant_id`; tenant-bound keys are restricted to their own
  tenant. `common.DevAddr` projects a 32-bit address as canonical hex text
  rather than a numeric `i64`. `Event` skips field IDs 12–19 between metadata
  and typed payloads. These existing declarations keep their wire IDs.
