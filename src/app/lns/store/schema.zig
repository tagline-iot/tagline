//! LNS SQLite schema: the complete migration history (OCaml
//! `lib/lns_store/schema.ml`). The SQL is byte-identical to the OCaml
//! strings, so a database written by either build opens in the other (D3).

const std = @import("std");
const lns_storage = @import("../../../lib/db/lns_storage.zig");
const Db = lns_storage.Db;
const Result = @import("../../../lib/result.zig").Result;

/// Initial tenancy and configuration migration.
pub const v1 =
    (
        \\
        \\CREATE TABLE tenants (
        \\  tenant_id TEXT NOT NULL PRIMARY KEY
        \\    CHECK (length(tenant_id) BETWEEN 1 AND 63 AND instr(tenant_id, char(0)) = 0
        \\    AND tenant_id GLOB '[a-z0-9]*' AND tenant_id NOT GLOB '*[^a-z0-9-]*'),
        \\  name TEXT NOT NULL,
        \\  enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
        \\  revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  UNIQUE (name)
        \\) STRICT;
        \\
        \\CREATE TABLE users (
        \\  id TEXT NOT NULL PRIMARY KEY
        \\    CHECK (length(id) BETWEEN 1 AND 63 AND instr(id, char(0)) = 0
        \\    AND id GLOB '[a-z0-9]*' AND id NOT GLOB '*[^a-z0-9-]*'),
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  email TEXT NOT NULL,
        \\  display_name TEXT,
        \\  password_hash TEXT NOT NULL,
        \\  roles_json TEXT NOT NULL DEFAULT '[]',
        \\  enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
        \\  revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  UNIQUE (tenant_id, email),
        \\  UNIQUE (tenant_id, id)
        \\) STRICT;
        \\
        \\CREATE TABLE api_keys (
        \\  id TEXT NOT NULL PRIMARY KEY
        \\    CHECK (length(id) BETWEEN 1 AND 63 AND instr(id, char(0)) = 0
        \\    AND id GLOB '[a-z0-9]*' AND id NOT GLOB '*[^a-z0-9-]*'),
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  user_id TEXT,
        \\  name TEXT NOT NULL,
        \\  key_prefix TEXT NOT NULL,
        \\  secret_hash BLOB NOT NULL,
        \\  scopes_json TEXT NOT NULL DEFAULT '[]',
        \\  expires_at TEXT,
        \\  last_used_at TEXT,
        \\  revoked_at TEXT,
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
        \\  FOREIGN KEY (tenant_id, user_id) REFERENCES users(tenant_id, id) ON DELETE RESTRICT,
        \\  UNIQUE (tenant_id, name),
        \\  UNIQUE (key_prefix)
        \\) STRICT;
        \\
        \\CREATE TABLE network_policies (
        \\  id TEXT NOT NULL PRIMARY KEY
        \\    CHECK (length(id) BETWEEN 1 AND 63 AND instr(id, char(0)) = 0
        \\    AND id GLOB '[a-z0-9]*' AND id NOT GLOB '*[^a-z0-9-]*'),
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  name TEXT NOT NULL,
        \\  net_id TEXT NOT NULL CHECK (length(net_id) = 6 AND instr(net_id, char(0)) = 0
        \\    AND net_id NOT GLOB '*[^0-9a-f]*'),
        \\  region TEXT NOT NULL DEFAULT 'EU868' CHECK (region = 'EU868'),
        \\  rx1_delay INTEGER NOT NULL DEFAULT 1 CHECK (rx1_delay BETWEEN 1 AND 15),
        \\  rx2_delay INTEGER NOT NULL DEFAULT 2 CHECK (rx2_delay BETWEEN 2 AND 16),
        \\  rx2_frequency_hz INTEGER NOT NULL DEFAULT 869525000,
        \\  rx2_data_rate INTEGER NOT NULL DEFAULT 0 CHECK (rx2_data_rate BETWEEN 0 AND 7),
        \\  enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
        \\  revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  UNIQUE (tenant_id, name),
        \\  UNIQUE (tenant_id, id)
        \\) STRICT;
        \\
        \\CREATE TABLE areas (
        \\  id TEXT NOT NULL PRIMARY KEY
        \\    CHECK (length(id) BETWEEN 1 AND 63 AND instr(id, char(0)) = 0
        \\    AND id GLOB '[a-z0-9]*' AND id NOT GLOB '*[^a-z0-9-]*'),
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  network_policy_id TEXT NOT NULL,
        \\  name TEXT NOT NULL,
        \\  description TEXT,
        \\  enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
        \\  revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  FOREIGN KEY (tenant_id, network_policy_id)
        \\    REFERENCES network_policies(tenant_id, id) ON DELETE RESTRICT,
        \\  UNIQUE (tenant_id, name),
        \\  UNIQUE (tenant_id, id)
        \\) STRICT;
        \\
        \\CREATE TABLE gateways (
        \\  gateway_eui TEXT NOT NULL PRIMARY KEY CHECK (length(gateway_eui) = 16 AND instr(gateway_eui, char(0)) = 0
        \\    AND gateway_eui NOT GLOB '*[^0-9a-f]*'),
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  area_id TEXT,
        \\  name TEXT NOT NULL,
        \\  description TEXT,
        \\  transport TEXT NOT NULL DEFAULT 'semtech_udp' CHECK (transport = 'semtech_udp'),
        \\  tx_rf_chain INTEGER NOT NULL DEFAULT 0 CHECK (tx_rf_chain >= 0),
        \\  antenna_gain_db REAL NOT NULL DEFAULT 0,
        \\  latitude REAL CHECK (latitude BETWEEN -90 AND 90),
        \\  longitude REAL CHECK (longitude BETWEEN -180 AND 180),
        \\  altitude_m REAL,
        \\  enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
        \\  revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  FOREIGN KEY (tenant_id, area_id) REFERENCES areas(tenant_id, id) ON DELETE RESTRICT,
        \\  UNIQUE (tenant_id, name),
        \\  UNIQUE (tenant_id, gateway_eui)
        \\) STRICT;
        \\
        \\CREATE TABLE gateway_status (
        \\  gateway_eui TEXT NOT NULL PRIMARY KEY CHECK (length(gateway_eui) = 16 AND instr(gateway_eui, char(0)) = 0
        \\    AND gateway_eui NOT GLOB '*[^0-9a-f]*'),
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  remote_endpoint TEXT,
        \\  last_seen_at TEXT,
        \\  last_pull_at TEXT,
        \\  last_tx_ack_at TEXT,
        \\  gps_locked INTEGER CHECK (gps_locked IN (0, 1)),
        \\  packets_received INTEGER NOT NULL DEFAULT 0 CHECK (packets_received >= 0),
        \\  packets_transmitted INTEGER NOT NULL DEFAULT 0 CHECK (packets_transmitted >= 0),
        \\  tx_failures INTEGER NOT NULL DEFAULT 0 CHECK (tx_failures >= 0),
        \\  health_json TEXT NOT NULL DEFAULT '{}',
        \\  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  FOREIGN KEY (tenant_id, gateway_eui) REFERENCES gateways(tenant_id, gateway_eui) ON DELETE RESTRICT
        \\) STRICT;
        \\
        \\CREATE TABLE applications (
        \\  id TEXT NOT NULL PRIMARY KEY
        \\    CHECK (length(id) BETWEEN 1 AND 63 AND instr(id, char(0)) = 0
        \\    AND id GLOB '[a-z0-9]*' AND id NOT GLOB '*[^a-z0-9-]*'),
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  name TEXT NOT NULL,
        \\  description TEXT,
        \\  enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
        \\  revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  UNIQUE (tenant_id, name),
        \\  UNIQUE (tenant_id, id)
        \\) STRICT;
        \\
        \\CREATE TABLE device_groups (
        \\  id TEXT NOT NULL PRIMARY KEY
        \\    CHECK (length(id) BETWEEN 1 AND 63 AND instr(id, char(0)) = 0
        \\    AND id GLOB '[a-z0-9]*' AND id NOT GLOB '*[^a-z0-9-]*'),
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  network_policy_id TEXT NOT NULL,
        \\  name TEXT NOT NULL,
        \\  description TEXT,
        \\  enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
        \\  revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  FOREIGN KEY (tenant_id, network_policy_id)
        \\    REFERENCES network_policies(tenant_id, id) ON DELETE RESTRICT,
        \\  UNIQUE (tenant_id, name),
        \\  UNIQUE (tenant_id, id)
        \\) STRICT;
        \\
        \\CREATE TABLE device_profiles (
        \\  id TEXT NOT NULL PRIMARY KEY
        \\    CHECK (length(id) BETWEEN 1 AND 63 AND instr(id, char(0)) = 0
        \\    AND id GLOB '[a-z0-9]*' AND id NOT GLOB '*[^a-z0-9-]*'),
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  group_id TEXT NOT NULL,
        \\  application_id TEXT NOT NULL,
        \\  name TEXT NOT NULL,
        \\  profile_revision INTEGER NOT NULL DEFAULT 1 CHECK (profile_revision > 0),
        \\  lorawan_version TEXT NOT NULL DEFAULT '1.0.4' CHECK (lorawan_version = '1.0.4'),
        \\  region TEXT NOT NULL DEFAULT 'EU868' CHECK (region = 'EU868'),
        \\  device_class TEXT NOT NULL DEFAULT 'A' CHECK (device_class = 'A'),
        \\  activation_mode TEXT NOT NULL DEFAULT 'OTAA' CHECK (activation_mode = 'OTAA'),
        \\  adr_enabled INTEGER NOT NULL DEFAULT 1 CHECK (adr_enabled IN (0, 1)),
        \\  max_data_rate INTEGER CHECK (max_data_rate BETWEEN 0 AND 7),
        \\  rx1_delay INTEGER NOT NULL DEFAULT 1 CHECK (rx1_delay BETWEEN 1 AND 15),
        \\  published_at TEXT,
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  FOREIGN KEY (tenant_id, group_id) REFERENCES device_groups(tenant_id, id) ON DELETE RESTRICT,
        \\  FOREIGN KEY (tenant_id, application_id) REFERENCES applications(tenant_id, id) ON DELETE RESTRICT,
        \\  UNIQUE (tenant_id, name, profile_revision),
        \\  UNIQUE (tenant_id, id)
        \\) STRICT;
        \\
        \\CREATE TABLE devices (
        \\  dev_eui TEXT NOT NULL PRIMARY KEY CHECK (length(dev_eui) = 16 AND instr(dev_eui, char(0)) = 0
        \\    AND dev_eui NOT GLOB '*[^0-9a-f]*'),
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  join_eui TEXT NOT NULL CHECK (length(join_eui) = 16 AND instr(join_eui, char(0)) = 0
        \\    AND join_eui NOT GLOB '*[^0-9a-f]*'),
        \\  device_profile_id TEXT NOT NULL,
        \\  name TEXT NOT NULL,
        \\  description TEXT,
        \\  join_credential_ref TEXT NOT NULL CHECK (length(join_credential_ref) > 0),
        \\  enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
        \\  revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  FOREIGN KEY (tenant_id, device_profile_id)
        \\    REFERENCES device_profiles(tenant_id, id) ON DELETE RESTRICT,
        \\  UNIQUE (tenant_id, name),
        \\  UNIQUE (tenant_id, dev_eui)
        \\) STRICT;
        \\
        \\CREATE TABLE integrations (
        \\  id TEXT NOT NULL PRIMARY KEY
        \\    CHECK (length(id) BETWEEN 1 AND 63 AND instr(id, char(0)) = 0
        \\    AND id GLOB '[a-z0-9]*' AND id NOT GLOB '*[^a-z0-9-]*'),
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  application_id TEXT NOT NULL,
        \\  name TEXT NOT NULL,
        \\  kind TEXT NOT NULL CHECK (kind IN ('http', 'mqtt')),
        \\  endpoint TEXT NOT NULL,
        \\  config_json TEXT NOT NULL DEFAULT '{}',
        \\  secret_ref TEXT,
        \\  enabled INTEGER NOT NULL DEFAULT 1 CHECK (enabled IN (0, 1)),
        \\  revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  FOREIGN KEY (tenant_id, application_id) REFERENCES applications(tenant_id, id) ON DELETE RESTRICT,
        \\  UNIQUE (tenant_id, name),
        \\  UNIQUE (tenant_id, id)
        \\) STRICT;
        \\
        \\-- Retain historical audit rows after tenant deletion.
        \\CREATE TABLE audit_events (
        \\  id TEXT NOT NULL PRIMARY KEY
        \\    CHECK (length(id) BETWEEN 1 AND 63 AND instr(id, char(0)) = 0
        \\    AND id GLOB '[a-z0-9]*' AND id NOT GLOB '*[^a-z0-9-]*'),
        \\  tenant_id TEXT NOT NULL
        \\    CHECK (length(tenant_id) BETWEEN 1 AND 63 AND instr(tenant_id, char(0)) = 0
        \\    AND tenant_id GLOB '[a-z0-9]*' AND tenant_id NOT GLOB '*[^a-z0-9-]*'),
        \\  actor_type TEXT NOT NULL,
        \\  actor_id TEXT NOT NULL,
        \\  action TEXT NOT NULL,
        \\  resource_type TEXT NOT NULL,
        \\  resource_id TEXT NOT NULL,
        \\  resource_revision INTEGER CHECK (resource_revision > 0),
        \\  correlation_id TEXT NOT NULL
        \\    CHECK (length(correlation_id) BETWEEN 1 AND 128 AND instr(correlation_id, char(0)) = 0
        \\    AND correlation_id NOT GLOB '*[^!-~]*'),
        \\  result TEXT NOT NULL CHECK (result IN ('success', 'denied', 'invalid', 'conflict', 'failed')),
        \\  detail_json TEXT NOT NULL DEFAULT '{}',
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  UNIQUE (tenant_id, id)
        \\) STRICT;
        \\
        \\CREATE TABLE command_results (
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  message_id TEXT NOT NULL,
        \\  correlation_id INTEGER NOT NULL CHECK (correlation_id > 0),
        \\  message_type TEXT NOT NULL,
        \\  outcome TEXT NOT NULL CHECK (outcome IN ('accepted', 'rejected')),
        \\  result_json TEXT NOT NULL,
        \\  committed_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  idempotency_key TEXT
        \\    CHECK (length(idempotency_key) BETWEEN 1 AND 128 AND instr(idempotency_key, char(0)) = 0
        \\    AND idempotency_key NOT GLOB '*[^!-~]*'),
        \\  request_fingerprint BLOB,
        \\  CHECK ((idempotency_key IS NULL) = (request_fingerprint IS NULL)),
        \\  PRIMARY KEY (tenant_id, message_id),
        \\  UNIQUE (tenant_id, message_type, idempotency_key)
        \\) STRICT;
        \\
        \\CREATE INDEX api_keys_tenant_user ON api_keys(tenant_id, user_id);
        \\CREATE INDEX areas_tenant_policy ON areas(tenant_id, network_policy_id);
        \\CREATE INDEX gateways_tenant_area ON gateways(tenant_id, area_id);
        \\CREATE INDEX groups_tenant_policy ON device_groups(tenant_id, network_policy_id);
        \\CREATE INDEX profiles_tenant_group ON device_profiles(tenant_id, group_id);
        \\CREATE INDEX profiles_tenant_application ON device_profiles(tenant_id, application_id);
        \\CREATE INDEX devices_tenant_profile ON devices(tenant_id, device_profile_id);
        \\CREATE INDEX integrations_tenant_application ON integrations(tenant_id, application_id);
        \\CREATE INDEX audit_resource_time ON audit_events(tenant_id, resource_type, resource_id, created_at);
        \\CREATE INDEX devices_resolve_join_identity ON devices(join_eui, dev_eui, enabled, tenant_id);
        \\CREATE INDEX command_results_committed_at ON command_results(committed_at);
        \\
    );

