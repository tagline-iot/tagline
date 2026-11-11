RESULT: pass

## Session

Planning role, pass 1 of 10, Codex (model not exposed), 2026-11-11.

## Changed paths

- `docs/implementation/slices/outbox-fault-tests/slice.md`
- `docs/implementation/slices/outbox-fault-tests/PLANNING_HANDOFF.md`

No production code or tests were edited.

## Requirement mapping

- `ADR-003 Fault tests, slice 8`: The plan maps the requirement to the ADR
  Decision and implementation queue. It assigns durable/reopen assertions to
  repository tests, claim/publish/update ordering and crash seams to relay
  tests, and duplicate observation to an idempotency-aware transport double.
  The acceptance evidence is the focused fault/restart/stale/duplicate filter,
  full host CI, and dokku check. Planned cases cover before and after commit,
  before publish, after transport acknowledgement/before delivered update,
  stale workers, stable identity, unchanged payload, and safe duplicates.

## Commands and results

- `sed -n '1,260p' AGENTS.md`: passed; layering, transaction/resource
  ownership, verification, and role restrictions were read.
- `sed -n '1,260p' .agents/skills/dokku/SKILL.md; sed -n '1,320p' .agents/skills/slicer/SKILL.md`:
  passed; docs, slice sizing, planning scope, and handoff rules were read.
- `sed -n '1,240p' docs/README.md; sed -n '1,240p' docs/memory/README.md`:
  passed; documentation routing was read and the memory index is empty.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search 'outbox fault crash restart duplicate idempot'`: passed as a search command; it returned no section containing all terms, so the ADR and queue were read directly.
- `sed -n '1,320p' docs/adr/0003-transactional-outbox.md; sed -n '1,240p' docs/implementation/SLICES.md`: passed; confirmed at-least-once delivery, stable IDs, fencing, publish-outside-transaction ordering, and slice-8 scope.
- `git status --short --branch; git log --oneline --decorate -14`: passed; observed `feat/outbox-fault-tests` at `0531f4f` with only the requested slice directory and predecessor commits through the QuickJS bridge.
- `rg --files src | rg 'outbox|test_root|migrations|app\\.zig|transport|relay'` and the corresponding outbox/fault search: passed; located the current repository, relay, transport, application, focused tests, and host commands.
- Read `src/app/repository/impl/outbox_repository.zig`, its focused tests, `src/app/outbox/relay.zig`, `relay_test.zig`, `transport.zig`, `mock.zig`, `app.zig`, `test_root.zig`, and `Makefile`: passed; verified claim/recovery/fenced updates, synchronous publishing, worker lifecycle, retry/dead policy, test registration, and cleanup conventions.
- `rg -n -i 'fault|inject|commit|rollback|openWith' kvstore/src src/lib src/app`: passed; found an existing commit fault-hook pattern in standalone kvstore but no equivalent application relay seam.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`: passed; returned `{"errors":0,"issues":[],"ok":true,"warnings":0}` after the plan and handoff edits.
- `/Users/viktornareiko/Code/side/slicer/target/release/slicer check docs/implementation/slices/outbox-fault-tests/PLANNING_HANDOFF.md`: passed; returned `RESULT pass`.

## Findings

- The relay already enforces recover -> claim -> publish outside transaction ->
  conditional update using `event_id` and `lease_token`.
- Existing tests cover ordinary restart/recovery, stale acknowledgements,
  retry/dead transitions, transport results, and lifecycle cleanup, but do not
  inject the requested interruption points or prove duplicate idempotency over
  restart.
- The standalone `kvstore` package already exposes and tests a deterministic
  commit fault hook plus same-connection KV/outbox transactions. The coding
  role should reuse that seam for before/after-commit evidence and avoid
  duplicating transaction semantics in the application layer.
- Claimed `Event` values are owned, and the mock transport deep-copies fields;
  the new test double can extend this with publication history keyed by ID.
- All requested cases share one fencing/idempotency invariant and fit one
  reviewable slice. No split is proposed.
- No new guide/reference/ADR is required because ADR-003 is authoritative and
  the fault seam should remain test-local unless coding exposes it.

## Limitations

- Planning did not implement or run Zig tests, host CI, or the docs gate.
- The exact relay hook representation is left to coding; before-commit coverage
  should consume the existing public kvstore hook unless it cannot express the
  required observation.
- Deterministic close/reopen simulation proves durable state-machine behavior,
  not actual OS power loss or external broker behavior. No UI paths apply.

## Next handoff

The coding role should implement only the minimal deterministic fault seam and
focused tests. Reuse the existing kvstore commit hook, preserve stable IDs,
compare payloads, model all interruption points by controlled stop/reopen,
reject stale lease updates, prove safe duplicates, and keep normal behavior
unchanged when hooks are absent. Run `cd kvstore && zig build test`, the
focused host filter, `make tagline-host-ci`, `dokku check --format json`, and
`git diff --check`, then record exact hook choices and observed output.
