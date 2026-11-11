RESULT: pass

## Session

Planning role, pass 1 of 10, Codex (model not exposed), 2026-11-11.

## Changed paths

- `docs/implementation/slices/outbox-retries-operations/slice.md`
- `docs/implementation/slices/outbox-retries-operations/PLANNING_HANDOFF.md`

No production code, tests, or unrelated documentation were edited.

## Requirement mapping

- `ADR-003 Relay flow,slice 6`: The plan maps the requirement to the ADR
  storage model and implementation queue. It assigns durable retry/dead,
  replay, retention, and queue-limit transitions to
  `src/app/repository/impl/outbox_repository.zig`; scheduling, jitter,
  transport-result policy, and in-process delivery metrics to
  `src/app/outbox/relay.zig`; and deterministic SQLite/relay behavior to the
  existing focused test modules. The acceptance gate requires fenced updates,
  bounded exponential backoff with jitter, non-claimable dead rows until
  replay, cutoff-correct retention, atomic backpressure, and race-safe metric
  snapshots.

## Commands and results

- `sed -n '1,260p' AGENTS.md`: passed; repository layering, database ownership,
  lifecycle, verification, and slice-role rules were read.
- `sed -n '1,260p' .agents/skills/dokku/SKILL.md; sed -n '1,320p' .agents/skills/slicer/SKILL.md`:
  passed; documentation source-of-truth, docs gate, slice sizing, scope, and
  handoff rules were read.
- `sed -n '1,220p' docs/README.md; sed -n '1,220p' docs/memory/README.md`:
  passed; both documentation indexes were read and the memory index is empty.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search 'retry'`,
  `/Users/viktornareiko/Code/side/dokku/target/release/dokku search 'dead-letter'`,
  and `/Users/viktornareiko/Code/side/dokku/target/release/dokku search 'outbox'`:
  passed; searches located ADR-003 and the slice-6 queue entry. ADR-003 and
  `docs/implementation/SLICES.md` were then read directly.
- `sed -n '1,240p' docs/implementation/slices/outbox-retries-operations/slice.md`:
  passed; the scaffold and requirement reference were inspected.
- `rg --files src kvstore; rg -n -i 'outbox|relay|claim|lease|delivery|transport|metric|backpressure|retention|replay' src kvstore`:
  passed; current outbox ownership, relay lifecycle, transport result contract,
  tests, and the absence of existing operational APIs were traced.
- Read `src/app/repository/impl/outbox_repository.zig`, its tests,
  `src/app/outbox/relay.zig`, `relay_test.zig`, `transport.zig`,
  `src/app/migrations.zig`, `src/app.zig`, `src/test_root.zig`, `Makefile`,
  and predecessor outbox planning/coding/architecture handoffs: passed; the
  current schema already contains state, attempts, availability, delivery,
  lease, and diagnostic-error fields, and the relay currently ignores
  retryable/permanent outcomes until lease recovery.
- `git status --short; git branch --show-current; git log --oneline -8`:
  passed; observed `feat/outbox-retries-operations` with only the requested
  untracked slice directory and predecessor commit `b8d3a6a` at the tip.

## Findings

- The existing `PublishResult` already distinguishes `acknowledged`,
  `retryable`, and `permanent`, so this slice should implement policy around
  that boundary rather than modify transport adapters.
- `outbox` already persists all fields needed for retry/dead/retention policy;
  the current migration is version 3 and should not be changed speculatively.
- `claimReady` increments attempts when a lease is acquired, while
  `Relay.scan` currently acknowledges only success and otherwise leaves the
  row to lease expiry. The coding role must make retry/dead updates conditional
  on the same event/token and preserve attempt-based behavior across restart.
- Retention, replay, and backpressure are not present in the current tree and
  require explicit bounded APIs and tests. ADR-003 does not prescribe exact
  constants or metric names, so those choices must be deterministic, bounded,
  and recorded by coding without creating an owner-only blocker.
- This is one reviewable slice: all requested behaviors share the leased
  publish-result state machine and cannot be validated independently without
  risking inconsistent attempt, fencing, and metric accounting. No split is
  proposed.

## Limitations

- Planning did not implement or run Zig tests, host CI, or the docs gate. The
  coding, testing, and architecture roles must report observed output for each
  applicable gate.
- Exact backoff base/cap, jitter distribution, maximum attempts, retention
  cutoff policy, replay batch semantics, queue limit, and metric names remain
  implementation choices constrained by ADR-003 and the plan. If coding finds
  that durable schema changes are unavoidable, they must be isolated in
  `src/app/migrations.zig` and called out for review.
- No new guide/reference/ADR is required at planning time because ADR-003 is
  authoritative and the operational API is not yet exposed through routes or
  a separate operator process.
- No UI paths are in scope, so the `cd ui && npm test` gate does not apply.

## Next handoff

The coding role should implement only the planned repository transitions,
bounded retry/jitter policy, retention/replay/backpressure operations, relay
metrics, and focused tests. It must preserve stable event identity, perform
all updates with `event_id` plus `lease_token` fencing, keep SQLite and
transport work off libuv callbacks, make restart/overflow/cleanup behavior
explicit, choose and record deterministic operational defaults, and run the
focused filter, `make tagline-host-ci`, `dokku check --format json`, and
`git diff --check`.