/// LoRaWAN state and durable application events.
pub const v2 =
    (
        \\
        \\CREATE TABLE device_sessions (
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  activation_id INTEGER NOT NULL CHECK (activation_id > 0),
        \\  dev_eui TEXT NOT NULL,
        \\  dev_addr INTEGER NOT NULL CHECK (dev_addr BETWEEN 0 AND 4294967295),
        \\  network_session_key BLOB NOT NULL CHECK (length(network_session_key) = 16),
        \\  application_session_key BLOB NOT NULL CHECK (length(application_session_key) = 16),
        \\  fcnt_up INTEGER NOT NULL DEFAULT 0 CHECK (fcnt_up BETWEEN 0 AND 4294967295),
        \\  fcnt_up_initialized INTEGER NOT NULL DEFAULT 0 CHECK (fcnt_up_initialized IN (0, 1)),
        \\  last_uplink_fingerprint BLOB CHECK (length(last_uplink_fingerprint) = 32),
        \\  last_uplink_correlation_id INTEGER CHECK (last_uplink_correlation_id > 0),
        \\  n_fcnt_down INTEGER NOT NULL DEFAULT 0 CHECK (n_fcnt_down BETWEEN 0 AND 4294967295),
        \\  a_fcnt_down INTEGER NOT NULL DEFAULT 0 CHECK (a_fcnt_down BETWEEN 0 AND 4294967295),
        \\  conf_fcnt INTEGER NOT NULL DEFAULT 0 CHECK (conf_fcnt BETWEEN 0 AND 4294967295),
        \\  adr_state_json TEXT NOT NULL DEFAULT '{}',
        \\  pending_mac_commands_json TEXT NOT NULL DEFAULT '[]',
        \\  last_seen_at TEXT,
        \\  active INTEGER NOT NULL DEFAULT 1 CHECK (active IN (0, 1)),
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  CHECK (fcnt_up_initialized = (last_uplink_fingerprint IS NOT NULL)),
        \\  CHECK (fcnt_up_initialized = (last_uplink_correlation_id IS NOT NULL)),
        \\  FOREIGN KEY (tenant_id, dev_eui) REFERENCES devices(tenant_id, dev_eui) ON DELETE RESTRICT,
        \\  PRIMARY KEY (tenant_id, activation_id),
        \\  UNIQUE (tenant_id, activation_id, dev_eui, dev_addr)
        \\) STRICT;
        \\
        \\CREATE UNIQUE INDEX device_sessions_one_active_device
        \\  ON device_sessions(tenant_id, dev_eui) WHERE active = 1;
        \\CREATE UNIQUE INDEX device_sessions_one_active_address
        \\  ON device_sessions(tenant_id, dev_addr) WHERE active = 1;
        \\CREATE INDEX device_sessions_resolve_address
        \\  ON device_sessions(dev_addr, tenant_id) WHERE active = 1;
        \\
        \\CREATE TABLE device_activations (
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  activation_id INTEGER NOT NULL CHECK (activation_id > 0),
        \\  dev_eui TEXT NOT NULL,
        \\  dev_addr INTEGER NOT NULL CHECK (dev_addr BETWEEN 0 AND 4294967295),
        \\  version INTEGER NOT NULL DEFAULT 1 CHECK (version > 0),
        \\  joined_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  ended_at TEXT,
        \\  end_reason TEXT,
        \\  join_request_fingerprint BLOB CHECK (length(join_request_fingerprint) = 32),
        \\  join_accept_payload BLOB,
        \\  FOREIGN KEY (tenant_id, activation_id, dev_eui, dev_addr)
        \\    REFERENCES device_sessions(tenant_id, activation_id, dev_eui, dev_addr) ON DELETE RESTRICT,
        \\  PRIMARY KEY (tenant_id, activation_id)
        \\) STRICT;
        \\
        \\CREATE UNIQUE INDEX device_activations_join_request
        \\  ON device_activations(tenant_id, dev_eui, join_request_fingerprint)
        \\  WHERE join_request_fingerprint IS NOT NULL;
        \\
        \\CREATE TABLE tenant_dev_addr_state (
        \\  tenant_id TEXT NOT NULL PRIMARY KEY REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  next_nwk_addr INTEGER NOT NULL DEFAULT 1 CHECK (next_nwk_addr BETWEEN 1 AND 33554431),
        \\  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
        \\) STRICT;
        \\
        \\CREATE TABLE uplink_frames (
        \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  dev_eui TEXT NOT NULL,
        \\  activation_id INTEGER NOT NULL,
        \\  correlation_id INTEGER NOT NULL CHECK (correlation_id > 0),
        \\  dev_addr INTEGER NOT NULL CHECK (dev_addr BETWEEN 0 AND 4294967295),
        \\  fcnt_up INTEGER NOT NULL CHECK (fcnt_up BETWEEN 0 AND 4294967295),
        \\  fport INTEGER CHECK (fport BETWEEN 0 AND 223),
        \\  confirmed INTEGER NOT NULL CHECK (confirmed IN (0, 1)),
        \\  ack_expires_at_ms INTEGER CHECK (confirmed = 1 AND ack_expires_at_ms > 0),
        \\  phy_payload BLOB NOT NULL,
        \\  application_payload BLOB,
        \\  received_at TEXT NOT NULL,
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  FOREIGN KEY (tenant_id, activation_id) REFERENCES device_activations(tenant_id, activation_id) ON DELETE RESTRICT,
        \\  FOREIGN KEY (tenant_id, activation_id, dev_eui, dev_addr)
        \\    REFERENCES device_sessions(tenant_id, activation_id, dev_eui, dev_addr) ON DELETE RESTRICT,
        \\  UNIQUE (tenant_id, id),
        \\  UNIQUE (tenant_id, correlation_id),
        \\  UNIQUE (tenant_id, activation_id, fcnt_up)
        \\) STRICT;
        \\
        \\CREATE INDEX uplink_frames_device_time ON uplink_frames(tenant_id, dev_eui, received_at);
        \\CREATE INDEX uplink_frames_pending_ack ON uplink_frames(tenant_id, activation_id, ack_expires_at_ms)
        \\  WHERE ack_expires_at_ms IS NOT NULL;
        \\
        \\CREATE TABLE uplink_receptions (
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  uplink_id INTEGER NOT NULL,
        \\  gateway_eui TEXT NOT NULL,
        \\  concentrator_tmst INTEGER CHECK (concentrator_tmst BETWEEN 0 AND 4294967295),
        \\  rx_rf_chain INTEGER CHECK (rx_rf_chain >= 0),
        \\  station_xtime INTEGER,
        \\  station_rctx INTEGER,
        \\  gps_time_us INTEGER,
        \\  frequency_hz INTEGER NOT NULL CHECK (frequency_hz > 0),
        \\  data_rate TEXT NOT NULL,
        \\  rssi REAL,
        \\  snr REAL,
        \\  received_at TEXT NOT NULL,
        \\  FOREIGN KEY (tenant_id, uplink_id) REFERENCES uplink_frames(tenant_id, id) ON DELETE RESTRICT,
        \\  FOREIGN KEY (tenant_id, gateway_eui) REFERENCES gateways(tenant_id, gateway_eui) ON DELETE RESTRICT,
        \\  PRIMARY KEY (tenant_id, uplink_id, gateway_eui)
        \\) STRICT;
        \\
        \\-- The high-water mark survives event retention.
        \\CREATE TABLE application_event_sequences (
        \\  tenant_id TEXT NOT NULL PRIMARY KEY REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  last_sequence INTEGER NOT NULL CHECK (last_sequence > 0)
        \\) STRICT;
        \\
        \\CREATE TABLE application_events (
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  sequence INTEGER NOT NULL CHECK (sequence > 0),
        \\  application_id TEXT NOT NULL,
        \\  correlation_id INTEGER NOT NULL CHECK (correlation_id > 0),
        \\  event_type TEXT NOT NULL,
        \\  payload_json TEXT NOT NULL,
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  FOREIGN KEY (tenant_id, application_id) REFERENCES applications(tenant_id, id) ON DELETE RESTRICT,
        \\  PRIMARY KEY (tenant_id, sequence)
        \\) STRICT;
        \\
        \\CREATE TABLE outbox_events (
        \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  application_id TEXT,
        \\  integration_id TEXT,
        \\  correlation_id INTEGER NOT NULL CHECK (correlation_id > 0),
        \\  event_type TEXT NOT NULL,
        \\  aggregate_type TEXT NOT NULL,
        \\  aggregate_id TEXT NOT NULL,
        \\  payload_json TEXT NOT NULL,
        \\  status TEXT NOT NULL DEFAULT 'pending'
        \\    CHECK (status IN ('pending', 'publishing', 'published', 'failed', 'dead_letter')),
        \\  attempts INTEGER NOT NULL DEFAULT 0 CHECK (attempts >= 0),
        \\  available_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  published_at TEXT,
        \\  last_error TEXT,
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  FOREIGN KEY (tenant_id, application_id) REFERENCES applications(tenant_id, id) ON DELETE RESTRICT,
        \\  FOREIGN KEY (tenant_id, integration_id) REFERENCES integrations(tenant_id, id) ON DELETE RESTRICT,
        \\  UNIQUE (tenant_id, id)
        \\) STRICT;
        \\
        \\CREATE INDEX outbox_events_ready ON outbox_events(tenant_id, status, available_at);
        \\
        \\CREATE TABLE actor_dead_letters (
        \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  message_id TEXT NOT NULL,
        \\  correlation_id INTEGER NOT NULL CHECK (correlation_id > 0),
        \\  message_type TEXT NOT NULL,
        \\  actor_key TEXT NOT NULL,
        \\  attempt INTEGER NOT NULL CHECK (attempt >= 0),
        \\  reason TEXT NOT NULL,
        \\  message_json TEXT NOT NULL,
        \\  failed_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  UNIQUE (tenant_id, message_id)
        \\) STRICT;
        \\
        \\CREATE INDEX actor_dead_letters_tenant_time ON actor_dead_letters(tenant_id, id);
        \\
    );

