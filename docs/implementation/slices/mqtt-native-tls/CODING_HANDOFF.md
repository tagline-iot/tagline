RESULT: pass

## Session

Coding role, correction pass 4 of 10, Codex (model not exposed), 2026-11-06.

## Changed paths

- `src/cshim/lw_uv.c`
- `tests/mqtt_tls_integration.sh`
- `docs/implementation/slices/mqtt-native-tls/CODING_HANDOFF.md`

The previously implemented TLS configuration, OpenSSL transport, build linkage,
and HTTP-preservation changes remain in the current tree. This correction adds
the missing TLS peer-shutdown path and its live integration coverage.

## Requirement mapping

- `MQTT-TLS-1`: Existing all-or-none configuration, plaintext fallback, and
  startup validation remain unchanged. Evidence: focused TLS tests and full CI
  passed in this session.
- `MQTT-TLS-2`: TLS connections now enter the normal idempotent close path when
  libuv reports EOF or a negative read error, including during handshake; this
  releases the libuv handle, OpenSSL object, read buffer, and encrypted output
  buffer through `tcp_closed`. Test: the integration fixture connects and closes
  before sending a ClientHello, then completes a second TLS handshake, proving
  the listener remains usable after the aborted peer. Evidence: live integration
  passed.
- `MQTT-TLS-3`: HTTP code and construction remain unchanged. The integration
  fixture still serves `/health` while MQTT TLS is enabled. Evidence: live
  integration and full CI passed.

## Commands and results

- `zig fmt --check build.zig src`: passed.
- `make tagline-host-test TAGLINE_TEST_FILTER='TLS'`: passed, exit 0.
- `sh -n tests/mqtt_tls_integration.sh`: passed, exit 0.
- `git diff --check`: passed, exit 0.
- `make tagline-host-ci`: passed, exit 0.
- `tests/mqtt_tls_integration.sh`: passed with approved loopback networking;
  printed two successful TCP connections and `mqtt TLS integration: PASS`,
  including the new pre-ClientHello peer close followed by a successful TLS
  handshake.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`:
  passed with `{"errors":0,"issues":[],"ok":true,"warnings":0}`.

## Findings

- Resolved the previous architecture blocker in `src/cshim/lw_uv.c`: TLS
  negative reads no longer bypass cleanup. The close is performed before the
  plaintext callback branch, and `nread == 0` remains a no-data callback rather
  than being incorrectly treated as EOF.
- The new integration sequence observes cleanup indirectly by confirming the
  listener accepts and completes a later handshake after the aborted peer.

## Limitations

- Host-system OpenSSL linkage was verified; embedded or cross-target OpenSSL
  builds were not tested, as required by the contract.
- The placeholder MQTT handler provides no application response, so the live
  test verifies transport-level handshake and input handling rather than MQTT
  business behavior.
- The fixture does not directly force every OpenSSL WANT_READ/WANT_WRITE or
  partial encrypted-write branch; this remains a limitation of the existing
  no-op MQTT transport test.

## Next handoff

Testing and architecture should recheck the current C read callback and the
new handshake-abort integration sequence. In particular, confirm that negative
libuv reads reach the idempotent close callback exactly once and that the
listener remains usable after peer shutdown during handshake.
