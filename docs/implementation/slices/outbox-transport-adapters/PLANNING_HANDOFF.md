RESULT: pass

## Session

Planning role, pass 1 of 10, Codex (model not exposed), 2026-11-11.

## Changed paths

- `docs/implementation/slices/outbox-transport-adapters/slice.md`
- `docs/implementation/slices/outbox-transport-adapters/PLANNING_HANDOFF.md`

No production code, tests, or unrelated documentation were edited.

## Requirement mapping

- `ADR-003 Relay flow, slice 4`: The plan maps the requirement to the ADR
  relay/storage model and implementation queue. It assigns the application
  transport contract, mock, MQTT adapter, HTTP adapter, and focused tests to
  `src/app`, while keeping claims and fenced database acknowledgement in
  `src/app/repository/impl/outbox_repository.zig`. The observable acceptance
  gate requires protocol-level acknowledgement, explicit retryable versus
  permanent failures, stable event identity propagation, and cleanup on all
  paths, verified by focused host tests, full host CI, and the dokku check.

## Commands and results

- `sed -n '1,240p' AGENTS.md`: passed; repository layering, ownership,
  lifecycle, verification, and implementation-slice role rules were read.
- `sed -n '1,260p' .agents/skills/dokku/SKILL.md`: passed; documentation
  search, source-of-truth, and docs-gate rules were read.
- `sed -n '1,220p' docs/README.md; sed -n '1,220p'
  docs/memory/README.md`: passed; the documentation indexes were read and the
  memory index contained no notes.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search 'ADR-003 transport outbox MQTT HTTP acknowledgement slice 4'`: passed; it located the ADR-003 implementation queue entry.
- Read `docs/adr/0003-transactional-outbox.md` and
  `docs/implementation/SLICES.md`: passed; confirmed stable event identity,
  publish-outside-transaction, conditional fenced acknowledgement, and the
  slice dependency order.
- Read the current slice plan and all files present in
  `docs/implementation/slices/outbox-transport-adapters/`: passed; no earlier
  handoff existed and the plan was the initial scaffold.
- Read the predecessor outbox slice plans/handoffs for schema, transaction,
  and relay claims: passed; verified the current `Event`/`Batch` ownership,
  lease-token, and `acknowledgeDelivered` boundary rather than relying on
  historical claims.
- `rg -n -i 'outbox|event_id|lease_token|transport|mqtt|http|publish|acknow' src build.zig Makefile ...`: passed; found no outbound publisher or
  transport contract, only inbound MQTT/TCP and HTTP server code plus the
  application outbox repository.
- Read `src/app/repository/impl/outbox_repository.zig`, its focused tests,
  `src/lib/db.zig`, `src/lib/db/sqlite/storage.zig`, `src/lib/tcp/tcp.zig`,
  `src/lib/http/transport.zig`, `src/test_root.zig`, `build.zig`, and
  `Makefile`: passed; verified the claimed event fields are independently
  owned, the DB transaction API is application-facing, and current network
  code is inbound-only.
- `git branch --show-current; git status --short; git log --oneline --decorate -14`: passed; observed `feat/outbox-transport-adapters` at the relay-claims commit with only the untracked slice directory.

## Findings

- The current application has no outbound transport abstraction. The existing
  `src/lib/tcp` and `src/lib/http/transport` modules implement inbound
  listeners, so the plan keeps event/destination policy in `src/app` and does
  not assume those APIs can publish.
- The predecessor repository returns copied `event_id`, destination,
  event-type, aggregate-id, payload, attempt, and lease fields, and exposes
  conditional `acknowledgeDelivered(event_id, lease_token, timestamp)`. The
  transport contract must consume those values without owning or mutating the
  database lifecycle.
- ADR-003 requires at-least-once delivery and says publication occurs outside
  the SQLite write transaction, but it does not define the exact MQTT wire
  version/QoS, HTTP request shape, or error taxonomy. The plan makes those
  choices explicit coding obligations and requires them to be documented and
  tested rather than silently inferred.
- MQTT and HTTP adapters can be tested locally through an injected I/O seam or
  loopback fixture. External brokers and services are excluded because they
  would make the focused gate nondeterministic.
- This is one reviewable slice: the result contract and both adapters must be
  tested together because later relay code depends on their shared meaning of
  acknowledgement and failure. No split is proposed.

## Limitations

- Planning did not implement adapters or run Zig tests, host CI, or the docs
  gate. The coding/testing roles must report observed output for every gate.
- Concrete public type names, MQTT wire version/QoS, destination mapping,
  identity metadata encoding, timeout values, and HTTP status taxonomy remain
  implementation choices constrained by the plan and ADR. If the owner wants
  a different wire contract, it must be decided before coding changes the
  planned mapping.
- No separate ADR or guide is required: ADR-003 remains the authoritative
  decision source. If the adapter contract becomes a reusable public API,
  coding should add the appropriate reference documentation and run `dokku
  nav`; otherwise source comments plus this slice plan are sufficient.
- No UI paths are in scope, so `cd ui && npm test` does not apply.

## Next handoff

The coding role should implement only the planned application transport
contract, mock, MQTT adapter, HTTP adapter, and focused local tests. It must
choose and document deterministic wire mappings, return success only after a
real protocol acknowledgement, distinguish retryable/permanent failures,
avoid any SQLite/database acknowledgement or retry policy, preserve borrowed
event ownership rules, and clean up every network/buffer resource on success
and failure. It should register tests, run the focused filter, `make
tagline-host-ci`, `dokku check --format json`, and `git diff --check`, then
record exact API/protocol choices and evidence in the coding handoff.