fn downlinkTables(comptime correlation: []const u8, comptime schema_columns: []const u8, comptime schema_constraints: []const u8) []const u8 {
    return (
        \\CREATE TABLE downlink_queue (
        \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  dev_eui TEXT NOT NULL,
        \\  activation_id INTEGER,
        \\  correlation_id 
    ) ++ correlation ++ (
        \\,
        \\  fport INTEGER CHECK (fport BETWEEN 1 AND 223),
        \\  confirmed INTEGER NOT NULL DEFAULT 0 CHECK (confirmed IN (0, 1)),
        \\  payload BLOB NOT NULL,
        \\  priority TEXT NOT NULL CHECK (priority IN ('normal', 'high')),
        \\  status TEXT NOT NULL CHECK (status IN
        \\    ('queued','claimed','scheduled','sent','acknowledged','failed','expired','cancelled')),
        \\  frame_counter INTEGER CHECK (frame_counter BETWEEN 0 AND 4294967295),
        \\  expires_at_ms INTEGER CHECK (expires_at_ms > 0),
        \\  claimed_at_ms INTEGER,
        \\  created_at_ms INTEGER NOT NULL,
        \\  ack_required INTEGER NOT NULL DEFAULT 0 CHECK (ack_required IN (0, 1)),
        \\  ack_expires_at_ms INTEGER CHECK (ack_expires_at_ms > 0),
        \\  ack_uplink_id INTEGER,
        \\
    ) ++ schema_columns ++ (
        \\  CHECK ((correlation_id IS NULL) = (fport IS NULL)),
        \\  CHECK (fport IS NOT NULL OR (ack_uplink_id IS NOT NULL AND length(payload) = 0)),
        \\  CHECK (ack_required = (ack_expires_at_ms IS NOT NULL)),
        \\  CHECK (ack_required = 0 OR (activation_id IS NOT NULL AND ack_uplink_id IS NOT NULL)),
        \\  FOREIGN KEY (tenant_id, dev_eui) REFERENCES devices(tenant_id, dev_eui) ON DELETE RESTRICT,
        \\  FOREIGN KEY (tenant_id, activation_id, dev_eui)
        \\    REFERENCES device_activations(tenant_id, activation_id, dev_eui) ON DELETE RESTRICT,
        \\  FOREIGN KEY (tenant_id, ack_uplink_id) REFERENCES uplink_frames(tenant_id, id) ON DELETE RESTRICT,
        \\
    ) ++ schema_constraints ++ (
        \\  UNIQUE (tenant_id, correlation_id),
        \\  UNIQUE (tenant_id, ack_uplink_id),
        \\  UNIQUE (tenant_id, id)
        \\) STRICT;
        \\
        \\CREATE INDEX downlinks_device_status
        \\  ON downlink_queue(tenant_id, dev_eui, status, created_at_ms, id);
        \\
        \\CREATE TABLE downlink_attempts (
        \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  downlink_id INTEGER NOT NULL,
        \\  gateway_eui TEXT NOT NULL,
        \\  attempt INTEGER NOT NULL CHECK (attempt = 1),
        \\  rx_window INTEGER NOT NULL CHECK (rx_window = 1),
        \\  concentrator_tmst INTEGER NOT NULL CHECK (concentrator_tmst BETWEEN 0 AND 4294967295),
        \\  frequency_hz INTEGER NOT NULL CHECK (frequency_hz > 0),
        \\  data_rate TEXT NOT NULL,
        \\  coding_rate TEXT NOT NULL,
        \\  power_dbm INTEGER NOT NULL CHECK (power_dbm <= 16),
        \\  handoff_deadline_monotonic_ms INTEGER NOT NULL CHECK (handoff_deadline_monotonic_ms > 0),
        \\  deadline_monotonic_ms INTEGER NOT NULL CHECK (deadline_monotonic_ms > 0),
        \\  phy_payload BLOB NOT NULL CHECK (length(phy_payload) > 0),
        \\  status TEXT NOT NULL CHECK (status IN ('planned','submitted','accepted','rejected','timeout')),
        \\  tx_ack_code TEXT,
        \\  created_at_ms INTEGER NOT NULL,
        \\  completed_at_ms INTEGER,
        \\  FOREIGN KEY (tenant_id, downlink_id) REFERENCES downlink_queue(tenant_id, id) ON DELETE RESTRICT,
        \\  FOREIGN KEY (tenant_id, gateway_eui) REFERENCES gateways(tenant_id, gateway_eui) ON DELETE RESTRICT,
        \\  UNIQUE (tenant_id, downlink_id, attempt)
        \\) STRICT;
        \\
        \\CREATE INDEX downlink_attempts_pending
        \\  ON downlink_attempts(tenant_id, status, deadline_monotonic_ms);
        \\
    );
}

