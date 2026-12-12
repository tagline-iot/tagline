# Implementation slice: app-kv-outbox-atomicity

<!-- docs-nav:start -->
[Docs](../../../README.md) · [All contents](../../../CONTENTS.md)

<details>
<summary>On this page</summary>

- [Objective](#objective)
- [Requirement IDs](#requirement-ids)
- [Scope and source of truth](#scope-and-source-of-truth)
- [Scope](#scope)
- [Acceptance gates](#acceptance-gates)
- [State](#state)
- [Handoffs](#handoffs)
- [Failure, restart, and resource cases](#failure-restart-and-resource-cases)
- [Remaining limitations](#remaining-limitations)
- [Slice sizing](#slice-sizing)

</details>
<!-- docs-nav:end -->

## Objective

Add an application-owned KV schema migration and Db-backed repository transaction seam so KV mutations and outbox enqueue commit atomically on the same SQLite connection, with migration, rollback, reopen, and binary-value tests.

## Requirement IDs

ADR-002 application integration,ADR-003 same-connection atomicity,user-selected approach 1

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| ADR-002 application integration | [ADR-002 Decision](../../../adr/0002-sqlite-kvstore.md#decision) requires a synchronous, binary-safe SQLite KV core while keeping application policy outside reusable infrastructure. The user-selected approach 1 narrows this work to the existing application database and `lib/db` abstraction, not the standalone `kvstore/` connection. | `src/app/migrations.zig` owns the application KV schema/version; a new application repository/transaction module under `src/app/repository/impl` (and its registration in `src/test_root.zig`) owns KV SQL and application composition; `src/lib/db.zig` remains the only DB API imported by app code. If BLOB binding is missing from the public DB abstraction, add the smallest generic `Statement` capability in `src/lib/db.zig` and its SQLite implementation without exposing C types. | Migration tests cover fresh schema, idempotence, rollback, and reopen. Repository tests cover binary keys/values, empty values, overwrite/delete behavior as applicable, and allocator/statement cleanup. Preserve existing app migrations, repositories, and outbox tests. | `make tagline-host-test TAGLINE_TEST_FILTER='KV migration|KV repository|KV transaction|outbox'` passes, and source inspection shows no app import of `storage.zig`, SQLite C types, or the standalone `kvstore` package. |
| ADR-003 same-connection atomicity | [ADR-003 Decision](../../../adr/0003-transactional-outbox.md#decision) and [Public boundary](../../../adr/0003-transactional-outbox.md#public-boundary) require the business KV mutation and outbox enqueue to be in one SQLite transaction, with explicit commit/rollback ownership and no cross-database or external-service atomicity. | An application transaction seam (new repository transaction module or the smallest equivalent) starts `Db.beginTransaction()`, passes `transaction.db()` to KV and outbox SQL helpers, and owns terminal commit/rollback. `src/app/repository/impl/outbox_repository.zig` should expose only an in-transaction enqueue helper in addition to its existing relay operations; it must not create a second transaction for the helper. `src/lib/db.zig` is the transaction lifecycle boundary. | Focused tests prove committed KV mutation plus outbox event are both visible before and after reopen; explicit rollback, KV failure, outbox constraint failure, and injected commit failure leave neither side visible. Tests also cover repeated terminal calls/use after finalization and binary/empty payloads. | A single transaction test can demonstrate that one successful commit persists the exact binary KV key/value and outbox payload together, while every failure path rolls both back and leaves the reopened database usable. |
| user-selected approach 1 | The slice request selects approach 1: integrate the KV schema and transaction seam into the existing application `Db`/migration/repository layers. This is a scope decision for this slice; ADR-002/003 remain the behavioral sources of truth. | Limit implementation to `src/app/migrations.zig`, application repository/transaction code and tests, plus the minimal `lib/db` BLOB-binding surface if required by the existing abstraction. Do not modify `kvstore/` or move the existing application outbox into another database. | A boundary test and source inspection show both writes use the same `Db.Transaction.db()` and no standalone store or raw SQLite handle is introduced. | `make tagline-host-ci` and `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` pass. |

## Scope

### Included

- Add the next application migration for a binary-safe KV table, using the
  existing `schema_migrations` transaction and an explicit schema name/version.
  Preserve the existing outbox migration and make rerunning `App.init` and
  reopening the file idempotent.
- Add the smallest application-owned KV repository API needed for binary
  put/get/delete (or the mutation/read subset required by the atomicity test),
  with copied/owned read results and SQL confined to the KV aggregate.
- Add a synchronous application transaction seam whose caller explicitly
  commits or rolls back. Its KV mutation and outbox enqueue must receive the
  same transaction-backed `*Db`; the seam must not expose SQLite C handles or
  hold a transaction across asynchronous work.
- Add an in-transaction outbox enqueue helper that binds metadata and BLOB
  payload through `lib/db`, while retaining the existing relay/claim/delivery
  repository methods and event identity semantics.
- Add migration, rollback, reopen, binary-value, successful atomic commit,
  explicit rollback, operation/constraint failure, commit-fault, terminal
  ownership, and resource-cleanup tests. Register new test modules in the
  existing host test root when needed.
- Keep documentation changes limited to this plan/handoff unless coding
  introduces a reusable public operator/API contract that needs a reference
  page; ADR-002 and ADR-003 remain the decision sources.

### Excluded

- The standalone `kvstore/` package, its private SQLite connection, public
  API, migrations, QuickJS adapter, async worker, or any attempt to bridge its
  store to the application database. Approach 1 intentionally uses the app's
  existing `Db` connection.
- New relay behavior: claims, leases, retries, dead-lettering, delivery
  acknowledgements, transport adapters, metrics, retention, or protocol
  semantics. The enqueue helper only creates the durable pending event needed
  to prove atomicity.
- HTTP/LoRaWAN/MQTT handler changes, a generic SQL escape hatch, nested
  transactions/savepoints, cross-database atomicity, or asynchronous transaction
  lifetimes.
- Direct imports of `src/lib/db/sqlite/storage.zig`, SQLite C types, or changes
  that make application code depend on a concrete database implementation.
- UI changes; no `ui/` paths are part of this slice.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='KV migration|KV repository|KV transaction|outbox'`, repeated once; inspect the transaction/repository source for same-`Db` use and forbidden SQLite/standalone-kvstore imports. | Pass: both repeated commands succeeded; individual KV migration (2/2), repository (2/2), transaction (5/5), and outbox (65/65) runs passed; source inspection found no forbidden app imports. |
| Full host verification | always | `make tagline-host-ci` | Pass on rerun; direct equivalent full test run passed 120/120. One initial run had a transient unrelated outbox allocation-failure test (119/120), then the repeated make target passed. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | Pass: `{"errors":0,"issues":[],"ok":true,"warnings":0}`. |

## State

- Status: `ready_for_owner_review`
- Owner review: `pending`
- Last workflow result: `pass`

## Handoffs

- [Planning](PLANNING_HANDOFF.md)
- [Coding](CODING_HANDOFF.md)
- [Testing](TESTING_HANDOFF.md)
- [Architecture](ARCHITECTURE_HANDOFF.md)

## Failure, restart, and resource cases

- Fresh application startup creates the KV table and migration row before the
  repository is usable; repeated migration and close/reopen preserve schema,
  committed binary keys/values, and exactly one migration record.
- A migration/schema failure rolls back its current version and leaves prior
  migrations and the database handle recoverable. `App.init` cleanup remains
  protected by its existing `errdefer database.destroy()` path.
- A successful same-connection transaction commits the KV mutation and one
  outbox event together. Reopening through `App.init` observes both exact
  binary values/payload bytes.
- Explicit rollback, invalid KV input/SQL failure, duplicate outbox identity,
  and an injected pre-COMMIT fault leave neither new row visible, both before
  and after reopen; an already committed row remains unchanged and the DB can
  be used for a subsequent transaction.
- Transaction finalization is caller-owned and terminal: commit/rollback,
  repeated finalization, mutation after finalization, and cleanup on every
  error path must not leak statements, leave the connection locked, or permit
  partial writes. No test holds the transaction across async callbacks.
- Empty and non-UTF-8/zero-containing KV keys, values, and outbox payloads
  round-trip as BLOB bytes; read results have explicit allocator ownership.

## Remaining limitations

- The objective does not prescribe public Zig type/method names, KV table
  naming beyond application ownership, whether a transaction supports delete
  in addition to put, or the exact outbox timestamp defaults. Coding should
  choose the smallest API consistent with existing repository conventions and
  document it in its handoff/tests.
- The existing `Statement` abstraction has text and integer bind helpers but no
  public BLOB bind helper. Coding must either add that minimal capability to
  `lib/db` and the SQLite backend or demonstrate an existing abstraction path;
  application code must not bypass it through `storage.zig`.
- The current `Db.Transaction.commitWithFault` hook is the available
  deterministic commit-failure seam. If its behavior is insufficient for the
  application test, extend it minimally at the lib boundary and explain why;
  do not use timing or filesystem faults.
- ADR-002's standalone package and ADR-003's later relay/QuickJS slices remain
  separate. This slice proves application integration only; it does not claim
  parity between the two KV implementations or delivery guarantees.
- Zig 0.17 compatibility must be reported by later roles; planning does not
  run the compiler. The UI gate is not applicable.

## Slice sizing

This is one reviewable slice. The migration, app-owned BLOB repository,
same-connection transaction wrapper, in-transaction outbox helper, and their
rollback/reopen tests form one atomicity boundary; splitting schema from the
transaction seam would leave the requested guarantee unverified. The
standalone `kvstore/` package and relay/transport behavior are explicitly
outside this boundary, so no split is proposed.
