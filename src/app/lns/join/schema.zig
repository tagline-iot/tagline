//! Migrations for the private join database, in version order (OCaml
//! `lib/lns_join/schema.ml`). The SQL is byte-identical to the OCaml
//! strings, so a database written by either build opens in the other (D3).

const v1 =
    (
        \\
        \\CREATE TABLE join_credentials (
        \\  tenant_id TEXT NOT NULL,
        \\  dev_eui TEXT NOT NULL,
        \\  join_eui TEXT NOT NULL,
        \\  credential_ref TEXT NOT NULL UNIQUE,
        \\  app_key BLOB NOT NULL CHECK (typeof(app_key) = 'blob' AND length(app_key) = 16),
        \\  state TEXT NOT NULL CHECK (state IN ('prepared', 'active')),
        \\  created_at INTEGER NOT NULL,
        \\  activated_at INTEGER,
        \\  CHECK ((state = 'active') = (activated_at IS NOT NULL)),
        \\  PRIMARY KEY (tenant_id, dev_eui)
        \\);
        \\
        \\CREATE TABLE device_join_state (
        \\  tenant_id TEXT NOT NULL,
        \\  dev_eui TEXT NOT NULL,
        \\  join_nonce INTEGER NOT NULL DEFAULT 0 CHECK (join_nonce BETWEEN 0 AND 16777215),
        \\  last_dev_nonce INTEGER CHECK (last_dev_nonce BETWEEN 0 AND 65535),
        \\  PRIMARY KEY (tenant_id, dev_eui)
        \\);
        \\
        \\CREATE TABLE used_dev_nonces (
        \\  tenant_id TEXT NOT NULL,
        \\  dev_eui TEXT NOT NULL,
        \\  dev_nonce INTEGER NOT NULL CHECK (dev_nonce BETWEEN 0 AND 65535),
        \\  used_at INTEGER NOT NULL,
        \\  PRIMARY KEY (tenant_id, dev_eui, dev_nonce),
        \\  FOREIGN KEY (tenant_id, dev_eui) REFERENCES device_join_state (tenant_id, dev_eui)
        \\);
        \\
        \\CREATE TABLE join_accept_handoffs (
        \\  tenant_id TEXT NOT NULL,
        \\  id TEXT NOT NULL,
        \\  dev_eui TEXT NOT NULL,
        \\  activation_id TEXT NOT NULL,
        \\  gateway_eui TEXT NOT NULL,
        \\  correlation_id TEXT NOT NULL,
        \\  phy_payload BLOB NOT NULL CHECK (length(phy_payload) BETWEEN 1 AND 255),
        \\  concentrator_tmst INTEGER NOT NULL CHECK (concentrator_tmst BETWEEN 0 AND 4294967295),
        \\  frequency_hz INTEGER NOT NULL CHECK (frequency_hz BETWEEN 863000000 AND 870000000),
        \\  data_rate TEXT NOT NULL,
        \\  coding_rate TEXT,
        \\  power_dbm INTEGER NOT NULL CHECK (power_dbm <= 16),
        \\  deadline_monotonic_ms INTEGER NOT NULL CHECK (deadline_monotonic_ms > 0),
        \\  status TEXT NOT NULL DEFAULT 'planned'
        \\    CHECK (status IN ('planned', 'submitted', 'accepted', 'rejected', 'timeout')),
        \\  created_at INTEGER NOT NULL,
        \\  submitted_at INTEGER,
        \\  completed_at INTEGER,
        \\  PRIMARY KEY (tenant_id, id),
        \\  UNIQUE (tenant_id, correlation_id)
        \\);
        \\
        \\CREATE INDEX join_accept_handoffs_pending
        \\  ON join_accept_handoffs(tenant_id, dev_eui, id)
        \\  WHERE status IN ('planned', 'submitted');
        \\
        \\CREATE TABLE commissioning_requests (
        \\  tenant_id TEXT NOT NULL,
        \\  method TEXT NOT NULL CHECK (method IN ('prepare', 'activate', 'delete')),
        \\  request_id TEXT NOT NULL,
        \\  dev_eui TEXT NOT NULL,
        \\  target TEXT NOT NULL,
        \\  key_proof BLOB,
        \\  result_ref TEXT,
        \\  result_join_eui TEXT,
        \\  result_created_at INTEGER,
        \\  result_activated_at INTEGER,
        \\  PRIMARY KEY (tenant_id, method, request_id)
        \\);
        \\
    );

