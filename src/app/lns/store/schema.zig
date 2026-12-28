//! LNS SQLite schema: the complete migration history (OCaml
//! `lib/lns_store/schema.ml`). The SQL is byte-identical to the OCaml
//! strings, so a database written by either build opens in the other (D3).

const std = @import("std");
const lns_storage = @import("../../../lib/db/lns_storage.zig");
const Db = lns_storage.Db;
const Result = @import("compat").Result;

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

// Port of `test/lns_store/schema_test.ml`, part 1: the schema, row
// decoders, constraints, the uplink transaction, candidate lookup,
// restart, migration upgrades, the cursor key and event retention. The
// downlink, payload and join sections are in `schema_downlink_test.zig`,
// `schema_payload_test.zig` and `schema_join_test.zig`.
const testing = std.testing;
const Allocator = std.mem.Allocator;
const test_Db = @import("../../../lib/db/lns_storage.zig").Db;
const gateway_core = @import("lorawan").gateway_core;
const store = @import("../store.zig");
const rows = @import("rows.zig");
const domain = @import("../domain.zig");
const support = @import("test/support.zig");
const check = support.check;
const ok = support.ok;
const UplinkTx = store.UplinkTx;
const Revision = domain.Revision;
const schema_support = @import("test/schema_support.zig");
const fixture = schema_support.fixture;
const alpha = schema_support.alpha;
const beta = schema_support.beta;
const activation = schema_support.activation;
const gateway = schema_support.gateway;
const dev_eui = schema_support.dev_eui;
const dev_addr = schema_support.dev_addr;
const revision = schema_support.revision;
const openAt = schema_support.openAt;
const expectVersion = schema_support.expectVersion;
const insertSessionKeys = schema_support.insertSessionKeys;
const fingerprint = schema_support.fingerprint;
const frame = schema_support.frame;
const rx = schema_support.rx;
const radioState = schema_support.radioState;
const load = schema_support.load;
const sessionEql = schema_support.sessionEql;

/// OCaml `one`: the single row of `table` for tenant alpha.
fn oneRow(comptime R: type, arena: Allocator, db: *test_Db, table: []const u8) !R {
    const sql = try std.mem.concat(arena, u8, &.{ "SELECT ", R.columns, " FROM ", table, " WHERE tenant_id = ?" });
    var q = try db.query(sql, &.{test_Db.text("alpha")});
    defer q.deinit();
    if (!try q.next()) return error.ExpectedOneRow;
    const row = switch (try R.ofRow(arena, &q)) {
        .ok => |r| r,
        .err => |e| {
            std.debug.print("{s} failed to decode {s}\n", .{ table, e.invalid_column });
            return error.DecodeFailed;
        },
    };
    if (try q.next()) return error.ExpectedOneRow;
    return row;
}

fn checkRows(arena: Allocator, db: *test_Db) !void {
    const tenant = try oneRow(rows.Tenants, arena, db, "tenants");
    try check("tenant ID", std.mem.eql(u8, tenant.tenant_id.toString(), "alpha"));
    _ = try oneRow(rows.Users, arena, db, "users");
    _ = try oneRow(rows.ApiKeys, arena, db, "api_keys");
    _ = try oneRow(rows.NetworkPolicies, arena, db, "network_policies");
    _ = try oneRow(rows.Areas, arena, db, "areas");
    _ = try oneRow(rows.Gateways, arena, db, "gateways");
    const status = try oneRow(rows.GatewayStatus, arena, db, "gateway_status");
    try check("gateway status boolean", status.gps_locked == false);
    _ = try oneRow(rows.Applications, arena, db, "applications");
    _ = try oneRow(rows.DeviceGroups, arena, db, "device_groups");
    _ = try oneRow(rows.DeviceProfiles, arena, db, "device_profiles");
    const device = try oneRow(rows.Devices, arena, db, "devices");
    try check("device EUI", device.dev_eui.eql(dev_eui));
    try check("join reference", std.mem.eql(u8, device.join_credential_ref, "join-reference"));
    _ = try oneRow(rows.AuditEvents, arena, db, "audit_events");
    const command = try oneRow(rows.CommandResults, arena, db, "command_results");
    try check("command correlation ID", command.correlation_id.toInt64() == 42);
}

fn checkConstraints(db: *test_Db) !void {
    const fk = "CONSTRAINT: FOREIGN KEY";
    try support.expectConstraint(db, "cross-tenant status", fk, "UPDATE gateway_status SET tenant_id='beta' WHERE tenant_id='alpha'");
    try support.expectConstraint(db, "cross-tenant API key", fk, "UPDATE api_keys SET tenant_id='beta' WHERE tenant_id='alpha'");
    try support.expectConstraint(db, "cross-tenant policy", fk, "UPDATE areas SET tenant_id='beta' WHERE tenant_id='alpha'");
    try support.expectConstraint(db, "restrict gateway with status", fk, "DELETE FROM gateways WHERE tenant_id='alpha'");
    var buf: [160]u8 = undefined;
    for ([_][]const u8{
        "'0123'",
        "'0123456789abcdeg'",
        "'0123456789abcdeF'",
        "'0123456789abcdef' || char(0) || 'hidden'",
    }) |join_eui| {
        const sql = try std.fmt.bufPrint(&buf, "UPDATE devices SET join_eui={s} WHERE tenant_id='alpha'", .{join_eui});
        try support.expectConstraint(db, join_eui, "CONSTRAINT: CHECK", sql);
    }
    try support.expectConstraint(db, "duplicate gateway EUI", "CONSTRAINT: UNIQUE", "INSERT INTO gateways (gateway_eui,tenant_id,name) VALUES " ++
        "('00112233445566aa','beta','Another gateway')");
    try support.expectConstraint(db, "duplicate idempotency key", "CONSTRAINT: UNIQUE", "INSERT INTO command_results " ++
        "(tenant_id,message_id,correlation_id,message_type,      " ++
        "outcome,result_json,idempotency_key,request_fingerprint)      VALUES " ++
        "('alpha','other-message',43,'create-device','accepted','{}','retry-key',x'00')");
}