/// Downlink lifecycle, ACK obligations and durable gateway attempts.
pub const v3 =
    (
        \\
        \\CREATE UNIQUE INDEX device_activations_device
        \\  ON device_activations(tenant_id, activation_id, dev_eui);
        \\
        \\
    ) ++ downlinkTables("INTEGER CHECK (correlation_id > 0)", "", "");

pub const v4 =
    (
        \\
        \\-- Replace the column in place to keep uplink IDs and their foreign keys.
        \\DROP INDEX uplink_frames_pending_ack;
        \\ALTER TABLE uplink_frames ADD COLUMN corrected_ack_expires_at_ms INTEGER
        \\  CHECK (corrected_ack_expires_at_ms IS NULL
        \\    OR (confirmed = 1 AND corrected_ack_expires_at_ms > 0));
        \\UPDATE uplink_frames SET corrected_ack_expires_at_ms = ack_expires_at_ms
        \\  WHERE ack_expires_at_ms IS NOT NULL;
        \\ALTER TABLE uplink_frames DROP COLUMN ack_expires_at_ms;
        \\ALTER TABLE uplink_frames RENAME COLUMN corrected_ack_expires_at_ms TO ack_expires_at_ms;
        \\CREATE INDEX uplink_frames_pending_ack ON uplink_frames(tenant_id, activation_id, ack_expires_at_ms)
        \\  WHERE ack_expires_at_ms IS NOT NULL;
        \\
    );

pub const printable_correlation =
    (
        \\TEXT CHECK (length(correlation_id) BETWEEN 1 AND 128
        \\          AND instr(correlation_id, char(0)) = 0
        \\          AND correlation_id NOT GLOB '*[^!-~]*')
    );

pub const v5 =
    (
        \\
        \\ALTER TABLE downlink_attempts RENAME TO downlink_attempts_v4;
        \\ALTER TABLE downlink_queue RENAME TO downlink_queue_v4;
        \\DROP INDEX downlinks_device_status;
        \\DROP INDEX downlink_attempts_pending;
        \\
    ) ++ downlinkTables(printable_correlation, "", "") ++ (
        \\
        \\INSERT INTO downlink_queue SELECT * FROM downlink_queue_v4;
        \\INSERT INTO downlink_attempts SELECT * FROM downlink_attempts_v4;
        \\
        \\-- Empty tables and deleted high IDs must retain their old high-water marks.
        \\INSERT INTO sqlite_sequence(name, seq)
        \\SELECT substr(old.name, 1, length(old.name) - 3), old.seq
        \\FROM sqlite_sequence AS old
        \\WHERE old.name IN ('downlink_queue_v4', 'downlink_attempts_v4')
        \\  AND NOT EXISTS (
        \\    SELECT 1 FROM sqlite_sequence AS current
        \\    WHERE current.name = substr(old.name, 1, length(old.name) - 3)
        \\  );
        \\UPDATE sqlite_sequence AS current SET seq = max(seq, coalesce((
        \\  SELECT old.seq FROM sqlite_sequence AS old WHERE old.name = current.name || '_v4'
        \\), 0))
        \\WHERE current.name IN ('downlink_queue', 'downlink_attempts');
        \\
        \\DROP TABLE downlink_attempts_v4;
        \\DROP TABLE downlink_queue_v4;
        \\
    );

