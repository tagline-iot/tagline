RESULT: pass

## Session

Coding role, pass 1 of 10, Codex, 2026-11-11.

## Changed paths

- `src/app/server.zig` starts the outbound MQTT publisher and relay on the application loop, and defers relay shutdown before the server returns to `App.deinit`.
- `src/app/outbox/mqtt.zig` adds the production TCP broker factory using the Zig 0.16 `std.Io.net` APIs; blocking broker I/O remains on the relay worker.
- `src/app/config.zig` adds independently configurable `TAGLINE_MQTT_BROKER_HOST` and `TAGLINE_MQTT_BROKER_PORT`, with loopback/1883 defaults and owned cleanup.
- `src/app/outbox/outbox_test.zig` adds application-level committed-event to MQTT PUBACK to delivered-state coverage.
- `docs/implementation/slices/outbox-mqtt-integration/CODING_HANDOFF.md` records this handoff.

## Requirement mapping

- ADR-003 Protocol integration, post-ADR follow-up — the composition root now creates a configured `mqtt.Publisher`, starts `Relay` against `App.db()`, and defers `relay.deinit()` before `run` returns; the production socket connector performs connect/read/write outside SQLite transactions. The integration test inserts a durable binary event, runs the relay against a scripted MQTT stream, verifies the row reaches `delivered` only after the matching PUBACK, and checks the exact binary payload appears on the wire. Evidence: focused test and full CI both passed.
- Destination validation, QoS acknowledgement ordering, and retry identity remain in the existing adapter/relay contracts; no protocol or outbox SQL behavior was changed. Existing MQTT and relay tests continue to pass in the focused and full suites.
- Runtime broker configuration is independent from the inbound MQTT listener and has a configuration test covering host/port separation and defaults.

## Commands and results

- `zig fmt src/app/config.zig src/app/outbox/mqtt.zig src/app/outbox/outbox_test.zig src/app/server.zig` — passed.
- `make tagline-host-test TAGLINE_TEST_FILTER='application outbox relay delivers|outbound MQTT broker endpoint|MQTT accepts fragmented|MQTT rejects invalid'` — passed.
- `make tagline-host-test TAGLINE_TEST_FILTER='outbox MQTT|MQTT relay|MQTT integration|outbox retry|outbox delivery'` — passed.
- `make tagline-host-ci` — passed; formatting check, complete host test suite, and executable build all succeeded.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` — passed with `errors: 0`, `issues: []`, `warnings: 0`.
- `git diff --check` — passed.

## Findings

- The configured outbound connector uses `std.Io.net` and an owned threaded I/O backend because this repository builds with Zig 0.16; the relay worker owns and closes each broker stream.
- No owner message changed the implementation direction.

## Limitations

- The focused end-to-end test uses the existing deterministic scripted stream; it does not require or verify an external broker, TLS, or authentication.
- The application still uses the relay’s default scan/retry policy; this slice does not add operator-facing relay tuning.
- A production deployment must provide a reachable broker at `TAGLINE_MQTT_BROKER_HOST`/`TAGLINE_MQTT_BROKER_PORT`; the defaults are `127.0.0.1:1883`.

## Next handoff

The testing role should independently rerun the focused integration and retry/lifecycle cases, inspect that relay shutdown precedes `App.deinit`, and verify no SQLite acknowledgement occurs before the matching PUBACK. The architecture role should review the new configuration ownership and `std.Io.net` connector boundary, then run the docs gate.