fn expectInvalid(comptime R: type, arena: Allocator, db: *test_Db, label: []const u8, sql: []const u8, expected: []const u8) !void {
    var q = try db.query(sql, &.{});
    defer q.deinit();
    try check(label, try q.next());
    const decoded = try R.ofRow(arena, &q);
    try check(label, decoded == .err and std.mem.eql(u8, decoded.err.invalid_column, expected));
    try check(label, !try q.next());
}

fn checkBadRows(arena: Allocator, db: *test_Db) !void {
    try expectInvalid(rows.Tenants, arena, db, "tenant slug", "SELECT 'Bad tenant'", "tenant_id");
    try expectInvalid(rows.Tenants, arena, db, "revision positive", "SELECT 'alpha','Alpha',1,0", "revision");
    try expectInvalid(rows.Tenants, arena, db, "revision integer", "SELECT 'alpha','Alpha',1,'1'", "revision");
    try expectInvalid(rows.Tenants, arena, db, "truncated projection", "SELECT 'alpha'", "name");
    try expectInvalid(rows.Devices, arena, db, "EUI parser", "SELECT '0123456789abcdeg'", "dev_eui");
    try expectInvalid(rows.CommandResults, arena, db, "correlation positive", "SELECT 'alpha','msg',0", "correlation_id");
}

fn checkRollback(db: *test_Db) !void {
    const Body = struct {
        fn run(d: *test_Db) test_Db.Fail!void {
            try d.begin();
            errdefer d.rollback();
            try d.exec("INSERT INTO tenants (tenant_id,name) VALUES ('rollback','Rollback')");
            return d.fail(.not_found);
        }
    };
    const result = test_Db.protect(db, void, Body.run(db));
    try check("rollback reported", result == .err and result.err == .not_found);
    try check("rollback persisted nothing", try support.scalar(db, "SELECT count(*) FROM tenants WHERE tenant_id = 'rollback'", &.{}) == 0);
}

fn expectCells(arena: Allocator, db: *test_Db, label: []const u8, sql: []const u8, expected: []const u8) !void {
    const actual = try support.cells(arena, db, sql, &.{});
    if (!std.mem.eql(u8, actual, expected)) {
        std.debug.print("{s}: got {s}, expected {s}\n", .{ label, actual, expected });
        return error.CheckFailed;
    }
}

const Caller = struct {
    arena: Allocator,
    db: *test_Db,

    fn accept(self: Caller, expected_version: Revision, f: UplinkTx.Frame) Result(UplinkTx.Accepted, store.Error) {
        return UplinkTx.accept(self.db, self.arena, null, alpha, .{ .id = activation, .expected_version = expected_version }, f, &.{rx});
    }

    /// OCaml `caller_accept`: null unless the counter decision is fresh.
    fn decideAndAccept(self: Caller, received: i64, f: UplinkTx.Frame) !?Result(UplinkTx.Accepted, store.Error) {
        const session = try load(self.arena, self.db);
        return switch (domain.FcntUp.decide(session.uplink_counter, received, f.fingerprint)) {
            .fresh => |fcnt_up| blk: {
                var fresh = f;
                fresh.fcnt_up = fcnt_up;
                break :blk UplinkTx.accept(self.db, self.arena, null, alpha, .{ .id = activation, .expected_version = session.version }, fresh, &.{rx});
            },
            else => null,
        };
    }
};