/// The history before payload schemas (the upgrade tests start from it).
pub const v5_migrations = [_][]const u8{ v1, v2, v3, v4, v5 };

pub const v6 =
    (
        \\
        \\CREATE TABLE payload_schemas (
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  schema_id TEXT NOT NULL CHECK (length(schema_id) BETWEEN 1 AND 128
        \\    AND instr(schema_id, char(0)) = 0 AND schema_id GLOB '[a-z0-9]*'
        \\    AND schema_id NOT GLOB '*[^a-z0-9._-]*'),
        \\  version INTEGER NOT NULL CHECK (version BETWEEN 1 AND 2147483647),
        \\  format TEXT NOT NULL CHECK (format = 'wiretype/1'),
        \\  content_hash TEXT NOT NULL CHECK (length(content_hash) = 71
        \\    AND instr(content_hash, char(0)) = 0 AND substr(content_hash, 1, 7) = 'sha256:'
        \\    AND substr(content_hash, 8) NOT GLOB '*[^0-9a-f]*'),
        \\  descriptor TEXT NOT NULL,
        \\  created_at TEXT NOT NULL,
        \\  created_by_key_id TEXT NOT NULL,
        \\  PRIMARY KEY (tenant_id, schema_id, version)
        \\) STRICT;
        \\
        \\CREATE TRIGGER payload_schemas_immutable BEFORE UPDATE ON payload_schemas
        \\BEGIN
        \\  SELECT RAISE(ABORT, 'immutable payload schema version');
        \\END;
        \\
        \\CREATE TABLE payload_bindings (
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  device_profile_id TEXT NOT NULL,
        \\  direction TEXT NOT NULL CHECK (direction IN ('uplink', 'downlink')),
        \\  fport INTEGER NOT NULL CHECK (fport BETWEEN 1 AND 223),
        \\  schema_id TEXT NOT NULL,
        \\  schema_version INTEGER NOT NULL,
        \\  revision INTEGER NOT NULL DEFAULT 1 CHECK (revision > 0),
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  PRIMARY KEY (tenant_id, device_profile_id, direction, fport),
        \\  FOREIGN KEY (tenant_id, device_profile_id)
        \\    REFERENCES device_profiles(tenant_id, id) ON DELETE RESTRICT,
        \\  FOREIGN KEY (tenant_id, schema_id, schema_version)
        \\    REFERENCES payload_schemas(tenant_id, schema_id, version) ON DELETE RESTRICT
        \\) STRICT;
        \\
        \\-- Uplink retention deletes the frame and cascades to its pinned reference.
        \\CREATE TABLE uplink_payload_refs (
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  uplink_id INTEGER NOT NULL,
        \\  schema_id TEXT NOT NULL,
        \\  schema_version INTEGER NOT NULL,
        \\  PRIMARY KEY (tenant_id, uplink_id),
        \\  FOREIGN KEY (tenant_id, uplink_id)
        \\    REFERENCES uplink_frames(tenant_id, id) ON DELETE CASCADE,
        \\  FOREIGN KEY (tenant_id, schema_id, schema_version)
        \\    REFERENCES payload_schemas(tenant_id, schema_id, version) ON DELETE RESTRICT
        \\) STRICT;
        \\
        \\-- Rebuild the queue and its dependent table to add a composite foreign key.
        \\ALTER TABLE downlink_attempts RENAME TO downlink_attempts_v5;
        \\ALTER TABLE downlink_queue RENAME TO downlink_queue_v5;
        \\DROP INDEX downlinks_device_status;
        \\DROP INDEX downlink_attempts_pending;
        \\
    ) ++ downlinkTables(printable_correlation, (
        \\  schema_id TEXT,
        \\  schema_version INTEGER,
        \\
    ), (
        \\  CHECK ((schema_id IS NULL) = (schema_version IS NULL)),
        \\  CHECK (schema_id IS NULL OR fport IS NOT NULL),
        \\  FOREIGN KEY (tenant_id, schema_id, schema_version)
        \\    REFERENCES payload_schemas(tenant_id, schema_id, version) ON DELETE RESTRICT,
        \\
    )) ++ (
        \\
        \\INSERT INTO downlink_queue SELECT *, NULL, NULL FROM downlink_queue_v5;
        \\INSERT INTO downlink_attempts SELECT * FROM downlink_attempts_v5;
        \\
        \\-- Preserve the high-water marks even when the old tables are empty.
        \\DELETE FROM sqlite_sequence WHERE name IN ('downlink_queue', 'downlink_attempts');
        \\INSERT INTO sqlite_sequence(name, seq)
        \\SELECT substr(name, 1, length(name) - 3), seq
        \\FROM sqlite_sequence WHERE name IN ('downlink_queue_v5', 'downlink_attempts_v5');
        \\
        \\DROP TABLE downlink_attempts_v5;
        \\DROP TABLE downlink_queue_v5;
        \\
    );

pub const v7 =
    (
        \\
        \\CREATE TABLE server_keys (
        \\  name TEXT PRIMARY KEY NOT NULL CHECK (name = 'traffic_cursor'),
        \\  key BLOB NOT NULL CHECK (typeof(key) = 'blob' AND length(key) = 32)
        \\);
        \\
    );

pub const v8 =
    (
        \\
        \\CREATE INDEX application_events_by_age ON application_events (created_at);
        \\
        \\DROP INDEX outbox_events_ready;
        \\DROP TABLE outbox_events;
        \\DROP TABLE integrations;
        \\
        \\-- Preserve the order of surviving scopes and leave invalid scope lists invalid.
        \\WITH scope_lists AS (
        \\  SELECT id, CASE WHEN json_valid(scopes_json) THEN
        \\    CASE WHEN json_type(scopes_json) = 'array' THEN scopes_json END
        \\  END AS scopes
        \\  FROM api_keys
        \\)
        \\UPDATE api_keys
        \\SET scopes_json = (
        \\  SELECT json_group_array(scope)
        \\  FROM (
        \\    SELECT value AS scope
        \\    FROM json_each(api_keys.scopes_json)
        \\    WHERE value NOT IN ('integrations:read', 'integrations:write')
        \\    ORDER BY key
        \\  )
        \\)
        \\WHERE id IN (
        \\  SELECT id FROM scope_lists
        \\  WHERE EXISTS (
        \\    SELECT 1 FROM json_each(scopes)
        \\    WHERE value IN ('integrations:read', 'integrations:write')
        \\  ) AND NOT EXISTS (
        \\    SELECT 1 FROM json_each(scopes) WHERE type <> 'text'
        \\  )
        \\);
        \\
    );

