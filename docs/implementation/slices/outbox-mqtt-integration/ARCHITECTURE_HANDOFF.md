RESULT: pass

## Session

Architecture review role, pass 1 of 10, Codex, 2026-11-11.

## Changed paths

- `docs/implementation/slices/outbox-mqtt-integration/ARCHITECTURE_HANDOFF.md`

The production and test changes were reviewed but not edited by this role.

## Requirement mapping

- `ADR-003 Protocol integration, post-ADR follow-up`: `src/app/server.zig:20-74` composes the application-owned `Broker`, `Publisher`, and `Relay`, starts the relay before the listener loop, and defers `relay.deinit()` before the function returns. `src/app/outbox/relay.zig:249-270` joins the worker before closing relay handles, while `src/main.zig:20-25` defers `App.deinit()` outside `server.run`, so the database outlives the relay. The relay's existing claim/publish/fenced-ack state machine remains unchanged and publishes outside SQLite transactions. Evidence: the committed-event integration test in `src/app/outbox/outbox_test.zig:107-154`, retry/recovery test at `:156-218`, invalid-destination test at `:220-272`, existing adapter/relay tests, focused host test, and full host CI all passed.
- Destination validation: `src/app/outbox/mqtt.zig:23-26` validates the event topic before invoking the factory; the relay-level test verifies an invalid destination is dead-lettered with zero stream writes. Existing MQTT invalid-topic tests also remain in scope. Evidence: focused host test passed.
- QoS acknowledgement ordering: `src/app/outbox/mqtt.zig:31-61` requires a valid CONNACK, writes MQTT 3.1.1 QoS 1, and returns acknowledged only after the exact PUBACK for packet identifier 1. The integration test then observes the relay's delivered state and acknowledgement metric; the existing fragmented/mismatched/truncated protocol tests cover partial I/O and rejection. Evidence: focused host test and full host CI passed.
- Retry identity: `src/app/outbox/relay.zig:287-322` continues to condition transitions on `event_id` and `lease_token`; `src/app/outbox/outbox_test.zig:156-218` verifies two attempts preserve the event id and binary payload, with one retryable failure followed by delivery. Evidence: focused host test and full host CI passed.
- Application connector/configuration boundary: `src/app/outbox/mqtt.zig:69-118` keeps blocking DNS/connect/read/write in a relay-worker-owned `std.Io.Threaded` backend and closes the stream/backend/state on every returned stream lifecycle. `src/app/config.zig:8-14,28-31,169-174,201-204` separates outbound broker host/port from the inbound MQTT listener and owns the configured host. The configuration test verifies independent values and defaults. Evidence: focused host test and full host CI passed.

## Commands and results

- `sed`/`rg` inspection of `AGENTS.md`, `.agents/skills/dokku/SKILL.md`, `docs/README.md`, `docs/memory/README.md`, the slice plan, all earlier slice handoffs, ADR-003, the changed files, relay, transport, repository, application lifecycle, and Makefile — passed; the actual tree and claims were checked.
- `git diff 9debb21158d849c85a7db053238e08794a8fbc25 -- ...` — passed; the complete slice change is limited to `src/app/config.zig`, `src/app/outbox/mqtt.zig`, `src/app/outbox/outbox_test.zig`, `src/app/server.zig`, and slice documentation.
- `git diff --check 9debb21158d849c85a7db053238e08794a8fbc25` — passed with no output.
- `make tagline-host-test TAGLINE_TEST_FILTER='outbox MQTT|MQTT relay|MQTT integration|outbox retry|outbox delivery'` — passed (exit 0).
- `make tagline-host-ci` — passed (exit 0; formatting, host tests, and executable build completed without output/errors).
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` — passed: `{"errors":0,"issues":[],"ok":true,"warnings":0`.

## Findings

No blocking or follow-up findings.

## Limitations

- The evidence uses the deterministic injected stream, as required by the slice; it does not exercise an external broker, TLS, authentication, or a live network deployment.
- The architecture review did not add a full `server.run` integration test because doing so would require a broker/listener orchestration beyond the deterministic acceptance boundary. The shutdown ordering is directly observable in the defer nesting and is covered by the relay lifecycle tests.

## Next handoff

The slice owner may review and merge the completed slice. No coding correction is required from this architecture pass.