fn checkUplink(arena: Allocator, db: *test_Db) !void {
    try insertSessionKeys(db);
    const gateway_row = try ok("gateway resolver", store.resolveGateway(db, arena, gateway));
    try check("gateway tenant", gateway_row.tenant_id.eql(alpha));
    const device_row = try ok("join resolver", store.resolveJoinIdentity(db, arena, support.eui("fedcba9876543210"), dev_eui));
    try check("join tenant", device_row.tenant_id.eql(alpha));
    const wrong = store.resolveJoinIdentity(db, arena, gateway, dev_eui);
    try check("wrong join EUI", wrong == .err and wrong.err == .not_found);
    const scoped = store.loadSession(db, arena, beta, activation);
    try check("session scoped by tenant", scoped == .err and scoped.err == .not_found);
    const candidates = try ok("candidates", store.devAddrCandidates(db, arena, dev_addr));
    try check("one candidate", candidates.len == 1 and sessionEql(candidates[0], try load(arena, db)));
    const keys = try ok("candidate keys", store.loadSessionKeys(db, arena, alpha, activation));
    try check("key length", keys.network_session_key.len == 16);

    const caller: Caller = .{ .arena = arena, .db = db };
    const first = try frame(arena, 0, 101);
    const accepted = (try caller.decideAndAccept(0, first)) orelse return error.ExpectedFirstAcceptedUplink;
    const a = try ok("first accepted uplink", accepted);
    try check("first application sequence", a.application_sequence == 1);
    try check("version incremented", a.version.eql(revision(2)));
    try expectCells(arena, db, "frame and ACK deadline", "SELECT fcnt_up, confirmed, ack_expires_at_ms FROM uplink_frames", "0,1,1000;");
    try expectCells(arena, db, "reception metadata", "SELECT gateway_eui, concentrator_tmst, frequency_hz FROM uplink_receptions", "'00112233445566aa',42,868100000;");
    try expectCells(arena, db, "application event sequence and payload", "SELECT sequence, json_extract(payload_json,'$.payload_base64') FROM " ++
        "application_events", "1,'cGF5bG9hZA==';");

    const before = try radioState(arena, db);
    const session = try load(arena, db);
    const stale = caller.accept(revision(1), try frame(arena, 1, 102));
    try check("stale CAS", stale == .err and stale.err == .stale_activation);
    try check("stale CAS changed nothing", std.mem.eql(u8, try radioState(arena, db), before) and sessionEql(try load(arena, db), session));

    try db.exec("UPDATE device_profiles SET device_class = 'B'");
    try db.exec("CREATE TEMP TRIGGER reject_event BEFORE INSERT ON application_events " ++
        "BEGIN      SELECT RAISE(ABORT, 'test rejection'); END");
    const rolled_back = UplinkTx.accept(db, arena, .{ .bit = true, .periodicity = 3 }, alpha, .{ .id = activation, .expected_version = session.version }, try frame(arena, 1, 102), &.{rx});
    try check("application event failure rolls back", rolled_back == .err and rolled_back.err == .unavailable);
    try expectCells(arena, db, "event failure also rolls back Class B state", "SELECT class_b_bit FROM device_class_b_state", "");
    try db.exec("DROP TRIGGER reject_event");
    try check("rollback changed nothing", std.mem.eql(u8, try radioState(arena, db), before) and sessionEql(try load(arena, db), session));
    try check("caller rejected repeated frame", try caller.decideAndAccept(0, first) == null);
    try check("caller rejected replay counter", try caller.decideAndAccept(-1, first) == null);
    try check("replay changed nothing", std.mem.eql(u8, try radioState(arena, db), before) and sessionEql(try load(arena, db), session));
    const pruned = try store.pruneApplicationEvents(db, arena, 4_102_444_800.0, 1);
    try check("prune the first uplink event", pruned == .ok and pruned.ok == 1);

    var unconfirmed = try frame(arena, 1, 102);
    unconfirmed.acknowledgment = .unconfirmed;
    const second = (try caller.decideAndAccept(1, unconfirmed)) orelse return error.ExpectedUnconfirmedUplink;
    try check("unconfirmed uplink must persist and retain event sequence", second == .ok and second.ok.application_sequence == 2);
    try expectCells(arena, db, "unconfirmed uplink has no ACK deadline", "SELECT confirmed, ack_expires_at_ms FROM uplink_frames WHERE fcnt_up = 1", "0,NULL;");
    try support.expectConstraint(db, "unconfirmed uplink cannot have an ACK deadline", "CONSTRAINT: CHECK", "UPDATE uplink_frames SET ack_expires_at_ms = 1000 WHERE fcnt_up = 1");
    try support.expectConstraint(db, "confirmed ACK deadline must be positive", "CONSTRAINT: CHECK", "UPDATE uplink_frames SET ack_expires_at_ms = 0 WHERE fcnt_up = 0");
}

fn addCandidate(arena: Allocator, db: *test_Db, n: usize) !void {
    const sql = try std.fmt.allocPrint(arena,
        \\INSERT INTO tenants (tenant_id,name) VALUES ('tenant-{[n]d}','Tenant {[n]d}');
        \\INSERT INTO network_policies (id,tenant_id,name,net_id)
        \\  VALUES ('net-{[n]d}','tenant-{[n]d}','EU','000000');
        \\INSERT INTO applications (id,tenant_id,name) VALUES ('app-{[n]d}','tenant-{[n]d}','App');
        \\INSERT INTO device_groups (id,tenant_id,network_policy_id,name)
        \\  VALUES ('group-{[n]d}','tenant-{[n]d}','net-{[n]d}','Group');
        \\INSERT INTO device_profiles (id,tenant_id,group_id,application_id,name)
        \\  VALUES ('profile-{[n]d}','tenant-{[n]d}','group-{[n]d}','app-{[n]d}','Profile');
        \\INSERT INTO devices (dev_eui,tenant_id,join_eui,device_profile_id,name,join_credential_ref)
        \\  VALUES ('{[n]x:0>16}','tenant-{[n]d}','fedcba9876543210','profile-{[n]d}','Device','ref');
        \\INSERT INTO device_sessions (tenant_id,activation_id,dev_eui,dev_addr,
        \\    network_session_key,application_session_key)
        \\  VALUES ('tenant-{[n]d}',1,'{[n]x:0>16}',42,zeroblob(16),zeroblob(16));
        \\INSERT INTO device_activations (tenant_id,activation_id,dev_eui,dev_addr)
        \\  VALUES ('tenant-{[n]d}',1,'{[n]x:0>16}',42);
    , .{ .n = n });
    try db.begin();
    errdefer db.rollback();
    try db.exec(sql);
    try db.commit();
}

fn checkCandidateLimit(arena: Allocator, db: *test_Db) !void {
    const max = domain.Resolution.max_candidates;
    for (1..max) |n| try addCandidate(arena, db, n);
    const candidates = try ok("candidate lookup at limit", store.devAddrCandidates(db, arena, dev_addr));
    try check("eight candidates", candidates.len == max);
    try addCandidate(arena, db, max);
    const overflow = store.devAddrCandidates(db, arena, dev_addr);
    try check("overflow fails closed", overflow == .err and overflow.err == .candidate_limit);
}

