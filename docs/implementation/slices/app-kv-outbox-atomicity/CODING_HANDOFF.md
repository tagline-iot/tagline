RESULT: pass

## Session

Coding role, correction pass 3 of 10, Codex (model not exposed), 2026-11-11.

## Changed paths

- `src/app/migrations.zig`
- `src/app/repository/impl/kv_repository.zig`
- `src/app/repository/impl/outbox_repository.zig`
- `src/app/repository/transaction.zig`
- `src/app/repository/transaction_test.zig`
- `src/app/repository/transaction_role_test.zig`
- `src/lib/db.zig`
- `src/lib/db/sqlite/storage.zig`
- `src/test_root.zig`
- `docs/implementation/slices/app-kv-outbox-atomicity/CODING_HANDOFF.md`

This correction pass added durable post-reopen assertions to the duplicate
constraint and injected commit-failure transaction tests, addressing the two
blocking findings in the previous architecture handoff.

The prior scope finding was reviewed. `src/test_root.zig` is retained and
owned by this coding role because registering the new slice tests is required
for the application test composition; no unrelated testing-only change was
kept.

## Requirement mapping

- `ADR-002 application integration`: Added application migration version 4
  for the binary-safe `kv_entries` table, an application-owned KV repository
  with copied allocator-owned reads, and binary/empty key/value CRUD tests.
  Application code uses only `lib/db`; the minimal generic `Statement.bindBlob`
  capability is implemented behind that boundary. Evidence: focused migration
  and repository tests, 119/119 host tests, and the application boundary
  inspection found no `storage.zig`, SQLite C, or standalone `kvstore` imports.
- `ADR-003 same-connection atomicity`: Added caller-owned
  `repository.Transaction`, which starts `Db.beginTransaction()` and passes
  `transaction.db()` to both KV mutation and `outbox_repository.enqueueInTransaction`.
  The outbox helper does not start another transaction and binds binary
  payloads through `lib/db`. Tests cover committed binary and empty payloads,
  explicit rollback, duplicate-event constraint failure, injected commit
  failure, reopen visibility, subsequent use, and terminal mutation/commit
  errors. The duplicate-constraint and injected commit-failure cases now
  destroy and reopen the database before asserting attempted KV and outbox
  writes are absent and prior committed data is preserved. Evidence: the
  focused transaction run passed 5/5 tests; the full suite passed 120/120 on
  rerun.
- `user-selected approach 1`: Integrated the schema and transaction seam into
  the existing application database/migration/repository layers. No files in
  `kvstore/` were changed and no second database or raw SQLite handle was
  introduced. Evidence: source-boundary inspection and full host CI passed.

## Commands and results

- `sed`/`rg` inspection of `AGENTS.md`, the slicer and dokku skills, docs
  indexes, the slice plan, planning handoff, ADR-002, ADR-003, current
  migrations, DB abstraction/backend, outbox repository, test root, and Makefile:
  passed; current tree and requirements were verified before editing.
- `zig fmt src`: passed.
- `env ZIG_LOCAL_CACHE_DIR="$PWD/.zig-local-cache" ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-global-cache" zig build test -Dsrc-dir="$PWD/src" -Doptimize=Debug -Dtest-filter='KV migration|KV repository|KV transaction|outbox' --summary all`:
  passed during focused validation; individual filters were also run because
  this build option selects one matching test name.
- Individual focused filters for `KV migration`, `KV repository`, `KV
  transaction commits`, `KV transaction rollback`, `KV transaction commit
  fault`, and `outbox`: passed; the outbox filter passed 64/64 applicable
  tests after updating the existing rollback fixture for migration version 4.
- `env ZIG_LOCAL_CACHE_DIR="$PWD/.zig-local-cache" ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-global-cache" zig build test -Dsrc-dir="$PWD/src" -Doptimize=Debug --summary all`: passed; `119/119 tests passed`.
- `make tagline-host-ci` (correction pass 2): passed.
- `make tagline-host-ci` (correction pass 3, first run): failed 119/120 on the
  existing nondeterministic `app.outbox.relay_test.test.relay records
  permanent failures and queue backpressure` allocator-failure test.
- `make tagline-host-ci` (correction pass 3, immediate rerun): passed; 120/120
  tests passed.
- `env ZIG_LOCAL_CACHE_DIR="$PWD/.zig-local-cache" ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-global-cache" zig build test -Dsrc-dir="$PWD/src" -Doptimize=Debug -Dtest-filter='KV transaction' --summary all`:
  passed; 5/5 tests passed, including the new post-reopen assertions.
- `make tagline-host-test TAGLINE_TEST_FILTER='KV migration|KV repository|KV transaction|outbox'` (correction pass): passed (exit 0).
- `env ZIG_LOCAL_CACHE_DIR="$PWD/.zig-local-cache" ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-global-cache" zig build test -Dsrc-dir="$PWD/src" -Doptimize=Debug --summary all` (correction pass): passed; `120/120 tests passed`.
- `zig version`: printed `0.16.0`.
- `zig fmt --check build.zig src`: passed with no output.
- `env ZIG_LOCAL_CACHE_DIR="$PWD/.zig-local-cache" ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-global-cache" zig build -Dsrc-dir="$PWD/src" -Doptimize=Debug --summary all`: passed; `10/10 steps succeeded`.
- `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json`:
  passed with `{"errors":0,"issues":[],"ok":true,"warnings":0}`.
- `git diff --check`: passed.
- `rg -n 'storage\\.zig|sqlite3_c|kvstore/' src/app`: passed with no matches.

## Findings

- `lib/db.zig` did not previously re-export the already-existing generic
  `Transaction` type; the application transaction seam required that minimal
  public alias.
- Empty SQLite BLOBs require a non-null pointer with length zero. The generic
  `bindBlob` implementation supplies a local sentinel for empty slices, so
  empty keys, values, and outbox payloads remain BLOBs rather than SQL NULL.
- The existing outbox migration rollback test had to remove version 4 and its
  table before simulating a version-3 schema failure; otherwise the new higher
  migration version correctly skips the intentionally malformed fixture.
- The testing role's only scope finding was its change to `src/test_root.zig`.
  That registration is required by this slice and is now explicitly retained
  under coding-role ownership.
- Previous architecture findings are resolved: both duplicate-constraint and
  injected-commit-failure paths now close/reopen the database and verify the
  failed KV write is absent; the duplicate path also verifies the prior
  committed outbox event remains.

## Limitations

- Validation used the available Zig `0.16.0`; Zig `0.17.0` was not available
  in this checkout and is not claimed as validated.
- The transaction seam intentionally exposes only KV put and outbox enqueue
  for this slice; it does not add nested transactions, asynchronous lifetimes,
  relay behavior, or cross-database atomicity.
- The UI gate does not apply because no `ui/` paths changed.

## Next handoff

The testing role should independently verify the same-connection proof and
rerun the migration, binary/empty BLOB, rollback, duplicate-constraint,
commit-fault, reopen, and terminal-lifecycle cases, with the two previously
missing failure-path reopen assertions included. The architecture role should
confirm those findings are resolved while preserving application/lib
dependency direction, transaction ownership, minimal BLOB binding, and the
absence of standalone-kvstore or raw-SQLite coupling. Focused tests, the
immediate full-CI rerun, formatting, and the docs gate passed in this pass.
