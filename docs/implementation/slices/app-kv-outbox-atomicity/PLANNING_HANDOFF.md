RESULT: pass

## Session

Planning role, pass 1 of 10, Codex (model not exposed), 2026-11-11.

## Changed paths

- `docs/implementation/slices/app-kv-outbox-atomicity/slice.md`
- `docs/implementation/slices/app-kv-outbox-atomicity/PLANNING_HANDOFF.md`

No production code, tests, or unrelated documentation were edited.

## Requirement mapping

- `ADR-002 application integration`: Mapped to the ADR decision and the
  selected approach 1. The application owns the KV migration and repository
  over `lib/db`; the standalone `kvstore/` package remains untouched. The plan
  requires binary-safe BLOB operations, explicit read ownership, and source
  boundary inspection. The acceptance evidence is the focused app test filter,
  repeated, plus host CI and the docs check.
- `ADR-003 same-connection atomicity`: Mapped to the ADR decision/public
  boundary. The plan requires one `Db.beginTransaction()`/`transaction.db()`
  connection shared by the KV mutation and outbox enqueue, explicit terminal
  ownership, and rollback on operation, constraint, and injected commit
  failures. The acceptance evidence is commit/rollback/failure visibility both
  before and after reopen, including binary values and payloads.
- `user-selected approach 1`: Treated as the scope decision to integrate into
  the existing application database and repository layers, rather than reuse
  or couple to the separate standalone `kvstore` connection. The plan limits
  production changes to application migration/repository code and the minimal
  generic BLOB-binding capability if needed.

## Commands and results

- `sed` of `AGENTS.md`, `.agents/skills/dokku/SKILL.md`, and
  `.agents/skills/slicer/SKILL.md`: passed; repository layering, docs workflow,
  slice sizing, role scope, and handoff contract were read.
- `sed` of `docs/README.md` and `docs/memory/README.md`: passed; docs routing
  was read and the memory index has no notes.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku search 'KV'`,
  `'outbox'`, and `'same connection'`: passed; relevant ADRs, implementation
  queue, and predecessor slice artifacts were located.
- `sed`/`rg` inspection of `docs/adr/0002-sqlite-kvstore.md`,
  `docs/adr/0003-transactional-outbox.md`, `docs/implementation/SLICES.md`,
  the current slice scaffold, predecessor outbox plans/handoffs,
  `src/app/migrations.zig`, `src/app.zig`, `src/lib/db.zig`,
  `src/lib/db/sqlite/storage.zig`, app repositories/outbox tests,
  `src/test_root.zig`, `Makefile`, and the standalone `kvstore/` API: passed;
  current ownership and API seams were checked against claims in the prior
  handoffs.
- `git status --short --branch`: passed; observed
  `feat/app-kv-outbox-atomicity` with only the requested untracked slice
  directory before planning edits.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`:
  passed before plan edits; the plan and handoff still require the coding role
  to run the final docs gate after any implementation documentation changes.
- `make tagline-host-test`/`make tagline-host-ci`: not run; this role plans
  only and made no implementation changes.

## Findings

- The application already has a versioned migration transaction through
  version 3 (`users`, tenants, and outbox), and `App.init` runs it on the same
  `lib/db` connection that application repositories receive. The new KV schema
  should be the next application migration rather than a standalone-package
  migration.
- `src/app/repository/impl/outbox_repository.zig` currently owns relay
  transitions and starts transactions for those operations, but no enqueue
  helper is present. The coding role should add a helper that accepts the
  transaction-backed `*Db` and must not begin a second transaction.
- The public `Db` abstraction exposes `Statement.bindText`/integer methods but
  no BLOB bind method, while the standalone `kvstore` uses raw SQLite binding.
  The planned application path therefore calls for the smallest generic
  `lib/db` BLOB-binding addition, preserving the rule that app code never
  imports SQLite C types or `storage.zig`.
- `Db.beginTransaction()` locks the parent connection and `Transaction.db()`
  presents a transaction-backed `Db`; this is the concrete same-connection
  seam to pass to both repositories. `commitWithFault` supplies a
  deterministic pre-COMMIT failure hook for rollback tests.
- The standalone `kvstore/` package already has a separate transaction API and
  schema, but using it here would violate the selected application integration
  approach and would not prove atomicity with the application outbox. It is
  explicitly excluded.
- No new guide, reference page, architecture page, or ADR is needed for this
  slice: the behavior is local to the existing app repository/migration
  boundary, and ADR-002/ADR-003 remain authoritative. The slice plan records
  the selected approach and its consequences.
- No owner message was received during this session.

## Limitations

- Planning did not run Zig tests, formatting, source inspection after coding,
  or the final docs gate. The coding/testing roles must report observed
  results, including the compiler version and any limitations.
- Exact public type/method names, KV schema name, and whether delete is part of
  the transaction surface remain implementation choices; the coding role must
  keep them minimal and cover them in tests/handoff.
- The slice does not add relay delivery behavior, standalone-package parity,
  QuickJS/async bindings, or cross-database atomicity.
- The UI test gate does not apply because no `ui/` path is in scope.

## Next handoff

The coding role should implement only the plan: add the next application KV
migration, the minimal `lib/db` BLOB bind surface if required, an app-owned KV
repository and transaction wrapper, and an outbox enqueue helper that operates
on the same transaction-backed `Db`. Add/register focused migration, binary,
commit/rollback, reopen, constraint/fault, terminal-ownership, and cleanup
tests. Preserve existing relay/outbox behavior and the application/lib
dependency direction. The testing role should independently verify the
atomicity matrix before and after reopen and repeat the focused test command;
the architecture role should review same-connection proof, ownership, BLOB
binding, and absence of standalone-kvstore/raw-SQLite coupling.