fn checkRestart(arena: Allocator, db: *test_Db) !void {
    const session = try load(arena, db);
    try check("restart reloaded activation version", session.version.eql(revision(3)));
    const expected = try fingerprint(arena, 1);
    try check("restart reloaded counter and fingerprint", switch (session.uplink_counter) {
        .accepted => |acc| acc.fcnt == 1 and std.mem.eql(u8, acc.fingerprint, expected),
        .uninitialized => false,
    });
}

const Fixture = struct {
    tmp: support.TempPath = .{},
    arena_state: std.heap.ArenaAllocator = .init(testing.allocator),

    fn init(self: *Fixture) !void {
        try self.tmp.init("schema");
    }

    fn arena(self: *Fixture) Allocator {
        return self.arena_state.allocator();
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.tmp.deinit();
    }
};

fn strings(arena: Allocator, db: *test_Db, sql: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var q = try db.query(sql, &.{});
    defer q.deinit();
    while (try q.next()) try out.append(arena, try arena.dupe(u8, q.columnText(0)));
    return out.items;
}

fn expectStrings(arena: Allocator, db: *test_Db, label: []const u8, sql: []const u8, expected: []const []const u8) !void {
    const actual = try strings(arena, db, sql);
    var equal = actual.len == expected.len;
    if (equal) for (actual, expected) |x, y| {
        if (!std.mem.eql(u8, x, y)) equal = false;
    };
    if (!equal) {
        std.debug.print("{s}: got {d} rows\n", .{ label, actual.len });
        for (actual) |s| std.debug.print("  {s}\n", .{s});
        return error.CheckFailed;
    }
}

fn foreignKeysValid(arena: Allocator, db: *test_Db) !bool {
    return (try support.cells(arena, db, "PRAGMA foreign_key_check", &.{})).len == 0;
}

test "lns_store schema: tables, constraints, uplink, candidates and restart" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    {
        var db = try support.openDb(f.tmp.path);
        defer db.close();
        try expectVersion(&db);
        try expectStrings(arena, &db, "missing downlink expiry indexes", "SELECT name FROM sqlite_schema WHERE type='index' " ++
            "AND name GLOB 'downlink*_expiry_*' ORDER BY name", &.{
            "downlink_attempts_expiry_planned",
            "downlink_attempts_expiry_submitted",
            "downlink_attempts_tenant_expiry_planned",
            "downlinks_expiry_ack",
            "downlinks_expiry_expires",
            "downlinks_expiry_mac",
            "downlinks_expiry_piggyback",
            "downlinks_tenant_expiry_ack",
            "downlinks_tenant_expiry_expires",
            "downlinks_tenant_expiry_mac",
        });
        try expectStrings(arena, &db, "unexpected LNS tables", "SELECT name FROM sqlite_schema WHERE type = 'table' AND name " ++
            "NOT GLOB 'sqlite_*' ORDER BY name", &.{
            "actor_dead_letters",          "api_keys",
            "application_event_sequences", "application_events",
            "applications",                "areas",
            "audit_events",                "command_results",
            "device_activations",          "device_class_b_state",
            "device_groups",               "device_profiles",
            "device_sessions",             "devices",
            "downlink_attempts",           "downlink_queue",
            "gateway_status",              "gateways",
            "network_policies",            "payload_bindings",
            "payload_schemas",             "server_keys",
            "tenant_dev_addr_state",       "tenants",
            "uplink_frames",               "uplink_payload_refs",
            "uplink_receptions",           "users",
        });
        try db.begin();
        try db.exec(fixture);
        try db.commit();
        try checkConstraints(&db);
        try checkBadRows(arena, &db);
        try checkRollback(&db);
        try checkUplink(arena, &db);
        try checkCandidateLimit(arena, &db);
    }
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try expectVersion(&db);
    try checkRows(arena, &db);
    try checkRestart(arena, &db);
}

test "lns_store schema: v5 upgrade" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    {
        var db = try openAt(f.tmp.path, v5_migrations.len);
        defer db.close();
        try db.exec(fixture);
        try db.exec(
            \\INSERT INTO downlink_queue (id, tenant_id, dev_eui, correlation_id, fport,
            \\                            payload, priority, status, created_at_ms)
            \\VALUES (7, 'alpha', '00112233445566bb', 'legacy/1', 4, x'00ff', 'normal', 'queued', 123);
            \\INSERT INTO downlink_attempts (
            \\  id, tenant_id, downlink_id, gateway_eui, attempt, rx_window, concentrator_tmst,
            \\  frequency_hz, data_rate, coding_rate, power_dbm, handoff_deadline_monotonic_ms,
            \\  deadline_monotonic_ms, phy_payload, status, created_at_ms
            \\) VALUES (9, 'alpha', 7, '00112233445566aa', 1, 1, 42, 868100000, 'SF7BW125',
            \\          '4/5', 14, 100, 200, x'aabb', 'planned', 123);
            \\UPDATE sqlite_sequence SET seq = 70 WHERE name = 'downlink_queue';
            \\UPDATE sqlite_sequence SET seq = 90 WHERE name = 'downlink_attempts';
        );
    }
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try expectVersion(&db);
    try checkRows(arena, &db);
    try expectCells(arena, &db, "v5 downlink preserved with a null schema reference", "SELECT id, correlation_id, payload, schema_id, schema_version FROM " ++
        "downlink_queue WHERE tenant_id = 'alpha'", "7,'legacy/1',x'00ff',NULL,NULL;");
    try expectCells(arena, &db, "v5 attempt preserved", "SELECT id, downlink_id, phy_payload FROM downlink_attempts WHERE " ++
        "tenant_id = 'alpha'", "9,7,x'aabb';");
    const timing = store.DownlinkTx.loadAttemptTiming(&db, arena, alpha, 9);
    try check("v5 attempt reloaded with its original tmst", timing == .ok and timing.ok == .tmst and timing.ok.tmst == 42);
    for ([_][]const u8{
        "UPDATE downlink_attempts SET concentrator_tmst = NULL",
        "UPDATE downlink_attempts SET station_xtime = 1, station_rctx = 2, " ++
            "rx_delay_s = 1",
        "UPDATE downlink_attempts SET concentrator_tmst = NULL, " ++
            "station_xtime = 1, rx_delay_s = 1",
    }) |sql| try check("invalid timing rejected by the schema", test_Db.protect(&db, void, db.exec(sql)) == .err);
    try expectCells(arena, &db, "v5 autoincrement sequences preserved", "SELECT seq FROM sqlite_sequence WHERE name IN ('downlink_queue', " ++
        "'downlink_attempts') ORDER BY name", "90;70;");
    try check("foreign keys hold after upgrade", try foreignKeysValid(arena, &db));
}

