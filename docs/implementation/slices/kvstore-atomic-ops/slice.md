# Implementation slice: kvstore-atomic-ops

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

Implement atomic batches, compare-and-swap, versioning, atomic increments, rollback behavior, and concurrency coverage for the kvstore.

## Requirement IDs

ADR-002 §6,S04

## Scope and source of truth

Before editing, map each requirement to its authoritative specification, issue, documentation, or existing behavior; the owning package or module; the source paths; the tests; the exclusions; and one observable acceptance gate.

| Requirement | Source of truth | Paths | Tests | Acceptance gate |
| --- | --- | --- | --- | --- |
| ADR-002 §6 | [ADR-002](../../../adr/0002-sqlite-kvstore.md), Decision: the synchronous core supplies transactional persistence, CAS, and atomic counters while keeping SQLite private and independent of host/protocol runtimes. ADR-002 has no literal §6 heading; this decision and the S04 queue entry are the operative source. | `kvstore/src/root.zig` owns the public atomic API and all SQL. Extend `kvstore_entries` with durable per-row version metadata and use one SQLite connection/transaction boundary per public batch or atomic operation. `kvstore/README.md` documents the operation, version, ownership, and failure contracts. | Root/package tests for successful and failed batches, CAS match/mismatch, version progression, increments, rollback, reopen durability, and concurrent writers. Preserve the existing CRUD and allocator tests. | `cd kvstore && zig build test --global-cache-dir /tmp/tagline-zig-cache --summary all` passes repeatedly; tests prove a failed batch leaves every affected key and version unchanged and concurrent increments have no lost updates. |
| S04 | [Implementation queue](../../SLICES.md) defines this bounded slice as batches, CAS, versioning, atomic increments, rollback, and concurrency coverage after S03 CRUD. The existing `Store`/SQLite lifecycle in `kvstore/src/root.zig` and the package build in `kvstore/build.zig` are the implementation/test boundary. | Add the smallest synchronous API that composes these behaviors: a batch operation list executed in one `BEGIN IMMEDIATE`/commit-or-rollback transaction; per-key monotonic versions; CAS that reports mismatch without mutation; and an atomic signed-counter operation. Do not expose SQLite handles or host-runtime types. | Use temporary database files and at least two independently opened `Store`s for contention. Assert that a batch containing an invalid operation or failed CAS rolls back earlier writes, successful writes advance versions exactly once, CAS mismatch does not advance them, and N concurrent increments produce the exact final count. | Focused package tests pass with no allocator leaks, all prepared statements finalize, the reopened store sees committed values/versions, and source review finds no QuickJS/libuv/root-application dependency. |

## Scope

### Included

- A package-owned schema evolution from the CRUD table that adds a non-null
  per-row version and any counter representation needed by the chosen public
  increment API, without changing the existing binary key/value ownership
  contract.
- Synchronous atomic operations in `kvstore/src/root.zig`: a bounded batch
  containing put/delete/increment (and, if useful for one coherent SQL path,
  CAS) operations; compare-and-swap with an explicit expected-version result;
  version reads/results sufficient to observe each mutation; and an atomic
  signed increment.
- One transaction for every batch, with rollback on any bind/step/CAS or
  validation failure. A failed CAS is a normal non-mutating result when used
  alone, but a failed CAS inside a batch aborts that batch so callers cannot
  observe a partial write set.
- Tests covering transaction rollback, durable versions, CAS match and
  mismatch, overflow/invalid-counter behavior, reopen persistence, two-store
  contention, and repeated concurrent increments. Keep tests deterministic,
  bounded, and independent of application code.
- `kvstore/README.md` updates for the public signatures/semantics, including
  version numbering, counter encoding, batch ownership, and whether batch
  inputs are copied before SQLite work begins.

### Excluded

- Scans, cursors, TTL/expiry cleanup, quotas, tenants, async workers, QuickJS,
  libuv, protocol-specific counters, replication, crash/restart guarantees,
  and performance benchmarking; those belong to later queue slices or ADR
  open validation.
- A general user-held transaction API, nested transactions/savepoints exposed
  publicly, cross-process coordination beyond SQLite's configured busy
  timeout, or a change to the root application's `src/lib/db` layer.
