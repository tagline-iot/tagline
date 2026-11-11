RESULT: pass

## Session

Planning role, pass 1 of 10, Codex (model not exposed), 2026-11-11.

## Changed paths

- `docs/implementation/slices/outbox-relay-claims/slice.md`
- `docs/implementation/slices/outbox-relay-claims/PLANNING_HANDOFF.md`

No production code, tests, or unrelated documentation were edited.

## Requirement mapping

- `ADR-003 Relay flow, slice 3 — bounded ready-batch claims`: mapped to the
  ADR Storage model/Relay flow text and `docs/implementation/SLICES.md`; the
  owning module is a new application outbox repository using the existing
  migration schema and transaction boundary. The plan requires deterministic
  bounded selection, copied returned events, and concurrent disjoint claims.
- `ADR-003 Relay flow, slice 3 — unique lease/fencing tokens`: mapped to the
  ADR lease/token requirement and existing `lease_expires_at_ms`/
  `lease_token` columns. The plan requires fresh per-claim tokens, persistence,
  returned tokens, and stale-token rejection across lease generations.
- `ADR-003 Relay flow, slice 3 — conditional delivery acknowledgements`:
  mapped to the ADR requirement to condition on `event_id` and `lease_token`.
  The planned repository transition marks only the active matching lease
  delivered and is tested for wrong, stale, duplicate, and unknown inputs.
- `ADR-003 Relay flow, slice 3 — expired-lease recovery`: mapped to the ADR
  recovery step, with retry/dead-letter behavior explicitly excluded. The plan
  requires inclusive expiry recovery, exact counts, cleared lease fields, and
  reclaim with a new fencing token.

## Commands and results

- `sed -n '1,280p' AGENTS.md`: passed; repository layering, DB transaction,
  cleanup, verification, and role-scope rules were read.
- `sed -n '1,260p' /Users/viktornareiko/Code/side/tagline/.agents/skills/dokku/SKILL.md`:
  passed; documentation indexes/search and final check requirements were read.
- `sed -n '1,220p' docs/README.md; sed -n '1,220p' docs/memory/README.md`:
  passed; documentation routing was read and the memory index is empty.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search 'ADR-003 relay outbox lease claim acknowledge expired'`:
  passed; it located the ADR-003 implementation queue entry. The ADR and
  queue were then read directly.
- `sed -n '1,320p' docs/adr/0003-transactional-outbox.md; sed -n '1,220p' docs/implementation/SLICES.md`:
  passed; confirmed the authoritative relay flow, short transactions, no
  network I/O during writes, bounded batches, and slice ordering.
- `rg -n -i 'outbox|enqueue|event_id|lease_token|processing|delivered' src`:
  passed; current application code contains only the migrated schema and
  restart fixtures, with no relay implementation.
- Source inspection of `src/app/migrations.zig`, `src/app.zig`,
  `src/lib/db.zig`, `src/lib/db/sqlite/storage.zig`, `src/lib/db/memory.zig`,
  repository implementations, `src/test_root.zig`, `Makefile`, and `build.zig`:
  passed; verified the existing schema, `BEGIN IMMEDIATE` transaction API,
  locking conventions, statement ownership, binary-column gap, test wiring,
  and host test commands.
- `git status --short --branch; git log -8 --oneline`: passed; observed
  `feat/outbox-relay-claims`, the pre-existing untracked slice directory, and
  the predecessor schema/transaction commits. No unrelated worktree edits
  were made.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`:
  not run during planning; coding/review must run it after the plan changes.

## Findings

- The current `src` application has no outbox claim repository. The prior
  `outbox-transaction-api` commit implements a separate `kvstore/` package and
  is not a callable API for this application database; the plan therefore
  does not assume it solves relay claims.
- `src/app/migrations.zig` already provides the required state, timestamps,
  lease columns, ready index, and expired-lease index. No schema migration is
  planned.
- `src/lib/db.zig` currently exposes text/integer reads but no BLOB read. A
  claim must return the binary payload, so the plan allows a minimal generic
  blob accessor while preserving the rule that application code does not
  import SQLite C storage internals.
- Existing `Db.beginTransaction()` holds the database lock until commit or
  rollback and starts `BEGIN IMMEDIATE`, which is the correct short claim
  transaction boundary. Network publishing remains outside the repository.
- Claims, recovery, and acknowledgements form one fencing invariant and are
  small enough for one pass. Transport adapters, retry policy, and wakeups are
  independent queue slices; no split is proposed.

## Limitations

- No implementation or focused test was run in this planning session. The
  exact public method names, token encoding, batch ceiling, and lease policy
  remain coding choices constrained by the plan and must be reported with
  observed test evidence.
- The current schema has no unique index on `lease_token`; the plan does not
  expand scope into another migration, but requires fresh tokens and
  event-plus-token conditional updates to provide fencing.
- The UI gate does not apply because no `ui/` path is in scope.
- No additional docs page is required unless the coding role introduces a
  reusable public contract that cannot be documented in source; ADR-003 remains
  authoritative.

## Next handoff

The coding role should implement only the planned application outbox
repository, minimal DB blob-reading support if needed, and focused tests. It
must use `beginTransaction()` for claim/recovery/ack writes, keep all network
work outside SQLite transactions, copy all returned fields before statement
cleanup, validate bounded inputs, generate and expose fresh fencing tokens,
and cover concurrency, stale acknowledgements, inclusive expiry recovery,
rollback, restart, and cleanup. It must run the focused host tests,
`make tagline-host-ci`, formatting/diff checks, and the dokku docs check, then
record exact API/policy choices and evidence in the coding handoff.