pub const v9 =
    (
        \\
        \\ALTER TABLE downlink_attempts RENAME TO downlink_attempts_v8;
        \\DROP INDEX downlink_attempts_pending;
        \\
        \\CREATE TABLE downlink_attempts (
        \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  downlink_id INTEGER NOT NULL,
        \\  gateway_eui TEXT NOT NULL,
        \\  attempt INTEGER NOT NULL CHECK (attempt = 1),
        \\  rx_window INTEGER NOT NULL CHECK (rx_window = 1),
        \\  concentrator_tmst INTEGER CHECK (concentrator_tmst BETWEEN 0 AND 4294967295),
        \\  station_xtime INTEGER,
        \\  station_rctx INTEGER,
        \\  rx_delay_s INTEGER CHECK (rx_delay_s BETWEEN 1 AND 15),
        \\  frequency_hz INTEGER NOT NULL CHECK (frequency_hz > 0),
        \\  data_rate TEXT NOT NULL,
        \\  coding_rate TEXT NOT NULL,
        \\  power_dbm INTEGER NOT NULL CHECK (power_dbm <= 16),
        \\  handoff_deadline_monotonic_ms INTEGER NOT NULL CHECK (handoff_deadline_monotonic_ms > 0),
        \\  deadline_monotonic_ms INTEGER NOT NULL CHECK (deadline_monotonic_ms > 0),
        \\  phy_payload BLOB NOT NULL CHECK (length(phy_payload) > 0),
        \\  status TEXT NOT NULL CHECK (status IN ('planned','submitted','accepted','rejected','timeout')),
        \\  tx_ack_code TEXT,
        \\  created_at_ms INTEGER NOT NULL,
        \\  completed_at_ms INTEGER,
        \\  CHECK (
        \\    (concentrator_tmst IS NOT NULL AND station_xtime IS NULL
        \\      AND station_rctx IS NULL AND rx_delay_s IS NULL)
        \\    OR
        \\    (concentrator_tmst IS NULL AND station_xtime IS NOT NULL
        \\      AND station_rctx IS NOT NULL AND rx_delay_s IS NOT NULL)
        \\  ),
        \\  FOREIGN KEY (tenant_id, downlink_id) REFERENCES downlink_queue(tenant_id, id) ON DELETE RESTRICT,
        \\  FOREIGN KEY (tenant_id, gateway_eui) REFERENCES gateways(tenant_id, gateway_eui) ON DELETE RESTRICT,
        \\  UNIQUE (tenant_id, downlink_id, attempt)
        \\) STRICT;
        \\
        \\CREATE INDEX downlink_attempts_pending
        \\  ON downlink_attempts(tenant_id, status, deadline_monotonic_ms);
        \\
        \\INSERT INTO downlink_attempts (
        \\  id, tenant_id, downlink_id, gateway_eui, attempt, rx_window, concentrator_tmst,
        \\  frequency_hz, data_rate, coding_rate, power_dbm, handoff_deadline_monotonic_ms,
        \\  deadline_monotonic_ms, phy_payload, status, tx_ack_code, created_at_ms, completed_at_ms
        \\)
        \\SELECT id, tenant_id, downlink_id, gateway_eui, attempt, rx_window, concentrator_tmst,
        \\  frequency_hz, data_rate, coding_rate, power_dbm, handoff_deadline_monotonic_ms,
        \\  deadline_monotonic_ms, phy_payload, status, tx_ack_code, created_at_ms, completed_at_ms
        \\FROM downlink_attempts_v8;
        \\
        \\-- A deleted attempt may have used an ID higher than any retained row.
        \\DELETE FROM sqlite_sequence WHERE name = 'downlink_attempts';
        \\INSERT INTO sqlite_sequence (name, seq)
        \\SELECT 'downlink_attempts', seq FROM sqlite_sequence WHERE name = 'downlink_attempts_v8';
        \\
        \\DROP TABLE downlink_attempts_v8;
        \\
    );

pub const v10 =
    (
        \\
        \\-- Every existing row has the v1 transport. Replace just the column so
        \\-- gateway keys, referencing rows and indexes stay in place.
        \\ALTER TABLE gateways DROP COLUMN transport;
        \\ALTER TABLE gateways ADD COLUMN transport TEXT NOT NULL DEFAULT 'semtech_udp'
        \\  CHECK (transport IN ('semtech_udp', 'basic_station'));
        \\
    );

pub const v11 =
    (
        \\
        \\-- Profiles have only RESTRICT inbound foreign keys. Keep them pointing
        \\-- at the final table name and validate the replacement before ending deferral.
        \\PRAGMA defer_foreign_keys = ON;
        \\
        \\CREATE TABLE device_profiles_v11 (
        \\  id TEXT NOT NULL PRIMARY KEY
        \\    CHECK (length(id) BETWEEN 1 AND 63 AND instr(id, char(0)) = 0
        \\    AND id GLOB '[a-z0-9]*' AND id NOT GLOB '*[^a-z0-9-]*'),
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  group_id TEXT NOT NULL,
        \\  application_id TEXT NOT NULL,
        \\  name TEXT NOT NULL,
        \\  profile_revision INTEGER NOT NULL DEFAULT 1 CHECK (profile_revision > 0),
        \\  lorawan_version TEXT NOT NULL DEFAULT '1.0.4' CHECK (lorawan_version = '1.0.4'),
        \\  region TEXT NOT NULL DEFAULT 'EU868' CHECK (region = 'EU868'),
        \\  device_class TEXT NOT NULL DEFAULT 'A' CHECK (device_class IN ('A', 'B')),
        \\  activation_mode TEXT NOT NULL DEFAULT 'OTAA' CHECK (activation_mode = 'OTAA'),
        \\  adr_enabled INTEGER NOT NULL DEFAULT 1 CHECK (adr_enabled IN (0, 1)),
        \\  max_data_rate INTEGER CHECK (max_data_rate BETWEEN 0 AND 7),
        \\  rx1_delay INTEGER NOT NULL DEFAULT 1 CHECK (rx1_delay BETWEEN 1 AND 15),
        \\  published_at TEXT,
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  ping_slot_periodicity INTEGER CHECK (ping_slot_periodicity BETWEEN 0 AND 7),
        \\  class_b_timeout_s INTEGER CHECK (class_b_timeout_s BETWEEN 1 AND 2147483647),
        \\  CHECK (device_class = 'B' OR (ping_slot_periodicity IS NULL AND class_b_timeout_s IS NULL)),
        \\  FOREIGN KEY (tenant_id, group_id) REFERENCES device_groups(tenant_id, id) ON DELETE RESTRICT,
        \\  FOREIGN KEY (tenant_id, application_id) REFERENCES applications(tenant_id, id) ON DELETE RESTRICT,
        \\  UNIQUE (tenant_id, name, profile_revision),
        \\  UNIQUE (tenant_id, id)
        \\) STRICT;
        \\
        \\INSERT INTO device_profiles_v11 (
        \\  id, tenant_id, group_id, application_id, name, profile_revision, lorawan_version,
        \\  region, device_class, activation_mode, adr_enabled, max_data_rate, rx1_delay,
        \\  published_at, created_at
        \\)
        \\SELECT id, tenant_id, group_id, application_id, name, profile_revision, lorawan_version,
        \\  region, device_class, activation_mode, adr_enabled, max_data_rate, rx1_delay,
        \\  published_at, created_at FROM device_profiles;
        \\DROP TABLE device_profiles;
        \\ALTER TABLE device_profiles_v11 RENAME TO device_profiles;
        \\CREATE INDEX profiles_tenant_group ON device_profiles(tenant_id, group_id);
        \\CREATE INDEX profiles_tenant_application ON device_profiles(tenant_id, application_id);
        \\
        \\CREATE TEMP TABLE class_b_fk_check (violations INTEGER CHECK (violations = 0));
        \\INSERT INTO class_b_fk_check SELECT count(*) FROM pragma_foreign_key_check;
        \\DROP TABLE class_b_fk_check;
        \\PRAGMA defer_foreign_keys = OFF;
        \\
        \\ALTER TABLE gateways ADD COLUMN beacon_enabled INTEGER NOT NULL DEFAULT 0
        \\  CHECK (beacon_enabled IN (0, 1));
        \\ALTER TABLE gateways ADD COLUMN class_b_downlink INTEGER NOT NULL DEFAULT 0
        \\  CHECK (class_b_downlink IN (0, 1));
        \\
        \\CREATE TABLE device_class_b_state (
        \\  tenant_id TEXT NOT NULL,
        \\  activation_id INTEGER NOT NULL,
        \\  ping_slot_periodicity INTEGER CHECK (ping_slot_periodicity BETWEEN 0 AND 7),
        \\  class_b_bit INTEGER NOT NULL DEFAULT 0 CHECK (class_b_bit IN (0, 1)),
        \\  last_class_b_uplink_ms INTEGER CHECK (last_class_b_uplink_ms >= 0),
        \\  PRIMARY KEY (tenant_id, activation_id),
        \\  FOREIGN KEY (tenant_id, activation_id)
        \\    REFERENCES device_activations(tenant_id, activation_id) ON DELETE CASCADE
        \\) STRICT;
        \\
        \\ALTER TABLE downlink_attempts RENAME TO downlink_attempts_v10;
        \\DROP INDEX downlink_attempts_pending;
        \\
        \\CREATE TABLE downlink_attempts (
        \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  downlink_id INTEGER NOT NULL,
        \\  gateway_eui TEXT NOT NULL,
        \\  attempt INTEGER NOT NULL CHECK (attempt = 1),
        \\  rx_window INTEGER,
        \\  concentrator_tmst INTEGER CHECK (concentrator_tmst BETWEEN 0 AND 4294967295),
        \\  station_xtime INTEGER,
        \\  station_rctx INTEGER,
        \\  rx_delay_s INTEGER CHECK (rx_delay_s BETWEEN 1 AND 15),
        \\  gps_time_us INTEGER CHECK (gps_time_us >= 0),
        \\  frequency_hz INTEGER NOT NULL CHECK (frequency_hz > 0),
        \\  data_rate TEXT NOT NULL,
        \\  coding_rate TEXT NOT NULL,
        \\  power_dbm INTEGER NOT NULL CHECK (power_dbm <= 16),
        \\  handoff_deadline_monotonic_ms INTEGER NOT NULL CHECK (handoff_deadline_monotonic_ms > 0),
        \\  deadline_monotonic_ms INTEGER NOT NULL CHECK (deadline_monotonic_ms > 0),
        \\  phy_payload BLOB NOT NULL CHECK (length(phy_payload) > 0),
        \\  status TEXT NOT NULL CHECK (status IN ('planned','submitted','accepted','rejected','timeout')),
        \\  tx_ack_code TEXT,
        \\  created_at_ms INTEGER NOT NULL,
        \\  completed_at_ms INTEGER,
        \\  CHECK (CASE WHEN gps_time_us IS NULL THEN rx_window IS 1 ELSE rx_window IS NULL END),
        \\  CHECK (
        \\    (concentrator_tmst IS NOT NULL AND station_xtime IS NULL
        \\      AND station_rctx IS NULL AND rx_delay_s IS NULL AND gps_time_us IS NULL)
        \\    OR
        \\    (concentrator_tmst IS NULL AND station_xtime IS NOT NULL
        \\      AND station_rctx IS NOT NULL AND rx_delay_s IS NOT NULL AND gps_time_us IS NULL)
        \\    OR
        \\    (concentrator_tmst IS NULL AND station_xtime IS NULL
        \\      AND station_rctx IS NULL AND rx_delay_s IS NULL AND gps_time_us IS NOT NULL)
        \\  ),
        \\  FOREIGN KEY (tenant_id, downlink_id) REFERENCES downlink_queue(tenant_id, id) ON DELETE RESTRICT,
        \\  FOREIGN KEY (tenant_id, gateway_eui) REFERENCES gateways(tenant_id, gateway_eui) ON DELETE RESTRICT,
        \\  UNIQUE (tenant_id, downlink_id, attempt)
        \\) STRICT;
        \\
        \\CREATE INDEX downlink_attempts_pending
        \\  ON downlink_attempts(tenant_id, status, deadline_monotonic_ms);
        \\
        \\INSERT INTO downlink_attempts (
        \\  id, tenant_id, downlink_id, gateway_eui, attempt, rx_window, concentrator_tmst,
        \\  station_xtime, station_rctx, rx_delay_s, frequency_hz, data_rate, coding_rate, power_dbm, handoff_deadline_monotonic_ms,
        \\  deadline_monotonic_ms, phy_payload, status, tx_ack_code, created_at_ms, completed_at_ms
        \\)
        \\SELECT id, tenant_id, downlink_id, gateway_eui, attempt, rx_window, concentrator_tmst,
        \\  station_xtime, station_rctx, rx_delay_s, frequency_hz, data_rate, coding_rate, power_dbm, handoff_deadline_monotonic_ms,
        \\  deadline_monotonic_ms, phy_payload, status, tx_ack_code, created_at_ms, completed_at_ms
        \\FROM downlink_attempts_v10;
        \\
        \\-- A deleted attempt may have used an ID higher than any retained row.
        \\DELETE FROM sqlite_sequence WHERE name = 'downlink_attempts';
        \\INSERT INTO sqlite_sequence (name, seq)
        \\SELECT 'downlink_attempts', seq FROM sqlite_sequence WHERE name = 'downlink_attempts_v10';
        \\
        \\DROP TABLE downlink_attempts_v10;
        \\
    );

