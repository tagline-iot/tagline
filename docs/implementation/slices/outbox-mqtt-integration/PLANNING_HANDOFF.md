RESULT: pass

## Session

Planning role, pass 1 of 10, Codex (model not exposed), 2026-11-11.

## Changed paths

- `docs/implementation/slices/outbox-mqtt-integration/slice.md`
- `docs/implementation/slices/outbox-mqtt-integration/PLANNING_HANDOFF.md`

No production code, tests, or unrelated documentation were edited.

## Requirement mapping

- `ADR-003 Protocol integration, post-ADR follow-up`: The plan maps the
  requirement to ADR-003's at-least-once and claim/publish/fenced-ack rules,
  the existing MQTT adapter's destination validation and QoS-1 PUBACK contract,
  and the application composition root. It assigns lifecycle wiring to
  `src/app/server.zig`, relay ordering to `src/app/outbox/relay.zig`, wire and
  destination behavior to `src/app/outbox/mqtt.zig`, and database lifetime to
  `src/app.zig`. The acceptance evidence is an end-to-end deterministic test
  proving `pending -> processing -> MQTT PUBACK -> delivered`, plus rejection,
  retry identity, lease recovery, and shutdown/resource cases.

## Commands and results

- `sed -n '1,280p' .agents/skills/dokku/SKILL.md; sed -n '1,280p' AGENTS.md`:
  passed; repository layering, ownership, lifecycle, slice-role, and
  documentation rules were read.
- `sed -n '1,240p' docs/README.md; sed -n '1,240p' docs/memory/README.md`:
  passed; both documentation indexes were read and the memory index contained
  no notes.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search
  'ADR-003 outbox MQTT mqtt relay acknowledgement retry destination'` and
  follow-up searches for `post-ADR`, `destination validation`, `QoS`, and
  `integration coverage`: passed; no separate post-ADR document was found,
  so ADR-003 and the objective remain the authoritative sources.
- `git status --short --branch; git worktree list; git log --oneline --decorate
  -20`: passed; observed `feat/outbox-mqtt-integration` at the load-test
  commit, with only the requested untracked slice directory.
- Read the current slice scaffold, ADR-003, implementation queue, relevant
  predecessor slice plans/handoffs, `src/app/server.zig`, `src/app.zig`,
  `src/app/config.zig`, `src/app/mqtt/handler.zig`, the outbox MQTT adapter,
  relay, transport, repository, tests, `src/test_root.zig`, and `Makefile`:
  passed; verified that the server currently owns only inbound MQTT, the
  publisher has an injected stream factory, and the relay already owns worker
  claim/publish/conditional-ack ordering.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format
  json`: passed with `{"errors":0,"issues":[],"ok":true,"warnings":0`.
- `git diff --check`: passed with no output.

## Findings

- The existing application MQTT path is an inbound TCP listener and a
  placeholder handler. It is not an outbound broker connector and must not be
  reused as if it were one.
- `src/app/outbox/mqtt.zig` already validates topics before opening a stream,
  publishes MQTT 3.1.1 QoS 1, waits for CONNACK and the exact PUBACK, and maps
  failures to the transport result. The integration work should preserve that
  contract rather than duplicate protocol logic.
- `src/app/outbox/relay.zig` already claims with leases, publishes outside the
  SQLite transaction, and conditionally updates with `event_id` plus
  `lease_token`; the new test must prove the adapter result reaches this
  existing state machine.
- The slice is one reviewable boundary. Composition lifecycle, the concrete
  MQTT stream/factory seam, and the end-to-end PUBACK-to-delivered assertion
  are inseparable for the requested guarantee, so no split is proposed.

## Limitations

- Planning did not implement code or run Zig tests/host CI. The coding and
  testing roles must report observed focused and full-host results.
- There is currently no outbound broker endpoint, host/port setting, or
  production stream connector in the application. The plan leaves the
  smallest safe seam to coding, but requires an owner decision if production
  integration would introduce a new deployment/authentication contract beyond
  the stated objective.
- The exact mapping of broker configuration and any new operator-facing
  setting is not prescribed by ADR-003. If coding exposes one, it must document
  it and run `dokku nav` as appropriate; otherwise ADR-003 and this plan remain
  sufficient documentation.
- The UI test gate does not apply because no `ui/` paths are in scope.

## Next handoff

The coding role should implement only the planned application integration and
focused tests. It must keep MQTT I/O outside SQLite write transactions, use the
existing destination/topic validation and exact QoS-1 PUBACK ordering, preserve
`event_id` and payload across retry/recovery, stop/join the relay before
`App.deinit`, and avoid changing inbound MQTT semantics. If a concrete broker
configuration or connector is required and cannot be derived safely from the
current application contract, ask the owner before expanding scope. Record
exact changed paths, protocol/config choices, focused test output, full host CI,
and the dokku check in the coding handoff.