- Replacing the existing arbitrary-byte value API with text or exposing raw
  SQLite statements/handles.

## Acceptance gates

| Gate | Applies when | Command or evidence | Result |
| --- | --- | --- | --- |
| Tests | changes under ui/ | `cd ui && npm test` |  |
| Focused behavior | always | `cd kvstore && zig build test --global-cache-dir /tmp/tagline-zig-cache --summary all`; repeat it; use the full suite as the focused evidence because the available Zig 0.16.0 test runner rejects `--test-filter` and the package has no supported filter option; run `zig version`; inspect the package for forbidden host-runtime imports and public SQLite handles. | Passed correction pass: 14/14 tests passed twice; Zig 0.16.0 and source-boundary checks passed. |
| Documentation | always | `/Users/viktornareiko/Code/side/dokku/target/release/dokku check --format json` | Passed: `{"errors":0,"issues":[],"ok":true,"warnings":0}` |

## State

- Status: `ready_for_owner_review`
- Owner review: `changes_requested` (architecture pass 1)
- Last workflow result: `pass`

## Handoffs

- [Planning](PLANNING_HANDOFF.md)
- [Coding](CODING_HANDOFF.md)
- [Testing](TESTING_HANDOFF.md)
- [Architecture](ARCHITECTURE_HANDOFF.md)

## Failure, restart, and resource cases

- A fresh database and a CRUD-created database must both migrate the new
  columns without losing existing rows or resetting their versions. Reopen
  must preserve committed values, versions, and counters.
- Every batch must finalize all statements and roll back on validation, bind,
  step, overflow, counter-decoding, or CAS failure. Verify both the values and
  versions of every key touched before the failure; no partial commit is
  acceptable.
- A CAS against a missing key, a stale version, or an invalid expected state
  must have a deterministic non-mutating result. A matching CAS must replace
  the complete value and advance that key's version exactly once.
- Increment must serialize concurrent writers, reject a non-counter value and
  signed overflow without mutation, and define the initial value for a
  missing key. Tests must verify the exact result rather than merely absence
  of an error.
- A second `Store` opened on the same file must either wait through the
  configured busy timeout or return the stable `error.Busy`; tests must close
  both stores on every path and avoid asserting an undocumented scheduling
  order.
- Returned values must remain caller-owned and valid after statement
  finalization. Batch input memory must not be borrowed after the call returns;
  all temporary allocations and stores must be cleaned up on success and
  failure.

## Remaining limitations

- ADR-002 is narrative and has no literal numbered §6 heading or exact S04
  signatures. The recommended implementation contract is: versions start at
  1 for an inserted row and increase by one per successful row mutation; a
  CAS mismatch returns a normal false/mismatch result without mutation; a
  batch CAS mismatch aborts the whole batch; and a missing-key increment starts
  from zero. Coding must make the concrete Zig types and result names public
  and document them in `kvstore/README.md`.
- The ADR does not specify how an integer counter coexists with arbitrary
  binary values. Prefer a dedicated nullable SQLite integer/counter field (or
  an equally explicit representation) so normal BLOB values remain binary
  safe; if coding instead uses an encoded BLOB, it must document the encoding,
  reject malformed values deterministically, and test it. This is the one API
  choice most likely to require a follow-up ADR if consumers need a different
  representation.
- The current package was previously validated with Zig 0.16.0 while the ADR
  targets Zig 0.17. Record the compiler actually used and do not claim
  Zig-0.17 compatibility unless that compiler is available.
- SQLite concurrency coverage demonstrates serialized same-file writers and
  no lost updates in this process; it is not a crash-recovery, multi-process
  benchmark, or production throughput claim.

## Slice sizing

This remains one reviewable slice. Batches, CAS, versions, and increments all
depend on the same per-row version and transaction machinery; rollback and
concurrency tests are the evidence that the machinery is actually atomic.
The API remains synchronous and package-local, keeping the change to one
module plus its package reference/tests. Splitting these operations would
duplicate schema and transaction decisions and weaken the end-to-end atomicity
proof.