pub const v12 =
    (
        \\ALTER TABLE downlink_queue ADD COLUMN mac_deadline_monotonic_ms INTEGER
        \\  CHECK (mac_deadline_monotonic_ms > 0);
        \\ALTER TABLE downlink_queue ADD COLUMN mac_fopts BLOB NOT NULL DEFAULT x''
        \\  CHECK ((length(mac_fopts) = 0 AND mac_deadline_monotonic_ms IS NULL) OR
        \\    (length(mac_fopts) BETWEEN 1 AND 15 AND fport IS NULL AND ack_required = 0
        \\     AND activation_id IS NOT NULL AND mac_deadline_monotonic_ms IS NOT NULL
        \\     AND status IN ('claimed','scheduled','sent','acknowledged','failed','expired')));
        \\CREATE INDEX downlinks_pending_mac_only
        \\  ON downlink_queue(tenant_id, mac_deadline_monotonic_ms)
        \\  WHERE status = 'claimed' AND mac_deadline_monotonic_ms IS NOT NULL;
        \\
    );

pub const v13 =
    (
        \\
        \\-- Profiles have only RESTRICT inbound foreign keys. Keep them pointing
        \\-- at the final table name and validate the replacement before ending deferral.
        \\PRAGMA defer_foreign_keys = ON;
        \\
        \\CREATE TABLE device_profiles_v13 (
        \\  id TEXT NOT NULL PRIMARY KEY
        \\    CHECK (length(id) BETWEEN 1 AND 63 AND instr(id, char(0)) = 0
        \\    AND id GLOB '[a-z0-9]*' AND id NOT GLOB '*[^a-z0-9-]*'),
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  group_id TEXT NOT NULL,
        \\  application_id TEXT NOT NULL,
        \\  name TEXT NOT NULL,
        \\  profile_revision INTEGER NOT NULL DEFAULT 1 CHECK (profile_revision > 0),
        \\  lorawan_version TEXT NOT NULL DEFAULT '1.0.4' CHECK (lorawan_version = '1.0.4'),
        \\  region TEXT NOT NULL DEFAULT 'EU868' CHECK (region = 'EU868'),
        \\  device_class TEXT NOT NULL DEFAULT 'A' CHECK (device_class IN ('A', 'B', 'C')),
        \\  activation_mode TEXT NOT NULL DEFAULT 'OTAA' CHECK (activation_mode = 'OTAA'),
        \\  adr_enabled INTEGER NOT NULL DEFAULT 1 CHECK (adr_enabled IN (0, 1)),
        \\  max_data_rate INTEGER CHECK (max_data_rate BETWEEN 0 AND 7),
        \\  rx1_delay INTEGER NOT NULL DEFAULT 1 CHECK (rx1_delay BETWEEN 1 AND 15),
        \\  published_at TEXT,
        \\  created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
        \\  ping_slot_periodicity INTEGER CHECK (ping_slot_periodicity BETWEEN 0 AND 7),
        \\  class_b_timeout_s INTEGER CHECK (class_b_timeout_s BETWEEN 1 AND 2147483647),
        \\  CHECK (device_class = 'B' OR (ping_slot_periodicity IS NULL AND class_b_timeout_s IS NULL)),
        \\  FOREIGN KEY (tenant_id, group_id) REFERENCES device_groups(tenant_id, id) ON DELETE RESTRICT,
        \\  FOREIGN KEY (tenant_id, application_id) REFERENCES applications(tenant_id, id) ON DELETE RESTRICT,
        \\  UNIQUE (tenant_id, name, profile_revision),
        \\  UNIQUE (tenant_id, id)
        \\) STRICT;
        \\
        \\INSERT INTO device_profiles_v13 (
        \\  id, tenant_id, group_id, application_id, name, profile_revision, lorawan_version,
        \\  region, device_class, activation_mode, adr_enabled, max_data_rate, rx1_delay,
        \\  published_at, created_at, ping_slot_periodicity, class_b_timeout_s
        \\)
        \\SELECT id, tenant_id, group_id, application_id, name, profile_revision, lorawan_version,
        \\  region, device_class, activation_mode, adr_enabled, max_data_rate, rx1_delay,
        \\  published_at, created_at, ping_slot_periodicity, class_b_timeout_s FROM device_profiles;
        \\DROP TABLE device_profiles;
        \\ALTER TABLE device_profiles_v13 RENAME TO device_profiles;
        \\CREATE INDEX profiles_tenant_group ON device_profiles(tenant_id, group_id);
        \\CREATE INDEX profiles_tenant_application ON device_profiles(tenant_id, application_id);
        \\
        \\CREATE TEMP TABLE class_c_fk_check (violations INTEGER CHECK (violations = 0));
        \\INSERT INTO class_c_fk_check SELECT count(*) FROM pragma_foreign_key_check;
        \\DROP TABLE class_c_fk_check;
        \\PRAGMA defer_foreign_keys = OFF;
        \\
        \\ALTER TABLE downlink_attempts RENAME TO downlink_attempts_v12;
        \\DROP INDEX downlink_attempts_pending;
        \\
        \\CREATE TABLE downlink_attempts (
        \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  tenant_id TEXT NOT NULL REFERENCES tenants(tenant_id) ON DELETE RESTRICT,
        \\  downlink_id INTEGER NOT NULL,
        \\  gateway_eui TEXT NOT NULL,
        \\  attempt INTEGER NOT NULL CHECK (attempt = 1),
        \\  rx_window INTEGER,
        \\  concentrator_tmst INTEGER CHECK (concentrator_tmst BETWEEN 0 AND 4294967295),
        \\  station_xtime INTEGER,
        \\  station_rctx INTEGER,
        \\  rx_delay_s INTEGER CHECK (rx_delay_s BETWEEN 1 AND 15),
        \\  gps_time_us INTEGER CHECK (gps_time_us >= 0),
        \\  immediate INTEGER CHECK (immediate = 1),
        \\  frequency_hz INTEGER NOT NULL CHECK (frequency_hz > 0),
        \\  data_rate TEXT NOT NULL,
        \\  coding_rate TEXT NOT NULL,
        \\  power_dbm INTEGER NOT NULL CHECK (power_dbm <= 16),
        \\  handoff_deadline_monotonic_ms INTEGER NOT NULL CHECK (handoff_deadline_monotonic_ms > 0),
        \\  deadline_monotonic_ms INTEGER NOT NULL CHECK (deadline_monotonic_ms > 0),
        \\  phy_payload BLOB NOT NULL CHECK (length(phy_payload) > 0),
        \\  status TEXT NOT NULL CHECK (status IN ('planned','submitted','accepted','rejected','timeout')),
        \\  tx_ack_code TEXT,
        \\  created_at_ms INTEGER NOT NULL,
        \\  completed_at_ms INTEGER,
        \\  CHECK (CASE WHEN gps_time_us IS NULL AND immediate IS NULL
        \\    THEN rx_window IS 1 ELSE rx_window IS NULL END),
        \\  CHECK (
        \\    (concentrator_tmst IS NOT NULL AND station_xtime IS NULL
        \\      AND station_rctx IS NULL AND rx_delay_s IS NULL AND gps_time_us IS NULL AND immediate IS NULL)
        \\    OR
        \\    (concentrator_tmst IS NULL AND station_xtime IS NOT NULL
        \\      AND station_rctx IS NOT NULL AND rx_delay_s IS NOT NULL AND gps_time_us IS NULL AND immediate IS NULL)
        \\    OR
        \\    (concentrator_tmst IS NULL AND station_xtime IS NULL
        \\      AND station_rctx IS NULL AND rx_delay_s IS NULL AND gps_time_us IS NOT NULL AND immediate IS NULL)
        \\    OR
        \\    (concentrator_tmst IS NULL AND station_xtime IS NULL
        \\      AND station_rctx IS NULL AND rx_delay_s IS NULL AND gps_time_us IS NULL AND immediate IS 1)
        \\  ),
        \\  FOREIGN KEY (tenant_id, downlink_id) REFERENCES downlink_queue(tenant_id, id) ON DELETE RESTRICT,
        \\  FOREIGN KEY (tenant_id, gateway_eui) REFERENCES gateways(tenant_id, gateway_eui) ON DELETE RESTRICT,
        \\  UNIQUE (tenant_id, downlink_id, attempt)
        \\) STRICT;
        \\
        \\CREATE INDEX downlink_attempts_pending
        \\  ON downlink_attempts(tenant_id, status, deadline_monotonic_ms);
        \\
        \\INSERT INTO downlink_attempts (
        \\  id, tenant_id, downlink_id, gateway_eui, attempt, rx_window, concentrator_tmst,
        \\  station_xtime, station_rctx, rx_delay_s, gps_time_us, frequency_hz, data_rate, coding_rate, power_dbm, handoff_deadline_monotonic_ms,
        \\  deadline_monotonic_ms, phy_payload, status, tx_ack_code, created_at_ms, completed_at_ms
        \\)
        \\SELECT id, tenant_id, downlink_id, gateway_eui, attempt, rx_window, concentrator_tmst,
        \\  station_xtime, station_rctx, rx_delay_s, gps_time_us, frequency_hz, data_rate, coding_rate, power_dbm, handoff_deadline_monotonic_ms,
        \\  deadline_monotonic_ms, phy_payload, status, tx_ack_code, created_at_ms, completed_at_ms
        \\FROM downlink_attempts_v12;
        \\
        \\-- A deleted attempt may have used an ID higher than any retained row.
        \\DELETE FROM sqlite_sequence WHERE name = 'downlink_attempts';
        \\INSERT INTO sqlite_sequence (name, seq)
        \\SELECT 'downlink_attempts', seq FROM sqlite_sequence WHERE name = 'downlink_attempts_v12';
        \\
        \\DROP TABLE downlink_attempts_v12;
        \\
    );