const v2 =
    (
        \\
        \\-- Existing handoffs have no retry metadata. New joins populate all five columns.
        \\ALTER TABLE join_accept_handoffs ADD COLUMN credential_ref TEXT;
        \\ALTER TABLE join_accept_handoffs ADD COLUMN request_payload BLOB;
        \\ALTER TABLE join_accept_handoffs ADD COLUMN dev_nonce INTEGER CHECK (dev_nonce BETWEEN 0 AND 65535);
        \\ALTER TABLE join_accept_handoffs ADD COLUMN dev_addr TEXT;
        \\ALTER TABLE join_accept_handoffs ADD COLUMN next_nwk_addr INTEGER CHECK (next_nwk_addr BETWEEN 1 AND 33554431);
        \\
        \\CREATE UNIQUE INDEX join_accept_handoffs_device_nonce
        \\  ON join_accept_handoffs(tenant_id, dev_eui, dev_nonce)
        \\  WHERE dev_nonce IS NOT NULL;
        \\
    );

const v3 =
    (
        \\
        \\ALTER TABLE join_accept_handoffs ADD COLUMN boot_id TEXT;
        \\
        \\CREATE INDEX join_accept_handoffs_replay
        \\  ON join_accept_handoffs(boot_id, deadline_monotonic_ms, id, tenant_id)
        \\  WHERE status IN ('planned', 'submitted');
        \\
        \\CREATE TABLE handoff_cursor_key (
        \\  key BLOB NOT NULL CHECK (length(key) = 16)
        \\);
        \\INSERT INTO handoff_cursor_key VALUES (randomblob(16));
        \\
    );

const v4 =
    (
        \\
        \\ALTER TABLE join_accept_handoffs ADD COLUMN tx_ack_code TEXT;
        \\
    );

const v5 =
    (
        \\
        \\ALTER TABLE commissioning_requests RENAME TO commissioning_requests_v4;
        \\CREATE TABLE commissioning_requests (
        \\  tenant_id TEXT NOT NULL,
        \\  method TEXT NOT NULL CHECK (method IN ('prepare', 'activate', 'delete', 'update_join_eui')),
        \\  request_id TEXT NOT NULL,
        \\  dev_eui TEXT NOT NULL,
        \\  target TEXT NOT NULL,
        \\  key_proof BLOB,
        \\  result_ref TEXT,
        \\  result_join_eui TEXT,
        \\  result_created_at INTEGER,
        \\  result_activated_at INTEGER,
        \\  PRIMARY KEY (tenant_id, method, request_id)
        \\);
        \\INSERT INTO commissioning_requests (
        \\  tenant_id, method, request_id, dev_eui, target, key_proof,
        \\  result_ref, result_join_eui, result_created_at, result_activated_at
        \\)
        \\SELECT tenant_id, method, request_id, dev_eui, target, key_proof,
        \\       result_ref, result_join_eui, result_created_at, result_activated_at
        \\FROM commissioning_requests_v4;
        \\DROP TABLE commissioning_requests_v4;
        \\
    );

const v6 =
    (
        \\
        \\-- Older joins could only produce opaque hex IDs that the LNS could not
        \\-- persist. Give their retained responses a stable, store-compatible ID.
        \\UPDATE join_accept_handoffs
        \\SET activation_id = CAST((random() & 4611686018427387903) + 4611686018427387904 AS TEXT)
        \\WHERE length(activation_id) = 32 AND activation_id NOT GLOB '*[^0-9a-f]*';
        \\CREATE UNIQUE INDEX join_accept_handoffs_numeric_activation
        \\  ON join_accept_handoffs(tenant_id, activation_id)
        \\  WHERE length(activation_id) = 19 AND activation_id NOT GLOB '*[^0-9]*';
        \\
    );

const v7 =
    (
        \\
        \\ALTER TABLE join_accept_handoffs ADD COLUMN net_id INTEGER NOT NULL DEFAULT 0
        \\  CHECK (net_id BETWEEN 0 AND 16777215);
        \\
    );