test "lns_store schema: gateway transport upgrade" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    {
        var db = try openAt(f.tmp.path, v5_migrations.len + 4);
        defer db.close();
        try db.exec(fixture);
        try db.exec("UPDATE gateways SET revision = 6 WHERE tenant_id = 'alpha'");
    }
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try expectVersion(&db);
    const migrated = try oneRow(rows.Gateways, arena, &db, "gateways");
    try check("existing UDP gateway is preserved", migrated.transport == .semtech_udp and
        migrated.revision.toInt64() == 6 and std.mem.eql(u8, migrated.name, "Gateway"));
    const status = try oneRow(rows.GatewayStatus, arena, &db, "gateway_status");
    try check("dependent status is preserved", status.gps_locked == false);
    try check("gateway foreign keys are valid", try foreignKeysValid(arena, &db));
    try checkConstraints(&db);
    try support.expectConstraint(&db, "invalid transport", "CONSTRAINT: CHECK", "UPDATE gateways SET transport = 'other' WHERE tenant_id = 'alpha'");
    try db.exec("UPDATE gateways SET transport = 'basic_station' WHERE tenant_id = " ++
        "'alpha'");
    try check("Basic Station is stored and decoded", (try oneRow(rows.Gateways, arena, &db, "gateways")).transport == .basic_station);
    try db.exec("INSERT INTO gateways (gateway_eui, tenant_id, name) VALUES " ++
        "('00112233445566cc', 'beta', 'New gateway')");
    try expectStrings(arena, &db, "transport still defaults to UDP", "SELECT transport FROM gateways WHERE tenant_id = 'beta'", &.{"semtech_udp"});
}