/// Index the queue and attempt deadline paths used by periodic runtime expiry.
pub const v14 =
    (
        \\
        \\CREATE INDEX downlinks_expiry_expires
        \\  ON downlink_queue(expires_at_ms, tenant_id)
        \\  WHERE status IN ('queued','claimed','scheduled') AND expires_at_ms IS NOT NULL;
        \\CREATE INDEX downlinks_expiry_ack
        \\  ON downlink_queue(ack_expires_at_ms, tenant_id)
        \\  WHERE status IN ('queued','claimed','scheduled') AND ack_expires_at_ms IS NOT NULL;
        \\CREATE INDEX downlinks_expiry_mac
        \\  ON downlink_queue(mac_deadline_monotonic_ms, tenant_id)
        \\  WHERE status IN ('queued','claimed','scheduled') AND mac_deadline_monotonic_ms IS NOT NULL;
        \\CREATE INDEX downlinks_expiry_piggyback
        \\  ON downlink_queue(tenant_id, activation_id)
        \\  WHERE status = 'queued' AND fport IS NOT NULL AND ack_required = 1;
        \\CREATE INDEX downlink_attempts_expiry_planned
        \\  ON downlink_attempts(handoff_deadline_monotonic_ms, tenant_id, downlink_id)
        \\  WHERE status = 'planned';
        \\CREATE INDEX downlink_attempts_expiry_submitted
        \\  ON downlink_attempts(deadline_monotonic_ms, tenant_id, downlink_id)
        \\  WHERE status = 'submitted';
        \\
    );

/// Tenant-leading deadline indexes for Store's per-tenant expiration sweep.
pub const v15 =
    (
        \\
        \\CREATE INDEX downlinks_tenant_expiry_expires
        \\  ON downlink_queue(tenant_id, expires_at_ms, id)
        \\  WHERE status IN ('queued','claimed','scheduled') AND expires_at_ms IS NOT NULL;
        \\CREATE INDEX downlinks_tenant_expiry_ack
        \\  ON downlink_queue(tenant_id, ack_expires_at_ms, id)
        \\  WHERE status IN ('queued','claimed','scheduled') AND ack_expires_at_ms IS NOT NULL;
        \\CREATE INDEX downlinks_tenant_expiry_mac
        \\  ON downlink_queue(tenant_id, mac_deadline_monotonic_ms, id)
        \\  WHERE status IN ('queued','claimed','scheduled') AND mac_deadline_monotonic_ms IS NOT NULL;
        \\CREATE INDEX downlink_attempts_tenant_expiry_planned
        \\  ON downlink_attempts(tenant_id, handoff_deadline_monotonic_ms, downlink_id)
        \\  WHERE status = 'planned';
        \\
    );

/// Every migration, in order.
pub const migrations = v5_migrations ++ [_][]const u8{ v6, v7, v8, v9, v10, v11, v12, v13, v14, v15 };

/// Open the database with the complete LNS migration history. `gpa` owns
/// the connection until `Db.close`.
pub fn openDb(gpa: std.mem.Allocator, path: []const u8) Result(Db, Db.Error) {
    return Db.open(gpa, path, &migrations);
}

// PORT STATUS
// source: lib/lns_store/schema.ml (+ .mli)
// todos: 0    confidence: high
// note: SQL literals converted mechanically; `downlink_tables` → comptime
//       `downlinkTables`; `open_db` takes an allocator
