RESULT: pass

## Session

Planning role, pass 1 of 10, Codex (model not exposed), 2026-11-13.

## Changed paths

- `docs/implementation/slices/z1-transactional-outbox/slice.md`
- `docs/implementation/slices/z1-transactional-outbox/PLANNING_HANDOFF.md`

No source code, tests, or unrelated documentation was changed.

## Requirement mapping

- **ADR-0004 §Z1; ADR-0003 atomicity/public boundary**: The plan assigns the
  same-connection state-plus-outbox transaction to
  `src/app/repository/transaction.zig`, the KV/outbox repositories, the
  migration, and transaction tests. Acceptance is a committed pair of rows,
  no pair after rollback or injected commit failure, and stable copied binary
  event identity/payload after reopen.
- **ADR-0003 relay flow; LUA-OUTBOX**: The plan assigns bounded claims,
  post-commit transport, lease expiry, token fencing and conditional delivery
  to `src/app/repository/impl/outbox_repository.zig` and
  `src/app/outbox/relay.zig`, with repository and relay tests. Acceptance is a
  bounded deterministic claim, no transport callback during the write
  transaction, and only the matching event/token transition to delivered.
- **ADR-0003 retry/dead-letter/retention; LUA-OUTBOX**: The plan assigns
  retry scheduling, bounded backoff, permanent/exhausted dead-lettering,
  delivered retention and explicit dead replay to the existing repository and
  relay modules. Acceptance covers fenced transitions, overflow-safe delay,
  bounded cleanup/replay, and preservation of event identity and payload.
- **ADR-0004 invariants 3/4; FIX-TENANTS**: Inspection found that the current
  Zig outbox schema and `EnqueueInput`/`Event` model do not yet carry the
  required Lua-compatible `tenant_id`, while the Lua schema requires it and
  the Lua repository validates it. The plan therefore makes tenant identity a
  required schema/API/claim field and adds two-tenant collision and mismatch
  tests. Acceptance is that tenant-mismatched acknowledgements, retries,
  replay, and updates cannot affect another tenant's event.
- **FIX-DURABLE**: The plan assigns migration, application restart, repository
  and relay tests to verify all durable states, identity and payload bytes over
  close/reopen and expired-lease recovery. Acceptance distinguishes recoverable
  processing rows from terminal delivered/dead rows.

## Commands and results

- `sed -n '1,240p' AGENTS.md`: passed; read the repository implementation,
  ownership, layering, and verification guidance.
- `sed -n '1,240p' /Users/viktornareiko/Code/side/tagline/.agents/skills/slicer/SKILL.md`:
  passed; read the planning role and handoff contract.
- `sed -n '1,240p' /Users/viktornareiko/Code/side/tagline/.agents/skills/dokku/SKILL.md`:
  passed; read the docs index/search/check workflow.
- `sed -n '1,220p' docs/README.md` and `sed -n '1,220p'
  docs/memory/README.md`: passed; memory index currently contains no notes.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search 'ADR-0004 ADR-0003 LUA-OUTBOX FIX-DURABLE FIX-TENANTS transactional outbox'`:
  passed; located ADRs, the adoption plan, Lua references, and prior outbox
  slice evidence.
- `git branch --show-current; git status --short; git worktree list`: passed;
  branch is `feat/z1-runtime-storage-contracts`, with pre-existing dirty
  changes from the sibling runtime/storage slice and this new slice directory.
  No branch/worktree mutation was performed.
- `sed -n '1,260p' docs/adr/0003-transactional-outbox.md`: passed; confirmed
  same SQLite transaction, stable `event_id`, at-least-once delivery, lease
  fencing, no network I/O in write transactions, bounded batches, retry/dead
  and retention policy requirements.
- `sed -n '1,180p' docs/adr/0004-pigeon-lns-zig-rewrite.md` and targeted reads of
  `pigeon-lns-zig-rewrite/ADR-001-zig.md`: passed; confirmed Z1 storage/outbox
  scope, tenant invariant, durable restart invariant, and the explicit
  requirement to preserve event identity.
- `sed -n '1128,1195p' pigeon-lns-lua/SPEC.md` and targeted reads of §§5.6,
  12.3, 12.4, and 16.3: passed; confirmed atomic session/outbox commit,
  publish-after-commit, stable IDs, bounded retries/dead-letter behavior, and
  tenant-scoped actor/data contracts.
- `sed -n '1,280p' pigeon-lns-lua/apps/repository/outbox_repository.lua`,
  `sed -n '1,220p' pigeon-lns-lua/apps/connector/outbox_worker.lua`, and the
  Lua migration/tests: passed; confirmed required `tenant_id`, insert/claim/
  complete/fail/recover transitions, and executable integration expectations.
- `rg --files src kvstore | rg 'outbox|transaction|migration|repository|app.zig|db'`
  and targeted source/test reads: passed; confirmed the Zig foundation already
  contains migration, same-connection transaction, repository, relay,
  transport, retry, retention and restart modules, but its outbox schema/API
  currently omits tenant identity.

## Findings

- This is one reviewable persistence/relay boundary rather than three
  independent slices: atomic enqueue, claim/fencing, and retry/dead/retention
  all share stable event identity and lease predicates.
- Existing prior outbox commits provide useful implementation context, but they
  are not acceptance evidence for this Pigeon slice. The coding/testing roles
  must re-check behavior against the tenant-bearing Lua contract.
- The key gap found in the actual tree is tenant propagation: current
  `src/app/migrations.zig`, `EnqueueInput`, `Event`, and relay SQL do not show a
  required `tenant_id`, whereas Lua `outbox_events.tenant_id` is `NOT NULL` and
  the Lua repository rejects missing tenant identity.
- Existing repository code already uses bounded constants and injected clock/
  jitter seams; the plan asks the coding role to retain or document those
  choices, not invent unbounded operational behavior.
- No additional guide, reference page, or ADR is required up front because
  ADR-0003 and the existing outbox implementation slices own the contract. If
  the tenant-bearing public API is not clear from source/ADR after coding, the
  coding role should update the appropriate reference and run `dokku nav`.

## Limitations

- The Lua project is a sibling source tree inside this workspace, not a Zig
  dependency. Lua tests/specs were inspected as authoritative references but
  were not run in this planning session.
- The current worktree contains unrelated pre-existing modifications from
  `z1-runtime-storage-contracts`; they were preserved and not used as evidence
  of this slice's implementation.
- No host tests, full CI, or docs check were run before writing the plan; those
  are acceptance gates for the coding/testing/review workflow.
- Host restart tests cannot establish physical power-loss durability or target
  radio timing; this slice should make no such claim.

## Next handoff

The coding role should first reconcile the existing outbox schema/API with the
required tenant-bearing Lua contract, then implement only the minimum changes
needed across migration, same-connection transaction enqueue, repository,
relay, and focused tests. It must preserve lib/application layering, keep all
transport calls after committed claims, use explicit cleanup on allocation and
SQLite failures, and document exact bounds/clock/token/retry/retention choices.
The testing role should independently exercise atomicity, tenant isolation,
claim/lease fencing, retry/dead transitions, retention/replay, transport
ordering, and close/reopen recovery before running `make tagline-host-ci` and
the dokku check.