test "lns_store schema: Class B upgrade" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    {
        var db = try openAt(f.tmp.path, v5_migrations.len + 5);
        defer db.close();
        try db.exec(fixture);
        try db.exec(
            \\INSERT INTO gateways (gateway_eui,tenant_id,name,transport)
            \\  VALUES ('00112233445566cc','alpha','Station','basic_station');
            \\INSERT INTO device_sessions (tenant_id,activation_id,dev_eui,dev_addr,
            \\    network_session_key,application_session_key)
            \\  VALUES ('alpha',1,'00112233445566bb',42,zeroblob(16),zeroblob(16));
            \\INSERT INTO device_activations (tenant_id,activation_id,dev_eui,dev_addr)
            \\  VALUES ('alpha',1,'00112233445566bb',42);
            \\INSERT INTO downlink_queue (id,tenant_id,dev_eui,correlation_id,fport,payload,
            \\    priority,status,created_at_ms)
            \\  VALUES (10,'alpha','00112233445566bb','udp',1,x'01','normal','scheduled',1),
            \\         (11,'alpha','00112233445566bb','station',1,x'01','normal','scheduled',1);
            \\INSERT INTO downlink_attempts (id, tenant_id, downlink_id, gateway_eui, attempt,
            \\    rx_window, concentrator_tmst, station_xtime, station_rctx, rx_delay_s,
            \\    frequency_hz, data_rate, coding_rate, power_dbm, handoff_deadline_monotonic_ms,
            \\    deadline_monotonic_ms, phy_payload, status, created_at_ms)
            \\  VALUES (20,'alpha',10,'00112233445566aa',1,1,123,NULL,NULL,NULL,
            \\    868100000,'SF7BW125','4/5',14,10,20,x'01','planned',1),
            \\    (21,'alpha',11,'00112233445566cc',1,1,NULL,456,789,1,
            \\    868100000,'SF7BW125','4/5',14,10,20,x'01','planned',1);
            \\UPDATE sqlite_sequence SET seq = 30 WHERE name = 'downlink_attempts';
        );
    }
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try expectVersion(&db);
    const profile = try oneRow(rows.DeviceProfiles, arena, &db, "device_profiles");
    try check("migrated Class A profile has no Class B settings", std.mem.eql(u8, profile.device_class, "A") and
        profile.ping_slot_periodicity == null and profile.class_b_timeout_s == null);
    try expectCells(arena, &db, "existing queue rows have empty FOpts after migration", "SELECT length(mac_fopts) FROM downlink_queue ORDER BY id", "0;0;");
    try expectCells(arena, &db, "gateway flags default to false on upgrade", "SELECT beacon_enabled, class_b_downlink FROM gateways", "0,0;0,0;");
    const timings = "SELECT id, concentrator_tmst, station_xtime, station_rctx, " ++
        "rx_delay_s, gps_time_us\n           FROM downlink_attempts ORDER BY id";
    try expectCells(arena, &db, "migrated UDP and Station attempts keep IDs and timing", timings, "20,123,NULL,NULL,NULL,NULL;21,NULL,456,789,1,NULL;");
    try expectCells(arena, &db, "attempt sequence preserves its high-water mark", "SELECT seq FROM sqlite_sequence WHERE name = 'downlink_attempts'", "30;");
    const check_constraint = "CONSTRAINT: CHECK";
    try support.expectConstraint(&db, "UDP timing and GPS timing cannot coexist", check_constraint, "UPDATE downlink_attempts SET gps_time_us = 1000 WHERE id = 20");
    try support.expectConstraint(&db, "partial Station timing is invalid", check_constraint, "UPDATE downlink_attempts SET station_rctx = NULL WHERE id = 21");
    try support.expectConstraint(&db, "timing is required", check_constraint, "UPDATE downlink_attempts SET concentrator_tmst = NULL WHERE id = 20");
    try support.expectConstraint(&db, "Class A cannot store Class B settings", check_constraint, "UPDATE device_profiles SET ping_slot_periodicity = 7");
    try support.expectConstraint(&db, "Class B periodicity is bounded", check_constraint, "UPDATE device_profiles SET device_class = 'B', ping_slot_periodicity " ++
        "= 8");
    try support.expectConstraint(&db, "gateway flags must be boolean", check_constraint, "UPDATE gateways SET beacon_enabled = 2");
    try support.expectConstraint(&db, "activation state is tenant scoped", "CONSTRAINT: FOREIGN KEY", "INSERT INTO device_class_b_state(tenant_id, activation_id) VALUES " ++
        "('beta',1)");
    try db.exec(
        \\UPDATE device_profiles SET device_class = 'B', ping_slot_periodicity = 0, class_b_timeout_s = 60;
        \\INSERT INTO device_class_b_state VALUES ('alpha',1,0,1,1234);
        \\UPDATE downlink_attempts SET concentrator_tmst = NULL, rx_window = NULL, gps_time_us = 1000 WHERE id = 20;
    );
    const after = try support.cells(arena, &db, timings, &.{});
    try check("new GPS timing persists", std.mem.startsWith(u8, after, "20,NULL,NULL,NULL,NULL,1000;"));
    try check("all migrated foreign keys are intact", try foreignKeysValid(arena, &db));
}

