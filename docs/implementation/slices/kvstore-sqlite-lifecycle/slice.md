# Implementation slice: kvstore-sqlite-lifecycle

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

Implement SQLite open/close lifecycle, required pragmas, ordered migrations, and stable SQLite error mapping for the standalone kvstore core; prove reopen and migration behavior.

## Requirement IDs

ADR-002 §5,§12,S02

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-002 §5 | [ADR-002](../../../adr/0002-sqlite-kvstore.md), Decision: SQLite uses WAL, `synchronous=FULL` for critical state, foreign keys, and a busy timeout. The S02 queue entry in [SLICES.md](../../SLICES.md) scopes this to the standalone kvstore core. ADR-002 has no literal numbered §5 heading; these decision statements are the operative source. | `kvstore/src/root.zig` and a package-local SQLite lifecycle module; keep the SQLite handle private behind the public `Store` API. Update `kvstore/README.md` if the lifecycle contract or command needs documenting. | Add package tests that open a temporary file, query `journal_mode`, `synchronous`, `foreign_keys`, and `busy_timeout`, then close and reopen it. Assert the configured values on both opens and exercise cleanup on initialization failure. | `cd kvstore && zig build test` passes; the focused test output demonstrates all required pragma values and a successful close/reopen. |
| ADR-002 §12 | [ADR-002](../../../adr/0002-sqlite-kvstore.md), Decision: the core is a synchronous SQLite library using migrations; the S02 queue entry explicitly requires migrations and stable SQLite error mapping. ADR-002 has no literal numbered §12 heading, so the decision and S02 entry are the operative source. | The same lifecycle module and public `kvstore` exports; a migration registry/version table owned by the core. No application migration files or root `src/lib/db` code. | Add tests with a fresh database and a pre-seeded lower migration version: migrations run in ascending order exactly once, the recorded version is durable across reopen, and a failing migration returns the mapped error without advancing the version. Add result-code mapping tests for representative SQLite status codes and an open/path failure. | `cd kvstore && zig build test` passes with assertions for ordered application, idempotent reopen, rollback/no version advance, and deterministic public error values. |
| S02 | [SLICES.md](../../SLICES.md) defines this slice as “SQLite open/close, pragmas, migrations, and stable error mapping” after `kvstore-scaffold`; the existing [kvstore scaffold](../kvstore-scaffold/slice.md) establishes the isolated package and SQLite FFI. | `kvstore/src/root.zig`, new package-local lifecycle/error/migration source as needed, package build wiring, focused lifecycle tests, and the package README only if public usage is otherwise unclear. | Reopen test against a real temporary SQLite file; migration ordering/idempotence/failure tests; pragma verification; error mapping tests; resource cleanup assertions via test cleanup and repeat runs. | Isolated package test/build succeeds without root application, QuickJS, or libuv dependencies, and repeated open/close/reopen tests leave no live handle or test artifact. |

## Scope

### Included

- A synchronous public store open/close lifecycle for file-backed SQLite, with
  ownership-safe cleanup on every success and failure path.
- Deterministic initialization of WAL, `synchronous=FULL`, foreign keys, and a
  documented busy-timeout value. The public API must not expose raw SQLite
  handles or depend on the root application database layer.
- An ordered, versioned migration runner with durable migration metadata,
  idempotent reopen behavior, and transactional failure handling. Keep the
  migration registry small and package-owned; the key-value schema and CRUD
  belong to later slices unless a metadata table is required by the runner.
- A stable public error set and one translation boundary from SQLite return
  codes/open failures/initialization failures into that set. Preserve enough
  distinction for invalid paths, busy/locked databases, constraint failures,
  corruption, and generic SQLite failures where the FFI exposes them.
- Focused package tests proving pragma state, close/reopen persistence,
  migration order and durability, failed-migration rollback, and error
  stability.

### Excluded

- Key/value CRUD, binary key/value ownership, versions, TTL, scans, CAS,
  counters, batches, or protocol-specific tables; those are later slices.
- The root application’s `src/lib/db` implementation, `src/app/migrations.zig`,
  libuv/QuickJS adapters, tenant isolation, and LoRaWAN/MQTT policy.
- A worker thread, asynchronous completion API, backup/checkpoint policy,
  crash-recovery/benchmark claims, or cross-process coordination beyond the
  configured SQLite busy timeout.
- New ADRs or changes to ADR-002’s numbering. The missing literal §5/§12
  headings are recorded as a traceability limitation below.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` | Does not apply: no `ui/` paths are in scope. |
| Focused behavior | always | `cd kvstore && zig build test`; inspect the package source for absence of `QuickJS`, `libuv`, and root application imports; repeat the lifecycle test so a database can be opened, closed, and reopened without leaked handles or stale migration state. | Passed: independently observed full and repeated focused tests passed (6/6 package tests), all four pragma values were asserted on both opens, invalid registries were rejected before SQLite initialization, and the lower-version migration/reopen scenario passed. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | Passed: `{"errors":0,"issues":[],"ok":true,"warnings":0}`. |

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

- Opening a new database creates its parent directory only if the public
  contract already permits that behavior; otherwise it returns a stable mapped
  error. Test an invalid/unwritable path and ensure a partially opened handle
  is closed before returning.
- A pragma or migration statement failure must close/finalize all SQLite
  resources and must not leave the migration version advanced. A migration that
  creates an object and then fails must be rolled back as one unit.
- Reopening an existing database must reapply/verify required pragmas safely,
  skip already-recorded migrations, and preserve the highest committed version.
- Migration order must be deterministic even when the registry is declared out
  of order; duplicate/non-contiguous versions should fail before mutating the
  database if the API validates those invariants.
- SQLite `BUSY`/`LOCKED`, constraint, corruption, and generic failures must map
  to stable public errors rather than leaking raw C integers. Tests should use
  deterministic SQL/path fixtures rather than timing-sensitive contention where
  possible.
- Every successful store and statement/transaction allocation gets immediate
  cleanup; tests must remove temporary files and tolerate the package's cache
  directories as ignored build output.

## Remaining limitations

- ADR-002 is a short narrative decision and contains no literal numbered §5 or
  §12 headings. This plan maps those supplied labels to the explicit SQLite
  pragma sentence, the synchronous migration/core decision, and S02 in
  `docs/implementation/SLICES.md`; the owner should not claim more detailed
  semantics than those sources provide.
- ADR-002 does not specify the busy-timeout duration, migration table/registry
  names, initial migration contents, exact public error names, or whether the
  store creates parent directories. Coding must choose one deterministic,
  minimal contract, test it, and document any user-visible choice in the
  package README or handoff. Avoid tying later CRUD schema decisions to this
  lifecycle slice.
- The current host/compiler is known from the predecessor slice to be Zig
  0.16.0 while ADR-002 targets Zig 0.17. The coding and testing roles must
  record the actual compiler and distinguish compatibility evidence from Zig
  0.17 validation.
- A true crash/restart or cross-process WAL recovery proof is S10 scope. This
  slice proves normal close/reopen and migration durability only.

## Slice sizing

This is one reviewable slice. Open/close ownership, initialization pragmas,
migration transactionality, and SQLite error translation are one lifecycle
boundary and can be tested through the standalone package without CRUD or
adapter code. Splitting them would leave each part without a usable store
initialization contract; the later slices remain independently bounded.