const v8 =
    (
        \\
        \\ALTER TABLE join_accept_handoffs RENAME TO join_accept_handoffs_v7;
        \\DROP INDEX join_accept_handoffs_pending;
        \\DROP INDEX join_accept_handoffs_device_nonce;
        \\DROP INDEX join_accept_handoffs_replay;
        \\DROP INDEX join_accept_handoffs_numeric_activation;
        \\
        \\CREATE TABLE join_accept_handoffs (
        \\  tenant_id TEXT NOT NULL,
        \\  id TEXT NOT NULL,
        \\  dev_eui TEXT NOT NULL,
        \\  activation_id TEXT NOT NULL,
        \\  gateway_eui TEXT NOT NULL,
        \\  correlation_id TEXT NOT NULL,
        \\  phy_payload BLOB NOT NULL CHECK (length(phy_payload) BETWEEN 1 AND 255),
        \\  concentrator_tmst INTEGER CHECK (concentrator_tmst BETWEEN 0 AND 4294967295),
        \\  station_xtime INTEGER,
        \\  station_rctx INTEGER,
        \\  rx_delay_s INTEGER CHECK (rx_delay_s = 5),
        \\  frequency_hz INTEGER NOT NULL CHECK (frequency_hz BETWEEN 863000000 AND 870000000),
        \\  data_rate TEXT NOT NULL,
        \\  coding_rate TEXT,
        \\  power_dbm INTEGER NOT NULL CHECK (power_dbm <= 16),
        \\  deadline_monotonic_ms INTEGER NOT NULL CHECK (deadline_monotonic_ms > 0),
        \\  status TEXT NOT NULL DEFAULT 'planned'
        \\    CHECK (status IN ('planned', 'submitted', 'accepted', 'rejected', 'timeout')),
        \\  created_at INTEGER NOT NULL,
        \\  submitted_at INTEGER,
        \\  completed_at INTEGER,
        \\  credential_ref TEXT,
        \\  request_payload BLOB,
        \\  dev_nonce INTEGER CHECK (dev_nonce BETWEEN 0 AND 65535),
        \\  dev_addr TEXT,
        \\  next_nwk_addr INTEGER CHECK (next_nwk_addr BETWEEN 1 AND 33554431),
        \\  boot_id TEXT,
        \\  tx_ack_code TEXT,
        \\  net_id INTEGER NOT NULL DEFAULT 0 CHECK (net_id BETWEEN 0 AND 16777215),
        \\  CHECK (
        \\    (concentrator_tmst IS NOT NULL AND station_xtime IS NULL
        \\      AND station_rctx IS NULL AND rx_delay_s IS NULL)
        \\    OR
        \\    (concentrator_tmst IS NULL AND station_xtime IS NOT NULL
        \\      AND station_rctx IS NOT NULL AND rx_delay_s IS NOT NULL)
        \\  ),
        \\  PRIMARY KEY (tenant_id, id),
        \\  UNIQUE (tenant_id, correlation_id)
        \\);
        \\
        \\CREATE INDEX join_accept_handoffs_pending
        \\  ON join_accept_handoffs(tenant_id, dev_eui, id)
        \\  WHERE status IN ('planned', 'submitted');
        \\
        \\INSERT INTO join_accept_handoffs (
        \\  tenant_id, id, dev_eui, activation_id, gateway_eui, correlation_id, phy_payload,
        \\  concentrator_tmst, frequency_hz, data_rate, coding_rate, power_dbm, deadline_monotonic_ms,
        \\  status, created_at, submitted_at, completed_at, credential_ref, request_payload,
        \\  dev_nonce, dev_addr, next_nwk_addr, boot_id, tx_ack_code, net_id
        \\)
        \\SELECT tenant_id, id, dev_eui, activation_id, gateway_eui, correlation_id, phy_payload,
        \\  concentrator_tmst, frequency_hz, data_rate, coding_rate, power_dbm, deadline_monotonic_ms,
        \\  status, created_at, submitted_at, completed_at, credential_ref, request_payload,
        \\  dev_nonce, dev_addr, next_nwk_addr, boot_id, tx_ack_code, net_id
        \\FROM join_accept_handoffs_v7;
        \\
        \\DROP TABLE join_accept_handoffs_v7;
        \\
        \\CREATE UNIQUE INDEX join_accept_handoffs_device_nonce
        \\  ON join_accept_handoffs(tenant_id, dev_eui, dev_nonce)
        \\  WHERE dev_nonce IS NOT NULL;
        \\
        \\CREATE INDEX join_accept_handoffs_replay
        \\  ON join_accept_handoffs(boot_id, deadline_monotonic_ms, id, tenant_id)
        \\  WHERE status IN ('planned', 'submitted');
        \\
        \\CREATE UNIQUE INDEX join_accept_handoffs_numeric_activation
        \\  ON join_accept_handoffs(tenant_id, activation_id)
        \\  WHERE length(activation_id) = 19 AND activation_id NOT GLOB '*[^0-9]*';
        \\
    );

const v9 =
    (
        \\
        \\CREATE TABLE gateway_handoff_quiescence (
        \\  tenant_id TEXT NOT NULL,
        \\  gateway_eui TEXT NOT NULL,
        \\  token TEXT NOT NULL UNIQUE,
        \\  created_at INTEGER NOT NULL,
        \\  PRIMARY KEY (tenant_id, gateway_eui)
        \\);
        \\
    );

pub const migrations = [_][]const u8{ v1, v2, v3, v4, v5, v6, v7, v8, v9 };

// PORT STATUS
// source: lib/lns_join/schema.ml (+ .mli)
// todos: 0    confidence: high
