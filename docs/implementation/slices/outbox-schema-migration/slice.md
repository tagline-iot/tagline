# Implementation slice: outbox-schema-migration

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

Add the SQLite transactional outbox schema, indexes, pragmas, migration wiring, and migration/restart tests without introducing relay or transport semantics.

## Requirement IDs

ADR-003 Storage model,slice 1

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| ADR-003 Storage model, slice 1 | [ADR-003 Storage model](../../../adr/0003-transactional-outbox.md#storage-model) requires a dedicated `outbox` table containing stable event identity, destination/type/aggregate metadata, binary payload, pending/processing/delivered/dead state, attempts, availability/creation timestamps, lease expiry/token, delivery timestamp, and diagnostic error; ready/expired-lease indexes; WAL and a documented `synchronous` policy. The queue entry in [SLICES.md](../../SLICES.md) narrows this pass to schema, pragmas, migrations, and restart tests. | `src/app/migrations.zig` owns the versioned application schema and migration transaction; `src/app.zig` owns SQLite initialization and connection pragmas; `src/lib/db.zig` remains the only DB abstraction consumed by application code. The schema should use explicit NOT NULL/CHECK/default constraints where the model requires them, preserve binary payloads as BLOB, and use stable `event_id`/`lease_token` values without implementing relay transitions. | Migration tests in the existing Zig test modules (preferably `src/app/migrations.zig` or a focused application test module) cover fresh creation, exact table/index metadata, pragma values, migration idempotence, persistence after close/reopen, and rollback/cleanup on migration/open failure where the current seams permit it. Existing tenant/user migration tests remain green. | A focused Zig test run shows the outbox table, required columns/constraints, ready and lease indexes, and configured `journal_mode=WAL`, `synchronous=FULL`, and bounded `busy_timeout`; running migrations twice and reopening the same file leaves one recorded outbox migration and the schema/data intact. `make tagline-host-ci` and `dokku check --format json` pass. |

## Scope

### Included

- Add the next versioned application migration for one dedicated `outbox`
  table and the two storage-model indexes: one ordered for ready events by
  availability/creation/event identity, and one ordered for expired leases by
  lease expiry.
- Configure and test the SQLite connection pragmas required by ADR-003 and
  the existing SQLite storage decision: WAL, `synchronous=FULL`, foreign keys,
  and a finite busy timeout. Keep the chosen busy-timeout value documented in
  code or the relevant reference/plan text.
- Wire the migration through the existing `App.init` path and add focused
  fresh-database, idempotence, failure/rollback, close/reopen, and resource
  cleanup coverage using temporary database files.
- Update only this slice plan/handoff as planning artifacts; the ADR remains
  the decision source of truth and does not need rewriting.

### Excluded

- Outbox enqueue APIs, same-connection transaction ownership, relay claims,
  lease recovery, publishing, retries, dead-letter behavior, transport
  adapters, wakeups, metrics, retention, quotas, or QuickJS bindings. Those
  belong to later ADR-003 slices.
- Protocol or actor semantics, application repositories, a generic SQL API,
  or a second database abstraction. No relay/transport behavior should be
  inferred merely from the presence of status and lease columns.
- Changes to the standalone `kvstore/` package or UI files; this slice owns
  the current application database and migration composition root.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `make tagline-host-test TAGLINE_TEST_FILTER='outbox migration|application restart|SQLite durability'`, followed by `make tagline-host-ci` | passed: focused schema/index/restart/pragma assertions and complete host CI pass. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | passed: `{"errors":0,"issues":[],"ok":true,"warnings":0}`. |

## State

- Status: `ready_for_owner_review`
- Owner review: `pass`
- Last workflow result: `pass`

## Handoffs

- [Planning](PLANNING_HANDOFF.md)
- [Coding](CODING_HANDOFF.md)
- [Testing](TESTING_HANDOFF.md)
- [Architecture](ARCHITECTURE_HANDOFF.md)

## Failure, restart, and resource cases

- Fresh database: all schema objects and pragmas are created before the
  application is usable, and the migration version/name is recorded once.
- Repeated startup/migration: `App.init`/migration reruns successfully without
  duplicate objects or duplicate migration rows; a closed database can be
  reopened and still reports the outbox schema, indexes, pragmas, and any
  committed fixture row.
- Migration failure: an induced schema/migration error rolls back the current
  migration and does not advance `schema_migrations`; already committed prior
  versions remain available. The test must use an isolated temporary file and
  must not damage the repository database.
- Resource cleanup: statements and transactions are finalized/rolled back on
  every assertion or error path, database handles are destroyed after each
  test, and WAL sidecar files/temp directories are cleaned by the test helper.
- Scope guard: tests inspect schema and persistence only; they do not claim
  delivery, claiming, retry, or transport semantics.

## Remaining limitations

- ADR-003 names the outbox fields semantically but does not prescribe exact
  SQLite affinities, timestamp units, status encoding, lease-token encoding,
  or a numeric busy-timeout value. The coding role must choose consistent
  values that preserve binary payloads and the existing SQLite style, then
  assert them through schema/pragma tests and record the choice in its
  handoff. A stable `event_id` primary key and explicit state constraint are
  required; exact relay transition behavior is deferred.
- The ADR does not explicitly say whether `tenant_id` is an outbox column.
  The implementation should include it only if the existing application/actor
  boundary makes it part of the persisted event identity, and must explain the
  choice in the coding handoff rather than silently coupling this schema to
  actor transport.
- SQLite open currently performs connection setup in the application
  composition root while migrations are application-owned. Keep that boundary
  unless a minimal lib change is needed to make pragma failures observable;
  do not expose SQLite C types to application tests.
- The UI test gate is not applicable. No implementation or full test suite was
  run during planning.

## Slice sizing

This is one reviewable slice. The schema, indexes, connection pragmas,
versioned migration, and restart/idempotence tests are one coupled persistence
boundary and are small enough for one coding/testing/architecture pass. Relay
and transaction API work is explicitly independent and already split into
later slices, so no further split is proposed.