test "lns_store schema: Class C upgrade" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    const profiles = "SELECT * FROM device_profiles ORDER BY id";
    const attempts =
        \\SELECT id, tenant_id, downlink_id, gateway_eui, attempt, rx_window,
        \\          concentrator_tmst, station_xtime, station_rctx, rx_delay_s, gps_time_us,
        \\          frequency_hz, data_rate, coding_rate, power_dbm, handoff_deadline_monotonic_ms,
        \\          deadline_monotonic_ms, phy_payload, status, tx_ack_code, created_at_ms, completed_at_ms
        \\        FROM downlink_attempts ORDER BY id
    ;
    var old_profiles: []const u8 = undefined;
    var old_attempts: []const u8 = undefined;
    {
        var db = try openAt(f.tmp.path, v5_migrations.len + 7);
        defer db.close();
        try db.exec(fixture);
        try db.exec(
            \\INSERT INTO device_profiles
            \\  (id,tenant_id,group_id,application_id,name,device_class,ping_slot_periodicity,class_b_timeout_s)
            \\  VALUES ('class-b','alpha','group','app','Class B','B',0,60);
            \\INSERT INTO gateways (gateway_eui,tenant_id,name,transport)
            \\  VALUES ('00112233445566cc','alpha','Station','basic_station');
            \\INSERT INTO downlink_queue
            \\  (id,tenant_id,dev_eui,correlation_id,fport,payload,priority,status,created_at_ms)
            \\  VALUES (10,'alpha','00112233445566bb','udp',1,x'01','normal','acknowledged',1),
            \\         (11,'alpha','00112233445566bb','station',1,x'01','normal','sent',1),
            \\         (12,'alpha','00112233445566bb','gps',1,x'01','normal','scheduled',1);
            \\INSERT INTO downlink_attempts
            \\  (id,tenant_id,downlink_id,gateway_eui,attempt,rx_window,concentrator_tmst,
            \\   station_xtime,station_rctx,rx_delay_s,gps_time_us,frequency_hz,data_rate,
            \\   coding_rate,power_dbm,handoff_deadline_monotonic_ms,deadline_monotonic_ms,
            \\   phy_payload,status,tx_ack_code,created_at_ms,completed_at_ms)
            \\  VALUES (20,'alpha',10,'00112233445566aa',1,1,123,NULL,NULL,NULL,NULL,
            \\    868100000,'SF7BW125','4/5',14,10,20,x'01','accepted','NONE',1,4),
            \\    (21,'alpha',11,'00112233445566cc',1,1,NULL,456,789,1,NULL,
            \\    868100000,'SF7BW125','4/5',14,10,20,x'02','submitted',NULL,2,NULL),
            \\    (22,'alpha',12,'00112233445566aa',1,NULL,NULL,NULL,NULL,NULL,128001500,
            \\    868100000,'SF7BW125','4/5',14,10,20,x'03','planned',NULL,3,NULL);
            \\UPDATE sqlite_sequence SET seq = 30 WHERE name = 'downlink_attempts';
        );
        old_profiles = try support.cells(arena, &db, profiles, &.{});
        old_attempts = try support.cells(arena, &db, attempts, &.{});
    }
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try expectVersion(&db);
    try expectCells(arena, &db, "v13 preserves Class A and Class B profiles", profiles, old_profiles);
    try expectCells(arena, &db, "v13 preserves UDP, Station and GPS attempts", attempts, old_attempts);
    try expectCells(arena, &db, "v13 preserves the attempt sequence high-water mark", "SELECT seq FROM sqlite_sequence WHERE name = 'downlink_attempts'", "30;");
    try expectCells(arena, &db, "existing timings have no immediate flag", "SELECT id FROM downlink_attempts WHERE immediate IS NOT NULL", "");
    try expectCells(arena, &db, "v13 preserves all three indexes",
        \\SELECT count(*) FROM sqlite_schema WHERE name IN
        \\             ('downlink_attempts_pending','profiles_tenant_group','profiles_tenant_application')
    , "3;");
    try check("v13 retains valid foreign keys", try foreignKeysValid(arena, &db));
    try support.expectConstraint(&db, "profile remains referenced by devices", "CONSTRAINT: FOREIGN KEY", "DELETE FROM device_profiles WHERE id = 'profile'");
    try support.expectConstraint(&db, "attempt still references its queue row", "CONSTRAINT: FOREIGN KEY", "DELETE FROM downlink_queue WHERE id = 12");
    const check_constraint = "CONSTRAINT: CHECK";
    try support.expectConstraint(&db, "Class C cannot retain Class B periodicity", check_constraint, "UPDATE device_profiles SET device_class = 'C', class_b_timeout_s = " ++
        "NULL WHERE id = 'class-b'");
    try support.expectConstraint(&db, "Class C cannot retain Class B timeout", check_constraint, "UPDATE device_profiles SET device_class = 'C', ping_slot_periodicity " ++
        "= NULL WHERE id = 'class-b'");
    var buf: [96]u8 = undefined;
    for ([_]i64{ 20, 21, 22 }) |id| {
        const sql = try std.fmt.bufPrint(&buf, "UPDATE downlink_attempts SET immediate = 1 WHERE id = {d}", .{id});
        try support.expectConstraint(&db, "immediate cannot coexist with timed plans", check_constraint, sql);
    }
    try db.exec("UPDATE downlink_attempts SET gps_time_us = NULL, immediate = 1 WHERE " ++
        "id = 22");
    try support.expectConstraint(&db, "immediate forbids an RX window", check_constraint, "UPDATE downlink_attempts SET rx_window = 1 WHERE id = 22");
    try support.expectConstraint(&db, "immediate requires true", check_constraint, "UPDATE downlink_attempts SET immediate = 0 WHERE id = 22");
    try support.expectConstraint(&db, "an attempt requires timing", check_constraint, "UPDATE downlink_attempts SET immediate = NULL WHERE id = 22");
}

test "lns_store schema: integration removal" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    {
        var db = try openAt(f.tmp.path, v5_migrations.len + 1);
        defer db.close();
        try db.exec(fixture);
        try db.exec(
            \\UPDATE api_keys SET scopes_json =
            \\  '["events:read","integrations:read","applications:write","integrations:write"]'
            \\WHERE id = 'key';
            \\INSERT INTO api_keys (id,tenant_id,user_id,name,key_prefix,secret_hash,scopes_json)
            \\  VALUES ('integration-only','alpha','user','Integration only','prefix-2',x'00',
            \\          '["integrations:write"]'),
            \\         ('unchanged','alpha','user','Unchanged','prefix-3',x'00',
            \\          '[ "events:read" ]'),
            \\         ('malformed','alpha','user','Malformed','prefix-4',x'00',
            \\          '["integrations:read",'),
            \\         ('mixed-type','alpha','user','Mixed type','prefix-5',x'00',
            \\          '["integrations:read","events:read",null]'),
            \\         ('object','alpha','user','Object','prefix-6',x'00',
            \\          '{"scope":"integrations:write"}');
            \\INSERT INTO integrations (id,tenant_id,application_id,name,kind,endpoint)
            \\  VALUES ('integration','alpha','app','Integration','http','https://example.test');
            \\INSERT INTO outbox_events (tenant_id,application_id,integration_id,correlation_id,
            \\    event_type,aggregate_type,aggregate_id,payload_json)
            \\  VALUES ('alpha','app','integration',42,'application.uplink','device',
            \\          '00112233445566bb','{}');
            \\INSERT INTO application_event_sequences (tenant_id,last_sequence)
            \\  VALUES ('alpha',1);
            \\INSERT INTO application_events
            \\    (tenant_id,sequence,application_id,correlation_id,event_type,payload_json)
            \\  VALUES ('alpha',1,'app',42,'application.uplink','{}');
        );
    }
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try expectVersion(&db);
    try expectStrings(arena, &db, "integration tables and indexes were removed", "SELECT name FROM sqlite_schema WHERE name GLOB 'integrations*' OR " ++
        "name GLOB 'outbox_events*'", &.{});
    try expectStrings(arena, &db, "only retired scopes are removed, in place", "SELECT scopes_json FROM api_keys ORDER BY id", &.{
        "[]",
        \\["events:read","applications:write"]
        ,
        \\["integrations:read",
        ,
        \\["integrations:read","events:read",null]
        ,
        \\{"scope":"integrations:write"}
        ,
        \\[ "events:read" ]
        ,
    });
    try expectStrings(arena, &db, "application events and sequence stay available", "SELECT application_id FROM application_events JOIN " ++
        "application_event_sequences USING (tenant_id) WHERE sequence = " ++
        "last_sequence", &.{"app"});
    try expectStrings(arena, &db, "audit history is retained", "SELECT id FROM audit_events", &.{"audit"});
    try check("upgraded database has valid foreign keys", try foreignKeysValid(arena, &db));
}

