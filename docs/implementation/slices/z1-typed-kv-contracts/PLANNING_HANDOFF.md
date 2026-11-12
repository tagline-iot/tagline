RESULT: pass

## Session

Planning role, pass 1 of 10, Codex (model not exposed), 2026-11-12,
Europe/Vilnius.

## Changed paths

- `docs/implementation/slices/z1-typed-kv-contracts/slice.md`
- `docs/implementation/slices/z1-typed-kv-contracts/PLANNING_HANDOFF.md`

Only the slice plan and this handoff were changed. No production code, tests,
or unrelated documentation were edited.

## Requirement mapping

- `ADR-0004 KV practices 1-3; ADR-0004 stored value/version format; ADR-0002`:
  The plan requires a typed application codec and envelope with canonical key,
  kind, `kv_format`, payload `schema_version`, per-key `revision`, tenant, and
  timestamp; it requires fail-closed compatibility errors and explicit
  migration. Owning paths are `src/app/repository/impl/kv_repository.zig`,
  `src/app/migrations.zig`, and the `src/lib/db` boundary. Tests cover codec,
  malformed/unsupported data, fresh/upgrade/reopen, and rollback. Acceptance
  is a persisted/reloaded envelope whose incompatible rows cannot become
  ordinary not-found results.
- `ADR-0004 KV practices 2/4; ADR-0004 invariant 3; FIX-TENANTS`:
  The plan requires canonical tenant-containing namespaced keys, normalized
  boundary validation, explicit indexed lookup primitives, SQLite uniqueness,
  atomic index updates, and isolation for colliding identifiers. Sources are
  ADR-001 practices 2/4 and invariant 3 plus Z0 ledger rows `TENANTS-001/002`
  and their listed gaps. Tests cover tenant mismatch, duplicate/stale index,
  and cross-tenant collision; acceptance is that every indexed operation is
  tenant-scoped and atomically consistent.
- `ADR-0004 KV practices 5-6; ADR-0004 invariants 3/4; FIX-DURABLE`:
  The plan requires named transaction primitives, insert-only missing-key
  behavior, expected-revision CAS, exact revision increments, and rollback
  across record/index changes. Sources are ADR-001 practices 5/6, revision
  rules, invariants 3/4, and Z0 `DURABLE-001/002` plus duplicate/injected-
  failure gaps. Tests cover stale CAS, rollback, commit fault, duplicate
  mutation, and reopen; acceptance is conflict-safe durable state with no
  partial mutation.
- `ADR-0004 KV practices 7-9; ADR-0004 invariants 3/4; ADR-0002`:
  The plan requires no sensitive payload/key logging, bounded reads and
  decoded records, explicit storage/resource errors, and allocator/statement/
  transaction cleanup. Sources are ADR-001 practices 7-9, invariants 3/4,
  ADR-0002, `AGENTS.md`, and the existing `Db` implementation. Tests cover
  busy/full or deterministic fault substitutes, allocation cleanup, bounds,
  and committed-state recovery; acceptance is no partial state and no leaked
  ownership after failure/reopen.

## Commands and results

- `sed -n '1,260p' .agents/skills/dokku/SKILL.md`: passed; read required
  documentation routing and docs-gate rules.
- `sed -n '1,320p' .agents/skills/slicer/SKILL.md`: passed; read slice role,
  scope, handoff, and gate conventions.
- `sed -n '1,260p' AGENTS.md`: passed; read layering, `Db` boundary, migration,
  repository, ownership, and verification rules.
- `sed -n '1,220p' docs/README.md; sed -n '1,220p' docs/memory/README.md`:
  passed; docs index and empty memory index were read first.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search 'ADR-0004 ADR-0002 FIX-DURABLE FIX-TENANTS'`:
  returned no all-term match; individual source searches and direct reads were
  then used.
- `git branch --show-current; git status --short`: passed; observed
  `feat/z1-typed-kv-contracts` and only the pre-existing untracked slice
  directory.
- `rg --files src/app src/lib kvstore`: passed; confirmed current KV,
  migration, transaction, Db, and test paths.
- Direct reads of `pigeon-lns-zig-rewrite/ADR-001-zig.md`,
  `docs/adr/0002-sqlite-kvstore.md`, the Z1 ticket, Z0 discovery/ledger,
  current `kv_repository.zig`, `migrations.zig`, `transaction.zig`,
  `repository.zig`, tenant repository, test root, Makefile, and build file:
  passed; the plan records the observed raw KV schema and existing boundaries.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`:
  passed before edits with `{"errors":0,"issues":[],"ok":true,"warnings":0}`.

## Findings

- This slice is appropriately bounded for one coding/testing/review pass: it
  changes the KV envelope/codec, migration, and explicit repository primitives
  plus focused tests, without implementing the actor shell or outbox relay.
  No proposed split is needed.
- Current migration 4 creates only `kv_entries(key BLOB PRIMARY KEY, value
  BLOB) WITHOUT ROWID`; current `kv_repository` exposes raw `put/get/delete`
  and the transaction wrapper exposes raw `put`. The coding role must replace
  or deliberately preserve these call sites behind typed APIs rather than
  widening raw storage access.
- Existing `Db`/`Transaction` APIs provide the intended application boundary;
  application code must not import SQLite C types or `storage.zig` directly.
- Z0 marks tenant collision execution and durable process/restart behavior as
  gaps. This slice can close the repository-level portions with SQLite tests,
  but must not claim complete Pigeon tenant/domain or outbox parity.
- No new docs page is required by the sources inspected: ADR-001 and ADR-0002
  own the contract, and the slice plan is the appropriate progress document.

## Limitations

- The plan leaves canonical escaping, concrete fixture record kind, bounds,
  legacy migration policy, and stale-index repair policy to coding, but makes
  each an explicit decision that must be tested and reported.
- This planning session did not run Zig builds/tests because it is prohibited
  from implementing or validating the production change; focused tests,
  `make tagline-host-ci`, and the docs gate belong to later roles.
- UI tests do not apply because no `ui/` files are in scope.

## Next handoff

The coding role should implement only the plan. It must preserve the
application-over-`Db` layering, add typed codec/envelope errors and migration
steps, make key/index/tenant identity explicit, implement revision/CAS and
transaction variants, and add focused tests for all listed negative, restart,
failure, and resource cases. It should choose and document the concrete
fixture record and bounds, run the focused host test command, repeat it after
corrections, run `make tagline-host-ci`, and run
`/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`.