const KeyRace = struct {
    path: []const u8,
    fill: u8,
    barrier: *std.atomic.Value(u32),
    generated: bool = false,
    failed: bool = false,

    const Random = struct {
        race: *KeyRace,

        pub fn bytes(self: Random, arena: Allocator, n: usize) Allocator.Error![]const u8 {
            self.race.generated = true;
            const out = try arena.alloc(u8, n);
            @memset(out, self.race.fill);
            return out;
        }
    };

    const Refuse = struct {
        race: *KeyRace,

        pub fn bytes(self: Refuse, _: Allocator, _: usize) Allocator.Error![]const u8 {
            self.race.failed = true;
            return error.OutOfMemory;
        }
    };

    fn run(self: *KeyRace) void {
        self.body() catch {
            self.failed = true;
        };
    }

    fn body(self: *KeyRace) !void {
        var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var db = switch (openDb(std.heap.page_allocator, self.path)) {
            .ok => |db| db,
            .err => return error.OpenFailed,
        };
        defer db.close();
        // Both connections are open before either initializes the key.
        _ = self.barrier.fetchSub(1, .acq_rel);
        while (self.barrier.load(.acquire) != 0) std.Thread.yield() catch {};
        const key = switch (store.cursorKey(&db, arena, Random{ .race = self })) {
            .ok => |k| k,
            .err => return error.InitializeFailed,
        };
        const stored = switch (store.cursorKey(&db, arena, Refuse{ .race = self })) {
            .ok => |k| k,
            .err => return error.RereadFailed,
        };
        if (!std.mem.eql(u8, key, stored)) return error.KeyChanged;
    }
};

// OCaml forks two startup processes; two threads with their own
// connections race on the same SQLite locks.
test "lns_store schema: cursor key initialization race" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    {
        var db = try openAt(f.tmp.path, v5_migrations.len + 1);
        db.close();
    }
    var barrier: std.atomic.Value(u32) = .init(2);
    var first: KeyRace = .{ .path = f.tmp.path, .fill = 'a', .barrier = &barrier };
    var second: KeyRace = .{ .path = f.tmp.path, .fill = 'b', .barrier = &barrier };
    const t1 = try std.Thread.spawn(.{}, KeyRace.run, .{&first});
    const t2 = try std.Thread.spawn(.{}, KeyRace.run, .{&second});
    t1.join();
    t2.join();
    try check("both startup connections succeeded", !first.failed and !second.failed);
    try check("exactly one startup connection generated the durable key", first.generated != second.generated);
}

test "lns_store schema: application event retention" {
    var f: Fixture = .{};
    try f.init();
    defer f.deinit();
    const arena = f.arena();
    var db = try support.openDb(f.tmp.path);
    defer db.close();
    try db.exec(fixture);
    try db.exec(
        \\INSERT INTO application_event_sequences VALUES ('alpha', 4);
        \\          INSERT INTO application_events
        \\            (tenant_id, sequence, application_id, correlation_id, event_type,
        \\             payload_json, created_at)
        \\          VALUES ('alpha', 1, 'app', 1, 'application.join', '{}', '1970-01-01 00:00:01'),
        \\                 ('alpha', 2, 'app', 2, 'application.join', '{}', '1970-01-01 00:00:02'),
        \\                 ('alpha', 3, 'app', 3, 'application.join', '{}', '1970-01-01 00:00:03'),
        \\                 ('alpha', 4, 'app', 4, 'application.join', '{}', '1970-01-01 00:00:04');
    );
    const remaining = "SELECT sequence FROM application_events ORDER BY sequence";
    const Case = struct { []const u8, f64, i64, i64, []const u8 };
    for ([_]Case{
        .{ "one deletion per transaction with a limit of one", 3.0, 1, 1, "2;3;4;" },
        .{ "the cutoff is exclusive", 3.0, 500, 1, "3;4;" },
        .{ "fractional cutoffs preserve strict age comparison", 3.5, 500, 1, "4;" },
        .{ "no qualifying rows", 4.0, 500, 0, "4;" },
    }) |c| {
        const pruned = try store.pruneApplicationEvents(&db, arena, c[1], c[2]);
        try check(c[0], pruned == .ok and pruned.ok == c[3]);
        try expectCells(arena, &db, c[0], remaining, c[4]);
    }
    try expectCells(arena, &db, "pruning preserves sequence high-water mark", "SELECT last_sequence FROM application_event_sequences", "4;");
    try testing.expectError(error.InvalidArgument, store.pruneApplicationEvents(&db, arena, 1.0, 0));
    try testing.expectError(error.InvalidArgument, store.pruneApplicationEvents(&db, arena, std.math.nan(f64), 1));
}

// PORT STATUS
// source: test/lns_store/schema_test.ml (lines 1-420, 999-1070, 1589-1963)
// todos: 0    confidence: medium
// note: `Sqlite3.row_data` comparisons → `support.cells` text; the forked
//       cursor-key race → two threads with separate connections
